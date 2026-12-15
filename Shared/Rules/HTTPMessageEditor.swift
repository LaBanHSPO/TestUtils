import Foundation

public enum RuleRegexError: Error, Equatable {
    case invalidPattern(String)
}

/// Header and body editing shared by the pure rule engine and the proxy.
public enum HTTPMessageEditor {
    public static func headerValues(name: String, in headers: [CapturedHeader]) -> [String] {
        headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }

    public static func addHeader(name: String, value: String, to headers: inout [CapturedHeader]) {
        headers.append(CapturedHeader(name: name, value: value))
    }

    public static func replaceHeader(name: String, value: String, in headers: inout [CapturedHeader]) {
        var replaced = false
        headers = headers.map { header in
            guard header.name.caseInsensitiveCompare(name) == .orderedSame else { return header }
            if replaced { return header }
            replaced = true
            return CapturedHeader(name: header.name, value: value)
        }
        if !replaced {
            headers.append(CapturedHeader(name: name, value: value))
        }
    }

    public static func removeHeader(name: String, from headers: inout [CapturedHeader]) {
        headers.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Applies a body change and fixes framing headers: Content-Length is
    /// recomputed, chunked transfer-encoding is removed, and Content-Encoding is
    /// removed because an edited body goes out uncompressed.
    public static func applyBody(_ body: Data, to headers: inout [CapturedHeader]) {
        removeHeader(name: "Transfer-Encoding", from: &headers)
        removeHeader(name: "Content-Encoding", from: &headers)
        replaceHeader(name: "Content-Length", value: "\(body.count)", in: &headers)
    }

    public static func replaceRegex(
        in text: String,
        pattern: String,
        replacement: String
    ) throws -> String {
        guard let expression = RegexCache.shared.expression(for: pattern) else {
            throw RuleRegexError.invalidPattern(pattern)
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return expression.stringByReplacingMatches(
            in: text,
            options: [],
            range: range,
            withTemplate: replacement
        )
    }

    public static func applyJSONSet(_ body: Data, path: String, rawValue: String) throws -> Data {
        let object = try jsonObject(body)
        let updated = try JSONPath.set(object, at: path, value: JSONValue.parse(rawValue))
        return try serialize(updated)
    }

    public static func applyJSONDelete(_ body: Data, path: String) throws -> Data {
        let object = try jsonObject(body)
        let updated = try JSONPath.delete(object, at: path)
        return try serialize(updated)
    }

    private static func jsonObject(_ body: Data) throws -> Any {
        guard let object = try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]) else {
            throw JSONPathError.invalidJSON
        }
        return object
    }

    private static func serialize(_ object: Any) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object,
            options: [.fragmentsAllowed, .withoutEscapingSlashes]
        )
    }
}
