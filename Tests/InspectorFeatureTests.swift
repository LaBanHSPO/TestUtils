import XCTest
import TestKitShared
@testable import TestKit

/// App-side phase 8 features: paged HAR export, cURL files, Repeat Request,
/// capture settings, pinning auto-bypass and wipe.
@MainActor
final class InspectorFeatureTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("testkit-inspector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Fakes

    private final class FakeTunnel: TunnelControlling {
        var state: TunnelConnectionState
        var stateDidChange: (() -> Void)?
        var sentCommands: [String] = []

        init(state: TunnelConnectionState = .idle) { self.state = state }
        func start() async {}
        func stop() {}
        func reloadExtension() async {}
        func sendCommand(_ name: String) async { sentCommands.append(name) }
    }

    private final class FakeSender: RepeatRequestSending {
        var requests: [URLRequest] = []
        var result: Result<RepeatResponse, Error> = .success(
            RepeatResponse(status: 201, headers: [], body: Data("ok".utf8), truncated: false, durationMs: 3)
        )

        func send(_ request: URLRequest, bodyLimit: Int) async throws -> RepeatResponse {
            requests.append(request)
            return try result.get()
        }
    }

    // MARK: - Helpers

    private var databasePath: String { directory.appendingPathComponent("capture.sqlite").path }
    private var bodyStore: BodyStore { BodyStore(directory: directory.appendingPathComponent("bodies")) }
    private var exportRoot: URL { directory.appendingPathComponent("exports", isDirectory: true) }

    private func session(_ index: Int, method: String = "GET", requestBody: Int = 0, truncated: Bool = false) -> CapturedSession {
        CapturedSession(
            id: String(format: "sess-%04d", index),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
            scheme: "https",
            method: method,
            host: "api.example.com",
            port: 443,
            path: "/items/\(index)?token=t\(index)",
            status: 200,
            state: .decrypted,
            requestHeaders: [
                CapturedHeader(name: "Authorization", value: "Bearer secret-\(index)"),
                CapturedHeader(name: "Content-Type", value: "application/json"),
                CapturedHeader(name: "Host", value: "api.example.com"),
                CapturedHeader(name: "Content-Length", value: "\(requestBody)"),
                CapturedHeader(name: "Proxy-Connection", value: "keep-alive")
            ],
            responseHeaders: [CapturedHeader(name: "Content-Type", value: "application/json")],
            requestTruncated: truncated,
            requestBodyCaptured: requestBody
        )
    }

    private func seed(_ sessions: [CapturedSession]) throws {
        let writer = try SessionWriter(path: databasePath)
        for item in sessions { writer.record(item) }
        writer.flushAndWait()
        writer.close()
    }

    private func writeBody(_ data: Data, id: String, kind: BodyKind = .request) throws {
        try data.write(to: bodyStore.url(sessionId: id, kind: kind))
    }

    private func exporter() -> SessionExporter {
        SessionExporter(databasePath: databasePath, bodyStore: bodyStore, exportRoot: exportRoot)
    }

    private func harEntries(_ url: URL) throws -> [[String: Any]] {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let log = try XCTUnwrap(object["log"] as? [String: Any])
        return try XCTUnwrap(log["entries"] as? [[String: Any]])
    }

    // MARK: - HAR export

    func testExportAllPagesThroughEveryFilteredSessionMasked() throws {
        var sessions = (0..<230).map { session($0) }
        sessions.append(contentsOf: (230..<240).map { session($0, method: "POST") })
        try seed(sessions)

        let files = try exporter().exportHAR(filters: SessionQuery(method: "GET"), includeSensitive: false)
        let url = try XCTUnwrap(files.files.first)
        let entries = try harEntries(url)
        XCTAssertEqual(entries.count, 230)
        let ids = Set(entries.compactMap { ($0["request"] as? [String: Any])?["url"] as? String })
        XCTAssertEqual(ids.count, 230, "no duplicates across pages")

        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("secret-1"))
        XCTAssertFalse(text.contains("token=t1"))

        SessionExporter.remove(files.directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testExportAllIncludeSensitiveKeepsHeaders() throws {
        try seed([session(1)])
        let files = try exporter().exportHAR(filters: SessionQuery(), includeSensitive: true)
        let text = try String(contentsOf: try XCTUnwrap(files.files.first), encoding: .utf8)
        XCTAssertTrue(text.contains("Bearer secret-1"))
        XCTAssertTrue(text.contains("token=t1"))
    }

    func testExportAllWithNoMatchesFailsAndLeavesNoFiles() throws {
        try seed([session(1)])
        XCTAssertThrowsError(try exporter().exportHAR(filters: SessionQuery(method: "DELETE"), includeSensitive: false)) {
            XCTAssertEqual($0 as? SessionExportError, .noSessions)
        }
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: exportRoot.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testSingleExportReadsBodyAndMasksJSON() throws {
        let body = Data(#"{"password":"hunter2","q":1}"#.utf8)
        try seed([session(5, method: "POST", requestBody: body.count)])
        try writeBody(body, id: "sess-0005")

        let files = try exporter().exportHAR(sessionID: "sess-0005", includeSensitive: false)
        let entry = try XCTUnwrap(try harEntries(try XCTUnwrap(files.files.first)).first)
        let request = try XCTUnwrap(entry["request"] as? [String: Any])
        let postData = try XCTUnwrap(request["postData"] as? [String: Any])
        let text = try XCTUnwrap(postData["text"] as? String)
        XCTAssertFalse(text.contains("hunter2"))
        XCTAssertTrue(text.contains("\"q\":1"))
    }

    func testNewExportRemovesLeftoverExportFolders() throws {
        let first = try exporter().makeExportDirectory()
        _ = try exporter().makeExportDirectory()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
    }

    // MARK: - cURL export

    func testCurlTextBodyIsAPasteboardCommand() throws {
        let body = Data(#"{"a":"b"}"#.utf8)
        let item = session(1, method: "POST", requestBody: body.count)
        try writeBody(body, id: item.id)
        let result = try exporter().exportCurl(session: item, includeSensitive: true)
        guard case .command(let command) = result else { return XCTFail("expected a command") }
        XCTAssertTrue(command.contains(#"--data-binary '{"a":"b"}'"#))
        XCTAssertTrue(command.contains("Bearer secret-1"))
    }

    func testCurlBinaryBodyIsSharedAsScriptPlusBodyFile() throws {
        let body = Data([0x00, 0x01, 0xFF])
        let item = session(2, method: "PUT", requestBody: body.count)
        try writeBody(body, id: item.id)
        let result = try exporter().exportCurl(session: item, includeSensitive: false)
        guard case .files(let files) = result else { return XCTFail("expected files") }
        XCTAssertEqual(files.files.count, 2)
        let script = try String(contentsOf: files.files[0], encoding: .utf8)
        XCTAssertTrue(script.contains("--data-binary '@\(files.files[1].lastPathComponent)'"))
        XCTAssertFalse(script.contains("secret-2"))
        XCTAssertEqual(try Data(contentsOf: files.files[1]), body)
        SessionExporter.remove(files.directory)
    }

    // MARK: - Repeat Request

    func testRepeatPrefillDropsHopHeadersAndLoadsTextBody() async throws {
        let body = Data("name=x".utf8)
        let item = session(3, method: "POST", requestBody: body.count)
        try writeBody(body, id: item.id)
        let sender = FakeSender()
        let model = RepeatRequestViewModel(session: item, bodyStore: bodyStore, sender: sender)

        XCTAssertEqual(model.headers.map(\.name), ["Authorization", "Content-Type"])
        XCTAssertFalse(model.canSend, "body still loading")
        await model.loadBody()
        XCTAssertEqual(model.bodyState, .text)
        XCTAssertEqual(model.bodyText, "name=x")

        model.bodyText = "name=y"
        await model.send()
        let request = try XCTUnwrap(sender.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.httpBody, Data("name=y".utf8))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret-3")
        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/items/3?token=t3")
        XCTAssertEqual(model.response?.status, 201)
        XCTAssertNil(model.errorMessage)
    }

    func testRepeatTruncatedBodyCannotBeSent() async {
        let sender = FakeSender()
        let model = RepeatRequestViewModel(
            session: session(4, method: "POST", requestBody: 10, truncated: true),
            bodyStore: bodyStore,
            sender: sender
        )
        XCTAssertEqual(model.bodyState, .truncated)
        XCTAssertFalse(model.canSend)
        await model.send()
        XCTAssertTrue(sender.requests.isEmpty)
        XCTAssertNotNil(model.errorMessage)
    }

    func testRepeatMissingBodyFileBlocksSend() async {
        let model = RepeatRequestViewModel(
            session: session(6, method: "POST", requestBody: 10),
            bodyStore: bodyStore,
            sender: FakeSender()
        )
        await model.loadBody()
        XCTAssertEqual(model.bodyState, .missing)
        XCTAssertFalse(model.canSend)
    }

    func testRepeatBinaryBodyIsSentByteExact() async throws {
        let body = Data([0x00, 0xFF])
        let item = session(7, method: "PUT", requestBody: body.count)
        try writeBody(body, id: item.id)
        let sender = FakeSender()
        let model = RepeatRequestViewModel(session: item, bodyStore: bodyStore, sender: sender)
        await model.loadBody()
        XCTAssertEqual(model.bodyState, .binary(body))
        await model.send()
        XCTAssertEqual(sender.requests.first?.httpBody, body)
    }

    func testRepeatValidation() {
        let model = RepeatRequestViewModel(session: session(8), bodyStore: bodyStore, sender: FakeSender())
        model.url = "ftp://example.com/x"
        XCTAssertThrowsError(try model.buildRequest()) { XCTAssertEqual($0 as? RepeatRequestError, .invalidURL) }
        model.url = "https://example.com/x"
        model.method = "GE T"
        XCTAssertThrowsError(try model.buildRequest()) { XCTAssertEqual($0 as? RepeatRequestError, .invalidMethod) }
        model.method = "get"
        model.headers = [EditableHeader(name: "Bad Name", value: "v")]
        XCTAssertThrowsError(try model.buildRequest()) {
            XCTAssertEqual($0 as? RepeatRequestError, .invalidHeader("Bad Name"))
        }
        model.headers = [EditableHeader(name: "X-Ok", value: "a\r\nInjected: 1")]
        XCTAssertThrowsError(try model.buildRequest())
        model.headers = [EditableHeader(name: "", value: ""), EditableHeader(name: "X-Ok", value: "1")]
        XCTAssertEqual(try model.buildRequest().httpMethod, "GET")
    }

    func testRepeatSenderConfigurationStoresNothing() {
        let configuration = URLSessionRepeatSender.makeConfiguration()
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.urlCredentialStorage)
    }

    func testCanRepeatRejectsConnectTunnels() {
        var tunnel = session(9)
        tunnel.method = "CONNECT"
        XCTAssertFalse(RepeatRequestViewModel.canRepeat(tunnel))
        XCTAssertTrue(RepeatRequestViewModel.canRepeat(session(9)))
    }

    // MARK: - Settings, auto-bypass, wipe

    private func makeInspector(state: TunnelConnectionState = .idle) throws -> (InspectorViewModel, AppGroupStore, FakeTunnel, UserDefaults) {
        let store = AppGroupStore(directory: directory.appendingPathComponent("group", isDirectory: true))
        let suite = "testkit-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let tunnel = FakeTunnel(state: state)
        return (InspectorViewModel(store: store, tunnel: tunnel, defaults: defaults), store, tunnel, defaults)
    }

    func testCaptureSettingsSaveThenReload() async throws {
        let (model, store, tunnel, _) = try makeInspector()
        await model.setBodyCaptureLimit(5 * 1_024 * 1_024)
        await model.setCacheMaxBytes(500 * 1_024 * 1_024)
        await model.setRetentionDays(14)
        let saved = store.loadInspectSettings()
        XCTAssertEqual(saved.bodyCaptureLimit, 5 * 1_024 * 1_024)
        XCTAssertEqual(saved.cacheMaxBytes, 500 * 1_024 * 1_024)
        XCTAssertEqual(saved.retentionDays, 14)
        XCTAssertEqual(tunnel.sentCommands, Array(repeating: TestKitConstants.Command.reload, count: 3))

        await model.setRetentionDays(14)
        XCTAssertEqual(tunnel.sentCommands.count, 3, "unchanged value is not re-saved")
    }

    func testCacheUsageCountsDatabaseAndBodies() async throws {
        let (model, store, _, _) = try makeInspector()
        try Data(count: 100).write(to: store.url(for: TestKitConstants.FileName.captureDatabase))
        try Data(count: 50).write(to: BodyStore(appGroup: store).url(sessionId: "x", kind: .response))
        await model.refreshCacheUsage()
        XCTAssertEqual(model.cacheUsageBytes, 150)
    }

    func testAutoBypassBannerShowsOncePerHost() throws {
        let (model, store, _, _) = try makeInspector()
        let bypass = AutoBypassStore(appGroup: store)
        try bypass.add(host: "pinned.example.com", date: Date())
        model.refreshAutoBypass()
        XCTAssertEqual(model.autoBypassBannerHost, "pinned.example.com")
        XCTAssertEqual(model.autoBypassEntries.map(\.host), ["pinned.example.com"])

        model.autoBypassBannerHost = nil
        model.refreshAutoBypass()
        XCTAssertNil(model.autoBypassBannerHost, "already announced")

        try bypass.add(host: "other.example.com", date: Date().addingTimeInterval(1))
        model.refreshAutoBypass()
        XCTAssertEqual(model.autoBypassBannerHost, "other.example.com")
    }

    func testRemoveAutoBypassHostReloadsExtension() async throws {
        let (model, store, tunnel, _) = try makeInspector()
        try AutoBypassStore(appGroup: store).add(host: "pinned.example.com", date: Date())
        model.refreshAutoBypass()
        await model.removeAutoBypass(host: "pinned.example.com")
        XCTAssertTrue(model.autoBypassEntries.isEmpty)
        XCTAssertTrue(AutoBypassStore(appGroup: store).load().isEmpty)
        XCTAssertEqual(tunnel.sentCommands, [TestKitConstants.Command.reload])
    }

    func testWipeClearsAutoBypassAndMapLocalFiles() async throws {
        let (model, store, tunnel, _) = try makeInspector(state: .connected)
        try AutoBypassStore(appGroup: store).add(host: "pinned.example.com", date: Date())
        let fixture = store.mapLocalDirectory.appendingPathComponent("fixture.json")
        try Data("{}".utf8).write(to: fixture)
        model.refreshAutoBypass()

        await model.wipeAll()

        XCTAssertTrue(AutoBypassStore(appGroup: store).load().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.path))
        XCTAssertTrue(model.autoBypassEntries.isEmpty)
        XCTAssertEqual(tunnel.sentCommands, [TestKitConstants.Command.wipe, TestKitConstants.Command.reload])
    }

    func testWipeWithTunnelDownRemovesCaptureFiles() async throws {
        let (model, store, tunnel, _) = try makeInspector()
        let database = store.url(for: TestKitConstants.FileName.captureDatabase)
        try Data(count: 10).write(to: database)
        await model.wipeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path))
        XCTAssertTrue(tunnel.sentCommands.isEmpty)
    }
}
