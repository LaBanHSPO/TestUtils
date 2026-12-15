import Foundation
import TestKitShared
import TunnelCore

/// Anything that accepts finished capture sessions (the SQLite writer in
/// production, a recording fake in tests).
public protocol SessionRecording: AnyObject {
    func record(_ session: CapturedSession)
}

public protocol SessionWiping: AnyObject {
    func deleteAll()
}

extension SessionWriter: SessionRecording, SessionWiping {}

/// Thread-safe holder for the configuration the proxy consults per request:
/// the hosts match table, the inspect/bypass lists, and the capture switch.
/// `reload` swaps the values without restarting the listener.
public final class ProxyRuntime {
    private let lock = NSLock()
    private var matchTableValue: MatchTable
    private var settingsValue: InspectSettings
    private var rulesValue: [Rule]
    private var autoBypassValue: Set<String> = []
    private var pausedValue = false
    private let recorder: SessionRecording?

    public init(
        matchTable: MatchTable,
        settings: InspectSettings,
        rules: [Rule] = [],
        recorder: SessionRecording?
    ) {
        self.matchTableValue = matchTable
        self.settingsValue = settings
        self.rulesValue = rules
        self.recorder = recorder
    }

    public var matchTable: MatchTable {
        lock.lock()
        defer { lock.unlock() }
        return matchTableValue
    }

    public var settings: InspectSettings {
        lock.lock()
        defer { lock.unlock() }
        return settingsValue
    }

    public var rules: [Rule] {
        lock.lock()
        defer { lock.unlock() }
        return rulesValue
    }

    public func update(matchTable: MatchTable, settings: InspectSettings, rules: [Rule]? = nil) {
        lock.lock()
        matchTableValue = matchTable
        settingsValue = settings
        if let rules { rulesValue = rules }
        lock.unlock()
        if rules != nil {
            // Compiled patterns of the previous rule set are no longer needed.
            RegexCache.shared.removeAll()
        }
    }

    /// Hosts the pinning detector stopped decrypting (`auto-bypass.json`).
    /// Exact host matches, on top of the user bypass list and the Apple floor.
    public var autoBypassHosts: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return autoBypassValue
    }

    public func setAutoBypassHosts<S: Sequence>(_ hosts: S) where S.Element == String {
        let normalized = Set(hosts.map(Self.normalizeHost))
        lock.lock()
        autoBypassValue = normalized
        lock.unlock()
    }

    public func addAutoBypassHost(_ host: String) {
        let normalized = Self.normalizeHost(host)
        lock.lock()
        autoBypassValue.insert(normalized)
        lock.unlock()
    }

    public func isAutoBypassed(host: String) -> Bool {
        autoBypassHosts.contains(Self.normalizeHost(host))
    }

    /// User bypass list + Apple floor + auto-bypass.
    public func isBypassed(host: String) -> Bool {
        settings.isBypassed(host: host) || isAutoBypassed(host: host)
    }

    public func setPaused(_ paused: Bool) {
        lock.lock()
        pausedValue = paused
        lock.unlock()
    }

    public var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pausedValue
    }

    public var isCapturing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return settingsValue.captureEnabled && !pausedValue
    }

    /// Records a finished session unless capture is paused/disabled.
    public func record(_ session: CapturedSession) {
        guard isCapturing else { return }
        recorder?.record(session)
    }

    public func deleteAllSessions() {
        (recorder as? SessionWiping)?.deleteAll()
    }

    /// True when the host must be decrypted (phase 6); false means the CONNECT
    /// tunnel is only metadata-logged.
    public func shouldDecrypt(host: String) -> Bool {
        settings.shouldDecrypt(host: host) && !isAutoBypassed(host: host)
    }

    static func normalizeHost(_ host: String) -> String {
        HostnameNormalizer.normalizeOrNil(host) ?? host.lowercased()
    }
}

/// Mutable per-connection capture state shared between the client and upstream
/// handlers. Counters are updated from both event loops, so they are locked.
public final class ProxySessionState {
    public let id: String
    public let startedAt: Date
    public let scheme: String
    public let host: String
    public let port: Int
    public private(set) var method: String
    public private(set) var path: String
    public private(set) var state: SessionState
    public private(set) var status: Int = 0
    public private(set) var requestBytes: Int = 0
    public private(set) var responseBytes: Int = 0
    public private(set) var hasRewrite = false
    public private(set) var errorMessage: String?
    private var requestHeaders: [CapturedHeader] = []
    private var responseHeaders: [CapturedHeader] = []
    private var requestTruncated = false
    private var responseTruncated = false
    private var requestBodyCaptured = 0
    private var responseBodyCaptured = 0
    private var connectMs = 0
    private var tlsMs = 0
    private var ttfbMs = 0
    private var rewriteSkipped: String?
    private var isFinished = false
    private let lock = NSLock()

    public init(
        id: String = UUID().uuidString,
        startedAt: Date = Date(),
        scheme: String,
        method: String,
        host: String,
        port: Int,
        path: String,
        state: SessionState
    ) {
        self.id = id
        self.startedAt = startedAt
        self.scheme = scheme
        self.method = method
        self.host = host
        self.port = port
        self.path = path
        self.state = state
    }

    public func setStatus(_ value: Int) {
        lock.lock(); status = value; lock.unlock()
    }

    public func setRequest(method: String, path: String) {
        lock.lock(); self.method = method; self.path = path; lock.unlock()
    }

    /// The method that the status/error describe, when it is not CONNECT.
    public func addRequestBytes(_ count: Int) {
        guard count > 0 else { return }
        lock.lock(); requestBytes += count; lock.unlock()
    }

    public func addResponseBytes(_ count: Int) {
        guard count > 0 else { return }
        lock.lock(); responseBytes += count; lock.unlock()
    }

    public func setState(_ value: SessionState) {
        lock.lock(); state = value; lock.unlock()
    }

    public func setRequestHeaders(_ headers: [CapturedHeader]) {
        lock.lock(); requestHeaders = headers; lock.unlock()
    }

    public func setResponseHeaders(_ headers: [CapturedHeader]) {
        lock.lock(); responseHeaders = headers; lock.unlock()
    }

    public func setTruncated(request: Bool? = nil, response: Bool? = nil) {
        lock.lock()
        if let request { requestTruncated = request }
        if let response { responseTruncated = response }
        lock.unlock()
    }

    public func setBodyCaptured(request: Int? = nil, response: Int? = nil) {
        lock.lock()
        if let request { requestBodyCaptured = request }
        if let response { responseBodyCaptured = response }
        lock.unlock()
    }

    public func setConnectMs(_ value: Int) {
        lock.lock(); connectMs = value; lock.unlock()
    }

    public func setTLSMs(_ value: Int) {
        lock.lock(); tlsMs = value; lock.unlock()
    }

    public func setTTFBMs(_ value: Int) {
        lock.lock(); ttfbMs = value; lock.unlock()
    }

    public func markRewritten() {
        lock.lock(); hasRewrite = true; lock.unlock()
    }

    public func markRewriteSkipped(_ reason: String) {
        lock.lock(); rewriteSkipped = reason; lock.unlock()
    }

    public func fail(_ message: String) {
        lock.lock(); errorMessage = message; state = .failed; lock.unlock()
    }

    /// True only the first time it is called, so a session is recorded once.
    public func markFinished() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isFinished { return false }
        isFinished = true
        return true
    }

    public func snapshot(durationMs: Int? = nil) -> CapturedSession {
        lock.lock()
        defer { lock.unlock() }
        let duration = durationMs ?? Int(Date().timeIntervalSince(startedAt) * 1000)
        return CapturedSession(
            id: id,
            startedAt: startedAt,
            durationMs: duration,
            scheme: scheme,
            method: method,
            host: host,
            port: port,
            path: path,
            status: status,
            requestBytes: requestBytes,
            responseBytes: responseBytes,
            state: state,
            hasRewrite: hasRewrite,
            error: errorMessage,
            requestHeaders: requestHeaders,
            responseHeaders: responseHeaders,
            requestTruncated: requestTruncated,
            responseTruncated: responseTruncated,
            requestBodyCaptured: requestBodyCaptured,
            responseBodyCaptured: responseBodyCaptured,
            timings: SessionTimings(
                connectMs: connectMs,
                tlsMs: tlsMs,
                ttfbMs: ttfbMs,
                totalMs: duration
            ),
            rewriteSkipped: rewriteSkipped
        )
    }
}

/// Records a session exactly once, from whichever handler sees the connection
/// finish first.
public final class SessionFinisher {
    public let state: ProxySessionState
    private let recorder: (CapturedSession) -> Void

    public init(state: ProxySessionState, recorder: @escaping (CapturedSession) -> Void) {
        self.state = state
        self.recorder = recorder
    }

    public func finish() {
        guard state.markFinished() else { return }
        recorder(state.snapshot())
    }
}
