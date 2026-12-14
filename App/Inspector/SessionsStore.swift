import Foundation
import TestKitShared

/// Pages the capture database from disk (100 rows at a time) with SQL filters,
/// so a large list never loads into memory. A read-only connection is opened per
/// page and closed immediately, which also avoids the 0xdead10cc lock issue when
/// the app is suspended.
@MainActor
final class SessionsStore: ObservableObject {
    @Published private(set) var sessions: [CapturedSession] = []
    @Published private(set) var isLoading = false
    @Published private(set) var hasMore = false

    private let databasePath: String
    private var currentQuery = SessionQuery()
    private var observer: DarwinObserver?
    private var generation = 0

    init(databasePath: String = AppGroupStore().url(for: TestKitConstants.FileName.captureDatabase).path) {
        self.databasePath = databasePath
        observer = DarwinObserver(name: TestKitConstants.Notification.sessionsUpdated) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                await self.reload(filters: self.currentQuery)
            }
        }
    }

    func reload(filters: SessionQuery) async {
        currentQuery = filters
        generation += 1
        let expected = generation
        isLoading = true

        let page = await fetch(filters)

        guard expected == generation else { return }
        sessions = page
        hasMore = page.count >= filters.limit
        isLoading = false
    }

    func loadMoreIfNeeded(current session: CapturedSession, filters: SessionQuery) async {
        guard hasMore, !isLoading, session.id == sessions.last?.id else { return }
        var next = filters
        next.beforeStartedAt = session.startedAt
        next.beforeID = session.id

        generation += 1
        let expected = generation
        isLoading = true

        let page = await fetch(next)

        guard expected == generation else { return }
        if !page.isEmpty {
            sessions.append(contentsOf: page)
        }
        hasMore = page.count >= filters.limit
        isLoading = false
    }

    private func fetch(_ query: SessionQuery) async -> [CapturedSession] {
        let path = databasePath
        return await Task.detached(priority: .userInitiated) {
            guard let reader = SessionReader.openIfExists(path: path) else { return [] }
            return (try? reader.fetch(query)) ?? []
        }.value
    }
}
