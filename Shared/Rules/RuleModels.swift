import Foundation

/// Bounds every stored rule value is clamped to before it reaches the proxy,
/// so a hand-edited or stale rules file can never produce a value that traps
/// (`HTTPResponseStatus(statusCode:)` on a negative code, or a `TimeAmount`
/// overflow on a huge delay).
public enum RuleLimits {
    public static let statusRange = 100...599
    public static let delayRangeMs = 0...60_000

    /// Out-of-range or missing values become `fallback`'s clamp.
    public static func clampStatus(_ value: Int?, fallback: Int) -> Int {
        clamp(value ?? fallback, to: statusRange)
    }

    public static func clampDelay(_ value: Int?) -> Int {
        clamp(value ?? 0, to: delayRangeMs)
    }

    static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

/// One ordered rule set. Profiles can point at a set, so switching a profile
/// switches its rules with one tap.
public struct RuleSet: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var rules: [Rule]

    public init(id: UUID = UUID(), name: String, rules: [Rule] = []) {
        self.id = id
        self.name = name
        self.rules = rules
    }
}

/// One rewrite rule. Request and response actions are separate lists so a rule
/// can edit only what it needs.
public struct Rule: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var match: RuleMatch
    public var requestActions: [RuleAction]
    public var responseActions: [RuleAction]

    public init(
        id: UUID = UUID(),
        name: String,
        enabled: Bool = true,
        match: RuleMatch = RuleMatch(),
        requestActions: [RuleAction] = [],
        responseActions: [RuleAction] = []
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.match = match
        self.requestActions = requestActions
        self.responseActions = responseActions
    }
}

/// Empty fields are ignored, so `RuleMatch()` matches every request. Host
/// values starting with `*.` match subdomains only; everything else is exact.
public struct RuleMatch: Codable, Equatable, Sendable {
    public var scheme: String?
    public var host: String?
    public var path: PathMatch?
    public var method: String?
    public var queryName: String?
    public var queryValue: String?
    public var headerName: String?
    public var headerValueContains: String?
    public var bodyContains: String?

    public init(
        scheme: String? = nil,
        host: String? = nil,
        path: PathMatch? = nil,
        method: String? = nil,
        queryName: String? = nil,
        queryValue: String? = nil,
        headerName: String? = nil,
        headerValueContains: String? = nil,
        bodyContains: String? = nil
    ) {
        self.scheme = scheme
        self.host = host
        self.path = path
        self.method = method
        self.queryName = queryName
        self.queryValue = queryValue
        self.headerName = headerName
        self.headerValueContains = headerValueContains
        self.bodyContains = bodyContains
    }

    public var needsRequestBody: Bool { bodyContains?.isEmpty == false }
}

public struct PathMatch: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case exact
        case prefix
        case regex
    }

    public var kind: Kind
    public var value: String

    public init(kind: Kind = .prefix, value: String = "") {
        self.kind = kind
        self.value = value
    }

    /// Regexes come from `RegexCache`, so a pattern is compiled once per rules
    /// reload rather than per request. The app editor rejects invalid patterns
    /// (`RuleValidator`), and the extension treats an unparsable one as no-match.
    func matches(_ path: String) -> Bool {
        switch kind {
        case .exact:
            return path == value
        case .prefix:
            return path.hasPrefix(value)
        case .regex:
            guard let expression = RegexCache.shared.expression(for: value) else { return false }
            let range = NSRange(path.startIndex..<path.endIndex, in: path)
            return expression.firstMatch(in: path, options: [], range: range) != nil
        }
    }
}

public struct RuleAction: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case addHeader
        case replaceHeader
        case removeHeader
        case replaceBody
        case setStatus
        case mapLocal
        case mapRemote
        case delay
        case block
    }

    public enum BodyEdit: String, Codable, CaseIterable, Sendable {
        case full
        case regex
        case jsonSet
        case jsonDelete
    }

    public var kind: Kind
    public var headerName: String?
    public var headerValue: String?
    public var bodyEdit: BodyEdit?
    public var bodyValue: String?
    public var find: String?
    public var replacement: String?
    public var jsonPath: String?
    public var jsonValue: String?
    public var status: Int?
    public var delayMs: Int?
    public var dropConnection: Bool?
    public var mapLocalFile: String?
    public var mapLocalStatus: Int?
    public var mapLocalHeaders: [CapturedHeader]?
    public var mapRemoteScheme: String?
    public var mapRemoteHost: String?
    public var mapRemotePort: Int?
    public var mapRemotePath: String?

    public init(
        kind: Kind,
        headerName: String? = nil,
        headerValue: String? = nil,
        bodyEdit: BodyEdit? = nil,
        bodyValue: String? = nil,
        find: String? = nil,
        replacement: String? = nil,
        jsonPath: String? = nil,
        jsonValue: String? = nil,
        status: Int? = nil,
        delayMs: Int? = nil,
        dropConnection: Bool? = nil,
        mapLocalFile: String? = nil,
        mapLocalStatus: Int? = nil,
        mapLocalHeaders: [CapturedHeader]? = nil,
        mapRemoteScheme: String? = nil,
        mapRemoteHost: String? = nil,
        mapRemotePort: Int? = nil,
        mapRemotePath: String? = nil
    ) {
        self.kind = kind
        self.headerName = headerName
        self.headerValue = headerValue
        self.bodyEdit = bodyEdit
        self.bodyValue = bodyValue
        self.find = find
        self.replacement = replacement
        self.jsonPath = jsonPath
        self.jsonValue = jsonValue
        self.status = status
        self.delayMs = delayMs
        self.dropConnection = dropConnection
        self.mapLocalFile = mapLocalFile
        self.mapLocalStatus = mapLocalStatus
        self.mapLocalHeaders = mapLocalHeaders
        self.mapRemoteScheme = mapRemoteScheme
        self.mapRemoteHost = mapRemoteHost
        self.mapRemotePort = mapRemotePort
        self.mapRemotePath = mapRemotePath
    }

    public static func addHeader(_ name: String, _ value: String) -> RuleAction {
        RuleAction(kind: .addHeader, headerName: name, headerValue: value)
    }

    public static func replaceHeader(_ name: String, _ value: String) -> RuleAction {
        RuleAction(kind: .replaceHeader, headerName: name, headerValue: value)
    }

    public static func removeHeader(_ name: String) -> RuleAction {
        RuleAction(kind: .removeHeader, headerName: name)
    }

    public static func replaceBody(_ value: String) -> RuleAction {
        RuleAction(kind: .replaceBody, bodyEdit: .full, bodyValue: value)
    }

    public static func regexReplace(_ find: String, _ replacement: String) -> RuleAction {
        RuleAction(kind: .replaceBody, bodyEdit: .regex, find: find, replacement: replacement)
    }

    public static func jsonSet(_ path: String, _ value: String) -> RuleAction {
        RuleAction(kind: .replaceBody, bodyEdit: .jsonSet, jsonPath: path, jsonValue: value)
    }

    public static func jsonDelete(_ path: String) -> RuleAction {
        RuleAction(kind: .replaceBody, bodyEdit: .jsonDelete, jsonPath: path)
    }

    public static func setStatus(_ value: Int) -> RuleAction {
        RuleAction(kind: .setStatus, status: value)
    }

    public static func mapLocal(file: String, status: Int = 200, headers: [CapturedHeader] = []) -> RuleAction {
        RuleAction(
            kind: .mapLocal,
            mapLocalFile: file,
            mapLocalStatus: status,
            mapLocalHeaders: headers
        )
    }

    public static func mapRemote(
        scheme: String? = nil,
        host: String? = nil,
        port: Int? = nil,
        path: String? = nil
    ) -> RuleAction {
        RuleAction(
            kind: .mapRemote,
            mapRemoteScheme: scheme,
            mapRemoteHost: host,
            mapRemotePort: port,
            mapRemotePath: path
        )
    }

    public static func delay(ms: Int) -> RuleAction {
        RuleAction(kind: .delay, delayMs: ms)
    }

    public static func block(status: Int? = nil, dropConnection: Bool = false) -> RuleAction {
        RuleAction(kind: .block, status: status, dropConnection: dropConnection)
    }

    public var isBodyEdit: Bool {
        kind == .replaceBody
    }
}

/// The rules file in the App Group (`rules.json`).
public struct RulesDocument: Codable, Equatable, Sendable {
    public var sets: [RuleSet]
    public var activeSetID: UUID?

    public init(sets: [RuleSet] = [], activeSetID: UUID? = nil) {
        self.sets = sets
        self.activeSetID = activeSetID
    }

    public var activeSet: RuleSet? {
        if let activeSetID, let match = sets.first(where: { $0.id == activeSetID }) {
            return match
        }
        return sets.first
    }

    public static func defaultDocument() -> RulesDocument {
        let set = RuleSet(name: "Default")
        return RulesDocument(sets: [set], activeSetID: set.id)
    }
}
