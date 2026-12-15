import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOTLS
import TestKitShared

/// Everything the capture path needs for TLS interception, created once by
/// `ProxyServer` (the upstream context loads trust roots, which is blocking).
///
/// Rules and the body capture limit are deliberately NOT stored here: they are
/// read from `ProxyRuntime` per request so a `reload` applies to the next
/// request without restarting the listener.
public final class MITMContext {
    public let leafCertCache: LeafCertCache
    public let upstreamTLSContext: NIOSSLContext
    public let fileIO: NonBlockingFileIO
    public let bodies: BodyStore?
    public let mapLocalDirectoryPath: String?

    public init(
        leafCertCache: LeafCertCache,
        upstreamTLSContext: NIOSSLContext,
        fileIO: NonBlockingFileIO,
        bodies: BodyStore?,
        mapLocalDirectoryPath: String? = nil
    ) {
        self.leafCertCache = leafCertCache
        self.upstreamTLSContext = upstreamTLSContext
        self.fileIO = fileIO
        self.bodies = bodies
        self.mapLocalDirectoryPath = mapLocalDirectoryPath
    }
}

/// Names for the decrypted pipeline. Kept separate from `ProxyPipelineNames` so
/// the tunnel path and the MITM path never collide.
enum MITMPipelineNames {
    static let serverTLS = "mitm.serverTLS"
    static let httpEncoder = "mitm.httpEncoder"
    static let httpDecoder = "mitm.httpDecoder"
    static let handler = "mitm.handler"
    static let clientTLS = "mitm.clientTLS"
    static let requestEncoder = "mitm.requestEncoder"
    static let responseDecoder = "mitm.responseDecoder"
    static let upstreamHandler = "mitm.upstreamHandler"
}

/// Waits for both body-capture futures before the session snapshot is recorded,
/// so captured byte counts/truncation flags are never lost to a background
/// file write.
final class MITMCaptureTracker {
    private let finisher: SessionFinisher
    private let eventLoop: EventLoop
    private var requestFuture: EventLoopFuture<Void>?
    private var responseFuture: EventLoopFuture<Void>?
    private var ended = false
    private var recorded = false

    init(finisher: SessionFinisher, eventLoop: EventLoop) {
        self.finisher = finisher
        self.eventLoop = eventLoop
    }

    func trackRequest(_ future: EventLoopFuture<Void>) {
        requestFuture = future
    }

    func trackResponse(_ future: EventLoopFuture<Void>) {
        responseFuture = future
    }

    func end() {
        guard !ended else { return }
        ended = true
        maybeRecord()
    }

    private func maybeRecord() {
        guard ended, !recorded else { return }
        recorded = true
        let request = requestFuture ?? eventLoop.makeSucceededVoidFuture()
        let response = responseFuture ?? eventLoop.makeSucceededVoidFuture()
        EventLoopFuture<Void>.andAllComplete([request, response], on: eventLoop).whenComplete { [finisher] _ in
            finisher.finish()
        }
    }
}

/// Request + idle timeout for one decrypted connection.
///
/// It is owned by the channel (the scheduled task and the close callback keep
/// it alive), not by a pipeline handler, so it keeps working after the
/// CONNECT handler is removed and after a WebSocket upgrade swaps the HTTP
/// handlers for a byte relay. A check that sees no new request/response bytes
/// since the previous check closes the connection: the first check runs after
/// `requestTimeout`, later ones every `idleTimeout`.
final class MITMTimeoutWatchdog {
    private let channel: Channel
    private let finisher: SessionFinisher
    private let requestTimeout: TimeAmount
    private let idleTimeout: TimeAmount
    private var task: Scheduled<Void>?
    private var lastBytes = 0
    private var stopped = false

    init(channel: Channel, finisher: SessionFinisher, requestTimeout: TimeAmount, idleTimeout: TimeAmount) {
        self.channel = channel
        self.finisher = finisher
        self.requestTimeout = requestTimeout
        self.idleTimeout = idleTimeout
    }

    /// Must run on the channel's event loop.
    func start() {
        lastBytes = totalBytes()
        schedule(after: requestTimeout)
        channel.closeFuture.whenComplete { [self] _ in
            stopped = true
            task?.cancel()
            task = nil
        }
    }

    private func schedule(after delay: TimeAmount) {
        guard !stopped else { return }
        task = channel.eventLoop.scheduleTask(in: delay) { [self] in
            check()
        }
    }

    private func check() {
        guard !stopped, channel.isActive else { return }
        let bytes = totalBytes()
        if bytes != lastBytes {
            lastBytes = bytes
            schedule(after: idleTimeout)
            return
        }
        let state = finisher.state
        if state.status == 0 {
            state.fail("mitm timeout")
        } else if state.status != 101 {
            state.fail("idle timeout")
        }
        // channelInactive on the handlers records the session (after the body
        // capture futures complete).
        channel.close(promise: nil)
    }

    private func totalBytes() -> Int {
        finisher.state.requestBytes + finisher.state.responseBytes
    }
}

/// Decrypted client side: reads HTTP/1.1 requests from the browser, connects
/// the upstream on the first request head (so `mapLocal` can answer without a
/// connection), streams request bodies while capturing their prefix, and
/// forwards everything to the upstream pipeline.
final class MITMClientHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let runtime: ProxyRuntime
    private let connector: UpstreamConnector
    private let mitm: MITMContext
    private let finisher: SessionFinisher
    private let targetHost: String
    private let targetPort: Int
    private let requestTimeout: TimeAmount
    private let idleTimeout: TimeAmount
    private let onClientHandshake: (_ succeeded: Bool) -> Void
    private let onFinished: () -> Void
    private let maxPendingBytes = 4 * 1_024 * 1_024
    private let tracker: MITMCaptureTracker

    /// Snapshot of the runtime rules/limit taken at the request head, so one
    /// request is evaluated against one consistent rule set.
    private var rules: [Rule] = []
    private var bodyLimit = 0

    private var upstream: Channel?
    private var upstreamReady = false
    /// Head held back while the request body is buffered for a rewrite.
    private var heldHead: HTTPRequestHead?
    private var pendingParts: [HTTPServerRequestPart] = []
    private var pendingBytes = 0
    private var requestHead: HTTPRequestHead?
    private var requestCapture: BodyCapture?
    private var requestStartedAt: Date?
    private var didFinish = false
    private var ruleContext: RuleContext?
    /// The request as received, used to forward the URI byte-for-byte unless
    /// a rule really changed the path or query.
    private var initialContext: RuleContext?
    private var rawURI = "/"
    private var rawQuery: String?
    private var bufferRequestBody = false
    private var requestBuffer = Data()
    private var requestBufferOverflow = false
    private var finalizedRequest: (head: HTTPRequestHead, body: Data, trailers: HTTPHeaders?)?
    private var upstreamHost: String?
    private var upstreamPort: Int?
    private var tlsEstablished = false
    private var handshakeReported = false

    init(
        runtime: ProxyRuntime,
        connector: UpstreamConnector,
        mitm: MITMContext,
        finisher: SessionFinisher,
        targetHost: String,
        targetPort: Int,
        eventLoop: EventLoop,
        requestTimeout: TimeAmount,
        idleTimeout: TimeAmount,
        onClientHandshake: @escaping (_ succeeded: Bool) -> Void = { _ in },
        onFinished: @escaping () -> Void
    ) {
        self.runtime = runtime
        self.connector = connector
        self.mitm = mitm
        self.finisher = finisher
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.requestTimeout = requestTimeout
        self.idleTimeout = idleTimeout
        self.onClientHandshake = onClientHandshake
        self.onFinished = onFinished
        self.tracker = MITMCaptureTracker(finisher: finisher, eventLoop: eventLoop)
    }

    func handlerAdded(context: ChannelHandlerContext) {
        MITMTimeoutWatchdog(
            channel: context.channel,
            finisher: finisher,
            requestTimeout: requestTimeout,
            idleTimeout: idleTimeout
        ).start()
    }

    // MARK: - Inbound

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            handleHead(head, context: context)

        case .body(let buffer):
            finisher.state.addRequestBytes(buffer.readableBytes)
            requestCapture?.capture(buffer)
            if bufferRequestBody {
                bufferRequestChunk(buffer, context: context)
                return
            }
            if upstreamReady, let upstream {
                writeBody(buffer, to: upstream, context: context)
            } else {
                bufferPart(.body(buffer), context: context)
            }

        case .end(let trailers):
            finishRequestCapture()
            if bufferRequestBody {
                finishBufferedRequest(trailers: trailers, context: context)
                return
            }
            if upstreamReady, let upstream {
                upstream.writeAndFlush(HTTPClientRequestPart.end(trailers), promise: nil)
            } else {
                bufferPart(.end(trailers), context: context)
            }
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case TLSUserEvent.handshakeCompleted = event {
            tlsEstablished = true
            let elapsed = Date().timeIntervalSince(finisher.state.startedAt)
            finisher.state.setTLSMs(Int(elapsed * 1000))
            onClientHandshake(true)
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        reportHandshakeFailureIfNeeded()
        upstream?.close(promise: nil)
        upstream = nil
        finishRequestCapture()
        if !didFinish {
            didFinish = true
            tracker.end()
            onFinished()
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        reportHandshakeFailureIfNeeded()
        finisher.state.fail("mitm client error: \(error)")
        upstream?.close(promise: nil)
        finishRequestCapture()
        finish()
        context.close(promise: nil)
    }

    /// A TLS error, alert or EOF before the client finished the handshake with
    /// our leaf is the pinning signal; reported at most once per connection.
    private func reportHandshakeFailureIfNeeded() {
        guard !tlsEstablished, !handshakeReported else { return }
        handshakeReported = true
        onClientHandshake(false)
    }

    // MARK: - Request

    private func handleHead(_ head: HTTPRequestHead, context: ChannelHandlerContext) {
        // One request per decrypted connection keeps capture and rewrite
        // semantics simple; the response closes the connection.
        guard requestHead == nil else {
            respondAndClose(context: context, status: .badRequest, reason: "pipelined request")
            return
        }
        requestHead = head
        rules = runtime.rules
        bodyLimit = runtime.settings.bodyCaptureLimit
        let fullPath = Self.originFormPath(head.uri) ?? "/"
        let parts = fullPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let pathOnly = String(parts.first ?? "/")
        rawURI = fullPath
        rawQuery = parts.count > 1 ? String(parts[1]) : nil
        let query = rawQuery.map(RuleContext.parseQuery) ?? []
        finisher.state.setRequest(method: head.method.rawValue, path: fullPath)
        finisher.state.setRequestHeaders(head.headers.map { CapturedHeader(name: $0.name, value: $0.value) })

        if let bodies = mitm.bodies, bodyLimit > 0 {
            requestCapture = BodyCapture(
                path: bodies.url(sessionId: finisher.state.id, kind: .request),
                limit: bodyLimit,
                fileIO: mitm.fileIO,
                eventLoop: context.eventLoop
            )
        }

        let capturedHeaders = head.headers.map { CapturedHeader(name: $0.name, value: $0.value) }
        let rulesContext = RuleContext(
            scheme: "https",
            host: targetHost,
            port: targetPort,
            path: pathOnly,
            queryItems: query,
            method: head.method.rawValue,
            headers: capturedHeaders,
            body: nil
        )
        ruleContext = rulesContext
        initialContext = rulesContext
        bufferRequestBody = RuleEngine.needsRequestBodyBuffer(rules: rules, context: rulesContext)
        let preview = RuleEngine.applyRequest(
            rules: rules,
            context: rulesContext,
            bodyLimit: bodyLimit
        )
        if let blocked = preview.block {
            respondBlocked(blocked, context: context)
            return
        }
        if let mapLocal = preview.mapLocal {
            respondMapLocal(mapLocal, context: context)
            return
        }
        if preview.hasRewrite { finisher.state.markRewritten() }
        let rewrittenHead = makeRequestHead(from: preview.context, original: head)
        upstreamHost = preview.context.host
        upstreamPort = preview.context.port
        requestStartedAt = Date()
        if !bufferRequestBody {
            context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        }
        connectUpstream(
            host: preview.context.host,
            port: preview.context.port,
            head: rewrittenHead,
            delayMs: preview.delayMs,
            context: context
        )
    }

    private func connectUpstream(
        host: String,
        port: Int,
        head: HTTPRequestHead,
        delayMs: Int,
        context: ChannelHandlerContext
    ) {
        let start = { [weak self, weak context] in
            guard let self, let context, !self.didFinish else { return }
            self.connector.connect(host: host, port: port, on: context.eventLoop).whenComplete { [weak self] result in
                context.eventLoop.execute {
                    guard let self else {
                        if case .success(let (channel, _)) = result { channel.close(promise: nil) }
                        return
                    }
                    switch result {
                    case .failure(let error):
                        guard !self.didFinish else { return }
                        self.respondAndClose(context: context, status: .badGateway, reason: "upstream connect failed: \(error)")
                    case .success(let (channel, _)):
                        // The client may have gone away while connecting (or
                        // while a delay rule held the request): do not wire an
                        // upstream nobody will read from.
                        guard !self.didFinish, context.channel.isActive else {
                            channel.close(promise: nil)
                            return
                        }
                        if let requestStartedAt = self.requestStartedAt {
                            self.finisher.state.setConnectMs(Int(Date().timeIntervalSince(requestStartedAt) * 1000))
                        }
                        self.installUpstream(
                            channel,
                            head: head,
                            host: host,
                            context: context,
                            deferHead: self.bufferRequestBody && !self.requestBufferOverflow
                        )
                    }
                }
            }
        }
        let delay = RuleLimits.clampDelay(delayMs)
        if delay > 0 {
            context.eventLoop.scheduleTask(in: .milliseconds(Int64(delay)), start)
        } else {
            start()
        }
    }

    private func installUpstream(
        _ channel: Channel,
        head: HTTPRequestHead,
        host: String,
        context: ChannelHandlerContext,
        deferHead: Bool
    ) {
        upstream = channel
        let clientChannel = context.channel
        let responds = MITMUpstreamHandler(
            finisher: finisher,
            tracker: tracker,
            clientChannel: clientChannel,
            mitm: mitm,
            rules: rules,
            bodyLimit: bodyLimit,
            requestContext: ruleContext ?? RuleContext(scheme: "https", host: host, port: 0, path: "/", method: "GET"),
            requestStartedAt: requestStartedAt ?? Date(),
            onFinished: { [self] in
                // The upstream handler closes the client itself, after the
                // final `.end` write completes.
                finish()
            }
        )

        let serverHostname = IPValidator.isValidAddress(host) ? nil : host
        do {
            let tlsHandler = try NIOSSLClientHandler(
                context: mitm.upstreamTLSContext,
                serverHostname: serverHostname
            )
            let sync = channel.pipeline.syncOperations
            try sync.addHandler(tlsHandler, name: MITMPipelineNames.clientTLS, position: ChannelPipeline.SynchronousOperations.Position.last)
            try sync.addHandler(HTTPRequestEncoder(), name: MITMPipelineNames.requestEncoder, position: ChannelPipeline.SynchronousOperations.Position.last)
            try sync.addHandler(
                ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes)),
                name: MITMPipelineNames.responseDecoder,
                position: ChannelPipeline.SynchronousOperations.Position.last
            )
            try sync.addHandler(responds, name: MITMPipelineNames.upstreamHandler, position: ChannelPipeline.SynchronousOperations.Position.last)
        } catch {
            respondAndClose(context: context, status: .internalServerError, reason: "upstream TLS setup failed: \(error)")
            return
        }

        if deferHead {
            // The request body is still being buffered for rewrite; the final
            // head/body are written by finishBufferedRequest, or the held head
            // is released when the body turns out to be too large.
            heldHead = head
            if finalizedRequest != nil {
                sendFinalizedRequest()
            }
            return
        }

        sendHead(head, to: channel, context: context)
        upstreamReady = true
        flushPendingParts(to: channel)
        context.channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
    }

    private func sendHead(_ head: HTTPRequestHead, to channel: Channel, context: ChannelHandlerContext) {
        channel.writeAndFlush(HTTPClientRequestPart.head(head)).whenFailure { [weak self] error in
            guard let self else { return }
            context.eventLoop.execute {
                self.respondAndClose(context: context, status: .badGateway, reason: "upstream write failed: \(error)")
            }
        }
    }

    /// Forwards one body chunk and pauses the client while the upstream
    /// socket is backed up; `MITMUpstreamHandler.channelWritabilityChanged`
    /// resumes it.
    private func writeBody(_ buffer: ByteBuffer, to upstream: Channel, context: ChannelHandlerContext) {
        upstream.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(buffer)), promise: nil)
        if !upstream.isWritable {
            context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        }
    }

    private func bufferRequestChunk(_ buffer: ByteBuffer, context: ChannelHandlerContext) {
        guard !requestBufferOverflow else {
            if upstreamReady, let upstream {
                writeBody(buffer, to: upstream, context: context)
            } else {
                bufferPart(.body(buffer), context: context)
            }
            return
        }
        let remaining = max(0, bodyLimit - requestBuffer.count)
        if buffer.readableBytes <= remaining {
            var slice = buffer
            if let bytes = slice.readBytes(length: buffer.readableBytes) {
                requestBuffer.append(contentsOf: bytes)
            }
            return
        }

        // Too large for a body rewrite: stop buffering, pass the prefix and
        // this chunk through unchanged and mark the skip.
        requestBufferOverflow = true
        bufferRequestBody = false
        finisher.state.markRewriteSkipped("tooLarge")
        let prefix = requestBuffer
        requestBuffer = Data()
        var prefixBuffer = context.channel.allocator.buffer(capacity: prefix.count)
        prefixBuffer.writeBytes(prefix)

        if !upstreamReady, let upstream, let head = heldHead {
            // The upstream connected while the body was still being buffered,
            // so its head is held here: release it now, or the request never
            // starts and the connection hangs until the timeout.
            heldHead = nil
            sendHead(head, to: upstream, context: context)
            upstreamReady = true
            flushPendingParts(to: upstream)
        }

        if upstreamReady, let upstream {
            if prefixBuffer.readableBytes > 0 {
                upstream.write(HTTPClientRequestPart.body(.byteBuffer(prefixBuffer)), promise: nil)
            }
            writeBody(buffer, to: upstream, context: context)
        } else {
            if prefixBuffer.readableBytes > 0 {
                pendingBytes += prefixBuffer.readableBytes
                pendingParts.append(.body(prefixBuffer))
            }
            pendingBytes += buffer.readableBytes
            pendingParts.append(.body(buffer))
        }
    }

    private func finishBufferedRequest(trailers: HTTPHeaders?, context: ChannelHandlerContext) {
        guard var working = ruleContext, let original = requestHead else { return }
        working.body = requestBuffer
        let result = RuleEngine.applyRequest(
            rules: rules,
            context: working,
            bodyLimit: bodyLimit
        )
        if let blocked = result.block {
            respondBlocked(blocked, context: context)
            return
        }
        if let mapLocal = result.mapLocal {
            respondMapLocal(mapLocal, context: context)
            return
        }
        let finalHead = makeRequestHead(from: result.context, original: original)
        let body = result.context.body ?? requestBuffer
        if result.hasRewrite { finisher.state.markRewritten() }
        if let reason = result.skippedBodyReason {
            finisher.state.markRewriteSkipped(reason)
        }
        finisher.state.setRequestHeaders(result.context.headers)
        finalizedRequest = (finalHead, body, trailers)
        if upstream != nil {
            sendFinalizedRequest()
        }
    }

    private func sendFinalizedRequest() {
        guard let final = finalizedRequest, let upstream else { return }
        finalizedRequest = nil
        heldHead = nil
        upstream.write(HTTPClientRequestPart.head(final.head), promise: nil)
        if !final.body.isEmpty {
            var buffer = upstream.allocator.buffer(capacity: final.body.count)
            buffer.writeBytes(final.body)
            upstream.write(HTTPClientRequestPart.body(.byteBuffer(buffer)), promise: nil)
        }
        let promise = upstream.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenFailure { [weak self] error in
            self?.finisher.state.fail("upstream write failed: \(error)")
        }
        upstream.writeAndFlush(HTTPClientRequestPart.end(final.trailers), promise: promise)
        upstreamReady = true
    }

    private func makeRequestHead(from context: RuleContext, original: HTTPRequestHead) -> HTTPRequestHead {
        var rewritten = original
        rewritten.uri = Self.requestURI(
            for: context,
            initial: initialContext ?? context,
            rawURI: rawURI,
            rawQuery: rawQuery
        )
        var headers = HTTPHeaders()
        for header in context.headers {
            headers.add(name: header.name, value: header.value)
        }
        if headers.first(name: "Host") == nil {
            headers.add(name: "Host", value: context.host)
        }
        rewritten.headers = ProxyHeaderPolicy.sanitizedHeaders(headers, allowUpgrade: true)
        return rewritten
    }

    /// The origin-form URI to send upstream. Unless a rule changed the path or
    /// the query, this is the client's URI byte-for-byte: decoding and
    /// re-encoding would corrupt reserved escapes such as `%26`, `%2B`, `%3D`
    /// and `%2F`. A changed path keeps the original raw query; only a query
    /// that a rule replaced is re-encoded (strictly, unreserved characters
    /// only, so its values cannot be split or merged).
    static func requestURI(
        for context: RuleContext,
        initial: RuleContext,
        rawURI: String,
        rawQuery: String?
    ) -> String {
        let sameQuery = context.hasSameQuery(as: initial)
        if context.path == initial.path, sameQuery {
            return rawURI
        }
        var uri = context.path.hasPrefix("/") ? context.path : "/" + context.path
        if sameQuery {
            if let rawQuery {
                uri += "?" + rawQuery
            }
        } else if !context.queryItems.isEmpty {
            uri += "?" + context.queryItems.map { pair in
                "\(encodeQueryComponent(pair.name))=\(encodeQueryComponent(pair.value))"
            }.joined(separator: "&")
        }
        return uri
    }

    private static let unreservedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func encodeQueryComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreservedCharacters) ?? value
    }

    private func respondBlocked(_ block: BlockResult, context: ChannelHandlerContext) {
        finisher.state.markRewritten()
        if block.dropConnection {
            finisher.state.fail("blocked by rule")
            upstream?.close(promise: nil)
            upstream = nil
            finish()
            context.close(promise: nil)
            return
        }
        let status = HTTPResponseStatus(statusCode: RuleLimits.clampStatus(block.status, fallback: 403))
        finisher.state.setStatus(Int(status.code))
        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: "0")
        headers.add(name: "Connection", value: "close")
        finisher.state.setResponseHeaders([CapturedHeader(name: "Content-Length", value: "0")])
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            context.close(promise: nil)
        }
        upstream?.close(promise: nil)
        upstream = nil
        finish()
    }

    private func respondMapLocal(_ map: MapLocalResponse, context: ChannelHandlerContext) {
        finisher.state.markRewritten()
        guard let directory = mitm.mapLocalDirectoryPath else {
            respondAndClose(context: context, status: .notFound, reason: "map local directory missing")
            return
        }
        let base = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        let file = base.appendingPathComponent(map.file).standardizedFileURL
        guard file.path.hasPrefix(base.path + "/"),
              let data = try? Data(contentsOf: file),
              file.path != base.path
        else {
            respondAndClose(context: context, status: .notFound, reason: "map local file not found")
            return
        }

        if let bodies = mitm.bodies, bodyLimit > 0 {
            let capture = BodyCapture(
                path: bodies.url(sessionId: finisher.state.id, kind: .response),
                limit: bodyLimit,
                fileIO: mitm.fileIO,
                eventLoop: context.eventLoop
            )
            var buffer = context.channel.allocator.buffer(capacity: data.count)
            buffer.writeBytes(data)
            capture?.capture(buffer)
            if let capture {
                let state = finisher.state
                let future = capture.finish().map { info -> Void in
                    state.setBodyCaptured(response: info.captured)
                    state.setTruncated(response: info.truncated)
                }.recover { _ in
                    state.setBodyCaptured(response: 0)
                }
                tracker.trackResponse(future)
            }
        }

        var headers = HTTPHeaders()
        for header in map.headers {
            headers.add(name: header.name, value: header.value)
        }
        if headers.first(name: "Content-Length") == nil {
            headers.add(name: "Content-Length", value: "\(data.count)")
        }
        headers.replaceOrAdd(name: "Connection", value: "close")
        let status = HTTPResponseStatus(statusCode: RuleLimits.clampStatus(map.status, fallback: 200))
        finisher.state.setStatus(Int(status.code))
        finisher.state.setResponseHeaders(headers.map { CapturedHeader(name: $0.name, value: $0.value) })
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        var body = context.channel.allocator.buffer(capacity: data.count)
        body.writeBytes(data)
        context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(body)))).flatMap {
            context.writeAndFlush(self.wrapOutboundOut(.end(nil)))
        }.whenComplete { _ in
            context.close(promise: nil)
        }
        finish()
    }

    private func bufferPart(_ part: HTTPServerRequestPart, context: ChannelHandlerContext) {
        switch part {
        case .body(let buffer): pendingBytes += buffer.readableBytes
        case .end: break
        case .head: break
        }
        guard pendingBytes <= maxPendingBytes else {
            respondAndClose(context: context, status: .payloadTooLarge, reason: "request buffered too much")
            return
        }
        pendingParts.append(part)
    }

    private func flushPendingParts(to channel: Channel) {
        let parts = pendingParts
        pendingParts.removeAll()
        pendingBytes = 0
        for part in parts {
            switch part {
            case .body(let buffer):
                channel.write(HTTPClientRequestPart.body(.byteBuffer(buffer)), promise: nil)
            case .end(let trailers):
                channel.write(HTTPClientRequestPart.end(trailers), promise: nil)
            case .head(let head):
                channel.write(HTTPClientRequestPart.head(head), promise: nil)
            }
        }
        channel.flush()
    }

    private func finishRequestCapture() {
        guard let capture = requestCapture else { return }
        requestCapture = nil
        let state = finisher.state
        let future = capture.finish().map { info -> Void in
            state.setBodyCaptured(request: info.captured)
            state.setTruncated(request: info.truncated)
        }.recover { _ in
            state.setBodyCaptured(request: 0)
        }
        tracker.trackRequest(future)
    }

    // MARK: - Responses the proxy generates itself

    /// Writes a bodiless error response and closes the client once it is
    /// flushed (closing right away could drop the queued response).
    private func respondAndClose(context: ChannelHandlerContext, status: HTTPResponseStatus, reason: String) {
        finisher.state.fail(reason)
        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: "0")
        headers.add(name: "Connection", value: "close")
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            context.close(promise: nil)
        }
        upstream?.close(promise: nil)
        upstream = nil
        finish()
    }

    private func finish() {
        guard !didFinish else { return }
        didFinish = true
        tracker.end()
        onFinished()
    }

    static func originFormPath(_ uri: String) -> String? {
        if let range = uri.range(of: "://") {
            let remainder = uri[range.upperBound...]
            guard let slash = remainder.firstIndex(where: { $0 == "/" || $0 == "?" }) else { return "/" }
            let path = String(remainder[slash...])
            return path.hasPrefix("/") ? path : "/" + path
        }
        return uri.hasPrefix("/") ? uri : "/" + uri
    }
}

/// Decrypted upstream side: receives the origin's plaintext HTTP response and
/// writes it to the client, capturing status, headers, body prefix and TTFB.
///
/// Header/status/block/delay rules are applied on the response head and the
/// body streams through. The body is buffered (up to the capture limit) only
/// when a matching rule edits it or needs it to decide a `bodyContains` match.
final class MITMUpstreamHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let finisher: SessionFinisher
    private let tracker: MITMCaptureTracker
    private let clientChannel: Channel
    private let mitm: MITMContext
    private let rules: [Rule]
    private let bodyLimit: Int
    private let requestContext: RuleContext
    private let requestStartedAt: Date
    private let onFinished: () -> Void
    private var responseCapture: BodyCapture?
    private var didFinish = false
    private var upgraded = false
    private var writabilityWatcher: ClientWritabilityWatcher?
    private var responseBuffer = Data()
    private var bufferResponse = false
    private var responseOverflow = false
    private var responseBlocked = false
    private var responseHead: HTTPResponseHead?
    /// Parts queued while a delay rule holds the response head.
    private var heldParts: [HTTPServerResponsePart]?

    init(
        finisher: SessionFinisher,
        tracker: MITMCaptureTracker,
        clientChannel: Channel,
        mitm: MITMContext,
        rules: [Rule],
        bodyLimit: Int,
        requestContext: RuleContext,
        requestStartedAt: Date,
        onFinished: @escaping () -> Void
    ) {
        self.finisher = finisher
        self.tracker = tracker
        self.clientChannel = clientChannel
        self.mitm = mitm
        self.rules = rules
        self.bodyLimit = bodyLimit
        self.requestContext = requestContext
        self.requestStartedAt = requestStartedAt
        self.onFinished = onFinished
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let watcher = ClientWritabilityWatcher { [weak self] writable in
            guard let self else { return }
            self.clientChannel.eventLoop.execute {
                guard self.heldParts == nil else { return }
                context.channel.setOption(ChannelOptions.autoRead, value: writable).whenFailure { _ in }
            }
        }
        writabilityWatcher = watcher
        clientChannel.pipeline.addHandler(
            watcher,
            name: "mitm.clientWritability",
            position: .last
        ).whenFailure { _ in }
    }

    /// Upload backpressure: the client handler pauses the client when this
    /// (upstream) socket backs up; resume it once the upstream drains.
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        clientChannel.setOption(ChannelOptions.autoRead, value: context.channel.isWritable).whenFailure { _ in }
        context.fireChannelWritabilityChanged()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // After a 101 head, the HTTP decoder may still emit its synthetic
        // `.end` in the same read cycle; the pipeline switch runs next tick.
        if upgraded || responseBlocked { return }
        switch unwrapInboundIn(data) {
        case .head(var head):
            finisher.state.setStatus(Int(head.status.code))
            finisher.state.setResponseHeaders(head.headers.map { CapturedHeader(name: $0.name, value: $0.value) })
            finisher.state.setTTFBMs(Int(Date().timeIntervalSince(requestStartedAt) * 1000))
            if head.status == .switchingProtocols {
                // WebSocket (or other HTTP/1.1 upgrade): capture the handshake
                // headers, then splice both decrypted legs into a raw byte relay.
                upgraded = true
                clientChannel.writeAndFlush(HTTPServerResponsePart.head(head), promise: nil)
                finishResponseCapture()
                context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
                clientChannel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
                let upstream = context.channel
                let client = self.clientChannel
                context.eventLoop.execute { [weak self] in
                    self?.upgradeToRawRelay(upstreamChannel: upstream, clientChannel: client)
                }
                return
            }
            head.headers.replaceOrAdd(name: "Connection", value: "close")
            head.headers.remove(name: "Keep-Alive")
            responseHead = head
            if let bodies = mitm.bodies, bodyLimit > 0 {
                responseCapture = BodyCapture(
                    path: bodies.url(sessionId: finisher.state.id, kind: .response),
                    limit: bodyLimit,
                    fileIO: mitm.fileIO,
                    eventLoop: context.eventLoop
                )
            }
            bufferResponse = RuleEngine.needsResponseBodyBuffer(
                rules: rules,
                context: requestContext,
                status: Int(head.status.code),
                headers: Self.captured(head.headers)
            )
            if !bufferResponse {
                startResponse(head, context: context)
            }

        case .body(let buffer):
            finisher.state.addResponseBytes(buffer.readableBytes)
            responseCapture?.capture(buffer)
            if bufferResponse {
                bufferResponseChunk(buffer, context: context)
            } else {
                sendToClient(.body(.byteBuffer(buffer)), upstream: context.channel)
            }

        case .end(let trailers):
            finishResponseCapture()
            if bufferResponse {
                finishBufferedResponse(trailers: trailers, context: context)
                return
            }
            sendToClient(.end(trailers), upstream: context.channel)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !didFinish {
            if finisher.state.status == 0 {
                finisher.state.fail("upstream closed the connection")
            }
            finishResponseCapture()
            clientChannel.close(promise: nil)
            finish()
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finisher.state.fail("upstream error: \(error)")
        finishResponseCapture()
        clientChannel.close(promise: nil)
        finish()
        context.close(promise: nil)
    }

    // MARK: - Streaming path

    /// Applies the head-only rules (headers, status, block, delay) and starts
    /// the client response; the body follows through `sendToClient`.
    private func startResponse(_ original: HTTPResponseHead, context: ChannelHandlerContext) {
        let result = RuleEngine.applyResponseHead(
            rules: rules,
            context: requestContext,
            status: Int(original.status.code),
            headers: Self.captured(original.headers)
        )
        if result.hasRewrite {
            finisher.state.markRewritten()
        }
        if let blocked = result.block {
            respondBlocked(blocked, context: context)
            return
        }
        var head = original
        if result.hasRewrite {
            head = Self.rewrittenHead(original, status: result.status, headers: result.headers)
            finisher.state.setStatus(Int(head.status.code))
            finisher.state.setResponseHeaders(Self.captured(head.headers))
        }
        let delay = RuleLimits.clampDelay(result.delayMs)
        guard delay > 0 else {
            sendToClient(.head(head), upstream: context.channel)
            return
        }
        // Hold the response for the delay: pause the upstream and queue what
        // is already in flight (at most one read), then release in order.
        heldParts = [.head(head)]
        let upstream = context.channel
        upstream.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        context.eventLoop.scheduleTask(in: .milliseconds(Int64(delay))) { [weak self] in
            self?.releaseHeldParts(upstream: upstream)
        }
    }

    private func releaseHeldParts(upstream: Channel) {
        guard let parts = heldParts else { return }
        heldParts = nil
        var ended = false
        for part in parts {
            if case .end = part { ended = true }
            sendToClient(part, upstream: upstream)
        }
        if !ended {
            upstream.setOption(ChannelOptions.autoRead, value: clientChannel.isWritable).whenFailure { _ in }
        }
    }

    /// Writes one part to the client (or queues it while the head is held).
    /// `.end` closes the client only after the write completes, so the tail of
    /// the response is never cut off.
    private func sendToClient(_ part: HTTPServerResponsePart, upstream: Channel) {
        if heldParts != nil {
            heldParts?.append(part)
            return
        }
        switch part {
        case .head:
            clientChannel.writeAndFlush(part, promise: nil)
        case .body:
            clientChannel.writeAndFlush(part, promise: nil)
            if !clientChannel.isWritable {
                upstream.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
            }
        case .end:
            let client = clientChannel
            client.writeAndFlush(part).whenComplete { _ in
                client.close(promise: nil)
            }
            finish()
        }
    }

    // MARK: - Buffered path

    private func bufferResponseChunk(_ buffer: ByteBuffer, context: ChannelHandlerContext) {
        let remaining = max(0, bodyLimit - responseBuffer.count)
        if buffer.readableBytes <= remaining {
            var slice = buffer
            if let bytes = slice.readBytes(length: buffer.readableBytes) {
                responseBuffer.append(contentsOf: bytes)
            }
            return
        }
        responseOverflow = true
        bufferResponse = false
        // The body rewrite is skipped; header/status changes still apply.
        finisher.state.markRewriteSkipped("tooLarge")
        guard let head = responseHead else { return }
        startResponse(head, context: context)
        guard !responseBlocked else { return }
        if !responseBuffer.isEmpty {
            var prefix = clientChannel.allocator.buffer(capacity: responseBuffer.count)
            prefix.writeBytes(responseBuffer)
            responseBuffer = Data()
            sendToClient(.body(.byteBuffer(prefix)), upstream: context.channel)
        }
        sendToClient(.body(.byteBuffer(buffer)), upstream: context.channel)
    }

    private func finishBufferedResponse(trailers: HTTPHeaders?, context: ChannelHandlerContext) {
        guard let originalHead = responseHead else {
            clientChannel.close(promise: nil)
            finish()
            return
        }
        let result = RuleEngine.applyResponse(
            rules: rules,
            context: requestContext,
            status: Int(originalHead.status.code),
            headers: Self.captured(originalHead.headers),
            body: responseBuffer,
            bodyLimit: bodyLimit
        )
        if result.hasRewrite {
            finisher.state.markRewritten()
        }
        if let reason = result.skippedBodyReason {
            finisher.state.markRewriteSkipped(reason)
        }
        if let blocked = result.block {
            respondBlocked(blocked, context: context)
            return
        }

        let head = Self.rewrittenHead(originalHead, status: result.status, headers: result.headers)
        finisher.state.setStatus(Int(head.status.code))
        finisher.state.setResponseHeaders(Self.captured(head.headers))

        let write = { [weak self] in
            guard let self else { return }
            self.clientChannel.write(HTTPServerResponsePart.head(head), promise: nil)
            if !result.body.isEmpty {
                var buffer = self.clientChannel.allocator.buffer(capacity: result.body.count)
                buffer.writeBytes(result.body)
                self.clientChannel.write(HTTPServerResponsePart.body(.byteBuffer(buffer)), promise: nil)
            }
            let client = self.clientChannel
            client.writeAndFlush(HTTPServerResponsePart.end(trailers)).whenComplete { _ in
                client.close(promise: nil)
            }
            self.finish()
        }
        let delay = RuleLimits.clampDelay(result.delayMs)
        if delay > 0 {
            context.eventLoop.scheduleTask(in: .milliseconds(Int64(delay)), write)
        } else {
            write()
        }
    }

    // MARK: - Helpers

    private func respondBlocked(_ blocked: BlockResult, context: ChannelHandlerContext) {
        responseBlocked = true
        heldParts = nil
        if blocked.dropConnection {
            finisher.state.fail("blocked by rule")
            clientChannel.close(promise: nil)
            finish()
            context.close(promise: nil)
            return
        }
        let status = HTTPResponseStatus(statusCode: RuleLimits.clampStatus(blocked.status, fallback: 403))
        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: "0")
        headers.add(name: "Connection", value: "close")
        finisher.state.setStatus(Int(status.code))
        finisher.state.setResponseHeaders([CapturedHeader(name: "Content-Length", value: "0")])
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        let client = clientChannel
        client.write(HTTPServerResponsePart.head(head), promise: nil)
        client.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in
            client.close(promise: nil)
        }
        finish()
        context.close(promise: nil)
    }

    /// Applies a rule result to the head. The proxy still closes after one
    /// response, so `Connection: close` is re-applied whatever the rules did.
    private static func rewrittenHead(
        _ original: HTTPResponseHead,
        status: Int,
        headers: [CapturedHeader]
    ) -> HTTPResponseHead {
        var head = original
        var rebuilt = HTTPHeaders()
        for header in headers {
            rebuilt.add(name: header.name, value: header.value)
        }
        rebuilt.replaceOrAdd(name: "Connection", value: "close")
        rebuilt.remove(name: "Keep-Alive")
        head.headers = rebuilt
        // Rule statuses are validated by the engine; clamping here only
        // guarantees `HTTPResponseStatus(statusCode:)` can never trap.
        head.status = HTTPResponseStatus(statusCode: min(max(status, 100), 999))
        return head
    }

    private static func captured(_ headers: HTTPHeaders) -> [CapturedHeader] {
        headers.map { CapturedHeader(name: $0.name, value: $0.value) }
    }

    private func upgradeToRawRelay(upstreamChannel: Channel, clientChannel: Channel) {
        let finished = onFinished
        let finisher = self.finisher
        let onClosed: () -> Void = { [weak upstreamChannel] in
            upstreamChannel?.close(promise: nil)
            finished()
        }

        // Upstream leg: [clientTLS, requestEncoder, responseDecoder, self]
        // becomes [clientTLS, upstreamRelay].
        do {
            let sync = upstreamChannel.pipeline.syncOperations
            let upstreamRelay = MITMByteRelayHandler(
                peer: clientChannel,
                countsRequestBytes: false,
                finisher: finisher,
                onClosed: onClosed
            )
            try sync.removeHandler(name: MITMPipelineNames.upstreamHandler)
            try sync.addHandler(upstreamRelay, name: "mitm.upstreamRelay", position: ChannelPipeline.SynchronousOperations.Position.last)
            try sync.removeHandler(name: MITMPipelineNames.responseDecoder)
            try sync.removeHandler(name: MITMPipelineNames.requestEncoder)
        } catch {
            finisher.state.fail("websocket upstream switch failed: \(error)")
            onClosed()
            return
        }

        // Client leg: [serverTLS, httpEncoder, httpDecoder, MITMClientHandler,
        // watcher] becomes [serverTLS, clientRelay].
        do {
            let sync = clientChannel.pipeline.syncOperations
            let clientRelay = MITMByteRelayHandler(
                peer: upstreamChannel,
                countsRequestBytes: true,
                finisher: finisher,
                onClosed: onClosed
            )
            try? sync.removeHandler(name: "mitm.clientWritability")
            try sync.removeHandler(name: MITMPipelineNames.handler)
            try sync.addHandler(clientRelay, name: "mitm.clientRelay", position: ChannelPipeline.SynchronousOperations.Position.last)
            try sync.removeHandler(name: MITMPipelineNames.httpDecoder)
            try sync.removeHandler(name: MITMPipelineNames.httpEncoder)
            clientChannel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
            upstreamChannel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        } catch {
            finisher.state.fail("websocket client switch failed: \(error)")
            onClosed()
        }
    }

    private func finishResponseCapture() {
        guard let capture = responseCapture else { return }
        responseCapture = nil
        let state = finisher.state
        let future = capture.finish().map { info -> Void in
            state.setBodyCaptured(response: info.captured)
            state.setTruncated(response: info.truncated)
        }.recover { _ in
            state.setBodyCaptured(response: 0)
        }
        tracker.trackResponse(future)
    }

    private func finish() {
        guard !didFinish else { return }
        didFinish = true
        tracker.end()
        onFinished()
    }
}


/// Added to the client channel; resumes or pauses the upstream channel as the
/// client's outbound buffer drains, so a large streamed response stays flat in
/// memory instead of deadlocking on paused autoRead.
final class ClientWritabilityWatcher: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    private let onChange: (Bool) -> Void

    init(onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        onChange(context.channel.isWritable)
        context.fireChannelWritabilityChanged()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.fireChannelRead(data)
    }
}


/// Raw byte relay used after an HTTP/1.1 upgrade (WebSocket). Both legs are
/// already TLS-decrypted; this copies frame bytes unchanged and applies
/// backpressure, counting bytes into the session.
final class MITMByteRelayHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer

    private let peer: Channel
    private let countsRequestBytes: Bool
    private let finisher: SessionFinisher
    private let onClosed: () -> Void
    private var closed = false

    init(
        peer: Channel,
        countsRequestBytes: Bool,
        finisher: SessionFinisher,
        onClosed: @escaping () -> Void
    ) {
        self.peer = peer
        self.countsRequestBytes = countsRequestBytes
        self.finisher = finisher
        self.onClosed = onClosed
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        let bytes = buffer.readableBytes
        if countsRequestBytes {
            finisher.state.addRequestBytes(bytes)
        } else {
            finisher.state.addResponseBytes(bytes)
        }
        peer.writeAndFlush(buffer, promise: nil)
        if !peer.isWritable {
            context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        peer.flush()
        context.fireChannelReadComplete()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        peer.setOption(ChannelOptions.autoRead, value: context.channel.isWritable).whenFailure { _ in }
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        closeOnce()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if finisher.state.errorMessage == nil {
            finisher.state.fail("websocket relay error: \(error)")
        }
        closeOnce()
        context.close(promise: nil)
    }

    private func closeOnce() {
        guard !closed else { return }
        closed = true
        peer.close(promise: nil)
        onClosed()
    }
}
