import Foundation
import SQLite3

public enum SessionStoreError: Error, Equatable {
    case openFailed(String)
    case sqlite(String)
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private enum SessionSQL {
    static let columns = """
    id, startedAt, durationMs, scheme, method, host, port, path, status,
    reqBytes, respBytes, state, hasRewrite, error,
    reqCaptured, respCaptured, reqTruncated, respTruncated,
    connectMs, tlsMs, ttfbMs, rewriteSkipped
    """
}

/// Minimal SQLite wrapper: open, exec, prepare, bind, step.
final class SQLiteConnection {
    private(set) var handle: OpaquePointer?

    init(path: String, flags: Int32) throws {
        var database: OpaquePointer?
        let result = sqlite3_open_v2(path, &database, flags, nil)
        guard result == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite error \(result)"
            if let database { sqlite3_close(database) }
            throw SessionStoreError.openFailed(message)
        }
        handle = database
        sqlite3_busy_timeout(database, 2_000)
    }

    deinit {
        if let handle {
            sqlite3_close(handle)
        }
    }

    func execute(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &errorPointer)
        guard result == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? "sqlite error \(result)"
            sqlite3_free(errorPointer)
            throw SessionStoreError.sqlite(message)
        }
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SessionStoreError.sqlite(String(cString: sqlite3_errmsg(handle)))
        }
        return statement
    }

    func lastError() -> String {
        String(cString: sqlite3_errmsg(handle))
    }

    func tableHasColumn(_ table: String, _ column: String) -> Bool {
        guard let statement = try? prepare("PRAGMA table_info(\(table))") else { return false }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if columnText(statement, 1) == column {
                return true
            }
        }
        return false
    }

    /// Adds a column when it does not exist yet (schema migration).
    func addColumnIfMissing(_ table: String, _ column: String, _ definition: String) throws {
        guard !tableHasColumn(table, column) else { return }
        try execute("ALTER TABLE \(table) ADD COLUMN \(column) \(definition)")
    }
}

func bindText(_ statement: OpaquePointer, _ index: Int32, _ value: String) {
    sqlite3_bind_text(statement, index, value, -1, sqliteTransient)
}

func bindTextOrNull(_ statement: OpaquePointer, _ index: Int32, _ value: String?) {
    if let value {
        bindText(statement, index, value)
    } else {
        sqlite3_bind_null(statement, index)
    }
}

func columnText(_ statement: OpaquePointer, _ index: Int32) -> String {
    guard let pointer = sqlite3_column_text(statement, index) else { return "" }
    return String(cString: pointer)
}

func columnTextOrNil(_ statement: OpaquePointer, _ index: Int32) -> String? {
    guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
    return columnText(statement, index)
}

/// Writes capture sessions in bounded, debounced batches.
///
/// The extension is the only writer. `record` never blocks on disk: it appends
/// to a bounded queue (max `maxPending`, beyond which the session is dropped and
/// counted) and a one-shot timer flushes everything in a single transaction,
/// then posts the `sessions-updated` Darwin notification.
public final class SessionWriter {
    public let path: String
    private let database: SQLiteConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pending: [CapturedSession] = []
    private var dropped = 0
    private var timer: DispatchSourceTimer?
    private let maxPending: Int
    private let flushInterval: TimeInterval
    private let notificationName: String
    private var isClosed = false

    public init(
        path: String,
        maxPending: Int = 500,
        flushInterval: TimeInterval = 1,
        notificationName: String = TestKitConstants.Notification.sessionsUpdated
    ) throws {
        self.path = path
        self.maxPending = maxPending
        self.flushInterval = flushInterval
        self.notificationName = notificationName
        self.queue = DispatchQueue(label: "com.pan.testkit.sessions.writer")
        self.database = try SQLiteConnection(
            path: path,
            flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        )
        try database.execute("PRAGMA journal_mode=WAL")
        try database.execute("PRAGMA synchronous=NORMAL")
        try database.execute("""
        CREATE TABLE IF NOT EXISTS sessions (
            id TEXT PRIMARY KEY NOT NULL,
            startedAt REAL NOT NULL,
            durationMs INTEGER NOT NULL DEFAULT 0,
            scheme TEXT NOT NULL DEFAULT '',
            method TEXT NOT NULL DEFAULT '',
            host TEXT NOT NULL DEFAULT '',
            port INTEGER NOT NULL DEFAULT 0,
            path TEXT NOT NULL DEFAULT '',
            status INTEGER NOT NULL DEFAULT 0,
            reqBytes INTEGER NOT NULL DEFAULT 0,
            respBytes INTEGER NOT NULL DEFAULT 0,
            state TEXT NOT NULL DEFAULT 'tunnel',
            hasRewrite INTEGER NOT NULL DEFAULT 0,
            error TEXT
        )
        """)
        try database.execute("""
        CREATE INDEX IF NOT EXISTS sessions_started_idx ON sessions (startedAt DESC, id DESC)
        """)
        // Phase 6 columns, added in place for databases created by phase 5.
        try database.addColumnIfMissing("sessions", "reqCaptured", "INTEGER NOT NULL DEFAULT 0")
        try database.addColumnIfMissing("sessions", "respCaptured", "INTEGER NOT NULL DEFAULT 0")
        try database.addColumnIfMissing("sessions", "reqTruncated", "INTEGER NOT NULL DEFAULT 0")
        try database.addColumnIfMissing("sessions", "respTruncated", "INTEGER NOT NULL DEFAULT 0")
        try database.addColumnIfMissing("sessions", "connectMs", "INTEGER NOT NULL DEFAULT 0")
        try database.addColumnIfMissing("sessions", "tlsMs", "INTEGER NOT NULL DEFAULT 0")
        try database.addColumnIfMissing("sessions", "ttfbMs", "INTEGER NOT NULL DEFAULT 0")
        try database.addColumnIfMissing("sessions", "rewriteSkipped", "TEXT")
        try database.execute("""
        CREATE TABLE IF NOT EXISTS headers (
            sessionId TEXT NOT NULL,
            direction TEXT NOT NULL,
            position INTEGER NOT NULL,
            name TEXT NOT NULL,
            value TEXT NOT NULL,
            PRIMARY KEY (sessionId, direction, position)
        )
        """)
    }

    /// Appends one session; never touches disk inline.
    public func record(_ session: CapturedSession) {
        var shouldSchedule = false
        lock.lock()
        if isClosed {
            lock.unlock()
            return
        }
        if pending.count >= maxPending {
            dropped += 1
            lock.unlock()
            return
        }
        pending.append(session)
        shouldSchedule = timer == nil
        lock.unlock()

        if shouldSchedule {
            scheduleFlush()
        }
    }

    public var droppedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return dropped
    }

    public func flushNow() {
        lock.lock()
        timer?.cancel()
        timer = nil
        let sessions = pending
        pending.removeAll(keepingCapacity: true)
        let closed = isClosed
        lock.unlock()

        guard !sessions.isEmpty, !closed else { return }

        queue.async {
            do {
                try self.database.execute("BEGIN IMMEDIATE")
                for session in sessions {
                    try self.insert(session)
                }
                try self.database.execute("COMMIT")
                self.postNotification()
            } catch {
                try? self.database.execute("ROLLBACK")
            }
        }
    }

    /// Flushes and waits for the write transaction to finish (tests).
    public func flushAndWait() {
        flushNow()
        queue.sync { }
    }

    public func deleteAll() {
        lock.lock()
        pending.removeAll()
        lock.unlock()
        queue.sync {
            try? database.execute("DELETE FROM sessions")
            try? database.execute("DELETE FROM headers")
            postNotification()
        }
    }

    /// Flushes and closes the database; called when the tunnel stops.
    public func close() {
        flushNow()
        lock.lock()
        isClosed = true
        timer?.cancel()
        timer = nil
        lock.unlock()
        queue.sync { }
    }

    // MARK: - Retention

    /// Deletes sessions older than `retentionDays`, then the oldest sessions
    /// until the body files are under `maxBytes`. Body files belonging to
    /// deleted sessions are removed. Runs synchronously on the writer queue.
    /// Returns the number of deleted sessions.
    @discardableResult
    public func prune(retentionDays: Int, maxBytes: Int, bodies: BodyStore?) -> Int {
        var deleted = 0
        queue.sync {
            deleted += pruneExpired(retentionDays: retentionDays, bodies: bodies)
            deleted += pruneBySize(maxBytes: maxBytes, bodies: bodies)
        }
        if deleted > 0 {
            postNotification()
        }
        return deleted
    }

    private func pruneExpired(retentionDays: Int, bodies: BodyStore?) -> Int {
        guard retentionDays > 0 else { return 0 }
        let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 86_400)
            .timeIntervalSince1970
        let ids = sessionIDs(where: "startedAt < \(cutoff)")
        guard !ids.isEmpty else { return 0 }
        deleteSessions(ids: ids, bodies: bodies)
        return ids.count
    }

    /// Size cap over the body files only.
    ///
    /// The SQLite file is deliberately excluded: deleting rows does not shrink
    /// it (freed pages stay in the file until a VACUUM), so counting it meant
    /// a database that alone exceeded the cap made the janitor delete every
    /// session and still not get under the cap. Rows are small and bounded by
    /// the retention window; bodies are what fill the cache.
    ///
    /// The body directory is measured once, each session's body size is read
    /// once, and the oldest sessions are deleted in batches until the total
    /// is under the cap or no remaining session owns body bytes (orphan files,
    /// for example a capture still in flight, are never a reason to wipe the
    /// history).
    private func pruneBySize(maxBytes: Int, bodies: BodyStore?) -> Int {
        guard maxBytes > 0, let bodies else { return 0 }
        var total = bodies.totalBytes()
        guard total > maxBytes else { return 0 }

        let ids = sessionIDs(where: "1=1 ORDER BY startedAt ASC")
        let sizes = ids.map { id in
            BodyKind.allCases.reduce(0) { $0 + (bodies.fileSize(sessionId: id, kind: $1) ?? 0) }
        }
        var reclaimable = sizes.reduce(0, +)
        var batch: [String] = []
        var deleted = 0
        for (id, size) in zip(ids, sizes) {
            guard total > maxBytes, reclaimable > 0 else { break }
            batch.append(id)
            total -= size
            reclaimable -= size
            if batch.count >= Self.pruneBatchSize {
                deleteSessions(ids: batch, bodies: bodies)
                deleted += batch.count
                batch.removeAll(keepingCapacity: true)
            }
        }
        if !batch.isEmpty {
            deleteSessions(ids: batch, bodies: bodies)
            deleted += batch.count
        }
        return deleted
    }

    private static let pruneBatchSize = 200

    private func sessionIDs(where clause: String) -> [String] {
        guard let statement = try? database.prepare(
            "SELECT id FROM sessions WHERE \(clause)"
        ) else { return [] }
        defer { sqlite3_finalize(statement) }
        var ids: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            ids.append(columnText(statement, 0))
        }
        return ids
    }

    private func deleteSessions(ids: [String], bodies: BodyStore?) {
        guard !ids.isEmpty else { return }
        do {
            try database.execute("BEGIN IMMEDIATE")
            let statement = try database.prepare("DELETE FROM sessions WHERE id = ?")
            let headerStatement = try database.prepare("DELETE FROM headers WHERE sessionId = ?")
            defer {
                sqlite3_finalize(statement)
                sqlite3_finalize(headerStatement)
            }
            for id in ids {
                sqlite3_reset(statement)
                bindText(statement, 1, id)
                _ = sqlite3_step(statement)
                sqlite3_reset(headerStatement)
                bindText(headerStatement, 1, id)
                _ = sqlite3_step(headerStatement)
                bodies?.delete(sessionId: id)
            }
            try database.execute("COMMIT")
        } catch {
            try? database.execute("ROLLBACK")
        }
    }

    // MARK: - Private

    private func scheduleFlush() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + flushInterval)
        timer.setEventHandler { [weak self] in
            self?.flushNow()
        }
        lock.lock()
        self.timer = timer
        lock.unlock()
        timer.resume()
    }

    private func insert(_ session: CapturedSession) throws {
        let statement = try database.prepare("""
        INSERT OR REPLACE INTO sessions
        (id, startedAt, durationMs, scheme, method, host, port, path, status, reqBytes, respBytes, state, hasRewrite, error,
         reqCaptured, respCaptured, reqTruncated, respTruncated, connectMs, tlsMs, ttfbMs, rewriteSkipped)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """)
        defer { sqlite3_finalize(statement) }

        bindText(statement, 1, session.id)
        sqlite3_bind_double(statement, 2, session.startedAt.timeIntervalSince1970)
        sqlite3_bind_int64(statement, 3, sqlite3_int64(session.durationMs))
        bindText(statement, 4, session.scheme)
        bindText(statement, 5, session.method)
        bindText(statement, 6, session.host)
        sqlite3_bind_int64(statement, 7, sqlite3_int64(session.port))
        bindText(statement, 8, session.path)
        sqlite3_bind_int64(statement, 9, sqlite3_int64(session.status))
        sqlite3_bind_int64(statement, 10, sqlite3_int64(session.requestBytes))
        sqlite3_bind_int64(statement, 11, sqlite3_int64(session.responseBytes))
        bindText(statement, 12, session.state.rawValue)
        sqlite3_bind_int(statement, 13, session.hasRewrite ? 1 : 0)
        bindTextOrNull(statement, 14, session.error)
        sqlite3_bind_int64(statement, 15, sqlite3_int64(session.requestBodyCaptured))
        sqlite3_bind_int64(statement, 16, sqlite3_int64(session.responseBodyCaptured))
        sqlite3_bind_int(statement, 17, session.requestTruncated ? 1 : 0)
        sqlite3_bind_int(statement, 18, session.responseTruncated ? 1 : 0)
        sqlite3_bind_int64(statement, 19, sqlite3_int64(session.timings.connectMs))
        sqlite3_bind_int64(statement, 20, sqlite3_int64(session.timings.tlsMs))
        sqlite3_bind_int64(statement, 21, sqlite3_int64(session.timings.ttfbMs))
        bindTextOrNull(statement, 22, session.rewriteSkipped)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SessionStoreError.sqlite(database.lastError())
        }

        try replaceHeaders(sessionId: session.id, direction: "req", headers: session.requestHeaders)
        try replaceHeaders(sessionId: session.id, direction: "resp", headers: session.responseHeaders)
    }

    private func replaceHeaders(sessionId: String, direction: String, headers: [CapturedHeader]) throws {
        let delete = try database.prepare("DELETE FROM headers WHERE sessionId = ? AND direction = ?")
        defer { sqlite3_finalize(delete) }
        bindText(delete, 1, sessionId)
        bindText(delete, 2, direction)
        guard sqlite3_step(delete) == SQLITE_DONE else {
            throw SessionStoreError.sqlite(database.lastError())
        }
        guard !headers.isEmpty else { return }

        let insert = try database.prepare("""
        INSERT OR REPLACE INTO headers (sessionId, direction, position, name, value)
        VALUES (?, ?, ?, ?, ?)
        """)
        defer { sqlite3_finalize(insert) }
        for (position, header) in headers.enumerated() {
            sqlite3_reset(insert)
            bindText(insert, 1, sessionId)
            bindText(insert, 2, direction)
            sqlite3_bind_int64(insert, 3, sqlite3_int64(position))
            bindText(insert, 4, header.name)
            bindText(insert, 5, header.value)
            guard sqlite3_step(insert) == SQLITE_DONE else {
                throw SessionStoreError.sqlite(database.lastError())
            }
        }
    }

    private func postNotification() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(notificationName as CFString),
            nil,
            nil,
            true
        )
    }
}

/// Read-only access used by the app (pagination from disk, SQL filters).
public final class SessionReader {
    private let database: SQLiteConnection

    public init(path: String) throws {
        database = try SQLiteConnection(path: path, flags: SQLITE_OPEN_READONLY)
    }

    /// Opens the database only when it already exists.
    public static func openIfExists(path: String) -> SessionReader? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return try? SessionReader(path: path)
    }

    public func fetch(_ query: SessionQuery) throws -> [CapturedSession] {
        var sql = "SELECT \(SessionSQL.columns) FROM sessions WHERE 1=1"
        var bindings: [String] = []

        if !query.text.isEmpty {
            sql += " AND (host LIKE ? ESCAPE '\\' OR path LIKE ? ESCAPE '\\' OR method LIKE ? ESCAPE '\\')"
            let pattern = Self.containsPattern(query.text)
            bindings.append(contentsOf: [pattern, pattern, pattern])
        }
        if !query.host.isEmpty {
            sql += " AND host LIKE ? ESCAPE '\\'"
            bindings.append(Self.containsPattern(query.host))
        }
        if !query.method.isEmpty {
            sql += " AND method = ?"
            bindings.append(query.method.uppercased())
        }
        switch query.statusClass {
        case .success: sql += " AND status BETWEEN 200 AND 299"
        case .redirect: sql += " AND status BETWEEN 300 AND 399"
        case .clientError: sql += " AND status BETWEEN 400 AND 499"
        case .serverError: sql += " AND status BETWEEN 500 AND 599"
        case .none: break
        }
        if query.hasRewriteOnly {
            sql += " AND hasRewrite = 1"
        }
        if let beforeStartedAt = query.beforeStartedAt, let beforeID = query.beforeID {
            sql += " AND (startedAt < ? OR (startedAt = ? AND id < ?))"
            bindings.append(String(beforeStartedAt.timeIntervalSince1970))
            bindings.append(String(beforeStartedAt.timeIntervalSince1970))
            bindings.append(beforeID)
        }
        sql += " ORDER BY startedAt DESC, id DESC LIMIT ?"

        let statement = try database.prepare(sql)
        defer { sqlite3_finalize(statement) }

        for (offset, value) in bindings.enumerated() {
            bindText(statement, Int32(offset + 1), value)
        }
        sqlite3_bind_int64(statement, Int32(bindings.count + 1), sqlite3_int64(max(1, query.limit)))

        var sessions: [CapturedSession] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            sessions.append(readRow(statement))
        }
        return sessions
    }

    /// `%text%` for `LIKE ... ESCAPE '\'`, with the user's `%`, `_` and `\`
    /// taken literally (a search for `a_b` must not match `axb`).
    static func containsPattern(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return "%\(escaped)%"
    }

    /// One session plus its header rows (list rows omit headers for speed).
    public func fetchDetail(id: String) throws -> CapturedSession? {
        let statement = try database.prepare(
            "SELECT \(SessionSQL.columns) FROM sessions WHERE id = ? LIMIT 1"
        )
        defer { sqlite3_finalize(statement) }
        bindText(statement, 1, id)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        var session = readRow(statement)
        session.requestHeaders = headers(sessionId: id, direction: "req")
        session.responseHeaders = headers(sessionId: id, direction: "resp")
        return session
    }

    public func headers(sessionId: String, direction: String) -> [CapturedHeader] {
        guard let statement = try? database.prepare("""
        SELECT name, value FROM headers
        WHERE sessionId = ? AND direction = ?
        ORDER BY position ASC
        """) else { return [] }
        defer { sqlite3_finalize(statement) }
        bindText(statement, 1, sessionId)
        bindText(statement, 2, direction)
        var result: [CapturedHeader] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append(CapturedHeader(name: columnText(statement, 0), value: columnText(statement, 1)))
        }
        return result
    }

    public func count() throws -> Int {
        let statement = try database.prepare("SELECT COUNT(*) FROM sessions")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func readRow(_ statement: OpaquePointer) -> CapturedSession {
        CapturedSession(
            id: columnText(statement, 0),
            startedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
            durationMs: Int(sqlite3_column_int64(statement, 2)),
            scheme: columnText(statement, 3),
            method: columnText(statement, 4),
            host: columnText(statement, 5),
            port: Int(sqlite3_column_int64(statement, 6)),
            path: columnText(statement, 7),
            status: Int(sqlite3_column_int64(statement, 8)),
            requestBytes: Int(sqlite3_column_int64(statement, 9)),
            responseBytes: Int(sqlite3_column_int64(statement, 10)),
            state: SessionState(rawValue: columnText(statement, 11)) ?? .tunnel,
            hasRewrite: sqlite3_column_int(statement, 12) == 1,
            error: columnTextOrNil(statement, 13),
            requestHeaders: [],
            responseHeaders: [],
            requestTruncated: sqlite3_column_int(statement, 16) == 1,
            responseTruncated: sqlite3_column_int(statement, 17) == 1,
            requestBodyCaptured: Int(sqlite3_column_int64(statement, 14)),
            responseBodyCaptured: Int(sqlite3_column_int64(statement, 15)),
            timings: SessionTimings(
                connectMs: Int(sqlite3_column_int64(statement, 18)),
                tlsMs: Int(sqlite3_column_int64(statement, 19)),
                ttfbMs: Int(sqlite3_column_int64(statement, 20)),
                totalMs: Int(sqlite3_column_int64(statement, 2))
            ),
            rewriteSkipped: columnTextOrNil(statement, 21)
        )
    }
}
