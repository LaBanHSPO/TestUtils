import XCTest
import TestKitShared
@testable import TestKit

@MainActor
final class HostsMapperViewModelTests: XCTestCase {
    // MARK: - Fakes

    /// Shared event log so the "save first, then reload" ordering is asserted on
    /// one timeline instead of two separate arrays.
    private final class Recorder {
        var events: [String] = []
    }

    private final class FakeStore: HostsStoring {
        let recorder: Recorder
        var document: ProfilesDocument
        var savedDocuments: [ProfilesDocument] = []
        var queryLog: [QueryLogEntry] = []
        var didClearLogFile = false
        var inspectDomainsPresent = false

        init(document: ProfilesDocument = ProfilesDocument.defaultDocument(), recorder: Recorder = Recorder()) {
            self.document = document
            self.recorder = recorder
        }

        func loadDocument() throws -> ProfilesDocument { document }

        func saveDocument(_ document: ProfilesDocument) throws {
            self.document = document
            savedDocuments.append(document)
            recorder.events.append("save")
        }

        func loadQueryLog() -> [QueryLogEntry] { queryLog }

        func hasInspectDomains() -> Bool { inspectDomainsPresent }

        func clearQueryLog() {
            queryLog = []
            didClearLogFile = true
            recorder.events.append("clearLogsFile")
        }
    }

    private final class FakeTunnel: TunnelControlling {
        let recorder: Recorder
        var state: TunnelConnectionState = .idle
        var stateDidChange: (() -> Void)?
        var startCount = 0
        var stopCount = 0
        var sentCommands: [String] = []

        init(recorder: Recorder = Recorder(), state: TunnelConnectionState = .idle) {
            self.recorder = recorder
            self.state = state
        }

        func start() async {
            startCount += 1
            recorder.events.append("start")
            state = .connected
            stateDidChange?()
        }

        func stop() {
            stopCount += 1
            recorder.events.append("stop")
            state = .idle
            stateDidChange?()
        }

        func reloadExtension() async {
            recorder.events.append("reload")
        }

        func sendCommand(_ name: String) async {
            sentCommands.append(name)
            recorder.events.append("command:\(name)")
        }
    }

    // MARK: - Helpers

    private func makeModel(
        entries: [HostEntry] = [HostEntry(hostname: "api.example.com", ipv4: "10.0.0.7")],
        connected: Bool = false
    ) -> (HostsMapperViewModel, FakeStore, FakeTunnel, Recorder) {
        let profile = Profile(name: "Default", entries: entries)
        let document = ProfilesDocument(profiles: [profile], activeProfileID: profile.id)
        let recorder = Recorder()
        let store = FakeStore(document: document, recorder: recorder)
        let tunnel = FakeTunnel(recorder: recorder, state: connected ? .connected : .idle)
        let model = HostsMapperViewModel(store: store, tunnel: tunnel)
        return (model, store, tunnel, recorder)
    }

    // MARK: - Connect refusal

    func testConnectRefusesWithNoEnabledEntries() async {
        let disabled = HostEntry(hostname: "api.example.com", ipv4: "10.0.0.7", enabled: false)
        let (model, _, tunnel, _) = makeModel(entries: [disabled])

        await model.connect()

        XCTAssertEqual(tunnel.startCount, 0, "tunnel must not be started")
        XCTAssertNotNil(model.alertMessage)
        XCTAssertFalse(model.isConnected)
    }

    func testConnectWithNoEntriesAtAllRefuses() async {
        let (model, _, tunnel, _) = makeModel(entries: [])
        await model.connect()
        XCTAssertEqual(tunnel.startCount, 0)
        XCTAssertNotNil(model.alertMessage)
    }

    func testConnectWithOnlyInspectDomainsStartsProxyOnlyMode() async {
        let (model, store, tunnel, _) = makeModel(entries: [])
        store.inspectDomainsPresent = true
        await model.connect()
        XCTAssertEqual(tunnel.startCount, 1)
        XCTAssertNil(model.alertMessage)
    }

    func testConnectStartsTunnelAndReflectsState() async {
        let (model, _, tunnel, _) = makeModel()
        await model.connect()
        XCTAssertEqual(tunnel.startCount, 1)
        XCTAssertTrue(model.isConnected)
    }

    // MARK: - Save / reload ordering

    func testSavePersistsBeforeReloading() async throws {
        let (model, _, tunnel, recorder) = makeModel(connected: true)
        try await model.saveEntry(HostEntry(hostname: "new.example.com", ipv4: "10.0.0.9"))

        XCTAssertEqual(recorder.events, ["save", "reload"], "reload must come after the save")
        XCTAssertEqual(model.entries.count, 2)
        XCTAssertTrue(tunnel.sentCommands.isEmpty)
    }

    func testSaveSkipsReloadWhenDisconnected() async throws {
        let (model, _, _, recorder) = makeModel(connected: false)
        try await model.saveEntry(HostEntry(hostname: "new.example.com", ipv4: "10.0.0.9"))

        XCTAssertEqual(recorder.events, ["save"], "no reload while disconnected")
    }

    func testEditingEntryKeepsItsIDAndOrder() async throws {
        let original = HostEntry(hostname: "api.example.com", ipv4: "10.0.0.7", note: "old")
        let (model, _, _, _) = makeModel(entries: [original])
        var edited = original
        edited.ipv4 = "10.0.0.99"
        edited.note = "new"

        try await model.saveEntry(edited, replacingID: original.id)

        XCTAssertEqual(model.entries.count, 1)
        XCTAssertEqual(model.entries[0].id, original.id)
        XCTAssertEqual(model.entries[0].ipv4, "10.0.0.99")
        XCTAssertEqual(model.entries[0].note, "new")
    }

    func testSaveNormalizesHostnameBeforeStoring() async throws {
        let (model, _, _, _) = makeModel()
        try await model.saveEntry(HostEntry(hostname: "API.Example.ORG.", ipv4: " 10.0.0.10 "))
        XCTAssertEqual(model.entries.last?.hostname, "api.example.org")
        XCTAssertEqual(model.entries.last?.ipv4, "10.0.0.10")
    }

    func testDuplicateHostnameIsRejectedAndNothingSaves() async {
        let (model, _, _, recorder) = makeModel(connected: true)
        do {
            try await model.saveEntry(HostEntry(hostname: "API.example.com", ipv4: "10.0.0.8"))
            XCTFail("expected duplicate error")
        } catch {
            XCTAssertEqual(error as? EntryValidationError, .duplicateHostnames(["api.example.com"]))
        }
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testInvalidAddressIsRejected() async {
        let (model, _, _, _) = makeModel()
        do {
            try await model.saveEntry(HostEntry(hostname: "a.example.com", ipv4: "nope"))
            XCTFail("expected validation error")
        } catch {
            XCTAssertEqual(error as? EntryValidationError, .invalidIPv4("nope"))
        }
    }

    // MARK: - Profile switching

    func testSelectProfileSavesAndReloadsWhenConnected() async {
        let (model, _, _, recorder) = makeModel(connected: true)
        try? await model.addProfile(named: "UAT")
        recorder.events.removeAll()

        let uatID = model.profiles.first(where: { $0.name == "UAT" })!.id
        await model.selectProfile(id: uatID)

        XCTAssertEqual(model.activeProfileID, uatID)
        XCTAssertEqual(recorder.events, ["save", "reload"], "profile switch saves then reloads")
    }

    func testSelectProfileDoesNotReloadWhenDisconnected() async {
        let (model, _, _, recorder) = makeModel(connected: false)
        try? await model.addProfile(named: "UAT")
        let defaultID = model.profiles.first(where: { $0.name == "Default" })!.id
        recorder.events.removeAll()
        await model.selectProfile(id: defaultID)
        XCTAssertEqual(recorder.events, ["save"])
    }

    func testActiveProfileCannotBeDeleted() async {
        let (model, _, _, _) = makeModel()
        do {
            try await model.deleteProfile(id: model.activeProfileID!)
            XCTFail("expected refusal")
        } catch {
            XCTAssertEqual(error as? SettingsValidationError, .cannotDeleteActiveProfile)
        }
    }

    func testDuplicateProfileCopiesEntriesWithNewIDs() async {
        let original = HostEntry(hostname: "api.example.com", ipv4: "10.0.0.7")
        let (model, _, _, _) = makeModel(entries: [original])
        let sourceID = model.activeProfileID!
        await model.duplicateProfile(id: sourceID)

        XCTAssertEqual(model.profiles.count, 2)
        XCTAssertEqual(model.entries.count, 1)
        XCTAssertNotEqual(model.entries[0].id, original.id)
        XCTAssertNotEqual(model.activeProfileID, sourceID)
    }

    // MARK: - Settings and logs

    func testUpstreamDNSValidation() async throws {
        let (model, _, _, _) = makeModel()
        do {
            try await model.updateUpstreamDNS("127.0.0.1")
            XCTFail("loopback must be rejected")
        } catch {
            XCTAssertEqual(error as? SettingsValidationError, .invalidUpstreamDNS)
        }
        try await model.updateUpstreamDNS(" 8.8.8.8 ")
        XCTAssertEqual(model.upstreamDNS, "8.8.8.8")
    }

    func testClearLogsClearsFileAndNotifiesExtension() async {
        let (model, store, tunnel, recorder) = makeModel()
        store.queryLog = [QueryLogEntry(domain: "a.com", type: "A", outcome: .mapped)]
        model.refreshQueryLog()
        XCTAssertEqual(model.queryLog.count, 1)
        recorder.events.removeAll()

        await model.clearLogs()

        XCTAssertTrue(store.didClearLogFile)
        XCTAssertTrue(model.queryLog.isEmpty)
        XCTAssertEqual(tunnel.sentCommands, [TestKitConstants.Command.clearLogs])
        XCTAssertEqual(recorder.events, ["clearLogsFile", "command:\(TestKitConstants.Command.clearLogs)"])
    }

    func testImportMergeSkipsDuplicates() async throws {
        let (model, _, _, _) = makeModel(entries: [HostEntry(hostname: "api.example.com", ipv4: "10.0.0.7")])
        let imported = [
            HostEntry(hostname: "api.example.com", ipv4: "10.0.0.8"),
            HostEntry(hostname: "new.example.com", ipv4: "10.0.0.9")
        ]
        let result = try await model.mergeImportedEntries(imported)

        XCTAssertEqual(result.added, 1)
        XCTAssertEqual(result.skippedDuplicates, ["api.example.com"])
        XCTAssertEqual(model.entries.count, 2)
        XCTAssertEqual(model.entries.first(where: { $0.hostname == "api.example.com" })?.ipv4, "10.0.0.7")
    }

    func testDisablingLastEntryReloadsButKeepsTheEntry() async {
        let entry = HostEntry(hostname: "api.example.com", ipv4: "10.0.0.7")
        let (model, _, _, recorder) = makeModel(entries: [entry], connected: true)
        await model.setEntryEnabled(entry.id, enabled: false)

        XCTAssertEqual(model.enabledEntriesCount, 0)
        XCTAssertEqual(recorder.events, ["save", "reload"])
        XCTAssertEqual(model.entries.count, 1, "disabling is not deleting")
    }

    func testToggleConnectionDisconnectsWhenConnected() async {
        let (model, _, tunnel, _) = makeModel(connected: true)
        await model.toggleConnection()
        XCTAssertEqual(tunnel.stopCount, 1)
    }
}
