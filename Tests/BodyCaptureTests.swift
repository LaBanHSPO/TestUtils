import Foundation
import NIOCore
import NIOPosix
import XCTest
import TestKitShared
import ProxyCore

/// Body capture stops exactly at the limit and flags truncation only when one
/// more byte arrived. Empty bodies leave no file behind.
final class BodyCaptureTests: XCTestCase {
    private var directory: URL!
    private var group: MultiThreadedEventLoopGroup!
    private var threadPool: NIOThreadPool!
    private var fileIO: NonBlockingFileIO!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("testkit-body-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        threadPool = NIOThreadPool(numberOfThreads: 1)
        threadPool.start()
        fileIO = NonBlockingFileIO(threadPool: threadPool)
    }

    override func tearDownWithError() throws {
        try? group.syncShutdownGracefully()
        try? threadPool.syncShutdownGracefully()
        try? FileManager.default.removeItem(at: directory)
    }

    private func buffer(_ bytes: [UInt8]) -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        return buffer
    }

    private func makeCapture(limit: Int) throws -> (BodyCapture, URL) {
        let url = directory.appendingPathComponent("body-\(UUID().uuidString).bin")
        let capture = try XCTUnwrap(
            BodyCapture(path: url, limit: limit, fileIO: fileIO, eventLoop: group.next())
        )
        return (capture, url)
    }

    func testExactlyLimitIsNotTruncated() throws {
        let (capture, url) = try makeCapture(limit: 10)
        capture.capture(buffer(Array(repeating: 0x41, count: 10)))
        let result = try capture.finish().wait()

        XCTAssertEqual(result.captured, 10)
        XCTAssertFalse(result.truncated)
        XCTAssertEqual(try Data(contentsOf: url).count, 10)
    }

    func testLimitPlusOneIsTruncated() throws {
        let (capture, url) = try makeCapture(limit: 10)
        capture.capture(buffer(Array(repeating: 0x42, count: 11)))
        let result = try capture.finish().wait()

        XCTAssertEqual(result.captured, 10)
        XCTAssertTrue(result.truncated)
        XCTAssertEqual(try Data(contentsOf: url).count, 10)
    }

    func testLimitPlusOneAcrossChunks() throws {
        let (capture, url) = try makeCapture(limit: 10)
        capture.capture(buffer(Array(repeating: 0x43, count: 4)))
        capture.capture(buffer(Array(repeating: 0x44, count: 6)))
        XCTAssertFalse(capture.truncated, "exactly at the limit is not truncation yet")
        capture.capture(buffer([0x45]))
        let result = try capture.finish().wait()

        XCTAssertEqual(result.captured, 10)
        XCTAssertTrue(result.truncated)
        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.count, 10)
        XCTAssertEqual([UInt8](data.prefix(4)), Array(repeating: 0x43, count: 4))
        XCTAssertEqual(Array(data[4..<10]), Array(repeating: 0x44, count: 6))
    }

    func testNoBodyLeavesNoFile() throws {
        let (capture, url) = try makeCapture(limit: 10)
        let result = try capture.finish().wait()

        XCTAssertEqual(result.captured, 0)
        XCTAssertFalse(result.truncated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testZeroLimitCapturesNothing() {
        let url = directory.appendingPathComponent("zero.bin")
        XCTAssertNil(BodyCapture(path: url, limit: 0, fileIO: fileIO, eventLoop: group.next()))
    }
}
