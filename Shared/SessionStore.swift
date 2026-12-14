import Foundation
import SQLite3

public enum SessionStoreError: Error, Equatable {
    case openFailed(String)
    case sqlite(String)
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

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
}

func bindText(_ statement: OpaquePointer, _ index: Int32, _ value: String) {
    sqlite3_bind_text(statement, index, value, -1, sqliteTransient)
}

func columnText(_ statement: OpaquePointer, _ index: Int32) -> String {
    guard let pointer = sqlite3_column_text(statement, index) else { return "" }
    return String(cString: pointer)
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
        (id, startedAt, durationMs, scheme, method, host, port, path, status, reqBytes, respBytes, state, hasRewrite, error)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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
        if let error = session.error {
            bindText(statement, 14, error)
        } else {
            sqlite3_bind_null(statement, 14)
        }

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SessionStoreError.sqlite(database.lastError())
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
        var sql = """
        SELECT id, startedAt, durationMs, scheme, method, host, port, path, status,
               reqBytes, respBytes, state, hasRewrite, error
        FROM sessions WHERE 1=1
        """
        var bindings: [String] = []

        if !query.text.isEmpty {
            sql += " AND (host LIKE ? OR path LIKE ? OR method LIKE ?)"
            let pattern = "%\(query.text)%"
            bindings.append(contentsOf: [pattern, pattern, pattern])
        }
        if !query.host.isEmpty {
            sql += " AND host LIKE ?"
            bindings.append("%\(query.host)%")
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
            error: sqlite3_column_type(statement, 13) == SQLITE_NULL ? nil : columnText(statement, 13)
        )
    }
}
