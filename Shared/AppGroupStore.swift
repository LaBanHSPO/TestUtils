import Foundation

/// Codable JSON storage in the shared App Group container.
///
/// The app owns `profiles.json`; the extension reads `active-profile.json`
/// (a flattened copy of the active profile plus settings) and writes the query
/// log. Nothing here uses `UserDefaults`.
public final class AppGroupStore {
    public let directory: URL
    private let fileManager: FileManager

    /// - Parameters:
    ///   - appGroupID: App Group identifier from Constants.
    ///   - directory: explicit override, used by tests; production passes nil.
    public init(
        appGroupID: String = TestKitConstants.appGroupID,
        directory: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        if let directory {
            self.directory = directory
        } else if let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            self.directory = container
        } else {
            // No entitlement (for example a unit-test bundle without a host):
            // fall back to Application Support so the code stays usable.
            let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.directory = base.appendingPathComponent("TestKit", isDirectory: true)
        }
        try? fileManager.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    // MARK: - Paths

    public func url(for fileName: String) -> URL {
        directory.appendingPathComponent(fileName, isDirectory: false)
    }

    public func directory(for name: String) -> URL {
        let url = directory.appendingPathComponent(name, isDirectory: true)
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    public func exists(_ fileName: String) -> Bool {
        fileManager.fileExists(atPath: url(for: fileName).path)
    }

    // MARK: - Generic JSON

    public func readData(_ fileName: String) -> Data? {
        try? Data(contentsOf: url(for: fileName))
    }

    public func writeData(_ data: Data, fileName: String) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url(for: fileName), options: .atomic)
    }

    public func read<T: Decodable>(_ type: T.Type, fileName: String) throws -> T? {
        guard let data = readData(fileName) else { return nil }
        return try JSONDecoder().decode(T.self, from: data)
    }

    public func write<T: Encodable>(_ value: T, fileName: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try writeData(try encoder.encode(value), fileName: fileName)
    }

    public func remove(_ fileName: String) {
        try? fileManager.removeItem(at: url(for: fileName))
    }

    // MARK: - Profiles

    public func loadProfiles() throws -> ProfilesDocument? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = readData(TestKitConstants.FileName.profiles) else { return nil }
        return try decoder.decode(ProfilesDocument.self, from: data)
    }

    /// Loads the document, creating a default one when the file is absent.
    public func loadOrCreateProfiles() throws -> ProfilesDocument {
        if let document = try loadProfiles() { return document }
        let document = ProfilesDocument.defaultDocument()
        try saveProfiles(document)
        return document
    }

    /// Writes `profiles.json` first, then the small `active-profile.json` the
    /// extension reads. The order matters: the extension must never observe an
    /// active profile that is newer than the document.
    public func saveProfiles(_ document: ProfilesDocument) throws {
        try write(document, fileName: TestKitConstants.FileName.profiles)
        try writeActiveProfile(document)
    }

    public func writeActiveProfile(_ document: ProfilesDocument) throws {
        guard let profile = document.activeProfile else {
            remove(TestKitConstants.FileName.activeProfile)
            return
        }
        let active = ActiveProfile(profile: profile, settings: document.settings)
        try write(active, fileName: TestKitConstants.FileName.activeProfile)
    }

    public func loadActiveProfile() throws -> ActiveProfile? {
        try read(ActiveProfile.self, fileName: TestKitConstants.FileName.activeProfile)
    }

    // MARK: - Inspect settings (module 2)

    public func loadInspectSettings() -> InspectSettings {
        (try? read(InspectSettings.self, fileName: TestKitConstants.FileName.inspectSettings)) ?? InspectSettings()
    }

    public func saveInspectSettings(_ settings: InspectSettings) throws {
        try write(settings, fileName: TestKitConstants.FileName.inspectSettings)
    }

    // MARK: - Rewrite rules (module 2)

    public func loadRulesDocument() -> RulesDocument {
        (try? read(RulesDocument.self, fileName: TestKitConstants.FileName.ruleSets)) ?? RulesDocument.defaultDocument()
    }

    public func saveRulesDocument(_ document: RulesDocument) throws {
        try write(document, fileName: TestKitConstants.FileName.ruleSets)
    }

    /// Map Local files live in the App Group so the extension can serve them.
    public var mapLocalDirectory: URL {
        directory(for: TestKitConstants.FileName.mapLocalDirectory)
    }

    // MARK: - Query log

    public func loadQueryLog() -> [QueryLogEntry] {
        (try? read([QueryLogEntry].self, fileName: TestKitConstants.FileName.queryLog)) ?? []
    }

    public func writeQueryLog(_ entries: [QueryLogEntry]) throws {
        try write(entries, fileName: TestKitConstants.FileName.queryLog)
    }

    public func clearQueryLog() {
        remove(TestKitConstants.FileName.queryLog)
    }
}
