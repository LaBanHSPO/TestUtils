import XCTest
import TestKitShared
@testable import ProxyCore

final class CaptureStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("testkit-capture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var databasePath: String {
        directory.appendingPathComponent("capture.sqlite").path
    }

    private func session(
        index: Int,
        host: String = "api.example.com",
        method: String = "GET",
        status: Int = 200,
        state: SessionState = .decrypted,
        hasRewrite: Bool = false
    ) -> CapturedSession {
        CapturedSession(
            id: String(format: "id-%04d", index),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000 - Double(index)),
            durationMs: index,
            scheme: "https",
            method: method,
            host: host,
            port: 443,
            path: "/v1/items/\(index)",
            status: status,
            requestBytes: index,
            responseBytes: index * 2,
            state: state,
            hasRewrite: hasRewrite
        )
    }

    func testBatchFlushWritesAllPendingSessions() throws {
        let writer = try SessionWriter(path: databasePath)
        for index in 0..<3 {
            writer.record(session(index: index))
        }
        XCTAssertEqual(writer.droppedCount, 0)
        writer.flushAndWait()

        let reader = try SessionReader(path: databasePath)
        XCTAssertEqual(try reader.count(), 3)
        writer.close()
    }

    func testBoundedQueueDropsBeyondLimit() throws {
        let writer = try SessionWriter(path: databasePath, maxPending: 2, flushInterval: 60)
        for index in 0..<5 {
            writer.record(session(index: index))
        }
        XCTAssertEqual(writer.droppedCount, 3)
        writer.flushAndWait()
        let reader = try SessionReader(path: databasePath)
        XCTAssertEqual(try reader.count(), 2)
        writer.close()
    }

    func testPaginationIsKeysetAndDescending() throws {
        let writer = try SessionWriter(path: databasePath)
        for index in 0..<250 {
            writer.record(session(index: index))
        }
        writer.flushAndWait()
        let reader = try SessionReader(path: databasePath)

        let first = try reader.fetch(SessionQuery(limit: 100))
        XCTAssertEqual(first.count, 100)
        XCTAssertEqual(first.first?.id, "id-0000")
        XCTAssertEqual(first.last?.id, "id-0099")

        var next = SessionQuery(limit: 100)
        next.beforeStartedAt = first.last?.startedAt
        next.beforeID = first.last?.id
        let second = try reader.fetch(next)
        XCTAssertEqual(second.count, 100)
        XCTAssertEqual(second.first?.id, "id-0100")
        XCTAssertEqual(second.last?.id, "id-0199")

        next.beforeStartedAt = second.last?.startedAt
        next.beforeID = second.last?.id
        let third = try reader.fetch(next)
        XCTAssertEqual(third.count, 50)
        XCTAssertEqual(third.first?.id, "id-0200")
        XCTAssertEqual(third.last?.id, "id-0249")

        writer.close()
    }

    func testFiltersRunAsSQL() throws {
        let writer = try SessionWriter(path: databasePath)
        writer.record(session(index: 0, host: "api.example.com", method: "GET", status: 200))
        writer.record(session(index: 1, host: "api.example.com", method: "POST", status: 500))
        writer.record(session(index: 2, host: "cdn.other.test", method: "GET", status: 404, hasRewrite: true))
        writer.record(session(index: 3, host: "api.example.com", method: "GET", status: 301))
        writer.flushAndWait()
        let reader = try SessionReader(path: databasePath)

        XCTAssertEqual(try reader.fetch(SessionQuery(host: "example.com")).count, 3)
        XCTAssertEqual(try reader.fetch(SessionQuery(method: "POST")).count, 1)
        XCTAssertEqual(try reader.fetch(SessionQuery(statusClass: .serverError)).count, 1)
        XCTAssertEqual(try reader.fetch(SessionQuery(statusClass: .success)).count, 1)
        XCTAssertEqual(try reader.fetch(SessionQuery(statusClass: .redirect)).count, 1)
        XCTAssertEqual(try reader.fetch(SessionQuery(hasRewriteOnly: true)).count, 1)
        XCTAssertEqual(try reader.fetch(SessionQuery(text: "/v1/items/2")).count, 1)
        XCTAssertEqual(try reader.fetch(SessionQuery(text: "nomatch")).count, 0)

        writer.close()
    }

    func testDeleteAllAndOpenIfExists() throws {
        let writer = try SessionWriter(path: databasePath)
        writer.record(session(index: 0))
        writer.flushAndWait()
        writer.deleteAll()
        XCTAssertEqual(try SessionReader(path: databasePath).count(), 0)
        writer.close()

        XCTAssertNotNil(SessionReader.openIfExists(path: databasePath))
        XCTAssertNil(SessionReader.openIfExists(path: directory.appendingPathComponent("missing.sqlite").path))
    }

    func testSearchTreatsLikeWildcardsLiterally() throws {
        let writer = try SessionWriter(path: databasePath)
        var underscore = session(index: 0)
        underscore.path = "/a_b"
        var other = session(index: 1)
        other.path = "/axb"
        var percent = session(index: 2)
        percent.path = "/100%25off"
        var backslash = session(index: 3)
        backslash.path = #"/dir\x"#
        for item in [underscore, other, percent, backslash] {
            writer.record(item)
        }
        writer.flushAndWait()
        let reader = try SessionReader(path: databasePath)

        XCTAssertEqual(try reader.fetch(SessionQuery(text: "a_b")).map(\.path), ["/a_b"])
        XCTAssertEqual(try reader.fetch(SessionQuery(text: "%")).map(\.path), ["/100%25off"])
        XCTAssertEqual(try reader.fetch(SessionQuery(text: #"\x"#)).map(\.path), [#"/dir\x"#])
        XCTAssertEqual(try reader.fetch(SessionQuery(host: "_")).count, 0)
        writer.close()
    }

    func testDatabaseAloneOverCapDoesNotWipeHistory() throws {
        let writer = try SessionWriter(path: databasePath)
        for index in 0..<50 {
            writer.record(session(index: index))
        }
        writer.flushAndWait()
        let bodies = BodyStore(directory: directory.appendingPathComponent("bodies", isDirectory: true))

        // 1 byte is far below the database file size; with no body files
        // there is nothing the janitor can reclaim, so nothing is deleted.
        XCTAssertEqual(writer.prune(retentionDays: 0, maxBytes: 1, bodies: bodies), 0)
        XCTAssertEqual(try SessionReader(path: databasePath).count(), 50)
        writer.close()
    }

    func testSizeCapDeletesOldestSessionsWithBodies() throws {
        let writer = try SessionWriter(path: databasePath)
        let bodies = BodyStore(directory: directory.appendingPathComponent("bodies", isDirectory: true))
        // id-0000 is the newest (startedAt decreases with the index).
        for index in 0..<10 {
            writer.record(session(index: index))
            try Data(repeating: 0x61, count: 1_000)
                .write(to: bodies.url(sessionId: String(format: "id-%04d", index), kind: .response))
        }
        // An orphan body file (for example a capture still in flight) is
        // counted but never makes the janitor wipe everything.
        try Data(repeating: 0x62, count: 5_000).write(to: bodies.url(sessionId: "in-flight", kind: .request))
        writer.flushAndWait()

        // 15_000 bytes on disk, cap 12_500: the 3 oldest sessions go.
        XCTAssertEqual(writer.prune(retentionDays: 0, maxBytes: 12_500, bodies: bodies), 3)
        let remaining = try SessionReader(path: databasePath).fetch(SessionQuery(limit: 100)).map(\.id)
        XCTAssertEqual(remaining.count, 7)
        XCTAssertFalse(remaining.contains("id-0009"))
        XCTAssertFalse(remaining.contains("id-0007"))
        XCTAssertTrue(remaining.contains("id-0006"))
        XCTAssertFalse(bodies.exists(sessionId: "id-0009", kind: .response))
        XCTAssertTrue(bodies.exists(sessionId: "in-flight", kind: .request))

        // Cap below the orphan size: every session with a body goes, but the
        // loop stops when nothing reclaimable is left.
        XCTAssertEqual(writer.prune(retentionDays: 0, maxBytes: 1_000, bodies: bodies), 7)
        writer.record(session(index: 20))
        writer.flushAndWait()
        XCTAssertEqual(writer.prune(retentionDays: 0, maxBytes: 1_000, bodies: bodies), 0)
        XCTAssertEqual(try SessionReader(path: databasePath).count(), 1)
        writer.close()
    }

    func testRecordAndSnapshotState() {
        let state = ProxySessionState(
            scheme: "https",
            method: "CONNECT",
            host: "api.example.com",
            port: 443,
            path: "",
            state: .bypassed
        )
        state.setStatus(200)
        state.addRequestBytes(10)
        state.addResponseBytes(20)
        let snapshot = state.snapshot(durationMs: 5)
        XCTAssertEqual(snapshot.requestBytes, 10)
        XCTAssertEqual(snapshot.responseBytes, 20)
        XCTAssertEqual(snapshot.status, 200)
        XCTAssertEqual(snapshot.state, .bypassed)
        XCTAssertEqual(snapshot.durationMs, 5)

        XCTAssertTrue(state.markFinished())
        XCTAssertFalse(state.markFinished(), "a session is recorded only once")
    }
}
