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
    @Published private(set) var hasRootCA = false
    @Published var alertMessage: String?
    /// Hosts the extension stopped decrypting (likely SSL pinning), newest first.
    @Published private(set) var autoBypassEntries: [AutoBypassEntry] = []
    /// A host to announce once in the app-wide banner; nil when nothing is new.
    @Published var autoBypassBannerHost: String?
    /// Bytes used by the capture database plus body files.
    @Published private(set) var cacheUsageBytes = 0

    /// Settings choices offered in the UI.
    static let bodyCaptureLimitOptions = [256 * 1_024, 1_024 * 1_024, 5 * 1_024 * 1_024, 10 * 1_024 * 1_024]
    static let cacheMaxOptions = [100 * 1_024 * 1_024, 200 * 1_024 * 1_024, 500 * 1_024 * 1_024]
    static let retentionDayOptions = [1, 3, 7, 14]
    static let announcedHostsKey = "inspector.autoBypass.announced"

    private let store: AppGroupStore
    private let tunnel: TunnelControlling
    private let autoBypass: AutoBypassStore
    private let defaults: UserDefaults
    private var observer: DarwinObserver?
    private var autoBypassObserver: DarwinObserver?

    init(store: AppGroupStore = AppGroupStore(), tunnel: TunnelControlling, defaults: UserDefaults = .standard) {
        self.store = store
        self.tunnel = tunnel
        self.autoBypass = AutoBypassStore(appGroup: store)
        self.defaults = defaults
        self.settings = store.loadInspectSettings()
        observer = DarwinObserver(name: TestKitConstants.Notification.sessionsUpdated) { [weak self] in
            Task { @MainActor in
                self?.refreshSessionCount()
            }
        }
        autoBypassObserver = DarwinObserver(name: TestKitConstants.Notification.autoBypassAdded) { [weak self] in
            Task { @MainActor in
                self?.refreshAutoBypass()
            }
        }
        refreshSessionCount()
        refreshRootCA()
        refreshAutoBypass()
    }

    var inspectDomains: [String] { settings.normalizedInspectDomains }
    var bypassDomains: [String] { settings.effectiveBypassDomains }
    var isTunnelConnected: Bool { tunnel.state.isConnected }

    /// A root CA alone is not enough: the tunnel must run, the inspect list must
    /// be non-empty, and the certificate must exist (phase 6 banner).
    var isMITMActive: Bool {
        isTunnelConnected && !inspectDomains.isEmpty && hasRootCA
    }

    func refreshRootCA() {
        let hasCertificate = store.exists(TestKitConstants.FileName.rootCertificate)
        hasRootCA = hasCertificate
    }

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

    /// Called only after the user confirmed the wipe dialog. Besides captures,
    /// bodies and logs it clears the pinning auto-bypass list and the Map Local
    /// files (both app-owned), then asks a running extension to reload so it
    /// forgets the auto-bypassed hosts too.
    func wipeAll() async {
        do {
            try autoBypass.removeAll()
        } catch {
            alertMessage = ValidationMessage.text(for: error)
        }
        let fileManager = FileManager.default
        let mapLocal = store.mapLocalDirectory
        if let files = try? fileManager.contentsOfDirectory(at: mapLocal, includingPropertiesForKeys: nil) {
            for file in files { try? fileManager.removeItem(at: file) }
        }
        defaults.removeObject(forKey: Self.announcedHostsKey)
        autoBypassEntries = []
        autoBypassBannerHost = nil

        if tunnel.state.isConnected {
            await tunnel.sendCommand(TestKitConstants.Command.wipe)
            await tunnel.sendCommand(TestKitConstants.Command.reload)
        } else {
            for suffix in ["", "-wal", "-shm"] {
                try? fileManager.removeItem(
                    at: store.url(for: TestKitConstants.FileName.captureDatabase + suffix)
                )
            }
            BodyStore(appGroup: store).deleteAll()
            store.clearQueryLog()
        }
        sessionCount = 0
        cacheUsageBytes = 0
    }

    // MARK: - Capture limits

    func setBodyCaptureLimit(_ bytes: Int) async {
        guard settings.bodyCaptureLimit != bytes else { return }
        settings.bodyCaptureLimit = bytes
        await persist()
    }

    func setCacheMaxBytes(_ bytes: Int) async {
        guard settings.cacheMaxBytes != bytes else { return }
        settings.cacheMaxBytes = bytes
        await persist()
    }

    func setRetentionDays(_ days: Int) async {
        guard settings.retentionDays != days else { return }
        settings.retentionDays = days
        await persist()
    }

    /// Database (with WAL/SHM) plus body files, measured off the main thread.
    func refreshCacheUsage() async {
        let store = self.store
        cacheUsageBytes = await Task.detached(priority: .utility) { () -> Int in
            let fileManager = FileManager.default
            let database = ["", "-wal", "-shm"].reduce(0) { total, suffix in
                let path = store.url(for: TestKitConstants.FileName.captureDatabase + suffix).path
                let size = (try? fileManager.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
                return total + size
            }
            return database + BodyStore(appGroup: store).totalBytes()
        }.value
    }

    // MARK: - Pinning auto-bypass

    /// Reloads the list and announces, once, any host not announced before.
    func refreshAutoBypass() {
        let entries = autoBypass.load()
        autoBypassEntries = entries.sorted { $0.date > $1.date }
        var announced = Set(defaults.stringArray(forKey: Self.announcedHostsKey) ?? [])
        let fresh = autoBypassEntries.filter { !announced.contains($0.host) }
        if let newest = fresh.first {
            autoBypassBannerHost = newest.host
        }
        guard !fresh.isEmpty else { return }
        announced.formUnion(fresh.map(\.host))
        // Forget hosts that are no longer listed so a re-add is announced again.
        announced.formIntersection(entries.map(\.host))
        defaults.set(Array(announced).sorted(), forKey: Self.announcedHostsKey)
    }

    /// Lets the host be decrypted again (until it fails the pinning check again).
    func removeAutoBypass(host: String) async {
        do {
            try autoBypass.remove(host: host)
        } catch {
            alertMessage = ValidationMessage.text(for: error)
            return
        }
        var announced = Set(defaults.stringArray(forKey: Self.announcedHostsKey) ?? [])
        announced.remove(host)
        defaults.set(Array(announced).sorted(), forKey: Self.announcedHostsKey)
        autoBypassEntries = autoBypass.load().sorted { $0.date > $1.date }
        if autoBypassBannerHost == host { autoBypassBannerHost = nil }
        await tunnel.sendCommand(TestKitConstants.Command.reload)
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
