import Foundation
import TestKitShared

/// Inspector home state: the inspect/bypass lists, capture pause, and session
/// count. Every change is saved to the App Group and then the extension is
/// asked to reload (the app never writes extension-owned data).
@MainActor
final class InspectorViewModel: ObservableObject {
    @Published private(set) var settings: InspectSettings
    @Published private(set) var isPaused = false
    @Published private(set) var sessionCount = 0
    @Published var alertMessage: String?

    private let store: AppGroupStore
    private let tunnel: TunnelControlling
    private var observer: DarwinObserver?

    init(store: AppGroupStore = AppGroupStore(), tunnel: TunnelControlling) {
        self.store = store
        self.tunnel = tunnel
        self.settings = store.loadInspectSettings()
        observer = DarwinObserver(name: TestKitConstants.Notification.sessionsUpdated) { [weak self] in
            Task { @MainActor in
                self?.refreshSessionCount()
            }
        }
        refreshSessionCount()
    }

    var inspectDomains: [String] { settings.normalizedInspectDomains }
    var bypassDomains: [String] { settings.effectiveBypassDomains }
    var isTunnelConnected: Bool { tunnel.state.isConnected }

    // MARK: - Domains

    func addInspectDomain(_ raw: String) async {
        guard let domain = normalizedDomain(raw) else {
            alertMessage = String(localized: "inspector.domain.invalid")
            return
        }
        guard !inspectDomains.contains(domain) else {
            alertMessage = String(localized: "inspector.domain.duplicate")
            return
        }
        settings.inspectDomains.append(domain)
        await persist()
    }

    func removeInspectDomain(_ domain: String) async {
        settings.inspectDomains.removeAll { normalizedDomain($0) == domain }
        await persist()
    }

    func addBypassDomain(_ raw: String) async {
        guard let domain = normalizedDomain(raw) else {
            alertMessage = String(localized: "inspector.domain.invalid")
            return
        }
        guard !bypassDomains.contains(domain) else {
            alertMessage = String(localized: "inspector.domain.duplicate")
            return
        }
        settings.bypassDomains.append(domain)
        await persist()
    }

    /// Removing an Apple floor domain is allowed in the UI list; the extension
    /// re-adds the floor, so it stays bypassed.
    func removeBypassDomain(_ domain: String) async {
        settings.bypassDomains.removeAll { normalizedDomain($0) == domain }
        await persist()
    }

    // MARK: - Capture

    func togglePause() async {
        isPaused.toggle()
        await tunnel.sendCommand(isPaused ? TestKitConstants.Command.pause : TestKitConstants.Command.resume)
    }

    func clearSessions() async {
        if tunnel.state.isConnected {
            await tunnel.sendCommand(TestKitConstants.Command.clearCapture)
        } else {
            // The extension is the only writer; with the tunnel down the app may
            // remove the database file.
            try? FileManager.default.removeItem(
                at: store.url(for: TestKitConstants.FileName.captureDatabase)
            )
            try? FileManager.default.removeItem(
                at: store.url(for: TestKitConstants.FileName.captureDatabase + "-wal")
            )
            try? FileManager.default.removeItem(
                at: store.url(for: TestKitConstants.FileName.captureDatabase + "-shm")
            )
        }
        sessionCount = 0
    }

    func refreshSessionCount() {
        let path = store.url(for: TestKitConstants.FileName.captureDatabase).path
        guard let reader = SessionReader.openIfExists(path: path) else {
            sessionCount = 0
            return
        }
        sessionCount = (try? reader.count()) ?? 0
    }

    // MARK: - Private

    private func normalizedDomain(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let normalized = HostnameNormalizer.normalizeOrNil(trimmed) else { return nil }
        return HostnameNormalizer.dnsSuffix(of: normalized)
    }

    private func persist() async {
        do {
            try store.saveInspectSettings(settings)
        } catch {
            alertMessage = ValidationMessage.text(for: error)
            return
        }
        await tunnel.sendCommand(TestKitConstants.Command.reload)
    }
}
