import Foundation
import XCTest
import TestKitShared

final class ExportTests: XCTestCase {
    private let session = CapturedSession(
        id: "s1",
        startedAt: Date(timeIntervalSince1970: 1_700_000_000),
        durationMs: 120,
        scheme: "https",
        method: "POST",
        host: "api.example.com",
        port: 443,
        path: "/v1/items?id=7",
        status: 200,
        requestBytes: 10,
        responseBytes: 20,
        state: .decrypted,
        requestHeaders: [
            CapturedHeader(name: "Content-Type", value: "application/json"),
            CapturedHeader(name: "Authorization", value: "Bearer secret-token"),
            CapturedHeader(name: "Accept-Encoding", value: "gzip"),
            CapturedHeader(name: "Proxy-Connection", value: "keep-alive")
        ],
        responseHeaders: [
            CapturedHeader(name: "Content-Type", value: "application/json")
        ],
        timings: SessionTimings(connectMs: 10, tlsMs: 20, ttfbMs: 50, totalMs: 120)
    )

    func testCurlDropsHopHeadersAndMasksSecrets() {
        let command = CurlBuilder.build(
            CurlRequest(
                method: "POST",
                url: session.urlString,
                headers: session.requestHeaders,
                body: Data(#"{"password":"p"}"#.utf8)
            )
        )
        XCTAssertTrue(command.hasPrefix("curl -X 'POST' 'https://api.example.com/v1/items?id=7'"))
        XCTAssertTrue(command.contains("--compressed"))
        XCTAssertFalse(command.lowercased().contains("proxy-connection"))
        XCTAssertFalse(command.contains("secret-token"))
        XCTAssertFalse(command.contains(#""password":"p""#))
    }

    func testCurlEscapesSingleQuotes() {
        let command = CurlBuilder.build(
            CurlRequest(
                method: "POST",
                url: "https://example.com/a'b",
                headers: [CapturedHeader(name: "X-Test", value: "a'b")],
                body: Data("it's body".utf8)
            ),
            includeSensitive: true
        )
        XCTAssertTrue(command.contains(#"'https://example.com/a'\''b'"#))
        XCTAssertTrue(command.contains(#"'X-Test: a'\''b'"#))
        XCTAssertTrue(command.contains(#"'it'\''s body'"#))
    }

    func testHARHasRequiredStructure() throws {
        let data = try HARBuilder.build(
            sessions: [session],
            requestBody: { _ in Data(#"{"id":7}"#.utf8) },
            responseBody: { _ in Data(#"{"ok":true}"#.utf8) }
        )
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let log = try XCTUnwrap(object["log"] as? [String: Any])
        XCTAssertEqual(log["version"] as? String, "1.2")
        let entries = try XCTUnwrap(log["entries"] as? [[String: Any]])
        let entry = try XCTUnwrap(entries.first)
        XCTAssertNotNil(entry["startedDateTime"])
        XCTAssertNotNil(entry["request"])
        XCTAssertNotNil(entry["response"])
        XCTAssertNotNil(entry["timings"])
        let request = try XCTUnwrap(entry["request"] as? [String: Any])
        let query = try XCTUnwrap(request["queryString"] as? [[String: String]])
        XCTAssertEqual(query.first?["name"], "id")
        XCTAssertEqual(query.first?["value"], "7")
        let response = try XCTUnwrap(entry["response"] as? [String: Any])
        let content = try XCTUnwrap(response["content"] as? [String: Any])
        XCTAssertEqual(content["text"] as? String, #"{"ok":true}"#)
    }

    func testHARBase64ForBinaryAndTruncationComment() throws {
        var binary = session
        binary.responseTruncated = true
        let data = try HARBuilder.build(
            sessions: [binary],
            responseBody: { _ in Data([0xFF, 0x00, 0x01]) }
        )
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let log = try XCTUnwrap(object["log"] as? [String: Any])
        let entries = try XCTUnwrap(log["entries"] as? [[String: Any]])
        let response = try XCTUnwrap(entries.first?["response"] as? [String: Any])
        let content = try XCTUnwrap(response["content"] as? [String: Any])
        XCTAssertEqual(content["encoding"] as? String, "base64")
        XCTAssertEqual(content["comment"] as? String, "truncated")
    }

    // MARK: - cURL quoting

    func testCurlQuotesMethod() {
        let command = CurlBuilder.build(CurlRequest(method: "PATCH;rm", url: "https://e.com/"))
        XCTAssertTrue(command.hasPrefix("curl -X 'PATCH;rm' 'https://e.com/'"))
    }

    func testCurlKeepsNewlinesDollarAndUnicodeInsideSingleQuotes() throws {
        let body = "line1\nline2 $HOME `id` $(whoami) \\ \"q\" xin chào 🚀"
        let export = CurlBuilder.makeExport(
            CurlRequest(method: "POST", url: "https://e.com/p?q=$x", body: Data(body.utf8)),
            includeSensitive: true
        )
        XCTAssertFalse(export.hasBodyFile)
        XCTAssertTrue(export.command.contains("'" + body + "'"))
        XCTAssertTrue(export.command.contains("'https://e.com/p?q=$x'"))
        try assertShellSyntaxValid(export.command)
    }

    func testCurlBinaryBodyWithNULGoesToSiblingFile() throws {
        let bytes = Data([0x00, 0xFF, 0x27, 0x0A, 0x41])
        let export = CurlBuilder.makeExport(
            CurlRequest(method: "PUT", url: "https://e.com/upload", body: bytes),
            includeSensitive: true,
            bodyFileName: "body file's.bin"
        )
        XCTAssertTrue(export.hasBodyFile)
        XCTAssertEqual(export.bodyFileData, bytes)
        XCTAssertTrue(export.command.hasSuffix("--data-binary '@body file'\\''s.bin'"))
        XCTAssertFalse(export.command.contains("\u{0}"))
        try assertShellSyntaxValid(export.command)
    }

    func testShellSyntaxCheckerRejectsBrokenQuoting() throws {
        guard let status = ShellSyntaxChecker.check("curl 'unterminated") else {
            throw XCTSkip("Spawning /bin/sh is not available in this environment")
        }
        XCTAssertNotEqual(status, 0)
    }

    func testCurlControlCharacterTextIsTreatedAsBinary() {
        let export = CurlBuilder.makeExport(
            CurlRequest(method: "POST", url: "https://e.com/", body: Data("a\u{1B}[31mb".utf8))
        )
        XCTAssertEqual(export.bodyFileName, CurlBuilder.defaultBodyFileName)
    }

    func testCurlMasksQueryAndFormBodyUnlessIncluded() throws {
        let request = CurlRequest(
            method: "POST",
            url: "https://e.com/login?Access_Token=abc123&page=2",
            headers: [CapturedHeader(name: "Content-Type", value: "application/x-www-form-urlencoded")],
            body: Data("user=bob&password=hunter2".utf8)
        )
        let masked = CurlBuilder.build(request)
        XCTAssertFalse(masked.contains("abc123"))
        XCTAssertFalse(masked.contains("hunter2"))
        XCTAssertTrue(masked.contains("page=2"))
        XCTAssertTrue(masked.contains("user=bob"))

        let full = CurlBuilder.build(request, includeSensitive: true)
        XCTAssertTrue(full.contains("Access_Token=abc123"))
        XCTAssertTrue(full.contains("password=hunter2"))
        try assertShellSyntaxValid(full)
    }

    func testCurlIncludeSensitiveKeepsAuthorization() {
        let command = CurlBuilder.build(
            CurlRequest(method: "GET", url: session.urlString, headers: session.requestHeaders),
            includeSensitive: true
        )
        XCTAssertTrue(command.contains("'Authorization: Bearer secret-token'"))
    }

    // MARK: - HAR masking and encoding

    private func harEntry(_ data: Data) throws -> [String: Any] {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let log = try XCTUnwrap(object["log"] as? [String: Any])
        let entries = try XCTUnwrap(log["entries"] as? [[String: Any]])
        return try XCTUnwrap(entries.first)
    }

    func testHARMasksByDefault() throws {
        var masked = session
        masked.path = "/v1/items?id=7&token=tok-123"
        masked.responseHeaders.append(CapturedHeader(name: "Set-Cookie", value: "sid=cookie-secret"))
        let data = try HARBuilder.build(
            sessions: [masked],
            requestBody: { _ in Data(#"{"password":"p4ss","name":"n"}"#.utf8) },
            responseBody: { _ in Data(#"{"access_token":"resp-secret"}"#.utf8) }
        )
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["secret-token", "tok-123", "p4ss", "cookie-secret", "resp-secret"] {
            XCTAssertFalse(text.contains(secret), "\(secret) leaked")
        }
        let entry = try harEntry(data)
        let request = try XCTUnwrap(entry["request"] as? [String: Any])
        let query = try XCTUnwrap(request["queryString"] as? [[String: String]])
        XCTAssertEqual(query.first { $0["name"] == "id" }?["value"], "7")
        XCTAssertEqual(query.first { $0["name"] == "token" }?["value"], Masking.maskedPlaceholder)
    }

    func testHARIncludeSensitiveKeepsValues() throws {
        let data = try HARBuilder.build(
            sessions: [session],
            includeSensitive: true,
            requestBody: { _ in Data(#"{"password":"p4ss"}"#.utf8) }
        )
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("secret-token"))
        XCTAssertTrue(text.contains("p4ss"))
    }

    func testHARBinaryRequestBodyIsBase64Labelled() throws {
        var truncated = session
        truncated.requestTruncated = true
        let data = try HARBuilder.build(
            sessions: [truncated],
            requestBody: { _ in Data([0xFF, 0x00, 0x10]) }
        )
        let request = try XCTUnwrap(try harEntry(data)["request"] as? [String: Any])
        let postData = try XCTUnwrap(request["postData"] as? [String: Any])
        XCTAssertEqual(postData["encoding"] as? String, "base64")
        XCTAssertEqual(postData["text"] as? String, Data([0xFF, 0x00, 0x10]).base64EncodedString())
        let comment = try XCTUnwrap(postData["comment"] as? String)
        XCTAssertTrue(comment.contains("base64"))
        XCTAssertTrue(comment.contains("truncated"))
    }

    func testHARStreamWriterProducesValidHARSubset() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString).har")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try HARStreamWriter(url: url)
        for index in 0..<3 {
            var item = session
            item.id = "s\(index)"
            try writer.append(HARBuilder.entry(session: item, requestBody: nil, responseBody: Data("ok".utf8)))
        }
        try writer.finish()
        XCTAssertThrowsError(try writer.append([:]))

        let data = try Data(contentsOf: url)
        try assertHARSubset(data, expectedEntries: 3)
    }

    func testEmptyHARStreamIsValidJSON() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID().uuidString).har")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try HARStreamWriter(url: url)
        try writer.finish()
        try assertHARSubset(try Data(contentsOf: url), expectedEntries: 0)
    }

    /// Required keys and types from the HAR 1.2 spec (a schema subset).
    private func assertHARSubset(_ data: Data, expectedEntries: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], file: file, line: line)
        let log = try XCTUnwrap(object["log"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(log["version"] as? String, "1.2", file: file, line: line)
        let creator = try XCTUnwrap(log["creator"] as? [String: Any], file: file, line: line)
        XCTAssertNotNil(creator["name"] as? String, file: file, line: line)
        XCTAssertNotNil(creator["version"] as? String, file: file, line: line)
        let entries = try XCTUnwrap(log["entries"] as? [[String: Any]], file: file, line: line)
        XCTAssertEqual(entries.count, expectedEntries, file: file, line: line)
        for entry in entries {
            XCTAssertNotNil(entry["startedDateTime"] as? String, file: file, line: line)
            XCTAssertNotNil(entry["time"] as? NSNumber, file: file, line: line)
            XCTAssertNotNil(entry["cache"] as? [String: Any], file: file, line: line)
            let request = try XCTUnwrap(entry["request"] as? [String: Any], file: file, line: line)
            for key in ["method", "url", "httpVersion"] {
                XCTAssertNotNil(request[key] as? String, "request.\(key)", file: file, line: line)
            }
            for key in ["cookies", "headers", "queryString"] {
                XCTAssertNotNil(request[key] as? [Any], "request.\(key)", file: file, line: line)
            }
            XCTAssertNotNil(request["headersSize"] as? NSNumber, file: file, line: line)
            XCTAssertNotNil(request["bodySize"] as? NSNumber, file: file, line: line)
            let response = try XCTUnwrap(entry["response"] as? [String: Any], file: file, line: line)
            XCTAssertNotNil(response["status"] as? NSNumber, file: file, line: line)
            XCTAssertNotNil(response["statusText"] as? String, file: file, line: line)
            XCTAssertNotNil(response["redirectURL"] as? String, file: file, line: line)
            let content = try XCTUnwrap(response["content"] as? [String: Any], file: file, line: line)
            XCTAssertNotNil(content["size"] as? NSNumber, file: file, line: line)
            XCTAssertNotNil(content["mimeType"] as? String, file: file, line: line)
            let timings = try XCTUnwrap(entry["timings"] as? [String: Any], file: file, line: line)
            for key in ["send", "wait", "receive"] {
                XCTAssertNotNil(timings[key] as? NSNumber, "timings.\(key)", file: file, line: line)
            }
        }
    }

    /// Runs `/bin/sh -n` on the command. Skipped where spawning a process is
    /// impossible (a physical device); the Simulator runs on the Mac host.
    private func assertShellSyntaxValid(_ command: String, file: StaticString = #filePath, line: UInt = #line) throws {
        guard let status = ShellSyntaxChecker.check(command) else {
            throw XCTSkip("Spawning /bin/sh is not available in this environment")
        }
        XCTAssertEqual(status, 0, "sh -n rejected: \(command)", file: file, line: line)
    }
}
