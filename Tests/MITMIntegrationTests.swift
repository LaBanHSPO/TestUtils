import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import XCTest
import TestKitShared
import TunnelCore
import ProxyCore

/// End-to-end TLS interception: a local TLS origin, the real proxy with a test
/// root CA, and a client that CONNECTs, completes TLS against the MITM leaf,
/// and reads the captured response from the origin.
final class MITMIntegrationTests: XCTestCase {
    private var directory: URL!
    private var group: MultiThreadedEventLoopGroup!
    private var authority: CertificateAuthority!
    private var proxy: ProxyServer?
    private var origin: OriginTLSServer?
    private var webSocketOrigin: WebSocketOriginServer?
    private var client: ProxyTLSClient?
    private var rawClient: RawProxyWSClient?

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("testkit-mitm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        authority = try CertificateAuthority.loadOrCreate(
            store: InMemoryCAPrivateKeyStore(),
            appGroup: AppGroupStore(directory: directory)
        )
    }

    override func tearDownWithError() throws {
        client?.close()
        client = nil
        proxy?.stop()
        proxy = nil
        rawClient?.close()
        rawClient = nil
        origin?.stop()
        origin = nil
        webSocketOrigin?.stop()
        webSocketOrigin = nil
        try? group.syncShutdownGracefully()
        group = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private var databasePath: String {
        directory.appendingPathComponent("capture.sqlite").path
    }

    private var bodiesPath: String {
        directory.appendingPathComponent("bodies", isDirectory: true).path
    }

    private func startProxy(
        host: String,
        port: Int,
        rules: [Rule] = [],
        mapLocalDirectory: String? = nil,
        bodyCaptureLimit: Int = TestKitConstants.bodyCaptureLimitBytes,
        requestTimeout: TimeInterval = 10,
        autoBypassStore: AutoBypassStore? = nil
    ) throws -> UInt16 {
        let table = MatchTable(entries: [
            HostEntry(hostname: host, ipv4: "127.0.0.1")
        ])
        let root = try NIOSSLCertificate(bytes: Array(authority.rootDER), format: .der)
        let configuration = ProxyServer.Configuration(
            matchTable: table,
            inspectSettings: InspectSettings(
                inspectDomains: [host],
                bypassDomains: [],
                bodyCaptureLimit: bodyCaptureLimit
            ),
            captureDatabasePath: databasePath,
            mitm: MITMConfiguration(
                certificateAuthority: authority,
                bodiesDirectoryPath: bodiesPath,
                upstreamTrustRoots: [root],
                rules: rules,
                mapLocalDirectoryPath: mapLocalDirectory
            ),
            autoBypassStore: autoBypassStore,
            requestTimeout: requestTimeout,
            idleTimeout: 10
        )
        let proxy = try ProxyServer(configuration: configuration)
        self.proxy = proxy
        _ = port
        return try proxy.start(port: 0)
    }

    private func sessions() throws -> [CapturedSession] {
        proxy?.flushSessionsAndWait()
        guard let reader = SessionReader.openIfExists(path: databasePath) else { return [] }
        let rows = try reader.fetch(SessionQuery(limit: 20))
        return try rows.compactMap { try reader.fetchDetail(id: $0.id) }
    }

    private func waitForSessions(timeout: TimeInterval = 8) throws -> [CapturedSession] {
        let deadline = Date().addingTimeInterval(timeout)
        var result: [CapturedSession] = []
        while Date() < deadline {
            result = try sessions()
            if !result.isEmpty { return result }
            usleep(50_000)
        }
        return result
    }

    // MARK: - Tests

    func testDecryptsHTTPSRequestAndCapturesBody() throws {
        let origin = try OriginTLSServer(
            authority: authority,
            hostname: "secure.testkit.test",
            group: group,
            response: .json(#"{"message":"hello through mitm"}"#)
        )
        try origin.start()
        self.origin = origin

        let proxyPort = try startProxy(host: "secure.testkit.test", port: Int(origin.port))
        let root = try NIOSSLCertificate(bytes: Array(authority.rootDER), format: .der)
        let client = try ProxyTLSClient(
            proxyPort: proxyPort,
            targetHost: "secure.testkit.test",
            targetPort: Int(origin.port),
            trustRoots: [root],
            group: group
        )
        self.client = client

        try client.connect()
        let response = try client.send(
            method: "GET",
            path: "/hello",
            headers: [("Accept", "application/json")]
        )
        XCTAssertTrue(response.contains("200 OK"), response)
        XCTAssertTrue(response.contains("hello through mitm"), response)

        let recorded = try waitForSessions()
        let session = try XCTUnwrap(recorded.first)
        XCTAssertEqual(session.host, "secure.testkit.test")
        XCTAssertEqual(session.method, "GET")
        XCTAssertEqual(session.path, "/hello")
        XCTAssertEqual(session.status, 200)
        XCTAssertEqual(session.state, .decrypted)
        XCTAssertFalse(session.requestHeaders.isEmpty)
        XCTAssertFalse(session.responseHeaders.isEmpty)
        XCTAssertTrue(session.responseHeaders.contains { $0.name.lowercased() == "content-type" })
        XCTAssertGreaterThan(session.responseBodyCaptured, 0)

        let bodyStore = BodyStore(directory: URL(fileURLWithPath: bodiesPath, isDirectory: true))
        let body = try XCTUnwrap(bodyStore.read(sessionId: session.id, kind: .response))
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("hello through mitm"))
    }

    func testBypassedHostStaysMetadataOnly() throws {
        // The Apple floor is applied by InspectSettings, even when the UI list
        // does not mention it.
        let inspect = InspectSettings(
            inspectDomains: ["apple.com"],
            bypassDomains: []
        )
        XCTAssertFalse(inspect.shouldDecrypt(host: "www.apple.com"))
        XCTAssertTrue(inspect.isBypassed(host: "www.apple.com"))
    }

    /// 50 MB streamed download: the proxy must keep memory flat. The test
    /// asserts the physical footprint grows by less than 20 MB while the body
    /// is streamed (the capture limit is 1 MB, so only a prefix is written).
    func testLargeStreamingDownloadKeepsMemoryFlat() throws {
        let origin = try OriginTLSServer(
            authority: authority,
            hostname: "big.testkit.test",
            group: group,
            response: .stream(totalBytes: 50 * 1_024 * 1_024, chunk: 64 * 1_024)
        )
        try origin.start()
        self.origin = origin

        let proxyPort = try startProxy(host: "big.testkit.test", port: Int(origin.port))
        let root = try NIOSSLCertificate(bytes: Array(authority.rootDER), format: .der)
        let client = try ProxyTLSClient(
            proxyPort: proxyPort,
            targetHost: "big.testkit.test",
            targetPort: Int(origin.port),
            trustRoots: [root],
            group: group
        )
        self.client = client
        try client.connect()

        let before = Self.physicalFootprint()
        let response = try client.send(
            method: "GET",
            path: "/big",
            headers: [],
            expectedBodyBytes: nil as Int?,
            collectBody: false
        )
        let after = Self.physicalFootprint()

        XCTAssertTrue(response.contains("200 OK"), String(response.prefix(200)))
        if before > 0, after > 0 {
            let growth = Int64(after) - Int64(before)
            XCTAssertLessThan(growth, 20 * 1_024 * 1_024, "footprint grew by \(growth) bytes")
        }

        let recorded = try waitForSessions(timeout: 20)
        let session = try XCTUnwrap(recorded.first)
        XCTAssertEqual(session.requestBodyCaptured >= 0, true)
        XCTAssertGreaterThan(session.responseBytes, 0)
        XCTAssertTrue(session.responseTruncated)
        XCTAssertLessThanOrEqual(
            session.responseBodyCaptured,
            TestKitConstants.bodyCaptureLimitBytes
        )
    }

    func testGzipResponseIsPassedThroughAndCapturedCompressed() throws {
        // 31 bytes: gzip of `{"ok":true}`.
        let gzipped: [UInt8] = [
            0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03,
            0xab, 0x56, 0x4a, 0xce, 0x4f, 0x49, 0x55, 0xb2, 0x52, 0x32,
            0x34, 0x30, 0x30, 0xe0, 0x02, 0xf2, 0x8a, 0xd2, 0x8b, 0x4a,
            0x8b, 0x4b, 0x8a, 0x4b, 0xf2, 0x8b, 0x4b, 0x00, 0x1f, 0x55,
            0x7c, 0x60
        ]
        let origin = try OriginTLSServer(
            authority: authority,
            hostname: "gzip.testkit.test",
            group: group,
            response: .raw(
                contentType: "application/json",
                encoding: "gzip",
                body: Data(gzipped)
            )
        )
        try origin.start()
        self.origin = origin

        let proxyPort = try startProxy(host: "gzip.testkit.test", port: Int(origin.port))
        let root = try NIOSSLCertificate(bytes: Array(authority.rootDER), format: .der)
        let client = try ProxyTLSClient(
            proxyPort: proxyPort,
            targetHost: "gzip.testkit.test",
            targetPort: Int(origin.port),
            trustRoots: [root],
            group: group
        )
        self.client = client
        try client.connect()
        let response = try client.send(method: "GET", path: "/gzip", headers: [("Accept-Encoding", "gzip")])
        XCTAssertTrue(response.contains("gzip"), response)

        let recorded = try waitForSessions()
        let session = try XCTUnwrap(recorded.first)
        XCTAssertEqual(session.status, 200)
        XCTAssertEqual(session.responseBodyCaptured, gzipped.count)
        let bodyStore = BodyStore(directory: URL(fileURLWithPath: bodiesPath, isDirectory: true))
        let saved = try XCTUnwrap(bodyStore.read(sessionId: session.id, kind: .response))
        XCTAssertEqual([UInt8](saved), gzipped)
    }

    func testWebSocketHandshakeCapturedAndFramesPassedThrough() throws {
        let origin = try WebSocketOriginServer(
            authority: authority,
            hostname: "ws.testkit.test",
            group: group
        )
        try origin.start()
        self.webSocketOrigin = origin

        let proxyPort = try startProxy(host: "ws.testkit.test", port: Int(origin.port))
        let root = try NIOSSLCertificate(bytes: Array(authority.rootDER), format: .der)
        let client = try RawProxyWSClient(
            proxyPort: proxyPort,
            targetHost: "ws.testkit.test",
            targetPort: Int(origin.port),
            trustRoots: [root],
            group: group
        )
        self.rawClient = client
        try client.connect()
        try client.upgrade(path: "/ws")
        XCTAssertTrue(client.wasUpgraded, "no 101 Switching Protocols through proxy")
        // The origin must see a real upgrade request: `Connection: Upgrade`
        // (not the proxy's usual `Connection: close`) plus the Upgrade header.
        let handshake = try XCTUnwrap(origin.handshakes.last).lowercased()
        XCTAssertTrue(handshake.contains("connection: upgrade"), handshake)
        XCTAssertFalse(handshake.contains("connection: close"), handshake)
        XCTAssertTrue(handshake.contains("upgrade: websocket"), handshake)

        // A masked client text frame ("Ping") and the same frame echoed back.
        let frame: [UInt8] = [0x81, 0x84, 0x01, 0x02, 0x03, 0x04, 0x50, 0x6B, 0x6E, 0x67]
        // The raw origin echoes the frame bytes unchanged.
        let expectedPayload = frame
        try client.sendRaw(frame)
        XCTAssertTrue(
            client.waitForBytes(Data(expectedPayload), timeout: 5),
            "websocket frame was not echoed through the relay"
        )
        client.close()

        let recorded = try waitForSessions()
        let session = try XCTUnwrap(recorded.first)
        XCTAssertEqual(session.state, .decrypted)
        XCTAssertEqual(session.status, 101)
        XCTAssertTrue(session.requestHeaders.contains {
            $0.name.lowercased() == "upgrade" && $0.value.lowercased() == "websocket"
        })
        XCTAssertTrue(session.responseHeaders.contains {
            $0.name.lowercased() == "upgrade" && $0.value.lowercased() == "websocket"
        })
        XCTAssertGreaterThan(session.requestBytes, 0)
        XCTAssertGreaterThan(session.responseBytes, 0)
    }

    func testResponseRewriteChangesWhatClientReceives() throws {
        let origin = try OriginTLSServer(
            authority: authority,
            hostname: "rewrite.testkit.test",
            group: group,
            response: .json(#"{"data":{"items":[{"price":10}]}}"#)
        )
        try origin.start()
        self.origin = origin

        let rule = Rule(
            name: "price",
            match: RuleMatch(host: "rewrite.testkit.test"),
            responseActions: [.jsonSet("$.data.items[0].price", "0")]
        )
        let proxyPort = try startProxy(
            host: "rewrite.testkit.test",
            port: Int(origin.port),
            rules: [rule]
        )
        let root = try NIOSSLCertificate(bytes: Array(authority.rootDER), format: .der)
        let client = try ProxyTLSClient(
            proxyPort: proxyPort,
            targetHost: "rewrite.testkit.test",
            targetPort: Int(origin.port),
            trustRoots: [root],
            group: group
        )
        self.client = client
        try client.connect()
        let response = try client.send(method: "GET", path: "/price", headers: [])
        XCTAssertTrue(response.contains(#""price":0"#), response)
        XCTAssertFalse(response.contains(#""price":10"#), response)

        let recorded = try waitForSessions()
        let session = try XCTUnwrap(recorded.first)
        XCTAssertTrue(session.hasRewrite)
        XCTAssertEqual(session.status, 200)
    }

    func testMapLocalAnswersWithoutOriginServer() throws {
        let mapDirectory = directory.appendingPathComponent("MapLocal", isDirectory: true)
        try FileManager.default.createDirectory(at: mapDirectory, withIntermediateDirectories: true)
        try Data(#"{"fixture":true}"#.utf8)
            .write(to: mapDirectory.appendingPathComponent("fixture.json"))

        let rule = Rule(
            name: "map",
            match: RuleMatch(host: "local.testkit.test", path: PathMatch(kind: .prefix, value: "/fixture")),
            requestActions: [.mapLocal(file: "fixture.json")]
        )
        let proxyPort = try startProxy(
            host: "local.testkit.test",
            port: 443,
            rules: [rule],
            mapLocalDirectory: mapDirectory.path
        )
        let root = try NIOSSLCertificate(bytes: Array(authority.rootDER), format: .der)
        let client = try ProxyTLSClient(
            proxyPort: proxyPort,
            targetHost: "local.testkit.test",
            targetPort: 443,
            trustRoots: [root],
            group: group
        )
        self.client = client
        try client.connect()
        let response = try client.send(method: "GET", path: "/fixture", headers: [])
        XCTAssertTrue(response.contains("200 OK"), response)
        XCTAssertTrue(response.contains(#""fixture":true"#), response)

        let recorded = try waitForSessions()
        let session = try XCTUnwrap(recorded.first)
        XCTAssertTrue(session.hasRewrite)
        XCTAssertEqual(session.status, 200)
        XCTAssertGreaterThan(session.responseBodyCaptured, 0)
    }

    // MARK: - Proxy engine regressions

    private func makeClient(host: String, port: UInt16, proxyPort: UInt16, roots: [NIOSSLCertificate]? = nil) throws -> ProxyTLSClient {
        let root = try NIOSSLCertificate(bytes: Array(authority.rootDER), format: .der)
        return ProxyTLSClient(
            proxyPort: proxyPort,
            targetHost: host,
            targetPort: Int(port),
            trustRoots: roots ?? [root],
            group: group
        )
    }

    private func startOrigin(_ host: String, _ response: OriginTLSServer.ResponseKind) throws -> OriginTLSServer {
        let origin = try OriginTLSServer(authority: authority, hostname: host, group: group, response: response)
        try origin.start()
        self.origin = origin
        return origin
    }

    /// Reserved escapes in the query must reach the origin byte-for-byte, with
    /// and without a (header-only) rule touching the request.
    func testEncodedQueryIsForwardedUnchanged() throws {
        let host = "query.testkit.test"
        let origin = try startOrigin(host, .json(#"{"ok":true}"#))
        let rule = Rule(
            name: "header",
            match: RuleMatch(host: host),
            requestActions: [.addHeader("X-Rule", "1")]
        )
        let proxyPort = try startProxy(host: host, port: Int(origin.port), rules: [rule])
        let uri = "/search?q=a%26b&s=%2B&p=%2F%3D&plus=a+b"

        let client = try makeClient(host: host, port: origin.port, proxyPort: proxyPort)
        self.client = client
        try client.connect()
        let response = try client.send(method: "GET", path: uri, headers: [])
        XCTAssertTrue(response.contains("200 OK"), response)

        let received = try XCTUnwrap(origin.recorder.last)
        XCTAssertEqual(received.uri, uri)
        XCTAssertTrue(received.headers.contains { $0.0 == "X-Rule" && $0.1 == "1" })
    }

    /// A body-edit rule buffers the request body; when the body turns out to
    /// be larger than the limit after the upstream already connected, the held
    /// head must be released instead of hanging until the timeout.
    func testOversizedRequestBodyAfterUpstreamConnectIsForwarded() throws {
        let host = "upload.testkit.test"
        let origin = try startOrigin(host, .json(#"{"uploaded":true}"#))
        let rule = Rule(
            name: "body",
            match: RuleMatch(host: host),
            requestActions: [.replaceBody("replaced")]
        )
        let proxyPort = try startProxy(
            host: host,
            port: Int(origin.port),
            rules: [rule],
            bodyCaptureLimit: 1_024,
            requestTimeout: 8
        )
        let client = try makeClient(host: host, port: origin.port, proxyPort: proxyPort)
        self.client = client
        try client.connect()

        let body = Data(repeating: 0x62, count: 64 * 1_024)
        // The delay lets the upstream connect while the body is still pending.
        let response = try client.send(
            method: "POST",
            path: "/upload",
            headers: [],
            body: body,
            bodyDelay: 0.5,
            timeout: 6
        )
        XCTAssertTrue(response.contains("200 OK"), response)
        XCTAssertTrue(response.contains("uploaded"), response)
        XCTAssertEqual(origin.recorder.last?.bodyBytes, body.count)

        let session = try XCTUnwrap(try waitForSessions().first)
        XCTAssertEqual(session.rewriteSkipped, "tooLarge")
        XCTAssertEqual(session.requestBytes, body.count)
    }

    /// Rules updated on a running server apply to the next request.
    func testRulesReloadAppliesToNextRequest() throws {
        let host = "reload.testkit.test"
        let origin = try startOrigin(host, .json(#"{"reload":true}"#))
        let proxyPort = try startProxy(host: host, port: Int(origin.port))

        let first = try makeClient(host: host, port: origin.port, proxyPort: proxyPort)
        try first.connect()
        let before = try first.send(method: "GET", path: "/one", headers: [])
        first.close()
        XCTAssertFalse(before.lowercased().contains("x-reloaded"), before)

        let rule = Rule(
            name: "reloaded",
            match: RuleMatch(host: host),
            responseActions: [.addHeader("X-Reloaded", "yes")]
        )
        let proxy = try XCTUnwrap(self.proxy)
        proxy.update(
            matchTable: proxy.runtime.matchTable,
            settings: proxy.runtime.settings,
            rules: [rule]
        )

        let second = try makeClient(host: host, port: origin.port, proxyPort: proxyPort)
        self.client = second
        try second.connect()
        let after = try second.send(method: "GET", path: "/two", headers: [])
        XCTAssertTrue(after.contains("X-Reloaded: yes"), after)
        XCTAssertTrue(after.contains(#""reload":true"#), after)
    }

    /// A header-only response rule must not buffer the body: a body larger
    /// than the capture limit still gets the header and streams completely.
    func testHeaderOnlyResponseRuleStreamsLargeBody() throws {
        let host = "headers.testkit.test"
        let total = 3 * 1_024 * 1_024
        let origin = try startOrigin(host, .stream(totalBytes: total, chunk: 64 * 1_024))
        let rule = Rule(
            name: "header",
            match: RuleMatch(host: host),
            responseActions: [.addHeader("X-Streamed", "1"), .setStatus(203)]
        )
        let proxyPort = try startProxy(host: host, port: Int(origin.port), rules: [rule], bodyCaptureLimit: 1_024)
        let client = try makeClient(host: host, port: origin.port, proxyPort: proxyPort)
        self.client = client
        try client.connect()
        let response = try client.send(method: "GET", path: "/big", headers: [])
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 203"), String(response.prefix(200)))
        XCTAssertTrue(response.contains("X-Streamed: 1"), String(response.prefix(400)))
        XCTAssertEqual(client.lastResponseBody.count, total)

        let session = try XCTUnwrap(try waitForSessions().first)
        XCTAssertNil(session.rewriteSkipped)
        XCTAssertTrue(session.hasRewrite)
        XCTAssertEqual(session.status, 203)
        XCTAssertEqual(session.responseBytes, total)
    }

    /// When a body rule has to give up (body over the limit), the rule's
    /// header/status changes are still applied and the skip is recorded.
    func testBodyRuleOverflowStillAppliesHeaderChanges() throws {
        let host = "overflow.testkit.test"
        let total = 256 * 1_024
        let origin = try startOrigin(host, .stream(totalBytes: total, chunk: 16 * 1_024))
        let rule = Rule(
            name: "body+header",
            match: RuleMatch(host: host),
            responseActions: [.replaceBody("small"), .addHeader("X-Kept", "1")]
        )
        let proxyPort = try startProxy(host: host, port: Int(origin.port), rules: [rule], bodyCaptureLimit: 1_024)
        let client = try makeClient(host: host, port: origin.port, proxyPort: proxyPort)
        self.client = client
        try client.connect()
        let response = try client.send(method: "GET", path: "/big", headers: [])
        XCTAssertTrue(response.contains("X-Kept: 1"), String(response.prefix(400)))
        XCTAssertEqual(client.lastResponseBody.count, total, "body passes through unchanged")

        let session = try XCTUnwrap(try waitForSessions().first)
        XCTAssertEqual(session.rewriteSkipped, "tooLarge")
        XCTAssertTrue(session.hasRewrite)
    }

    /// The decrypted connection keeps a request timeout after the CONNECT
    /// handler leaves the pipeline.
    func testDecryptedRequestTimesOut() throws {
        let host = "slow.testkit.test"
        let origin = try startOrigin(host, .hang)
        let proxyPort = try startProxy(host: host, port: Int(origin.port), requestTimeout: 1)
        let client = try makeClient(host: host, port: origin.port, proxyPort: proxyPort)
        self.client = client
        try client.connect()
        // The write may race the timeout itself; only the close matters here.
        try? client.sendWithoutWaiting(method: "GET", path: "/never")
        XCTAssertTrue(client.waitUntilClosed(timeout: 5), "decrypted connection never timed out")

        let session = try XCTUnwrap(try waitForSessions().first)
        XCTAssertEqual(session.state, .failed)
        XCTAssertEqual(session.error, "mitm timeout")
    }

    /// Three failed client handshakes (the client rejects our leaf, as a
    /// pinning app does) put the host on the auto-bypass list.
    func testRepeatedHandshakeFailuresAutoBypassHost() throws {
        let host = "pinned.testkit.test"
        let origin = try startOrigin(host, .json(#"{"pinned":true}"#))
        let store = AutoBypassStore(appGroup: AppGroupStore(directory: directory.appendingPathComponent("group")))
        let proxyPort = try startProxy(host: host, port: Int(origin.port), autoBypassStore: store)

        // A client that trusts a different root fails the handshake.
        let otherAuthority = try CertificateAuthority.loadOrCreate(
            store: InMemoryCAPrivateKeyStore(),
            appGroup: AppGroupStore(directory: directory.appendingPathComponent("other-ca"))
        )
        let otherRoot = try NIOSSLCertificate(bytes: Array(otherAuthority.rootDER), format: .der)
        for _ in 0..<TestKitConstants.pinningFailureThreshold {
            let client = try makeClient(host: host, port: origin.port, proxyPort: proxyPort, roots: [otherRoot])
            try client.connect()
            XCTAssertTrue(client.waitUntilClosed(timeout: 5), "handshake failure did not close the connection")
            client.close()
        }

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, store.load().isEmpty {
            usleep(50_000)
        }
        let proxy = try XCTUnwrap(self.proxy)
        XCTAssertTrue(proxy.runtime.isAutoBypassed(host: host))
        XCTAssertFalse(proxy.runtime.shouldDecrypt(host: host))
        XCTAssertEqual(store.load().map(\.host), [host])

        let sessions = try waitForSessions()
        XCTAssertTrue(
            sessions.contains { $0.state == .bypassed && $0.error == "possible pinning" && $0.host == host },
            "\(sessions.map { ($0.state, $0.error) })"
        )
    }

    // MARK: - Memory

    private static func physicalFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
    }
}

// MARK: - Origin server

/// What an origin received: the request head as it arrived on the wire and
/// the number of body bytes.
final class OriginRecorder {
    struct Request {
        var uri: String
        var headers: [(String, String)]
        var bodyBytes: Int
    }

    private let lock = NSLock()
    private var requests: [Request] = []

    func append(_ request: Request) {
        lock.lock(); requests.append(request); lock.unlock()
    }

    var all: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    var last: Request? { all.last }
}

final class OriginTLSServer {
    enum ResponseKind {
        case json(String)
        case raw(contentType: String, encoding: String?, body: Data)
        case stream(totalBytes: Int, chunk: Int)
        /// Reads the request and never answers.
        case hang
    }

    let recorder = OriginRecorder()

    private let authority: CertificateAuthority
    private let hostname: String
    private let group: EventLoopGroup
    private let kind: ResponseKind
    private var channel: Channel?
    private(set) var port: UInt16 = 0

    init(
        authority: CertificateAuthority,
        hostname: String,
        group: EventLoopGroup,
        response: ResponseKind
    ) {
        self.authority = authority
        self.hostname = hostname
        self.group = group
        self.kind = response
    }

    func start() throws {
        let leaf = try authority.issueLeaf(hostname: hostname)
        let certificate = try NIOSSLCertificate(bytes: Array(leaf.certificateDER), format: .der)
        let key = try NIOSSLPrivateKey(bytes: Array(leaf.privateKeyDER), format: .der)
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(certificate)],
            privateKey: .privateKey(key)
        )
        configuration.applicationProtocols = ["http/1.1"]
        let context = try NIOSSLContext(configuration: configuration)
        let kind = self.kind
        let recorder = self.recorder

        let bootstrap = ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                do {
                    let tls = try NIOSSLServerHandler(context: context)
                    return channel.pipeline.addHandlers([
                        tls,
                        HTTPResponseEncoder(),
                        ByteToMessageHandler(HTTPRequestDecoder()),
                        OriginResponder(kind: kind, recorder: recorder)
                    ])
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
        let channel = try bootstrap.bind(host: "127.0.0.1", port: 0).wait()
        guard let boundPort = channel.localAddress?.port else {
            throw NSError(domain: "testkit.origin", code: 1)
        }
        self.channel = channel
        self.port = UInt16(boundPort)
    }

    func stop() {
        try? channel?.close().wait()
        channel = nil
    }
}

final class OriginResponder: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let kind: OriginTLSServer.ResponseKind
    private let recorder: OriginRecorder?
    private var streamed = 0
    private var current: OriginRecorder.Request?

    init(kind: OriginTLSServer.ResponseKind, recorder: OriginRecorder? = nil) {
        self.kind = kind
        self.recorder = recorder
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            current = OriginRecorder.Request(
                uri: head.uri,
                headers: head.headers.map { ($0.name, $0.value) },
                bodyBytes: 0
            )
        case .body(let buffer):
            current?.bodyBytes += buffer.readableBytes
        case .end:
            if let current { recorder?.append(current) }
            current = nil
            respond(context: context)
        }
    }

    private func respond(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Connection", value: "close")

        switch kind {
        case .json(let json):
            let body = Array(json.utf8)
            headers.add(name: "Content-Type", value: "application/json")
            headers.add(name: "Content-Length", value: "\(body.count)")
            writeHead(context: context, status: .ok, headers: headers)
            var buffer = context.channel.allocator.buffer(capacity: body.count)
            buffer.writeBytes(body)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                context.close(promise: nil)
            }

        case .raw(let contentType, let encoding, let body):
            headers.add(name: "Content-Type", value: contentType)
            if let encoding {
                headers.add(name: "Content-Encoding", value: encoding)
            }
            headers.add(name: "Content-Length", value: "\(body.count)")
            writeHead(context: context, status: .ok, headers: headers)
            var buffer = context.channel.allocator.buffer(capacity: body.count)
            buffer.writeBytes(body)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                context.close(promise: nil)
            }

        case .hang:
            break

        case .stream(let totalBytes, let chunkSize):
            headers.add(name: "Content-Type", value: "application/octet-stream")
            headers.add(name: "Content-Length", value: "\(totalBytes)")
            writeHead(context: context, status: .ok, headers: headers)
            streamed = 0
            writeChunks(context: context, totalBytes: totalBytes, chunkSize: chunkSize)
        }
    }

    private func writeHead(context: ChannelHandlerContext, status: HTTPResponseStatus, headers: HTTPHeaders) {
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
    }

    private func writeChunks(context: ChannelHandlerContext, totalBytes: Int, chunkSize: Int) {
        var written = 0
        while written < totalBytes {
            let size = min(chunkSize, totalBytes - written)
            var buffer = context.channel.allocator.buffer(capacity: size)
            buffer.writeBytes([UInt8](repeating: 0x61, count: size))
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            written += size
            if !context.channel.isWritable {
                // Resume from the writability callback.
                context.flush()
                context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
                context.eventLoop.scheduleTask(in: .milliseconds(5)) { [weak self, weak context] in
                    guard let self, let context else { return }
                    self.writeChunks(context: context, totalBytes: totalBytes, chunkSize: chunkSize)
                }
                return
            }
        }
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            context.close(promise: nil)
        }
    }
}

// MARK: - Proxy client

final class ProxyTLSClient {
    private let proxyPort: UInt16
    private let targetHost: String
    private let targetPort: Int
    private let trustRoots: [NIOSSLCertificate]
    private let group: EventLoopGroup

    private var channel: Channel?
    private let collector = ConnectCollector()
    private let responseCollector = ResponseCollector()

    init(
        proxyPort: UInt16,
        targetHost: String,
        targetPort: Int,
        trustRoots: [NIOSSLCertificate],
        group: EventLoopGroup
    ) {
        self.proxyPort = proxyPort
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.trustRoots = trustRoots
        self.group = group
    }

    func connect(timeout: TimeInterval = 8) throws {
        let bootstrap = ClientBootstrap(group: group)
        let channel = try bootstrap.connect(host: "127.0.0.1", port: Int(proxyPort)).wait()
        self.channel = channel
        channel.pipeline.addHandler(collector, name: "connectCollector").whenFailure { _ in }

        var buffer = channel.allocator.buffer(capacity: 128)
        buffer.writeString("CONNECT \(targetHost):\(targetPort) HTTP/1.1\r\nHost: \(targetHost):\(targetPort)\r\n\r\n")
        try channel.writeAndFlush(buffer).wait()
        guard collector.waitFor("200", timeout: timeout) else {
            throw NSError(domain: "testkit.client", code: 2, userInfo: [NSLocalizedDescriptionKey: "no CONNECT 200"])
        }
        try channel.setOption(ChannelOptions.autoRead, value: false).wait()
        try channel.pipeline.removeHandler(name: "connectCollector").wait()

        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.certificateVerification = .fullVerification
        configuration.trustRoots = .certificates(trustRoots)
        configuration.applicationProtocols = ["http/1.1"]
        let context = try NIOSSLContext(configuration: configuration)
        let tls = try NIOSSLClientHandler(context: context, serverHostname: targetHost)

        try channel.pipeline.addHandlers([
            tls,
            HTTPRequestEncoder(),
            ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .dropBytes)),
            responseCollector
        ]).wait()
        try channel.setOption(ChannelOptions.autoRead, value: true).wait()
    }

    /// Sends one request and waits for the response. When `collectBody` is
    /// false the (potentially huge) body is discarded as it arrives.
    @discardableResult
    func send(
        method: String,
        path: String,
        headers: [(String, String)],
        expectedBodyBytes: Int? = nil,
        collectBody: Bool = true,
        body: Data? = nil,
        bodyDelay: TimeInterval = 0,
        timeout: TimeInterval = 30
    ) throws -> String {
        guard let channel else { throw NSError(domain: "testkit.client", code: 3) }
        responseCollector.begin(collectBody: collectBody)
        var head = HTTPRequestHead(
            version: .http1_1,
            method: HTTPMethod(rawValue: method),
            uri: path
        )
        head.headers.add(name: "Host", value: targetHost)
        for (name, value) in headers {
            head.headers.add(name: name, value: value)
        }
        if let body {
            head.headers.add(name: "Content-Length", value: "\(body.count)")
        }
        try channel.writeAndFlush(HTTPClientRequestPart.head(head)).wait()
        if let body {
            if bodyDelay > 0 {
                usleep(useconds_t(bodyDelay * 1_000_000))
            }
            var buffer = channel.allocator.buffer(capacity: body.count)
            buffer.writeBytes(body)
            try channel.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(buffer))).wait()
        }
        try channel.writeAndFlush(HTTPClientRequestPart.end(nil)).wait()

        guard responseCollector.waitForEnd(timeout: timeout) else {
            throw NSError(domain: "testkit.client", code: 4, userInfo: [NSLocalizedDescriptionKey: "no response end"])
        }
        return responseCollector.summary(includeBody: collectBody)
    }

    /// Writes a request without waiting for a response.
    func sendWithoutWaiting(method: String, path: String) throws {
        guard let channel else { throw NSError(domain: "testkit.client", code: 3) }
        var head = HTTPRequestHead(version: .http1_1, method: HTTPMethod(rawValue: method), uri: path)
        head.headers.add(name: "Host", value: targetHost)
        try channel.writeAndFlush(HTTPClientRequestPart.head(head)).wait()
        try channel.writeAndFlush(HTTPClientRequestPart.end(nil)).wait()
    }

    /// True when the proxy closed the connection within `timeout`.
    func waitUntilClosed(timeout: TimeInterval) -> Bool {
        guard let channel else { return true }
        let closed = DispatchSemaphore(value: 0)
        channel.closeFuture.whenComplete { _ in closed.signal() }
        return closed.wait(timeout: .now() + timeout) == .success
    }

    /// The last response head plus body (empty when none arrived).
    var lastResponseBody: Data { responseCollector.receivedBody }

    func close() {
        try? channel?.close().wait()
        channel = nil
    }
}

final class ConnectCollector: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    private let lock = NSLock()
    private var data = Data()

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes) {
            lock.lock()
            self.data.append(contentsOf: bytes)
            lock.unlock()
        }
    }

    func waitFor(_ needle: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let text = String(decoding: data, as: UTF8.self)
            lock.unlock()
            if text.contains(needle) { return true }
            usleep(10_000)
        }
        return false
    }
}

final class ResponseCollector: ChannelInboundHandler {
    typealias InboundIn = HTTPClientResponsePart

    private let lock = NSLock()
    private var head: HTTPResponseHead?
    private var body = Data()
    private var ended = false
    private var collectBody = true

    func begin(collectBody: Bool) {
        lock.lock()
        self.collectBody = collectBody
        head = nil
        body = Data()
        ended = false
        lock.unlock()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            lock.lock(); self.head = head; lock.unlock()
        case .body(var buffer):
            if collectBody, let bytes = buffer.readBytes(length: buffer.readableBytes) {
                lock.lock(); body.append(contentsOf: bytes); lock.unlock()
            }
        case .end:
            lock.lock(); ended = true; lock.unlock()
        }
    }

    func waitForEnd(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let finished = ended
            lock.unlock()
            if finished { return true }
            usleep(10_000)
        }
        return false
    }

    var receivedBody: Data {
        lock.lock()
        defer { lock.unlock() }
        return body
    }

    func summary(includeBody: Bool) -> String {
        lock.lock()
        defer { lock.unlock() }
        let status = head.map { "HTTP/1.1 \($0.status.code) \($0.status.reasonPhrase)" } ?? "no response"
        let headers = head?.headers.map { "\($0.name): \($0.value)" }.joined(separator: "\r\n") ?? ""
        let bodyText = includeBody ? String(decoding: body, as: UTF8.self) : "<body omitted>"
        return "\(status)\r\n\(headers)\r\n\r\n\(bodyText)"
    }
}


// MARK: - WebSocket helpers

final class WebSocketOriginServer {
    /// Raw handshake request text as the origin received it.
    let handshakes = HandshakeRecorder()
    private let authority: CertificateAuthority
    private let hostname: String
    private let group: EventLoopGroup
    private var channel: Channel?
    private(set) var port: UInt16 = 0

    init(authority: CertificateAuthority, hostname: String, group: EventLoopGroup) {
        self.authority = authority
        self.hostname = hostname
        self.group = group
    }

    func start() throws {
        let leaf = try authority.issueLeaf(hostname: hostname)
        let certificate = try NIOSSLCertificate(bytes: Array(leaf.certificateDER), format: .der)
        let key = try NIOSSLPrivateKey(bytes: Array(leaf.privateKeyDER), format: .der)
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(certificate)],
            privateKey: .privateKey(key)
        )
        configuration.applicationProtocols = ["http/1.1"]
        let context = try NIOSSLContext(configuration: configuration)
        let handshakes = self.handshakes

        let bootstrap = ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                do {
                    let tls = try NIOSSLServerHandler(context: context)
                    return channel.pipeline.addHandlers([tls, RawWebSocketOriginHandler(recorder: handshakes)])
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
        let channel = try bootstrap.bind(host: "127.0.0.1", port: 0).wait()
        guard let boundPort = channel.localAddress?.port else {
            throw NSError(domain: "testkit.wsorigin", code: 1)
        }
        self.channel = channel
        self.port = UInt16(boundPort)
    }

    func stop() {
        try? channel?.close().wait()
        channel = nil
    }
}

final class HandshakeRecorder {
    private let lock = NSLock()
    private var texts: [String] = []

    func append(_ text: String) {
        lock.lock(); texts.append(text); lock.unlock()
    }

    var last: String? {
        lock.lock()
        defer { lock.unlock() }
        return texts.last
    }
}

final class RawWebSocketOriginHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let recorder: HandshakeRecorder?
    private var handshake = Data()
    private var upgraded = false

    init(recorder: HandshakeRecorder? = nil) {
        self.recorder = recorder
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if upgraded {
            context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
            return
        }
        guard let bytes = buffer.readBytes(length: buffer.readableBytes) else { return }
        handshake.append(contentsOf: bytes)
        let separator = Data("\r\n\r\n".utf8)
        guard let range = handshake.range(of: separator) else { return }
        upgraded = true
        recorder?.append(String(decoding: handshake[..<range.lowerBound], as: UTF8.self))
        let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: test-accept\r\n\r\n"
        var out = context.channel.allocator.buffer(capacity: response.utf8.count + 32)
        out.writeString(response)
        context.writeAndFlush(wrapOutboundOut(out), promise: nil)
        // Echo any frame bytes that arrived in the same read as the handshake.
        let leftover = handshake[range.upperBound...]
        if !leftover.isEmpty {
            var rest = context.channel.allocator.buffer(capacity: leftover.count)
            rest.writeBytes(leftover)
            context.writeAndFlush(wrapOutboundOut(rest), promise: nil)
        }
    }
}

final class RawProxyWSClient {
    private let proxyPort: UInt16
    private let targetHost: String
    private let targetPort: Int
    private let trustRoots: [NIOSSLCertificate]
    private let group: EventLoopGroup
    private var channel: Channel?
    private var bytes = Data()
    private let lock = NSLock()
    private(set) var wasUpgraded = false

    init(
        proxyPort: UInt16,
        targetHost: String,
        targetPort: Int,
        trustRoots: [NIOSSLCertificate],
        group: EventLoopGroup
    ) {
        self.proxyPort = proxyPort
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.trustRoots = trustRoots
        self.group = group
    }

    func connect(timeout: TimeInterval = 8) throws {
        let bootstrap = ClientBootstrap(group: group)
        let channel = try bootstrap.connect(host: "127.0.0.1", port: Int(proxyPort)).wait()
        self.channel = channel
        let collector = RawCollector { [weak self] data in
            self?.append(data)
        }
        try channel.pipeline.addHandler(collector, name: "rawCollector").wait()
        var buffer = channel.allocator.buffer(capacity: 128)
        buffer.writeString("CONNECT \(targetHost):\(targetPort) HTTP/1.1\r\nHost: \(targetHost):\(targetPort)\r\n\r\n")
        try channel.writeAndFlush(buffer).wait()
        guard waitForBytes(Data("200".utf8), timeout: timeout) else {
            throw NSError(domain: "testkit.rawclient", code: 2, userInfo: [NSLocalizedDescriptionKey: "no CONNECT 200"])
        }
        try channel.setOption(ChannelOptions.autoRead, value: false).wait()
        try channel.pipeline.removeHandler(name: "rawCollector").wait()
        clearBytes()

        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.certificateVerification = .fullVerification
        configuration.trustRoots = .certificates(trustRoots)
        configuration.applicationProtocols = ["http/1.1"]
        let context = try NIOSSLContext(configuration: configuration)
        let tls = try NIOSSLClientHandler(context: context, serverHostname: targetHost)
        let tlsCollector = RawCollector { [weak self] data in
            self?.append(data)
        }
        try channel.pipeline.addHandlers([tls, tlsCollector]).wait()
        try channel.setOption(ChannelOptions.autoRead, value: true).wait()
    }

    func upgrade(path: String, timeout: TimeInterval = 8) throws {
        guard let channel else { throw NSError(domain: "testkit.rawclient", code: 3) }
        let request = "GET \(path) HTTP/1.1\r\nHost: \(targetHost)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        var buffer = channel.allocator.buffer(capacity: request.utf8.count)
        buffer.writeString(request)
        try channel.writeAndFlush(buffer).wait()
        guard waitForBytes(Data("101 Switching Protocols".utf8), timeout: timeout) else {
            return
        }
        wasUpgraded = true
    }

    func sendRaw(_ bytes: [UInt8]) throws {
        guard let channel else { throw NSError(domain: "testkit.rawclient", code: 4) }
        var buffer = channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        try channel.writeAndFlush(buffer).wait()
    }

    func waitForBytes(_ needle: Data, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let snapshot = bytes
            lock.unlock()
            if snapshot.range(of: needle) != nil { return true }
            usleep(10_000)
        }
        return false
    }

    func close() {
        try? channel?.close().wait()
        channel = nil
    }

    private func append(_ data: Data) {
        lock.lock()
        bytes.append(data)
        lock.unlock()
    }

    private func clearBytes() {
        lock.lock()
        bytes = Data()
        lock.unlock()
    }
}

final class RawCollector: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    private let onData: (Data) -> Void

    init(onData: @escaping (Data) -> Void) {
        self.onData = onData
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes) {
            onData(Data(bytes))
        }
    }
}
