import Foundation

/// Request facts used for rule matching. `path` excludes the query string;
/// `queryItems` holds the decoded pairs.
public struct RuleContext: Equatable, Sendable {
    public var scheme: String
    public var host: String
    public var port: Int
    public var path: String
    public var queryItems: [(name: String, value: String)]
    public var method: String
    public var headers: [CapturedHeader]
    public var body: Data?

    public init(
        scheme: String,
        host: String,
        port: Int,
        path: String,
        queryItems: [(name: String, value: String)] = [],
        method: String,
        headers: [CapturedHeader] = [],
        body: Data? = nil
    ) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.path = path
        self.queryItems = queryItems
        self.method = method
        self.headers = headers
        self.body = body
    }

    public static func == (lhs: RuleContext, rhs: RuleContext) -> Bool {
        lhs.scheme == rhs.scheme &&
            lhs.host == rhs.host &&
            lhs.port == rhs.port &&
            lhs.path == rhs.path &&
            lhs.method == rhs.method &&
            lhs.headers == rhs.headers &&
            lhs.body == rhs.body &&
            lhs.queryItems.count == rhs.queryItems.count &&
            zip(lhs.queryItems, rhs.queryItems).allSatisfy { $0.name == $1.name && $0.value == $1.value }
    }

    /// Decodes a raw query string (`a=1&b=x%26y`) into name/value pairs; `+`
    /// in a value means a space. Used for matching only: the proxy forwards
    /// the original percent-encoded query untouched unless a rule changes it.
    public static func parseQuery(_ query: String) -> [(name: String, value: String)] {
        query.split(separator: "&", omittingEmptySubsequences: true).map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawName = String(parts.first ?? "")
            let name = rawName.removingPercentEncoding ?? rawName
            let raw = parts.count > 1 ? String(parts[1]) : ""
            let value = raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? raw
            return (name: name, value: value)
        }
    }

    /// True when both contexts carry the same decoded query pairs, in order.
    public func hasSameQuery(as other: RuleContext) -> Bool {
        queryItems.count == other.queryItems.count &&
            zip(queryItems, other.queryItems).allSatisfy { $0.name == $1.name && $0.value == $1.value }
    }
}

public struct MapLocalResponse: Equatable, Sendable {
    public var file: String
    public var status: Int
    public var headers: [CapturedHeader]
    public var matchedRuleIDs: [UUID]

    public init(file: String, status: Int, headers: [CapturedHeader], matchedRuleIDs: [UUID]) {
        self.file = file
        self.status = status
        self.headers = headers
        self.matchedRuleIDs = matchedRuleIDs
    }
}

public struct BlockResult: Equatable, Sendable {
    public var status: Int?
    public var dropConnection: Bool
    public var matchedRuleIDs: [UUID]

    public init(status: Int?, dropConnection: Bool, matchedRuleIDs: [UUID]) {
        self.status = status
        self.dropConnection = dropConnection
        self.matchedRuleIDs = matchedRuleIDs
    }
}

public struct RequestRewriteResult: Equatable, Sendable {
    public var context: RuleContext
    public var delayMs: Int
    public var mapLocal: MapLocalResponse?
    public var block: BlockResult?
    public var matchedRuleIDs: [UUID]
    public var skippedBodyReason: String?
    public var hasRewrite: Bool
}

public struct ResponseRewriteResult: Equatable, Sendable {
    public var status: Int
    public var headers: [CapturedHeader]
    public var body: Data
    public var delayMs: Int
    public var block: BlockResult?
    public var matchedRuleIDs: [UUID]
    public var skippedBodyReason: String?
    public var hasRewrite: Bool
}

/// Pure, testable rule evaluation. All enabled matching rules apply in list
/// order; `mapLocal` and `block` short-circuit.
public enum RuleEngine {
    public static func match(
        _ rule: Rule,
        context: RuleContext,
        responseStatus: Int? = nil,
        responseHeaders: [CapturedHeader]? = nil,
        responseBody: Data? = nil
    ) -> Bool {
        guard rule.enabled else { return false }
        let match = rule.match
        if let scheme = match.scheme, !scheme.isEmpty,
           scheme.lowercased() != context.scheme.lowercased() { return false }
        if let host = match.host, !host.isEmpty,
           !hostMatches(host: host, host: context.host) { return false }
        if let path = match.path, !path.value.isEmpty,
           !path.matches(context.path) { return false }
        if let method = match.method, !method.isEmpty,
           method.uppercased() != context.method.uppercased() { return false }
        if let queryName = match.queryName, !queryName.isEmpty {
            let candidates = context.queryItems.filter { $0.name == queryName }
            if candidates.isEmpty { return false }
            if let queryValue = match.queryValue, !queryValue.isEmpty,
               !candidates.contains(where: { $0.value == queryValue }) { return false }
        }
        if let headerName = match.headerName, !headerName.isEmpty {
            let headers = responseHeaders ?? context.headers
            let values = HTTPMessageEditor.headerValues(name: headerName, in: headers)
            if values.isEmpty { return false }
            if let contains = match.headerValueContains, !contains.isEmpty,
               !values.contains(where: { $0.range(of: contains, options: .caseInsensitive) != nil }) {
                return false
            }
        }
        if let bodyContains = match.bodyContains, !bodyContains.isEmpty {
            let body = responseBody ?? context.body ?? Data()
            guard let text = String(data: body, encoding: .utf8),
                  text.contains(bodyContains) else { return false }
        }
        _ = responseStatus
        return true
    }

    public static func requestRules(for rules: [Rule], context: RuleContext) -> [Rule] {
        rules.filter { match($0, context: context) }
    }

    public static func responseRules(
        for rules: [Rule],
        context: RuleContext,
        status: Int,
        headers: [CapturedHeader],
        body: Data
    ) -> [Rule] {
        rules.filter {
            match(
                $0,
                context: context,
                responseStatus: status,
                responseHeaders: headers,
                responseBody: body
            )
        }
    }

    /// True when any enabled rule needs a body buffered for the request phase.
    public static func needsRequestBodyBuffer(rules: [Rule], context: RuleContext) -> Bool {
        rules.contains { rule in
            guard rule.enabled else { return false }
            var withoutBody = rule
            withoutBody.match.bodyContains = nil
            guard match(withoutBody, context: context) else { return false }
            return rule.match.needsRequestBody || rule.requestActions.contains(where: \.isBodyEdit)
        }
    }

    /// True when the response must be buffered before its head can be sent:
    /// a matching rule edits the body, or its `bodyContains` condition can only
    /// be decided once the body is known. Header/status/block/delay rules are
    /// applied on the head and the body streams through.
    public static func needsResponseBodyBuffer(
        rules: [Rule],
        context: RuleContext,
        status: Int,
        headers: [CapturedHeader]
    ) -> Bool {
        rules.contains { rule in
            guard rule.enabled, !rule.responseActions.isEmpty else { return false }
            var withoutBody = rule
            withoutBody.match.bodyContains = nil
            guard match(
                withoutBody,
                context: context,
                responseStatus: status,
                responseHeaders: headers,
                responseBody: Data()
            ) else { return false }
            return rule.match.needsRequestBody || rule.responseActions.contains(where: \.isBodyEdit)
        }
    }

    /// Applies only what can be decided from the response head: header,
    /// status, block and delay actions of rules without a `bodyContains`
    /// condition. Body edits are skipped (the body streams through unchanged).
    public static func applyResponseHead(
        rules: [Rule],
        context: RuleContext,
        status: Int,
        headers: [CapturedHeader]
    ) -> ResponseRewriteResult {
        applyResponse(
            rules: rules.filter { !$0.match.needsRequestBody },
            context: context,
            status: status,
            headers: headers,
            body: Data(),
            bodyLimit: 0,
            applyBodyActions: false
        )
    }

    public static func applyRequest(
        rules: [Rule],
        context: RuleContext,
        bodyLimit: Int
    ) -> RequestRewriteResult {
        var working = context
        var delayMs = 0
        var matched: [UUID] = []
        var rewrite = false
        var skippedReason: String?

        for rule in requestRules(for: rules, context: context) {
            matched.append(rule.id)
            for action in rule.requestActions {
                switch action.kind {
                case .addHeader:
                    guard let name = action.headerName, !name.isEmpty else { continue }
                    HTTPMessageEditor.addHeader(name: name, value: action.headerValue ?? "", to: &working.headers)
                    rewrite = true
                case .replaceHeader:
                    guard let name = action.headerName, !name.isEmpty else { continue }
                    HTTPMessageEditor.replaceHeader(name: name, value: action.headerValue ?? "", in: &working.headers)
                    rewrite = true
                case .removeHeader:
                    guard let name = action.headerName, !name.isEmpty else { continue }
                    HTTPMessageEditor.removeHeader(name: name, from: &working.headers)
                    rewrite = true
                case .replaceBody:
                    guard let body = working.body else { continue }
                    if bodyLimit > 0, body.count > bodyLimit {
                        skippedReason = "tooLarge"
                        continue
                    }
                    if let updated = applyBody(action: action, to: body) {
                        working.body = updated
                        HTTPMessageEditor.applyBody(updated, to: &working.headers)
                        rewrite = true
                    } else {
                        skippedReason = "invalidBody"
                    }
                case .setStatus:
                    // Status belongs to the response; ignored in request phase.
                    continue
                case .mapLocal:
                    guard let file = action.mapLocalFile, !file.isEmpty else { continue }
                    rewrite = true
                    return RequestRewriteResult(
                        context: working,
                        delayMs: delayMs,
                        mapLocal: MapLocalResponse(
                            file: file,
                            status: RuleLimits.clampStatus(action.mapLocalStatus, fallback: 200),
                            headers: action.mapLocalHeaders ?? [],
                            matchedRuleIDs: matched
                        ),
                        block: nil,
                        matchedRuleIDs: matched,
                        skippedBodyReason: skippedReason,
                        hasRewrite: true
                    )
                case .mapRemote:
                    if let scheme = action.mapRemoteScheme, !scheme.isEmpty {
                        working.scheme = scheme.lowercased()
                    }
                    if let host = action.mapRemoteHost, !host.isEmpty {
                        working.host = host
                    }
                    if let port = action.mapRemotePort {
                        working.port = port
                    }
                    if let path = action.mapRemotePath, !path.isEmpty {
                        // A path with its own `?query` replaces the query;
                        // otherwise the original query is kept.
                        let parts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
                        working.path = String(parts.first ?? "")
                        if parts.count > 1 {
                            working.queryItems = RuleContext.parseQuery(String(parts[1]))
                        }
                    }
                    if let host = action.mapRemoteHost, !host.isEmpty {
                        HTTPMessageEditor.replaceHeader(name: "Host", value: host, in: &working.headers)
                    }
                    rewrite = true
                case .delay:
                    delayMs = RuleLimits.clampDelay(delayMs + RuleLimits.clampDelay(action.delayMs))
                    rewrite = true
                case .block:
                    rewrite = true
                    return RequestRewriteResult(
                        context: working,
                        delayMs: delayMs,
                        mapLocal: nil,
                        block: BlockResult(
                            status: action.status.map { RuleLimits.clampStatus($0, fallback: 403) },
                            dropConnection: action.dropConnection ?? false,
                            matchedRuleIDs: matched
                        ),
                        matchedRuleIDs: matched,
                        skippedBodyReason: skippedReason,
                        hasRewrite: true
                    )
                }
            }
        }
        return RequestRewriteResult(
            context: working,
            delayMs: delayMs,
            mapLocal: nil,
            block: nil,
            matchedRuleIDs: matched,
            skippedBodyReason: skippedReason,
            hasRewrite: rewrite
        )
    }

    public static func applyResponse(
        rules: [Rule],
        context: RuleContext,
        status: Int,
        headers: [CapturedHeader],
        body: Data,
        bodyLimit: Int,
        applyBodyActions: Bool = true
    ) -> ResponseRewriteResult {
        var workingHeaders = headers
        var workingStatus = status
        var workingBody = body
        var delayMs = 0
        var matched: [UUID] = []
        var rewrite = false
        var skippedReason: String?

        for rule in responseRules(
            for: rules,
            context: context,
            status: status,
            headers: headers,
            body: body
        ) {
            matched.append(rule.id)
            for action in rule.responseActions {
                switch action.kind {
                case .addHeader:
                    guard let name = action.headerName, !name.isEmpty else { continue }
                    HTTPMessageEditor.addHeader(name: name, value: action.headerValue ?? "", to: &workingHeaders)
                    rewrite = true
                case .replaceHeader:
                    guard let name = action.headerName, !name.isEmpty else { continue }
                    HTTPMessageEditor.replaceHeader(name: name, value: action.headerValue ?? "", in: &workingHeaders)
                    rewrite = true
                case .removeHeader:
                    guard let name = action.headerName, !name.isEmpty else { continue }
                    HTTPMessageEditor.removeHeader(name: name, from: &workingHeaders)
                    rewrite = true
                case .replaceBody:
                    guard applyBodyActions else { continue }
                    if bodyLimit > 0, workingBody.count > bodyLimit {
                        skippedReason = "tooLarge"
                        continue
                    }
                    if let updated = applyBody(action: action, to: workingBody) {
                        workingBody = updated
                        HTTPMessageEditor.applyBody(updated, to: &workingHeaders)
                        rewrite = true
                    } else {
                        skippedReason = "invalidBody"
                    }
                case .setStatus:
                    guard let value = action.status, RuleLimits.statusRange.contains(value) else { continue }
                    workingStatus = value
                    rewrite = true
                case .mapLocal, .mapRemote:
                    // Only meaningful in the request phase.
                    continue
                case .delay:
                    delayMs = RuleLimits.clampDelay(delayMs + RuleLimits.clampDelay(action.delayMs))
                    rewrite = true
                case .block:
                    rewrite = true
                    return ResponseRewriteResult(
                        status: workingStatus,
                        headers: workingHeaders,
                        body: workingBody,
                        delayMs: delayMs,
                        block: BlockResult(
                            status: action.status.map { RuleLimits.clampStatus($0, fallback: 403) },
                            dropConnection: action.dropConnection ?? false,
                            matchedRuleIDs: matched
                        ),
                        matchedRuleIDs: matched,
                        skippedBodyReason: skippedReason,
                        hasRewrite: true
                    )
                }
            }
        }
        return ResponseRewriteResult(
            status: workingStatus,
            headers: workingHeaders,
            body: workingBody,
            delayMs: delayMs,
            block: nil,
            matchedRuleIDs: matched,
            skippedBodyReason: skippedReason,
            hasRewrite: rewrite
        )
    }

    private static func applyBody(action: RuleAction, to body: Data) -> Data? {
        guard action.kind == .replaceBody else { return nil }
        switch action.bodyEdit ?? .full {
        case .full:
            return (action.bodyValue ?? "").data(using: .utf8)
        case .regex:
            guard let find = action.find, !find.isEmpty,
                  let text = String(data: body, encoding: .utf8),
                  let replaced = try? HTTPMessageEditor.replaceRegex(
                      in: text,
                      pattern: find,
                      replacement: action.replacement ?? ""
                  )
            else { return nil }
            return replaced.data(using: .utf8)
        case .jsonSet:
            guard let path = action.jsonPath else { return nil }
            return try? HTTPMessageEditor.applyJSONSet(
                body,
                path: path,
                rawValue: action.jsonValue ?? "null"
            )
        case .jsonDelete:
            guard let path = action.jsonPath else { return nil }
            return try? HTTPMessageEditor.applyJSONDelete(body, path: path)
        }
    }

    private static func hostMatches(host pattern: String, host: String) -> Bool {
        let normalizedPattern = pattern.lowercased()
        let normalizedHost = host.lowercased()
        if normalizedPattern.hasPrefix("*.") {
            let suffix = String(normalizedPattern.dropFirst(2))
            return normalizedHost.hasSuffix("." + suffix)
        }
        return normalizedHost == normalizedPattern
    }
}
