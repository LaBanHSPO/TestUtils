import Foundation
import XCTest
import TestKitShared

final class JSONPathTests: XCTestCase {
    private func object(_ json: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
    }

    private func json(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    func testSetNestedKey() throws {
        let updated = try JSONPath.set(object(#"{"a":{"b":1}}"#), at: "$.a.b", value: 2)
        XCTAssertEqual(try json(updated), #"{"a":{"b":2}}"#)
    }

    func testSetArrayElement() throws {
        let updated = try JSONPath.set(
            object(#"{"data":{"items":[{"price":10},{"price":20}]}}"#),
            at: "$.data.items[0].price",
            value: 0
        )
        XCTAssertEqual(try json(updated), #"{"data":{"items":[{"price":0},{"price":20}]}}"#)
    }

    func testSetQuotedKey() throws {
        let updated = try JSONPath.set(object(#"{"a-b":1}"#), at: "$['a-b']", value: 3)
        XCTAssertEqual(try json(updated), #"{"a-b":3}"#)
    }

    func testDeleteNestedKey() throws {
        let updated = try JSONPath.delete(object(#"{"a":{"b":1,"c":2}}"#), at: "$.a.b")
        XCTAssertEqual(try json(updated), #"{"a":{"c":2}}"#)
    }

    func testDeleteArrayElement() throws {
        let updated = try JSONPath.delete(object(#"{"items":[1,2,3]}"#), at: "$.items[1]")
        XCTAssertEqual(try json(updated), #"{"items":[1,3]}"#)
    }

    func testInvalidSyntaxIsRejected() {
        XCTAssertThrowsError(try JSONPath.parse("a.b"))
        XCTAssertThrowsError(try JSONPath.parse("$.a[abc]"))
        XCTAssertThrowsError(try JSONPath.parse("$.a["))
    }
}

final class RuleEngineTests: XCTestCase {
    private func context(
        host: String = "api.example.com",
        path: String = "/v1/items",
        method: String = "GET",
        headers: [CapturedHeader] = [],
        body: Data? = nil,
        query: [(name: String, value: String)] = []
    ) -> RuleContext {
        RuleContext(
            scheme: "https",
            host: host,
            port: 443,
            path: path,
            queryItems: query,
            method: method,
            headers: headers,
            body: body
        )
    }

    func testHostExactAndWildcardMatching() {
        let exact = Rule(name: "exact", match: RuleMatch(host: "api.example.com"))
        XCTAssertTrue(RuleEngine.match(exact, context: context()))
        XCTAssertFalse(RuleEngine.match(exact, context: context(host: "www.api.example.com")))

        let wildcard = Rule(name: "wild", match: RuleMatch(host: "*.example.com"))
        XCTAssertTrue(RuleEngine.match(wildcard, context: context(host: "www.example.com")))
        XCTAssertFalse(RuleEngine.match(wildcard, context: context(host: "example.com")))
    }

    func testPathExactPrefixRegexMethodQueryHeaderBody() {
        XCTAssertTrue(RuleEngine.match(
            Rule(name: "p", match: RuleMatch(path: PathMatch(kind: .prefix, value: "/v1"))),
            context: context()
        ))
        XCTAssertTrue(RuleEngine.match(
            Rule(name: "re", match: RuleMatch(path: PathMatch(kind: .regex, value: #"/items/(\d+)$"#))),
            context: context(path: "/items/42")
        ))
        XCTAssertFalse(RuleEngine.match(
            Rule(name: "badre", match: RuleMatch(path: PathMatch(kind: .regex, value: "["))),
            context: context()
        ))
        XCTAssertTrue(RuleEngine.match(
            Rule(name: "m", match: RuleMatch(method: "get")),
            context: context()
        ))
        XCTAssertTrue(RuleEngine.match(
            Rule(name: "q", match: RuleMatch(queryName: "page", queryValue: "2")),
            context: context(query: [("page", "2"), ("q", "x")])
        ))
        XCTAssertTrue(RuleEngine.match(
            Rule(name: "h", match: RuleMatch(headerName: "X-Test", headerValueContains: "yes")),
            context: context(headers: [CapturedHeader(name: "x-test", value: "YES please")])
        ))
        XCTAssertTrue(RuleEngine.match(
            Rule(name: "b", match: RuleMatch(bodyContains: "needle")),
            context: context(body: Data("a needle here".utf8))
        ))
    }

    func testAllMatchingRulesApplyInOrder() {
        let first = Rule(
            name: "first",
            match: RuleMatch(host: "api.example.com"),
            responseActions: [.setStatus(201)]
        )
        let second = Rule(
            name: "second",
            match: RuleMatch(path: PathMatch(kind: .prefix, value: "/v1")),
            responseActions: [.addHeader("X-Second", "1")]
        )
        let result = RuleEngine.applyResponse(
            rules: [first, second],
            context: context(),
            status: 200,
            headers: [],
            body: Data(),
            bodyLimit: 1024
        )
        XCTAssertEqual(result.status, 201)
        XCTAssertEqual(result.headers, [CapturedHeader(name: "X-Second", value: "1")])
        XCTAssertEqual(result.matchedRuleIDs, [first.id, second.id])
        XCTAssertTrue(result.hasRewrite)
    }

    func testJSONSetResponseAction() {
        let rule = Rule(
            name: "price",
            match: RuleMatch(host: "api.example.com"),
            responseActions: [.jsonSet("$.data.items[0].price", "0")]
        )
        let body = Data(#"{"data":{"items":[{"price":10}]}}"#.utf8)
        let result = RuleEngine.applyResponse(
            rules: [rule],
            context: context(),
            status: 200,
            headers: [CapturedHeader(name: "Content-Length", value: "\(body.count)")],
            body: body,
            bodyLimit: 1024
        )
        XCTAssertEqual(
            String(decoding: result.body, as: UTF8.self),
            #"{"data":{"items":[{"price":0}]}}"#
        )
        XCTAssertEqual(
            result.headers.first { $0.name == "Content-Length" }?.value,
            "\(result.body.count)"
        )
    }

    func testHeaderActionsAreCaseInsensitive() {
        var headers = [CapturedHeader(name: "X-Token", value: "a")]
        HTTPMessageEditor.replaceHeader(name: "x-token", value: "b", in: &headers)
        XCTAssertEqual(headers, [CapturedHeader(name: "X-Token", value: "b")])
        HTTPMessageEditor.removeHeader(name: "X-TOKEN", from: &headers)
        XCTAssertTrue(headers.isEmpty)
    }

    func testBodyEditRemovesEncodingAndTransferEncoding() {
        var headers = [
            CapturedHeader(name: "Transfer-Encoding", value: "chunked"),
            CapturedHeader(name: "Content-Encoding", value: "gzip"),
            CapturedHeader(name: "Content-Length", value: "500")
        ]
        HTTPMessageEditor.applyBody(Data("abc".utf8), to: &headers)
        XCTAssertEqual(headers, [CapturedHeader(name: "Content-Length", value: "3")])
    }

    func testRegexReplaceWithCaptureGroup() throws {
        let result = try HTTPMessageEditor.replaceRegex(
            in: #"{"id":"42"}"#,
            pattern: #""id":"(\d+)""#,
            replacement: #""id":"0$1""#
        )
        XCTAssertEqual(result, #"{"id":"042"}"#)
    }

    func testOversizedBodySkipsBodyAction() {
        let rule = Rule(
            name: "large",
            requestActions: [.replaceBody("new")]
        )
        let body = Data(repeating: 0x41, count: 20)
        let result = RuleEngine.applyRequest(
            rules: [rule],
            context: context(method: "POST", body: body),
            bodyLimit: 10
        )
        XCTAssertEqual(result.context.body, body)
        XCTAssertEqual(result.skippedBodyReason, "tooLarge")
        XCTAssertFalse(result.hasRewrite)
    }

    func testMapLocalAndBlockShortCircuit() {
        let map = Rule(name: "map", requestActions: [.mapLocal(file: "fixture.json")])
        let result = RuleEngine.applyRequest(rules: [map], context: context(), bodyLimit: 1024)
        XCTAssertEqual(result.mapLocal?.file, "fixture.json")

        let block = Rule(name: "block", requestActions: [.block(status: 403, dropConnection: false)])
        let blocked = RuleEngine.applyRequest(rules: [block], context: context(), bodyLimit: 1024)
        XCTAssertEqual(blocked.block?.status, 403)
        XCTAssertEqual(blocked.block?.dropConnection, false)
    }

    func testBodyContainsRequiresRequestBuffer() {
        let rule = Rule(name: "contains", match: RuleMatch(bodyContains: "x"))
        XCTAssertTrue(RuleEngine.needsRequestBodyBuffer(rules: [rule], context: context()))
        let pathOnly = Rule(name: "path", match: RuleMatch(path: PathMatch(kind: .prefix, value: "/v1")))
        XCTAssertFalse(RuleEngine.needsRequestBodyBuffer(rules: [pathOnly], context: context()))
    }
}
