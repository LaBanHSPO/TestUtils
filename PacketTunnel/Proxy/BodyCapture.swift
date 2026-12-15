import Foundation
import NIOCore
import NIOPosix
import TestKitShared

/// Streams the first `limit` bytes of one body direction to disk.
///
/// Each incoming chunk is written straight to the file through the single
/// `NonBlockingFileIO` thread pool; the event loop never sees more than the
/// chunk it is currently forwarding. Once the limit is reached, arrival of one
/// more byte marks the body as truncated and further chunks are ignored (they
/// still flow to the client/upstream).
public final class BodyCapture {
    public let path: String
    private let fileIO: NonBlockingFileIO
    private let eventLoop: EventLoop
    private let limit: Int
    private var handle: NIOFileHandle?
    private var offset: Int64 = 0
    private var lastWrite: EventLoopFuture<Void>?
    private var finished = false

    public private(set) var capturedBytes = 0
    public private(set) var truncated = false
    public private(set) var failed = false

    /// Opens (or truncates) the body file. Returns nil when the limit is zero
    /// or the file cannot be created, in which case capture is simply skipped.
    public init?(path: URL, limit: Int, fileIO: NonBlockingFileIO, eventLoop: EventLoop) {
        guard limit > 0 else { return nil }
        let descriptor = path.path.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        }
        guard descriptor >= 0 else { return nil }
        self.path = path.path
        self.limit = limit
        self.fileIO = fileIO
        self.eventLoop = eventLoop
        self.handle = NIOFileHandle(descriptor: descriptor)
    }

    /// Copies the prefix of `buffer` that still fits into the file. The buffer
    /// is not consumed, so the caller can forward it unchanged.
    public func capture(_ buffer: ByteBuffer) {
        guard !finished, !truncated, let handle else { return }
        let readable = buffer.readableBytes
        guard readable > 0 else { return }

        let remaining = limit - capturedBytes
        let allowed = min(readable, remaining)
        if allowed < readable {
            truncated = true
        }
        guard allowed > 0 else { return }

        var slice = buffer
        guard let part = slice.readSlice(length: allowed) else { return }
        capturedBytes += allowed
        let target = offset
        offset += Int64(allowed)

        let write = (lastWrite ?? eventLoop.makeSucceededVoidFuture()).flatMap {
            self.fileIO.write(
                fileHandle: handle,
                toOffset: target,
                buffer: part,
                eventLoop: self.eventLoop
            )
        }
        lastWrite = write
        write.whenFailure { [weak self] _ in
            self?.failed = true
        }
    }

    /// Waits for pending writes, closes the file, and reports the result. An
    /// empty file is removed so "no body" is representable on disk.
    public func finish() -> EventLoopFuture<(captured: Int, truncated: Bool)> {
        guard !finished else {
            return eventLoop.makeSucceededFuture((capturedBytes, truncated))
        }
        finished = true
        let handle = self.handle
        self.handle = nil
        let path = self.path
        let future = (lastWrite ?? eventLoop.makeSucceededVoidFuture())
        return future.flatMapThrowing {
            try handle?.close()
            if self.capturedBytes == 0 {
                try? FileManager.default.removeItem(atPath: path)
            }
            return (self.capturedBytes, self.truncated)
        }.flatMapErrorThrowing { _ in
            try? handle?.close()
            try? FileManager.default.removeItem(atPath: path)
            return (self.capturedBytes, self.truncated)
        }
    }
}
