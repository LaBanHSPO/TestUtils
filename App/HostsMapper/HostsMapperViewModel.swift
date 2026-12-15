import Foundation
import TestKitShared

/// Result of merging a hosts-file import into the active profile.
struct ImportMergeResult: Equatable {
    var added: Int
    var skippedDuplicates: [String]
}

enum SettingsValidationError: Error, Equatable {
    case invalidUpstreamDNS
    case emptyProfileName
    case cannotDeleteActiveProfile

    var localizationKey: String {
        switch self {
        case .invalidUpstreamDNS: return "settings.upstream.invalid"
        case .emptyProfileName: return "profile.error.emptyName"
        case .cannotDeleteActiveProfile: return "profile.error.cannotDeleteActive"
        }
    }

    var detail: String { "" }
}

/// Owns the Hosts Mapper screen state: the profiles document, the tunnel
/// connection state, and the DNS query log.
///
/// All mutations follow the brief's update rule: persist the JSON first, then
/// ask the extension to reload, and only when the tunnel is connected.
@MainActor
final class HostsMapperViewModel: ObservableObject {
    @Published private(set) var document: ProfilesDocument
    @Published private(set) var connectionState: TunnelConnectionState
    @Published private(set) var queryLog: [QueryLogEntry] = []
    @Published var alertMessage: String?

    private let store: HostsStoring
    private let tunnel: TunnelControlling
    private var logObserver: DarwinObserver?

    init(store: HostsStoring, tunnel: TunnelControlling) {
        self.store = store
        self.tunnel = tunnel
        self.document = (try? store.loadDocument()) ?? ProfilesDocument.defaultDocument()
        self.connectionState = tunnel.state

        tunnel.stateDidChange = { [weak self, weak tunnel] in
            guard let self, let tunnel else { return }
            self.connectionState = tunnel.state
        }

        logObserver = DarwinObserver(name: TestKitConstants.Notification.logUpdated) { [weak self] in
            Task { @MainActor in
                self?.refreshQueryLog()
            }
        }
        refreshQueryLog()
    }

    // MARK: - Derived state

    var profiles: [Profile] { document.profiles }

    var activeProfile: Profile {
        document.activeProfile ?? Profile(name: "Default")
    }

    var activeProfileID: UUID? { document.activeProfile?.id }

    var entries: [HostEntry] { activeProfile.entries }

    var enabledEntriesCount: Int { activeProfile.enabledEntries.count }

    var upstreamDNS: String { document.settings.upstreamDNS }

    var isConnected: Bool { connectionState.isConnected }

    var statusKey: String { connectionState.localizationKey }

    // MARK: - Connection

    func connect() async {
        // Refuse before touching the tunnel when there is nothing to map and
        // nothing to inspect, so DNS is never captured for an empty list. An
        // inspect domain alone is enough to start (proxy-only mode).
        guard enabledEntriesCount > 0 || store.hasInspectDomains() else {
            alertMessage = String(localized: "tunnel.error.noEnabledEntries")
            return
        }
        await tunnel.start()
        connectionState = tunnel.state
    }

    func disconnect() {
        tunnel.stop()
        connectionState = tunnel.state
    }

    func toggleConnection() async {
        if connectionState.isConnected || connectionState.isBusy {
            disconnect()
        } else {
            await connect()
        }
    }

    // MARK: - Entries

    func saveEntry(_ entry: HostEntry, replacingID: UUID? = nil) async throws {
        do {
            var normalized = entry
            normalized.hostname = try HostnameNormalizer.normalize(entry.hostname)
            normalized.ipv4 = entry.ipv4.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedIPv6 = entry.ipv6OrNil?.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.ipv6 = (trimmedIPv6?.isEmpty ?? true) ? nil : trimmedIPv6
            normalized.note = entry.note.trimmingCharacters(in: .whitespacesAndNewlines)
            try HostEntryValidator.validate(normalized)

            var updated = document
            guard let profileIndex = activeProfileIndex(in: updated) else {
                throw SettingsValidationError.emptyProfileName
            }
            var entries = updated.profiles[profileIndex].entries
            if let replacingID, let index = entries.firstIndex(where: { $0.id == replacingID }) {
                entries[index] = normalized
            } else {
                entries.append(normalized)
            }
            updated.profiles[profileIndex].entries = entries
            try ProfileValidator.validate(updated.profiles[profileIndex])
            try await persist(updated)
        } catch let error as SettingsValidationError {
            throw error
        } catch {
            throw EntryValidationError(error)
        }
    }

    func deleteEntry(id: UUID) async {
        var updated = document
        guard let profileIndex = activeProfileIndex(in: updated) else { return }
        updated.profiles[profileIndex].entries.removeAll { $0.id == id }
        try? await persist(updated)
    }

    func setEntryEnabled(_ id: UUID, enabled: Bool) async {
        var updated = document
        guard let profileIndex = activeProfileIndex(in: updated),
              let index = updated.profiles[profileIndex].entries.firstIndex(where: { $0.id == id })
        else { return }
        updated.profiles[profileIndex].entries[index].enabled = enabled
        try? await persist(updated)
    }

    /// Merges parsed hosts-file entries into the active profile. Hostnames that
    /// already exist are skipped and reported, never silently replaced.
    @discardableResult
    func mergeImportedEntries(_ imported: [HostEntry]) async throws -> ImportMergeResult {
        var updated = document
        guard let profileIndex = activeProfileIndex(in: updated) else {
            return ImportMergeResult(added: 0, skippedDuplicates: [])
        }
        var entries = updated.profiles[profileIndex].entries
        var existing = Set(entries.map { HostnameNormalizer.normalizeOrNil($0.hostname) ?? $0.hostname })
        var added = 0
        var skipped: [String] = []
        for entry in imported {
            guard let hostname = HostnameNormalizer.normalizeOrNil(entry.hostname) else { continue }
            if existing.contains(hostname) {
                skipped.append(hostname)
                continue
            }
            var stored = entry
            stored.hostname = hostname
            entries.append(stored)
            existing.insert(hostname)
            added += 1
        }
        updated.profiles[profileIndex].entries = entries
        do {
            try ProfileValidator.validate(updated.profiles[profileIndex])
        } catch {
            throw EntryValidationError(error)
        }
        try await persist(updated)
        return ImportMergeResult(added: added, skippedDuplicates: skipped)
    }

    // MARK: - Profiles

    func addProfile(named name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SettingsValidationError.emptyProfileName }
        var updated = document
        let profile = Profile(name: trimmed)
        updated.profiles.append(profile)
        updated.activeProfileID = profile.id
        try await persist(updated)
    }

    func renameProfile(id: UUID, to name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SettingsValidationError.emptyProfileName }
        var updated = document
        guard let index = updated.profiles.firstIndex(where: { $0.id == id }) else { return }
        updated.profiles[index].name = trimmed
        try await persist(updated)
    }

    func deleteProfile(id: UUID) async throws {
        guard id != activeProfileID else { throw SettingsValidationError.cannotDeleteActiveProfile }
        var updated = document
        updated.profiles.removeAll { $0.id == id }
        try await persist(updated)
    }

    func duplicateProfile(id: UUID) async {
        var updated = document
        guard let original = updated.profiles.first(where: { $0.id == id }) else { return }
        var copy = original
        copy.id = UUID()
        copy.name = "\(original.name) \(String(localized: "profile.copySuffix"))"
        copy.entries = original.entries.map { entry in
            var newEntry = entry
            newEntry.id = UUID()
            return newEntry
        }
        updated.profiles.append(copy)
        updated.activeProfileID = copy.id
        try? await persist(updated)
    }

    func selectProfile(id: UUID) async {
        guard document.profiles.contains(where: { $0.id == id }) else { return }
        var updated = document
        updated.activeProfileID = id
        try? await persist(updated)
    }

    // MARK: - Settings

    func updateUpstreamDNS(_ value: String) async throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard IPValidator.isValidUpstreamDNS(trimmed) else {
            throw SettingsValidationError.invalidUpstreamDNS
        }
        var updated = document
        updated.settings.upstreamDNS = trimmed
        try await persist(updated)
    }

    func clearLogs() async {
        store.clearQueryLog()
        queryLog = []
        await tunnel.sendCommand(TestKitConstants.Command.clearLogs)
    }

    func refreshQueryLog() {
        queryLog = store.loadQueryLog().sorted { $0.time > $1.time }
    }

    // MARK: - Private

    private func activeProfileIndex(in document: ProfilesDocument) -> Int? {
        if let activeID = document.activeProfileID,
           let index = document.profiles.firstIndex(where: { $0.id == activeID }) {
            return index
        }
        return document.profiles.indices.first
    }

    /// Save JSON first, then reload the extension while it is connected or
    /// still connecting (the extension may already have read the old file).
    private func persist(_ updated: ProfilesDocument) async throws {
        try store.saveDocument(updated)
        document = updated
        connectionState = tunnel.state
        if connectionState.isConnected || connectionState == .connecting {
            await tunnel.reloadExtension()
        }
    }
}
