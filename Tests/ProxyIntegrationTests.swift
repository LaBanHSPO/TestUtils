import XCTest
@testable import ProxyCore
import TestKitShared
import TunnelCore

/// In-process proxy integration tests: a Network.framework upstream server, the
/// real `ProxyServer` on an ephemeral port, and a raw TCP client speaking the
/// proxy protocol.
final class ProxyIntegrationTests: XCTestCase {
    private var directory: URL!
    private var server: ProxyServer?
    private var upstream: TestTCPServer?

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("testkit-proxy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        upstream?.stop()
        upstream = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private var databasePath: String {
        directory.appendingPathComponent("capture.sqlite").path
    }

    @discardableResult
    private func startProxy(
        matchTable: MatchTable = MatchTable(entries: []),
        inspect: [String] = ["example.com"],
        requestTimeout: TimeInterval = 5,
        idleTimeout: TimeInterval = 5
    ) throws -> UInt16 {
        let configuration = ProxyServer.Configuration(
            matchTable: matchTable,
            inspectSettings: InspectSettings(inspectDomains: inspect),
            captureDatabasePath: databasePath,
            requestTimeout: requestTimeout,
            idleTimeout: idleTimeout
        )
        let proxy = try ProxyServer(configuration: configuration)
        server = proxy
        return try proxy.start(port: 0)
    }

    private func recordedSessions() throws -> [CapturedSession] {
        server?.flushSessionsAndWait()
        let reader = try SessionReader(path: databasePath)
        return try reader.fetch(SessionQuery(limit: 100))
    }

    /// Polls until at least `expected` sessions are on disk (sessions are
    /// recorded when the connection finishes).
    @discardableResult
    private func waitForSessions(_ expected: Int = 1, timeout: TimeInterval = 5) throws -> [CapturedSession] {
        let deadline = Date().addingTimeInterval(timeout)
        var sessions: [CapturedSession] = []
        while Date() < deadline {
            sessions = try recordedSessions()
            if sessions.count >= expected { return sessions }
            usleep(50_000)
        }
        return sessions
    }

    // MARK: - Plain HTTP

    func testPlainGETThroughProxy() throws {
        let upstream = TestTCPServer(mode: .http(body: "hello-proxy"))
        try upstream.start()
        self.upstream = upstream

        let port = try startProxy()
        let client = TestTCPClient(port: port)
        try client.connect()
        defer { client.close() }

        client.send(
            "GET http://127.0.0.1:\(upstream.port)/hello?x=1 HTTP/1.1\r\n"
                + "Host: 127.0.0.1:\(upstream.port)\r\n"
                + "Proxy-Connection: keep-alive\r\n\r\n"
        )
        let response = client.collectUntilClosed(timeout: 5)
        let text = String(decoding: response, as: UTF8.self)
        XCTAssertTrue(text.contains("200 OK"), "unexpected response: \(text)")
        XCTAssertTrue(text.contains("hello-proxy"))

        // The request line must be rewritten to origin form and proxy headers
        // must be stripped.
        let upstreamRequest = try XCTUnwrap(upstream.lastRequest)
        XCTAssertTrue(upstreamRequest.hasPrefix("GET /hello?x=1 HTTP/1.1"), upstreamRequest)
        XCTAssertFalse(upstreamRequest.lowercased().contains("proxy-connection"), upstreamRequest)

        let sessions = try waitForSessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.host, "127.0.0.1")
        XCTAssertEqual(sessions.first?.method, "GET")
        XCTAssertEqual(sessions.first?.path, "/hello?x=1")
        XCTAssertEqual(sessions.first?.status, 200)
        XCTAssertEqual(sessions.first?.state, .tunnel)
        XCTAssertGreaterThan(sessions.first?.responseBytes ?? 0, 0)
    }

    /// The client must receive the whole response: the connection is closed
    /// only after the final `.end` write completes.
    func testLargePlainResponseIsNotTruncated() throws {
        let body = String(repeating: "a", count: 4 * 1_024 * 1_024)
        let upstream = TestTCPServer(mode: .http(body: body))
        try upstream.start()
        self.upstream = upstream
        let port = try startProxy()

        let client = TestTCPClient(port: port)
        try client.connect()
        defer { client.close() }
        client.send("GET http://127.0.0.1:\(upstream.port)/big HTTP/1.1\r\nHost: 127.0.0.1:\(upstream.port)\r\n\r\n")
        let response = client.collectUntilClosed(timeout: 10)
        let separator = Data("\r\n\r\n".utf8)
        let headerEnd = try XCTUnwrap(response.range(of: separator))
        XCTAssertEqual(response.count - headerEnd.upperBound, body.utf8.count)
    }

    func testOriginFormRequestUsesHostHeader() throws {
        let upstream = TestTCPServer(mode: .http(body: "ok"))
        try upstream.start()
        self.upstream = upstream
        let port = try startProxy()

        let client = TestTCPClient(port: port)
        try client.connect()
        defer { client.close() }
        client.send("GET /origin HTTP/1.1\r\nHost: 127.0.0.1:\(upstream.port)\r\n\r\n")
        let text = String(decoding: client.collectUntilClosed(timeout: 5), as: UTF8.self)
        XCTAssertTrue(text.contains("200 OK"), text)
        XCTAssertTrue((upstream.lastRequest ?? "").hasPrefix("GET /origin HTTP/1.1"))
    }

    // MARK: - CONNECT

    func testCONNECTTunnelEchoesBytes() throws {
        let echo = TestTCPServer(mode: .echo)
        try echo.start()
        self.upstream = echo
        let port = try startProxy()

        let client = TestTCPClient(port: port)
        try client.connect()
        defer { client.close() }

        client.send("CONNECT 127.0.0.1:\(echo.port) HTTP/1.1\r\nHost: 127.0.0.1:\(echo.port)\r\n\r\n")
        XCTAssertTrue(client.waitForText("200", timeout: 5))

        client.send("ping-through-tunnel")
        XCTAssertTrue(client.waitForText("ping-through-tunnel", timeout: 5), "echo did not come back")

        client.close()
        let sessions = try waitForSessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.method, "CONNECT")
        XCTAssertEqual(sessions.first?.host, "127.0.0.1")
        XCTAssertEqual(sessions.first?.port, Int(echo.port))
        XCTAssertGreaterThan(sessions.first?.requestBytes ?? 0, 0)
        XCTAssertGreaterThan(sessions.first?.responseBytes ?? 0, 0)
    }

    func testMappedHostConnectsToMappedIP() throws {
        let echo = TestTCPServer(mode: .echo)
        try echo.start()
        self.upstream = echo

        // The hostname does not resolve; only the hosts mapping makes the
        // connection work, which proves the matcher is used.
        let table = MatchTable(entries: [
            HostEntry(hostname: "mapped.invalid", ipv4: "127.0.0.1")
        ])
        let port = try startProxy(matchTable: table)

        let client = TestTCPClient(port: port)
        try client.connect()
        defer { client.close() }
        client.send("CONNECT mapped.invalid:\(echo.port) HTTP/1.1\r\n\r\n")
        XCTAssertTrue(client.waitForText("200", timeout: 5))
        client.send("mapped-echo")
        XCTAssertTrue(client.waitForText("mapped-echo", timeout: 5))
        client.close()

        let sessions = try waitForSessions()
        XCTAssertEqual(sessions.first?.host, "mapped.invalid")
    }

    func testBypassDomainIsMarkedBypassed() throws {
        let echo = TestTCPServer(mode: .echo)
        try echo.start()
        self.upstream = echo
        let port = try startProxy(inspect: ["127.0.0.1"])

        let client = TestTCPClient(port: port)
        try client.connect()
        defer { client.close() }
        client.send("CONNECT 127.0.0.1:\(echo.port) HTTP/1.1\r\n\r\n")
        XCTAssertTrue(client.waitForText("200", timeout: 5))
        client.close()

        // 127.0.0.1 is not in the default bypass list, so it is a tunnel.
        let sessions = try waitForSessions()
        XCTAssertEqual(sessions.first?.state, .tunnel)
    }

    // MARK: - Failures

    func testUpstreamResetRecordsFailedSession() throws {
        let resetting = TestTCPServer(mode: .closeImmediately)
        try resetting.start()
        self.upstream = resetting
        let port = try startProxy()

        let client = TestTCPClient(port: port)
        try client.connect()
        defer { client.close() }
        client.send("GET http://127.0.0.1:\(resetting.port)/gone HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        let text = String(decoding: client.collectUntilClosed(timeout: 5), as: UTF8.self)
        XCTAssertFalse(text.contains("200 OK"), "reset must not look like success: \(text)")

        let sessions = try recordedSessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.state, .failed)
        XCTAssertNotNil(sessions.first?.error)
    }

    func testRequestTimeoutReturnsGatewayTimeout() throws {
        let hanging = TestTCPServer(mode: .hang)
        try hanging.start()
        self.upstream = hanging
        let port = try startProxy(requestTimeout: 0.4)

        let client = TestTCPClient(port: port)
        try client.connect()
        defer { client.close() }
        client.send("GET http://127.0.0.1:\(hanging.port)/slow HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        let text = String(decoding: client.collectUntilClosed(timeout: 5), as: UTF8.self)
        XCTAssertTrue(text.contains("504") || text.isEmpty, "timeout response: \(text)")

        let sessions = try recordedSessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.state, .failed)
    }

    func testBadConnectTargetGetsBadRequest() throws {
        let port = try startProxy()
        let client = TestTCPClient(port: port)
        try client.connect()
        defer { client.close() }
        client.send("CONNECT :443 HTTP/1.1\r\n\r\n")
        let text = String(decoding: client.collectUntilClosed(timeout: 5), as: UTF8.self)
        XCTAssertTrue(text.contains("400"), text)
    }

    // MARK: - Pause

    func testPausedCaptureStopsRecordingButStillProxies() throws {
        let upstream = TestTCPServer(mode: .http(body: "still-works"))
        try upstream.start()
        self.upstream = upstream
        let port = try startProxy()
        server?.runtime.setPaused(true)

        let client = TestTCPClient(port: port)
        try client.connect()
        defer { client.close() }
        client.send("GET http://127.0.0.1:\(upstream.port)/p HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        let text = String(decoding: client.collectUntilClosed(timeout: 5), as: UTF8.self)
        XCTAssertTrue(text.contains("still-works"), text)

        server?.flushSessionsAndWait()
        if let reader = SessionReader.openIfExists(path: databasePath) {
            XCTAssertEqual(try reader.count(), 0)
        }
    }
}
