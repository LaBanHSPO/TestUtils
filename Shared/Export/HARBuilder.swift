import Foundation

/// HAR 1.2 export. A body is text when it is valid UTF-8, base64 otherwise
/// (`encoding: "base64"` on both `postData` and `content`; on `postData` this
/// is a documented extension, explained in its `comment`). Truncated captures
/// carry a `comment` so a reader knows the payload is short.
///
/// Masked by default: credential headers, token-like query parameters, and
/// secret-looking JSON / form fields are replaced unless `includeSensitive`.
public enum HARBuilder {
    public static let creatorName = "TestKit"
    public static let creatorVersion = "0.1.0"

    static let base64Comment = "base64-encoded binary body"
    static let truncatedComment = "truncated"

    public static func build(
        sessions: [CapturedSession],
        includeSensitive: Bool = false,
        requestBody: (CapturedSession) -> Data? = { _ in nil },
        responseBody: (CapturedSession) -> Data? = { _ in nil }
    ) throws -> Data {
        let entries = sessions.map { session in
            entry(
                session: session,
                requestBody: requestBody(session),
                responseBody: responseBody(session),
                includeSensitive: includeSensitive
            )
        }
        let log: [String: Any] = [
            "version": "1.2",
            "creator": creator,
            "entries": entries
        ]
        return try JSONSerialization.data(withJSONObject: ["log": log], options: [.prettyPrinted, .sortedKeys])
    }

    static var creator: [String: String] {
        ["name": creatorName, "version": creatorVersion]
    }

    public static func entry(
        session: CapturedSession,
        requestBody: Data?,
        responseBody: Data?,
        includeSensitive: Bool = false
    ) -> [String: Any] {
        let requestHeaders = includeSensitive ? session.requestHeaders : Masking.maskedHeaders(session.requestHeaders)
        let responseHeaders = includeSensitive ? session.responseHeaders : Masking.maskedHeaders(session.responseHeaders)
        let url = includeSensitive ? session.urlString : Masking.maskQuery(in: session.urlString)

        var request: [String: Any] = [
            "method": session.method,
            "url": url,
            "httpVersion": "HTTP/1.1",
            "cookies": [],
            "headers": headers(requestHeaders),
            "queryString": queryPairs(url),
            "headersSize": -1,
            "bodySize": requestBody?.count ?? 0
        ]
        if let requestBody, !requestBody.isEmpty {
            let mimeType = header("content-type", in: session.requestHeaders) ?? "application/octet-stream"
            let body = includeSensitive ? requestBody : Masking.maskBody(requestBody, contentType: mimeType)
            var postData: [String: Any] = ["mimeType": mimeType]
            var comments: [String] = []
            if let text = String(data: body, encoding: .utf8) {
                postData["text"] = text
            } else {
                postData["text"] = body.base64EncodedString()
                postData["encoding"] = "base64"
                comments.append(base64Comment)
            }
            if session.requestTruncated { comments.append(truncatedComment) }
            if !comments.isEmpty { postData["comment"] = comments.joined(separator: "; ") }
            request["postData"] = postData
        }

        let responseBodyContent = content(
            body: responseBody,
            headers: session.responseHeaders,
            truncated: session.responseTruncated,
            includeSensitive: includeSensitive
        )
        let response: [String: Any] = [
            "status": session.status,
            "statusText": "",
            "httpVersion": "HTTP/1.1",
            "cookies": [],
            "headers": headers(responseHeaders),
            "content": responseBodyContent,
            "redirectURL": header("location", in: responseHeaders).map {
                includeSensitive ? $0 : Masking.maskQuery(in: $0)
            } ?? "",
            "headersSize": -1,
            "bodySize": session.responseBytes > 0 ? session.responseBytes : (responseBody?.count ?? 0)
        ]

        let wait = max(0, session.timings.ttfbMs)
        let receive = max(0, session.timings.totalMs - wait)
        let timings: [String: Any] = [
            "blocked": 0,
            "dns": 0,
            "connect": session.timings.connectMs,
            "send": 0,
            "wait": wait,
            "receive": receive,
            "ssl": session.timings.tlsMs
        ]

        return [
            "startedDateTime": ISO8601DateFormatter().string(from: session.startedAt),
            "time": session.timings.totalMs,
            "request": request,
            "response": response,
            "cache": [:],
            "timings": timings
        ]
    }

    private static func content(
        body: Data?,
        headers: [CapturedHeader],
        truncated: Bool,
        includeSensitive: Bool
    ) -> [String: Any] {
        let mimeType = header("content-type", in: headers) ?? "application/octet-stream"
        var result: [String: Any] = [
            "size": body?.count ?? 0,
            "mimeType": mimeType
        ]
        if let body, !body.isEmpty {
            let data = includeSensitive ? body : Masking.maskBody(body, contentType: mimeType)
            if let text = String(data: data, encoding: .utf8) {
                result["text"] = text
            } else {
                result["text"] = data.base64EncodedString()
                result["encoding"] = "base64"
            }
        }
        if truncated { result["comment"] = truncatedComment }
        return result
    }

    private static func headers(_ headers: [CapturedHeader]) -> [[String: String]] {
        headers.map { ["name": $0.name, "value": $0.value] }
    }

    private static func header(_ name: String, in headers: [CapturedHeader]) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    private static func queryPairs(_ url: String) -> [[String: String]] {
        guard let mark = url.firstIndex(of: "?") else { return [] }
        var query = url[url.index(after: mark)...]
        if let hash = query.firstIndex(of: "#") { query = query[..<hash] }
        return query.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return [
                "name": String(parts.first ?? ""),
                "value": parts.count > 1 ? String(parts[1]) : ""
            ]
        }
    }
}

/// Streams a HAR 1.2 file entry by entry, so exporting thousands of sessions
/// never holds more than one entry in memory. Call `finish()` to close the
/// JSON; a writer that is dropped without `finish()` leaves an incomplete file
/// the caller must delete.
public final class HARStreamWriter {
    public let url: URL
    private let handle: FileHandle
    private var count = 0
    private var isFinished = false
    private var isClosed = false

    public init(url: URL) throws {
        self.url = url
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: url)
        guard fileManager.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
        let creator = try JSONSerialization.data(withJSONObject: HARBuilder.creator, options: [.sortedKeys])
        try write(Data(#"{"log":{"version":"1.2","creator":"#.utf8) + creator + Data(#","entries":["#.utf8))
    }

    deinit {
        if !isClosed { try? handle.close() }
    }

    /// Number of entries written so far.
    public var entryCount: Int { count }

    public func append(_ entry: [String: Any]) throws {
        guard !isFinished else { throw CocoaError(.fileWriteUnknown) }
        let data = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
        if count > 0 { try write(Data(",\n".utf8)) }
        try write(data)
        count += 1
    }

    public func finish() throws {
        guard !isFinished else { return }
        isFinished = true
        try write(Data("]}}\n".utf8))
        try handle.synchronize()
        isClosed = true
        try handle.close()
    }

    private func write(_ data: Data) throws {
        try handle.write(contentsOf: data)
    }
}
