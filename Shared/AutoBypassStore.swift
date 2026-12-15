import Foundation

/// One host the extension stopped decrypting because its TLS handshakes kept
/// failing (likely certificate pinning).
public struct AutoBypassEntry: Codable, Equatable, Sendable {
    public let host: String
    public let date: Date

    public init(host: String, date: Date) {
        self.host = host
        self.date = date
    }
}

/// `auto-bypass.json` in the App Group. The extension appends hosts when the
/// pinning detector fires; the app lists them and can remove them. The
/// extension treats these hosts as bypassed in addition to the user bypass list
/// and the Apple floor, and re-reads the file on `reload`.
///
/// Bounded: at most `TestKitConstants.autoBypassMaxEntries` hosts, oldest
/// dropped first, one entry per host.
public final class AutoBypassStore {
    private let appGroup: AppGroupStore
    private let maxEntries: Int
    private let lock = NSLock()

    public init(appGroup: AppGroupStore = AppGroupStore()) {
        self.appGroup = appGroup
        self.maxEntries = TestKitConstants.autoBypassMaxEntries
    }

    /// Entries oldest first; an unreadable or missing file is an empty list.
    public func load() -> [AutoBypassEntry] {
        lock.lock()
        defer { lock.unlock() }
        return read()
    }

    /// Adds (or refreshes the date of) a host. Hosts are normalized, so
    /// `API.Example.com.` and `api.example.com` are one entry.
    public func add(host: String, date: Date) throws {
        guard let normalized = Self.normalize(host) else { return }
        lock.lock()
        defer { lock.unlock() }
        var entries = read().filter { $0.host != normalized }
        entries.append(AutoBypassEntry(host: normalized, date: date))
        entries.sort { $0.date < $1.date }
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        try write(entries)
    }

    public func remove(host: String) throws {
        guard let normalized = Self.normalize(host) else { return }
        lock.lock()
        defer { lock.unlock() }
        let entries = read()
        let remaining = entries.filter { $0.host != normalized }
        guard remaining.count != entries.count else { return }
        try write(remaining)
    }

    public func removeAll() throws {
        lock.lock()
        defer { lock.unlock() }
        try write([])
    }

    static func normalize(_ host: String) -> String? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return HostnameNormalizer.normalizeOrNil(trimmed) ?? trimmed.lowercased()
    }

    private func read() -> [AutoBypassEntry] {
        guard let data = appGroup.readData(TestKitConstants.FileName.autoBypass) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([AutoBypassEntry].self, from: data)) ?? []
    }

    private func write(_ entries: [AutoBypassEntry]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try appGroup.writeData(try encoder.encode(entries), fileName: TestKitConstants.FileName.autoBypass)
    }
}
