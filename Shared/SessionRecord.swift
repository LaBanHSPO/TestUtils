import Foundation

/// What the proxy did with one session.
public enum SessionState: String, Codable, CaseIterable, Sendable {
    /// TLS decrypted and fully captured (MITM).
    case decrypted
    /// In the bypass list: only CONNECT metadata is recorded.
    case bypassed
    /// Plain HTTP/TCP tunneled without decryption.
    case tunnel
    /// The connection or handshake failed.
    case failed
}

/// One row of the capture database.
public struct CapturedSession: Identifiable, Equatable, Sendable {
    public var id: String
    public var startedAt: Date
    public var durationMs: Int
    public var scheme: String
    public var method: String
    public var host: String
    public var port: Int
    public var path: String
    /// 0 when unknown (for example a CONNECT tunnel).
    public var status: Int
    public var requestBytes: Int
    public var responseBytes: Int
    public var state: SessionState
    public var hasRewrite: Bool
    public var error: String?

    public init(
        id: String = UUID().uuidString,
        startedAt: Date = Date(),
        durationMs: Int = 0,
        scheme: String = "http",
        method: String = "GET",
        host: String,
        port: Int = 80,
        path: String = "/",
        status: Int = 0,
        requestBytes: Int = 0,
        responseBytes: Int = 0,
        state: SessionState = .tunnel,
        hasRewrite: Bool = false,
        error: String? = nil
    ) {
        self.id = id
        self.startedAt = startedAt
        self.durationMs = durationMs
        self.scheme = scheme
        self.method = method
        self.host = host
        self.port = port
        self.path = path
        self.status = status
        self.requestBytes = requestBytes
        self.responseBytes = responseBytes
        self.state = state
        self.hasRewrite = hasRewrite
        self.error = error
    }
}

/// Filters and page cursor for the sessions list. Every filter becomes SQL, so
/// large lists never load into memory.
public struct SessionQuery: Equatable, Sendable {
    public enum StatusClass: String, CaseIterable, Sendable {
        case none, success, redirect, clientError, serverError
    }

    public var text: String
    public var host: String
    public var method: String
    public var statusClass: StatusClass
    public var hasRewriteOnly: Bool
    public var limit: Int
    /// Keyset cursor: return rows strictly older than this pair.
    public var beforeStartedAt: Date?
    public var beforeID: String?

    public init(
        text: String = "",
        host: String = "",
        method: String = "",
        statusClass: StatusClass = .none,
        hasRewriteOnly: Bool = false,
        limit: Int = 100,
        beforeStartedAt: Date? = nil,
        beforeID: String? = nil
    ) {
        self.text = text
        self.host = host
        self.method = method
        self.statusClass = statusClass
        self.hasRewriteOnly = hasRewriteOnly
        self.limit = limit
        self.beforeStartedAt = beforeStartedAt
        self.beforeID = beforeID
    }

    public var hasFilters: Bool {
        !text.isEmpty || !host.isEmpty || !method.isEmpty || statusClass != .none || hasRewriteOnly
    }
}
