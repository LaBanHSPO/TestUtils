import Foundation

public struct CurlRequest: Equatable, Sendable {
    public var method: String
    public var url: String
    public var headers: [CapturedHeader]
    public var body: Data?

    public init(method: String, url: String, headers: [CapturedHeader] = [], body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

/// A cURL command plus, for a binary body, the file it reads with
/// `--data-binary @file`. The file must be saved next to where the command runs.
public struct CurlExport: Equatable, Sendable {
    public var command: String
    public var bodyFileName: String?
    public var bodyFileData: Data?

    public var hasBodyFile: Bool { bodyFileName != nil }
}

/// Builds a runnable cURL command. Proxy hop headers are dropped, secrets are
/// masked unless the caller explicitly includes them, and every argument is
/// POSIX single-quoted (`'` becomes `'\''`) so the result pastes into `sh`,
/// `bash` and `zsh` as-is.
///
/// A body that is not plain UTF-8 text (invalid UTF-8, NUL, or other control
/// bytes) cannot live inside a shell word, so it is moved to a sibling file and
/// referenced with `--data-binary @file`.
public enum CurlBuilder {
    public static let defaultBodyFileName = "body.bin"

    private static let hopHeaders: Set<String> = [
        "proxy-connection", "proxy-authorization", "proxy-authenticate",
        "connection", "keep-alive", "transfer-encoding"
    ]

    public static func build(_ request: CurlRequest, includeSensitive: Bool = false) -> String {
        makeExport(request, includeSensitive: includeSensitive).command
    }

    public static func makeExport(
        _ request: CurlRequest,
        includeSensitive: Bool = false,
        bodyFileName: String = CurlBuilder.defaultBodyFileName
    ) -> CurlExport {
        let url = includeSensitive ? request.url : Masking.maskQuery(in: request.url)
        var parts: [String] = ["curl", "-X", quote(request.method), quote(url)]
        var hasAcceptEncoding = false
        var contentType: String?

        for header in request.headers {
            let lower = header.name.lowercased()
            guard !hopHeaders.contains(lower) else { continue }
            var value = header.value
            if !includeSensitive && Masking.isSensitiveHeader(header.name) {
                value = Masking.maskedValue(value)
            }
            if lower == "accept-encoding" { hasAcceptEncoding = true }
            if lower == "content-type" { contentType = header.value }
            parts.append("-H")
            parts.append(quote("\(header.name): \(value)"))
        }

        if hasAcceptEncoding { parts.append("--compressed") }

        var export = CurlExport(command: "")
        if let body = request.body, !body.isEmpty {
            let data = includeSensitive ? body : Masking.maskBody(body, contentType: contentType)
            parts.append("--data-binary")
            if let text = shellSafeText(data) {
                parts.append(quote(text))
            } else {
                parts.append(quote("@" + bodyFileName))
                export.bodyFileName = bodyFileName
                export.bodyFileData = data
            }
        }
        export.command = parts.joined(separator: " ")
        return export
    }

    /// POSIX single-quote escaping: `'` becomes `'\''`.
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The body as text when it can sit inside single quotes unchanged: valid
    /// UTF-8 with no control characters other than tab, CR and LF.
    public static func shellSafeText(_ data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let hasControl = text.unicodeScalars.contains { scalar in
            (scalar.value < 0x20 && scalar != "\t" && scalar != "\n" && scalar != "\r") || scalar.value == 0x7F
        }
        return hasControl ? nil : text
    }
}
