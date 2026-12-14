import Foundation
import NIOCore
import NIOHTTP1
import TestKitShared

/// Forwards the upstream HTTP response to the client while counting bytes and
/// capturing the status. Never buffers a body: every chunk is written through
/// immediately.
final class UpstreamHTTPHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let finisher: SessionFinisher
    private let clientChannel: Channel
    private let onFinished: () -> Void
    private var didFinish = false

    init(finisher: SessionFinisher, clientChannel: Channel, onFinished: @escaping () -> Void) {
        self.finisher = finisher
        self.clientChannel = clientChannel
        self.onFinished = onFinished
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(var head):
            finisher.state.setStatus(Int(head.status.code))
            head.headers.replaceOrAdd(name: "Connection", value: "close")
            head.headers.remove(name: "Keep-Alive")
            clientChannel.writeAndFlush(HTTPServerResponsePart.head(head), promise: nil)

        case .body(let buffer):
            finisher.state.addResponseBytes(buffer.readableBytes)
            clientChannel.writeAndFlush(
                HTTPServerResponsePart.body(.byteBuffer(buffer)),
                promise: nil
            )
            if !clientChannel.isWritable {
                context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
            }

        case .end(let trailers):
            clientChannel.writeAndFlush(HTTPServerResponsePart.end(trailers)).flatMap {
                self.clientChannel.close()
            }.whenFailure { _ in
                self.clientChannel.close(promise: nil)
            }
            finishOnce()
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        clientChannel.setOption(ChannelOptions.autoRead, value: context.channel.isWritable).whenFailure { _ in }
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !didFinish {
            if finisher.state.status == 0 {
                finisher.state.fail("upstream closed the connection")
            }
            clientChannel.close(promise: nil)
            finishOnce()
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finisher.state.fail("upstream error: \(error)")
        clientChannel.close(promise: nil)
        finishOnce()
        context.close(promise: nil)
    }

    private func finishOnce() {
        guard !didFinish else { return }
        didFinish = true
        finisher.finish()
        onFinished()
    }
}

/// Raw TCP relay used for CONNECT tunnels (phase 5) so a host that is only
/// metadata-captured still works.
final class TunnelRelayHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let peer: Channel
    private let countsRequestBytes: Bool
    private let timeout: TimeAmount
    private let finisher: SessionFinisher
    private var timeoutTask: Scheduled<Void>?
    private var isClosed = false

    init(peer: Channel, countsRequestBytes: Bool, timeout: TimeAmount, finisher: SessionFinisher) {
        self.peer = peer
        self.countsRequestBytes = countsRequestBytes
        self.timeout = timeout
        self.finisher = finisher
    }

    func handlerAdded(context: ChannelHandlerContext) {
        scheduleTimeout(context: context)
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
        scheduleTimeout(context: context)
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
        closeBoth(context: context)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if finisher.state.errorMessage == nil {
            finisher.state.fail("tunnel error: \(error)")
        }
        closeBoth(context: context)
        context.close(promise: nil)
    }

    private func scheduleTimeout(context: ChannelHandlerContext) {
        timeoutTask?.cancel()
        guard !isClosed else { return }
        timeoutTask = context.eventLoop.scheduleTask(in: timeout) { [weak self] in
            guard let self, !self.isClosed else { return }
            self.finisher.state.fail("idle timeout")
            self.closeBoth(context: context)
        }
    }

    private func closeBoth(context: ChannelHandlerContext) {
        guard !isClosed else { return }
        isClosed = true
        timeoutTask?.cancel()
        timeoutTask = nil
        finisher.finish()
        peer.close(promise: nil)
        context.close(promise: nil)
    }
}
