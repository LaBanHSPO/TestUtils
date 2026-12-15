import Foundation
import TestKitShared

/// Storage seam for the Hosts Mapper so tests can record the save step.
protocol HostsStoring: AnyObject {
    func loadDocument() throws -> ProfilesDocument
    func saveDocument(_ document: ProfilesDocument) throws
    func loadQueryLog() -> [QueryLogEntry]
    func clearQueryLog()
    /// True when the Traffic Inspector has at least one inspect domain, which
    /// on its own is enough to start the tunnel (proxy-only mode).
    func hasInspectDomains() -> Bool
}

/// Production implementation backed by the App Group.
final class AppGroupHostsStore: HostsStoring {
    private let store: AppGroupStore

    init(store: AppGroupStore = AppGroupStore()) {
        self.store = store
    }

    func loadDocument() throws -> ProfilesDocument {
        try store.loadOrCreateProfiles()
    }

    func saveDocument(_ document: ProfilesDocument) throws {
        try store.saveProfiles(document)
    }

    func loadQueryLog() -> [QueryLogEntry] {
        store.loadQueryLog()
    }

    func clearQueryLog() {
        store.clearQueryLog()
    }

    func hasInspectDomains() -> Bool {
        !store.loadInspectSettings().normalizedInspectDomains.isEmpty
    }
}
