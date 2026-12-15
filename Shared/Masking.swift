import Foundation

/// Hides credentials in the UI and in exports. The UI has a "Show sensitive"
/// toggle; exports always ask before including them.
///
/// Covered: the credential headers below, JSON keys and form-urlencoded fields
/// that look secret, and token-like URL query parameters.
public enum Masking {
    public static let sensitiveHeaderNames: Set<String> = [
        "authorization",
        "proxy-authorization",
        "cookie",
        "set-cookie"
    ]

    /// Exact query/form parameter names that carry credentials, compared
    /// case-insensitively. Names matching the JSON key pattern are also masked.
    public static let sensitiveParameterNames: Set<String> = [
        "token", "access_token", "api_key", "apikey", "key",
        "password", "secret", "sig", "signature"
    ]

    public static let maskedPlaceholder = "••••••••"

    private static let sensitiveKeyPattern = try? NSRegularExpression(
        pattern: "pass(word)?|secret|token|api[_-]?key",
        options: [.caseInsensitive]
    )

    public static func isSensitiveHeader(_ name: String) -> Bool {
        sensitiveHeaderNames.contains(name.lowercased())
    }

    public static func isSensitiveJSONKey(_ key: String) -> Bool {
        guard let pattern = sensitiveKeyPattern else { return false }
        let range = NSRange(key.startIndex..<key.endIndex, in: key)
        return pattern.firstMatch(in: key, options: [], range: range) != nil
    }

    /// Query-string and form field names: the explicit list plus the JSON key
    /// pattern (so `client_secret` or `refresh_token` are masked too).
    public static func isSensitiveParameterName(_ name: String) -> Bool {
        sensitiveParameterNames.contains(name.lowercased()) || isSensitiveJSONKey(name)
    }

    /// Keeps the length class visible ("Bearer ••••") but never the secret.
    public static func maskedValue(_ value: String) -> String {
        if let space = value.firstIndex(of: " "), space != value.startIndex {
            let prefix = String(value[..<space])
            let rest = value[value.index(after: space)...]
            guard rest.count >= 8 else { return maskedPlaceholder }
            return "\(prefix) \(maskedPlaceholder)"
        }
        return maskedPlaceholder
    }

    public static func maskedHeader(_ header: CapturedHeader) -> CapturedHeader {
        guard isSensitiveHeader(header.name) else { return header }
        return CapturedHeader(name: header.name, value: maskedValue(header.value))
    }

    public static func maskedHeaders(_ headers: [CapturedHeader]) -> [CapturedHeader] {
        headers.map(maskedHeader)
    }

    // MARK: - URLs and form bodies

    /// Masks token-like query parameter values in a URL or a path with a query
    /// (`/a?token=x#f`). Names, order, other values and the fragment are kept
    /// byte-for-byte.
    public static func maskQuery(in urlOrPath: String) -> String {
        guard let mark = urlOrPath.firstIndex(of: "?") else { return urlOrPath }
        let head = urlOrPath[..<mark]
        var rest = urlOrPath[urlOrPath.index(after: mark)...]
        var fragment: Substring = ""
        if let hash = rest.firstIndex(of: "#") {
            fragment = rest[hash...]
            rest = rest[..<hash]
        }
        return String(head) + "?" + maskPairs(String(rest)) + String(fragment)
    }

    /// Masks `application/x-www-form-urlencoded` values whose names look
    /// secret. Returns nil when the data is not UTF-8 text.
    public static func maskFormBody(_ data: Data) -> Data? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return Data(maskPairs(text).utf8)
    }

    /// Best-effort body masking for exports: JSON is walked, form bodies are
    /// masked by field name, anything else is returned unchanged.
    public static func maskBody(_ data: Data, contentType: String?) -> Data {
        if let masked = maskJSON(data) { return masked }
        if let contentType, contentType.lowercased().contains("application/x-www-form-urlencoded"),
           let masked = maskFormBody(data) {
            return masked
        }
        return data
    }

    /// `a=1&token=x` → `a=1&token=••••••••`. Splits on `&` only (no `;`), and a
    /// name is compared after percent-decoding so `api%5Fkey` is caught too.
    private static func maskPairs(_ query: String) -> String {
        query
            .split(separator: "&", omittingEmptySubsequences: false)
            .map { pair -> String in
                guard let equals = pair.firstIndex(of: "=") else { return String(pair) }
                let rawName = String(pair[..<equals])
                let decodedName = rawName
                    .replacingOccurrences(of: "+", with: " ")
                    .removingPercentEncoding ?? rawName
                guard isSensitiveParameterName(decodedName) else { return String(pair) }
                let value = pair[pair.index(after: equals)...]
                return value.isEmpty ? String(pair) : rawName + "=" + maskedPlaceholder
            }
            .joined(separator: "&")
    }

    // MARK: - JSON

    /// Best-effort JSON masking for exports: walks the object and replaces the
    /// values of keys that look secret.
    public static func maskJSON(_ data: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        let masked = mask(object)
        return try? JSONSerialization.data(withJSONObject: masked, options: [.fragmentsAllowed])
    }

    private static func mask(_ object: Any) -> Any {
        if let dictionary = object as? [String: Any] {
            var result: [String: Any] = [:]
            for (key, value) in dictionary {
                if isSensitiveJSONKey(key), value is String || value is NSNumber {
                    result[key] = maskedPlaceholder
                } else {
                    result[key] = mask(value)
                }
            }
            return result
        }
        if let array = object as? [Any] {
            return array.map(mask)
        }
        return object
    }
}
