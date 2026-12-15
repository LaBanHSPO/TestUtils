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

/// One captured header line, kept in wire order (duplicates preserved).
public struct CapturedHeader: Codable, Equatable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// Phase timings for one session, in milliseconds (0 when unknown).
public struct SessionTimings: Codable, Equatable, Sendable {
    /// TCP connect to the upstream.
    public var connectMs: Int
    /// Client-side TLS handshake.
    public var tlsMs: Int
    /// From request head to response head.
    public var ttfbMs: Int
    /// Whole connection.
    public var totalMs: Int

    public init(connectMs: Int = 0, tlsMs: Int = 0, ttfbMs: Int = 0, totalMs: Int = 0) {
        self.connectMs = connectMs
        self.tlsMs = tlsMs
        self.ttfbMs = ttfbMs
        self.totalMs = totalMs
    }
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
    /// Headers in wire order; empty for non-decrypted sessions.
    public var requestHeaders: [CapturedHeader]
    public var responseHeaders: [CapturedHeader]
    /// True when the body was longer than the capture limit.
    public var requestTruncated: Bool
    public var responseTruncated: Bool
    /// Bytes actually written to the body file (0 = no body file).
    public var requestBodyCaptured: Int
    public var responseBodyCaptured: Int
    public var timings: SessionTimings
    /// Set when a body rule was skipped because the body exceeded the limit.
    public var rewriteSkipped: String?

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
        error: String? = nil,
        requestHeaders: [CapturedHeader] = [],
        responseHeaders: [CapturedHeader] = [],
        requestTruncated: Bool = false,
        responseTruncated: Bool = false,
        requestBodyCaptured: Int = 0,
        responseBodyCaptured: Int = 0,
        timings: SessionTimings = SessionTimings(),
        rewriteSkipped: String? = nil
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
        self.requestHeaders = requestHeaders
        self.responseHeaders = responseHeaders
        self.requestTruncated = requestTruncated
        self.responseTruncated = responseTruncated
        self.requestBodyCaptured = requestBodyCaptured
        self.responseBodyCaptured = responseBodyCaptured
        self.timings = timings
        self.rewriteSkipped = rewriteSkipped
    }

    /// True when the request or response body was written to disk.
    public var hasRequestBody: Bool { requestBodyCaptured > 0 }
    public var hasResponseBody: Bool { responseBodyCaptured > 0 }

    public var urlString: String {
        let defaultPort = scheme == "https" ? 443 : 80
        let authority = port == defaultPort ? host : "\(host):\(port)"
        return "\(scheme)://\(authority)\(path)"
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
