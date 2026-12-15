import Foundation
import NIOCore
import NIOHTTP1
import NIOSSL
import TestKitShared
import TunnelCore

/// Pipeline handler names, so the CONNECT path can swap the HTTP codecs for a
/// raw relay without guessing positions.
public enum ProxyPipelineNames {
    public static let httpDecoder = "proxy.httpDecoder"
    public static let httpEncoder = "proxy.httpEncoder"
    public static let handler = "proxy.handler"
    public static let relay = "proxy.relay"
    public static let upstreamRelay = "proxy.upstreamRelay"
    public static let writability = "proxy.writability"
}

/// One client connection.
///
/// Plain HTTP/1.1 requests are proxied with the NIO HTTP codecs: the request
/// line is rewritten to origin form, proxy hop headers are stripped, and body
/// chunks are forwarded as they arrive (never buffered). `CONNECT` switches the
/// pipeline to a raw byte relay (phase 5) — phase 6 replaces that with TLS
/// decryption for inspected hosts.
final class ProxyConnectionHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private enum Mode {
        case http
        case tunnel
        /// Decrypted HTTP inside a CONNECT tunnel (phase 6).
        case mitm
    }

    private let runtime: ProxyRuntime
    private let connector: UpstreamConnector
    private let mitm: MITMContext?
    private let requestTimeout: TimeAmount
    private let idleTimeout: TimeAmount
    private let onSession: (CapturedSession) -> Void
    private let onClientHandshake: (_ host: String, _ port: Int, _ succeeded: Bool) -> Void

    private var mode: Mode = .http
    private var upstream: Channel?
    private var state: ProxySessionState?
    private var finisher: SessionFinisher?
    private var timeoutTask: Scheduled<Void>?
    private var isClosed = false

    init(
        runtime: ProxyRuntime,
        connector: UpstreamConnector,
        mitm: MITMContext?,
        requestTimeout: TimeAmount,
        idleTimeout: TimeAmount,
        onSession: @escaping (CapturedSession) -> Void,
        onClientHandshake: @escaping (_ host: String, _ port: Int, _ succeeded: Bool) -> Void = { _, _, _ in }
    ) {
        self.runtime = runtime
        self.connector = connector
        self.mitm = mitm
        self.requestTimeout = requestTimeout
        self.idleTimeout = idleTimeout
        self.onSession = onSession
        self.onClientHandshake = onClientHandshake
    }

    // MARK: - Inbound

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch mode {
        case .http:
            break
        case .mitm, .tunnel:
            // The HTTP handler is removed once the pipeline switches, but if a
            // part arrives in the same read cycle it must not be swallowed.
            context.fireChannelRead(data)
            return
        }
        switch unwrapInboundIn(data) {
        case .head(let head):
            handleHead(head, context: context)
        case .body(let buffer):
            state?.addRequestBytes(buffer.readableBytes)
            upstream?.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(buffer)), promise: nil)
        case .end(let trailers):
            upstream?.writeAndFlush(HTTPClientRequestPart.end(trailers), promise: nil)
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        upstream?.setOption(ChannelOptions.autoRead, value: context.channel.isWritable).whenFailure { _ in }
        context.fireChannelWritabilityChanged()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        failCurrentSession(reason: "client error: \(error)")
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        isClosed = true
        upstream?.close(promise: nil)
        finishCurrentSession()
        context.fireChannelInactive()
    }

    // MARK: - Request handling

    private func handleHead(_ head: HTTPRequestHead, context: ChannelHandlerContext) {
        timeoutTask?.cancel()
        if head.method == .CONNECT {
            handleConnect(head, context: context)
        } else {
            handlePlainHTTP(head, context: context)
        }
    }

    private func handlePlainHTTP(_ head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard let target = ProxyRequestTarget.parse(requestHead: head) else {
            respondAndFinish(context: context, status: .badRequest, state: nil, reason: "bad request target")
            return
        }
        let sessionState = ProxySessionState(
            scheme: target.scheme,
            method: head.method.rawValue,
            host: target.host,
            port: target.port,
            path: target.path,
            state: .tunnel
        )
        state = sessionState
        let finisher = SessionFinisher(state: sessionState, recorder: onSession)
        self.finisher = finisher
        scheduleRequestTimeout(context: context, finisher: finisher)

        // Stop reading while the upstream connects; bounded by the socket.
        context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }

        connector.connect(host: target.host, port: target.port, on: context.eventLoop).whenComplete { [weak self] result in
            guard let self else { return }
            context.eventLoop.execute {
                switch result {
                case .failure(let error):
                    self.respondAndFinish(
                        context: context,
                        status: .badGateway,
                        state: finisher,
                        reason: "upstream connect failed: \(error)"
                    )
                case .success(let (channel, _)):
                    self.attachUpstream(channel, head: head, target: target, context: context, finisher: finisher)
                }
            }
        }
    }

    private func attachUpstream(
        _ channel: Channel,
        head: HTTPRequestHead,
        target: ProxyRequestTarget,
        context: ChannelHandlerContext,
        finisher: SessionFinisher
    ) {
        upstream = channel
        let clientChannel = context.channel
        let responseHandler = UpstreamHTTPHandler(
            finisher: finisher,
            clientChannel: clientChannel,
            onFinished: { [weak self] in
                // The response handler closes the client only after the final
                // `.end` write completes; closing here would cut the tail.
                self?.timeoutTask?.cancel()
            }
        )
        var rewritten = head
        rewritten.uri = target.originForm
        rewritten.headers = ProxyHeaderPolicy.sanitizedHeaders(head.headers)

        channel.pipeline.addHandlers([
            HTTPRequestEncoder(),
            ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .dropBytes)),
            responseHandler
        ]).flatMap {
            channel.writeAndFlush(HTTPClientRequestPart.head(rewritten))
        }.flatMap {
            context.channel.setOption(ChannelOptions.autoRead, value: true)
        }.whenFailure { error in
            context.eventLoop.execute {
                self.respondAndFinish(
                    context: context,
                    status: .badGateway,
                    state: finisher,
                    reason: "upstream setup failed: \(error)"
                )
            }
        }
    }

    private func handleConnect(_ head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard let (host, port) = ProxyRequestTarget.parseConnect(uri: head.uri) else {
            respondAndFinish(context: context, status: .badRequest, state: nil, reason: "bad CONNECT target")
            return
        }
        let isBypassed = runtime.isBypassed(host: host)
        let canDecrypt = mitm != nil && runtime.shouldDecrypt(host: host)
        let sessionState = ProxySessionState(
            scheme: "https",
            method: "CONNECT",
            host: host,
            port: port,
            path: "",
            state: canDecrypt ? .decrypted : (isBypassed ? .bypassed : .tunnel)
        )
        state = sessionState
        let finisher = SessionFinisher(state: sessionState, recorder: onSession)
        self.finisher = finisher
        scheduleRequestTimeout(context: context, finisher: finisher)

        context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }

        if canDecrypt, let mitm {
            let leafContext: NIOSSLContext
            do {
                leafContext = try mitm.leafCertCache.context(for: host)
            } catch {
                // A leaf could not be issued: fall back to a metadata-only
                // tunnel instead of breaking the user's connection.
                sessionState.setState(.tunnel)
                connectAndTunnel(host: host, port: port, context: context, finisher: finisher)
                return
            }
            startMITM(host: host, port: port, leafContext: leafContext, context: context, finisher: finisher)
        } else {
            connectAndTunnel(host: host, port: port, context: context, finisher: finisher)
        }
    }

    private func connectAndTunnel(
        host: String,
        port: Int,
        context: ChannelHandlerContext,
        finisher: SessionFinisher
    ) {
        connector.connect(host: host, port: port, on: context.eventLoop).whenComplete { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.respondAndFinish(
                    context: context,
                    status: .badGateway,
                    state: finisher,
                    reason: "upstream connect failed: \(error)"
                )
            case .success(let (channel, _)):
                self.upstream = channel
                self.switchToTunnel(context: context, finisher: finisher)
            }
        }
    }

    // MARK: - MITM start

    private func startMITM(
        host: String,
        port: Int,
        leafContext: NIOSSLContext,
        context: ChannelHandlerContext,
        finisher: SessionFinisher
    ) {
        guard let mitm else {
            finisher.state.setState(.tunnel)
            connectAndTunnel(host: host, port: port, context: context, finisher: finisher)
            return
        }

        let serverTLS: NIOSSLServerHandler
        do {
            serverTLS = try NIOSSLServerHandler(context: leafContext)
        } catch {
            finisher.state.setState(.tunnel)
            connectAndTunnel(host: host, port: port, context: context, finisher: finisher)
            return
        }

        let responseHead = HTTPResponseHead(version: .http1_1, status: .ok)
        context.writeAndFlush(wrapOutboundOut(.head(responseHead))).whenComplete { [weak self] result in
            guard let self else { return }
            context.eventLoop.execute {
                if case .failure(let error) = result {
                    self.respondAndFinish(
                        context: context,
                        status: .badGateway,
                        state: finisher,
                        reason: "200 response failed: \(error)"
                    )
                    return
                }
                self.installMITMPipeline(
                    host: host,
                    port: port,
                    serverTLS: serverTLS,
                    mitm: mitm,
                    context: context,
                    finisher: finisher
                )
            }
        }
    }

    private func installMITMPipeline(
        host: String,
        port: Int,
        serverTLS: NIOSSLServerHandler,
        mitm: MITMContext,
        context: ChannelHandlerContext,
        finisher: SessionFinisher
    ) {
        mode = .mitm
        timeoutTask?.cancel()
        timeoutTask = nil

        let clientChannel = context.channel
        let onClientHandshake = self.onClientHandshake
        // The request/idle timeout lives on the MITM handler: this handler is
        // removed from the pipeline below, so a timer owned by it would lose
        // its context and never fire.
        let handler = MITMClientHandler(
            runtime: runtime,
            connector: connector,
            mitm: mitm,
            finisher: finisher,
            targetHost: host,
            targetPort: port,
            eventLoop: context.eventLoop,
            requestTimeout: requestTimeout,
            idleTimeout: idleTimeout,
            onClientHandshake: { succeeded in
                onClientHandshake(host, port, succeeded)
            },
            onFinished: {}
        )

        let pipeline = clientChannel.pipeline
        do {
            // Already on the event loop here, so the synchronous view avoids a
            // chain of futures for a straight-line pipeline rewrite.
            let sync = pipeline.syncOperations
            try sync.removeHandler(name: ProxyPipelineNames.httpEncoder)
            try sync.removeHandler(name: ProxyPipelineNames.httpDecoder)
            try sync.addHandler(serverTLS, name: MITMPipelineNames.serverTLS, position: ChannelPipeline.SynchronousOperations.Position.first)
            try sync.addHandler(
                HTTPResponseEncoder(),
                name: MITMPipelineNames.httpEncoder,
                position: .before(self)
            )
            try sync.addHandler(
                ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)),
                name: MITMPipelineNames.httpDecoder,
                position: .before(self)
            )
            try sync.addHandler(
                handler,
                name: MITMPipelineNames.handler,
                position: .before(self)
            )
            _ = try sync.removeHandler(name: ProxyPipelineNames.handler)
            clientChannel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        } catch {
            finisher.state.fail("mitm pipeline failed: \(error)")
            finisher.finish()
            clientChannel.close(promise: nil)
        }
    }

    // MARK: - CONNECT switch

    private func switchToTunnel(context: ChannelHandlerContext, finisher: SessionFinisher) {
        guard let upstream else { return }
        timeoutTask?.cancel()
        let responseHead = HTTPResponseHead(version: .http1_1, status: .ok)
        context.writeAndFlush(wrapOutboundOut(.head(responseHead))).whenComplete { [weak self] result in
            guard let self else { return }
            context.eventLoop.execute {
                if case .failure(let error) = result {
                    self.respondAndFinish(
                        context: context,
                        status: .badGateway,
                        state: finisher,
                        reason: "200 response failed: \(error)"
                    )
                    return
                }
                self.installRelays(context: context, upstream: upstream, finisher: finisher)
            }
        }
    }

    private func installRelays(
        context: ChannelHandlerContext,
        upstream: Channel,
        finisher: SessionFinisher
    ) {
        mode = .tunnel
        timeoutTask?.cancel()
        timeoutTask = nil

        let clientChannel = context.channel
        let clientRelay = TunnelRelayHandler(
            peer: upstream,
            countsRequestBytes: true,
            timeout: idleTimeout,
            finisher: finisher
        )
        let upstreamRelay = TunnelRelayHandler(
            peer: clientChannel,
            countsRequestBytes: false,
            timeout: idleTimeout,
            finisher: finisher
        )

        // The relay goes first so tunneled bytes never reach the HTTP handler,
        // whose inbound type is an HTTP part. The HTTP handler itself cannot be
        // removed from inside its own callback stack (NIO reports
        // "Unremovable handler"), so it is removed on the next loop turn.
        clientChannel.pipeline.removeHandler(name: ProxyPipelineNames.httpEncoder).flatMap {
            clientChannel.pipeline.addHandler(
                clientRelay,
                name: ProxyPipelineNames.relay,
                position: .first
            )
        }.flatMap {
            clientChannel.pipeline.removeHandler(name: ProxyPipelineNames.httpDecoder)
        }.flatMap {
            upstream.pipeline.addHandler(upstreamRelay, name: ProxyPipelineNames.upstreamRelay)
        }.flatMap {
            clientChannel.setOption(ChannelOptions.autoRead, value: true)
        }.flatMap {
            upstream.setOption(ChannelOptions.autoRead, value: true)
        }.whenComplete { result in
            clientChannel.eventLoop.execute {
                _ = clientChannel.pipeline.removeHandler(name: ProxyPipelineNames.handler)
            }
            switch result {
            case .success:
                break
            case .failure(let error):
                finisher.state.fail("relay setup failed: \(error)")
                finisher.finish()
                clientChannel.close(promise: nil)
                upstream.close(promise: nil)
            }
        }
    }

    // MARK: - Helpers

    private func scheduleRequestTimeout(context: ChannelHandlerContext, finisher: SessionFinisher) {
        let timeout = requestTimeout
        timeoutTask?.cancel()
        timeoutTask = context.eventLoop.scheduleTask(in: timeout) { [weak self] in
            guard let self else { return }
            if finisher.state.status == 0 {
                self.respondAndFinish(context: context, status: .gatewayTimeout, state: finisher, reason: "timeout")
            } else {
                finisher.state.fail("timeout")
                finisher.finish()
                context.channel.close(promise: nil)
            }
        }
    }

    private func respondAndFinish(
        context: ChannelHandlerContext,
        status: HTTPResponseStatus,
        state: SessionFinisher?,
        reason: String
    ) {
        state?.state.fail(reason)
        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: "0")
        headers.add(name: "Connection", value: "close")
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        context.writeAndFlush(wrapOutboundOut(.head(head))).flatMap { [weak self] in
            guard let self else { return context.eventLoop.makeSucceededVoidFuture() }
            return context.writeAndFlush(self.wrapOutboundOut(.end(nil)))
        }.flatMap {
            context.channel.close()
        }.whenFailure { _ in
            context.channel.close(promise: nil)
        }
        state?.finish()
        upstream?.close(promise: nil)
        upstream = nil
    }

    private func failCurrentSession(reason: String) {
        finisher?.state.fail(reason)
        finisher?.finish()
    }

    private func finishCurrentSession() {
        finisher?.finish()
    }
}
