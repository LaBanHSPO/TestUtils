import Foundation
import NIOHTTP1
import XCTest
import TestKitShared
import TunnelCore
@testable import ProxyCore

final class RuleSafetyTests: XCTestCase {
    private func context(path: String = "/v1", query: [(name: String, value: String)] = []) -> RuleContext {
        RuleContext(scheme: "https", host: "api.example.com", port: 443, path: path, queryItems: query, method: "GET")
    }

    func testStoredValuesAreClampedSoTheyCannotTrap() {
        let block = Rule(name: "b", requestActions: [.block(status: -5)])
        XCTAssertEqual(RuleEngine.applyRequest(rules: [block], context: context(), bodyLimit: 0).block?.status, 100)

        let bigBlock = Rule(name: "b2", responseActions: [.block(status: 70_000)])
        let blocked = RuleEngine.applyResponse(
            rules: [bigBlock], context: context(), status: 200, headers: [], body: Data(), bodyLimit: 0
        )
        XCTAssertEqual(blocked.block?.status, 599)

        let map = Rule(name: "m", requestActions: [.mapLocal(file: "f.json", status: -1)])
        XCTAssertEqual(RuleEngine.applyRequest(rules: [map], context: context(), bodyLimit: 0).mapLocal?.status, 100)

        let delays = Rule(name: "d", requestActions: [.delay(ms: Int.max), .delay(ms: Int.max), .delay(ms: -10)])
        XCTAssertEqual(RuleEngine.applyRequest(rules: [delays], context: context(), bodyLimit: 0).delayMs, 60_000)

        let negative = Rule(name: "n", responseActions: [.delay(ms: -100)])
        XCTAssertEqual(
            RuleEngine.applyResponse(
                rules: [negative], context: context(), status: 200, headers: [], body: Data(), bodyLimit: 0
            ).delayMs,
            0
        )

        let badStatus = Rule(name: "s", responseActions: [.setStatus(-1)])
        let status = RuleEngine.applyResponse(
            rules: [badStatus], context: context(), status: 200, headers: [], body: Data(), bodyLimit: 0
        )
        XCTAssertEqual(status.status, 200, "an invalid setStatus is ignored")
    }

    func testValidatorReportsErrorKeys() {
        XCTAssertEqual(RuleValidator.errors(for: Rule(name: "ok", responseActions: [.setStatus(404), .delay(ms: 500)])), [])
        XCTAssertEqual(
            RuleValidator.errors(for: Rule(name: "re", match: RuleMatch(path: PathMatch(kind: .regex, value: "(")))),
            ["rule.error.invalidRegex"]
        )
        XCTAssertEqual(
            RuleValidator.errors(for: Rule(name: "body", responseActions: [.regexReplace("[", "x")])),
            [RuleValidator.ErrorKey.invalidRegex]
        )
        XCTAssertEqual(
            RuleValidator.errors(for: Rule(name: "status", responseActions: [.setStatus(42), .block(status: 600)])),
            ["rule.error.statusRange"]
        )
        XCTAssertEqual(
            RuleValidator.errors(for: Rule(name: "status", responseActions: [RuleAction(kind: .setStatus)])),
            ["rule.error.statusRange"]
        )
        XCTAssertEqual(
            RuleValidator.errors(for: Rule(name: "delay", requestActions: [.delay(ms: 60_001)])),
            ["rule.error.delayRange"]
        )
        XCTAssertEqual(
            RuleValidator.errors(for: Rule(
                name: "all",
                match: RuleMatch(path: PathMatch(kind: .regex, value: "[")),
                requestActions: [.delay(ms: -1)],
                responseActions: [.setStatus(1_000)]
            )),
            ["rule.error.invalidRegex", "rule.error.delayRange", "rule.error.statusRange"]
        )
    }

    func testRegexIsCompiledOncePerPattern() {
        let cache = RegexCache()
        let first = cache.expression(for: #"/items/\d+"#)
        let second = cache.expression(for: #"/items/\d+"#)
        XCTAssertNotNil(first)
        XCTAssertTrue(first === second, "the cached instance is reused")
        XCTAssertNil(cache.expression(for: "("), "an invalid pattern stays a non-match")
        XCTAssertNil(cache.expression(for: "("))
        XCTAssertEqual(cache.count, 2)
        cache.removeAll()
        XCTAssertEqual(cache.count, 0)

        let rule = Rule(name: "bad", match: RuleMatch(path: PathMatch(kind: .regex, value: "(")))
        XCTAssertFalse(RuleEngine.match(rule, context: context()))
    }

    func testRulesReloadClearsTheSharedRegexCache() {
        _ = RegexCache.shared.expression(for: "reload-[a-z]+")
        XCTAssertGreaterThan(RegexCache.shared.count, 0)
        let runtime = ProxyRuntime(matchTable: MatchTable(entries: []), settings: InspectSettings(), recorder: nil)
        runtime.update(matchTable: MatchTable(entries: []), settings: InspectSettings(), rules: [])
        XCTAssertEqual(RegexCache.shared.count, 0)
    }

    func testMapRemotePathKeepsOrReplacesQuery() {
        let original = context(path: "/old", query: [(name: "q", value: "a&b")])
        let keep = Rule(name: "k", requestActions: [.mapRemote(path: "/new")])
        let kept = RuleEngine.applyRequest(rules: [keep], context: original, bodyLimit: 0).context
        XCTAssertEqual(kept.path, "/new")
        XCTAssertTrue(kept.hasSameQuery(as: original))

        let replace = Rule(name: "r", requestActions: [.mapRemote(path: "/new?x=1&y=a%26b")])
        let replaced = RuleEngine.applyRequest(rules: [replace], context: original, bodyLimit: 0).context
        XCTAssertEqual(replaced.path, "/new")
        XCTAssertEqual(replaced.queryItems.map(\.name), ["x", "y"])
        XCTAssertEqual(replaced.queryItems.map(\.value), ["1", "a&b"])
    }

    func testOnlyBodyNeedsBufferTheResponse() {
        let headerOnly = Rule(name: "h", responseActions: [.addHeader("X", "1"), .setStatus(201), .delay(ms: 10)])
        XCTAssertFalse(RuleEngine.needsResponseBodyBuffer(rules: [headerOnly], context: context(), status: 200, headers: []))

        let bodyEdit = Rule(name: "b", responseActions: [.jsonSet("$.a", "1")])
        XCTAssertTrue(RuleEngine.needsResponseBodyBuffer(rules: [bodyEdit], context: context(), status: 200, headers: []))

        let bodyCondition = Rule(name: "c", match: RuleMatch(bodyContains: "x"), responseActions: [.addHeader("X", "1")])
        XCTAssertTrue(RuleEngine.needsResponseBodyBuffer(rules: [bodyCondition], context: context(), status: 200, headers: []))

        let other = Rule(name: "o", match: RuleMatch(host: "other.test"), responseActions: [.replaceBody("x")])
        XCTAssertFalse(RuleEngine.needsResponseBodyBuffer(rules: [other], context: context(), status: 200, headers: []))
    }

    func testResponseHeadAppliesHeadersButNotBody() {
        let rule = Rule(name: "mixed", responseActions: [.replaceBody("new"), .addHeader("X-Kept", "1"), .setStatus(202)])
        let conditional = Rule(name: "cond", match: RuleMatch(bodyContains: "x"), responseActions: [.addHeader("X-No", "1")])
        let result = RuleEngine.applyResponseHead(
            rules: [rule, conditional],
            context: context(),
            status: 200,
            headers: [CapturedHeader(name: "Content-Length", value: "10")]
        )
        XCTAssertEqual(result.status, 202)
        XCTAssertTrue(result.headers.contains(CapturedHeader(name: "X-Kept", value: "1")))
        XCTAssertFalse(result.headers.contains { $0.name == "X-No" })
        XCTAssertTrue(result.headers.contains(CapturedHeader(name: "Content-Length", value: "10")), "framing untouched")
        XCTAssertNil(result.skippedBodyReason)
    }

    func testParseQueryDecodesReservedEscapes() {
        let items = RuleContext.parseQuery("q=a%26b&s=%2B&plus=a+b&empty")
        XCTAssertEqual(items.map(\.name), ["q", "s", "plus", "empty"])
        XCTAssertEqual(items.map(\.value), ["a&b", "+", "a b", ""])
    }
}

final class MITMRequestURITests: XCTestCase {
    private let rawURI = "/search?q=a%26b&s=%2B&p=%2F%3D"
    private let rawQuery = "q=a%26b&s=%2B&p=%2F%3D"

    private var initial: RuleContext {
        RuleContext(
            scheme: "https",
            host: "h.test",
            port: 443,
            path: "/search",
            queryItems: RuleContext.parseQuery(rawQuery),
            method: "GET"
        )
    }

    func testUnchangedRequestKeepsRawURI() {
        XCTAssertEqual(
            MITMClientHandler.requestURI(for: initial, initial: initial, rawURI: rawURI, rawQuery: rawQuery),
            rawURI
        )
    }

    func testChangedPathKeepsRawQuery() {
        var changed = initial
        changed.path = "/v2/search"
        XCTAssertEqual(
            MITMClientHandler.requestURI(for: changed, initial: initial, rawURI: rawURI, rawQuery: rawQuery),
            "/v2/search?" + rawQuery
        )
    }

    func testReplacedQueryIsStrictlyEncoded() {
        var changed = initial
        changed.queryItems = [(name: "x y", value: "a&b=c+d/é")]
        XCTAssertEqual(
            MITMClientHandler.requestURI(for: changed, initial: initial, rawURI: rawURI, rawQuery: rawQuery),
            "/search?x%20y=a%26b%3Dc%2Bd%2F%C3%A9"
        )
    }

    func testUpgradeKeepsConnectionUpgradeOnlyWhenAllowed() {
        var headers = HTTPHeaders()
        headers.add(name: "Upgrade", value: "websocket")
        headers.add(name: "Connection", value: "Upgrade")
        headers.add(name: "Proxy-Connection", value: "keep-alive")
        let decrypted = ProxyHeaderPolicy.sanitizedHeaders(headers, allowUpgrade: true)
        XCTAssertEqual(decrypted.first(name: "Connection"), "Upgrade")
        XCTAssertEqual(decrypted.first(name: "Upgrade"), "websocket")
        XCTAssertNil(decrypted.first(name: "Proxy-Connection"))

        XCTAssertEqual(ProxyHeaderPolicy.sanitizedHeaders(headers).first(name: "Connection"), "close")

        var plain = HTTPHeaders()
        plain.add(name: "Connection", value: "keep-alive")
        XCTAssertEqual(ProxyHeaderPolicy.sanitizedHeaders(plain, allowUpgrade: true).first(name: "Connection"), "close")
    }
}

final class PinningDetectorTests: XCTestCase {
    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    func testThresholdWithinWindowReportsOnce() {
        let clock = Clock()
        let detector = PinningDetector(threshold: 3, window: 600, now: { clock.now })
        XCTAssertFalse(detector.recordFailure(host: "Pinned.Example.com"))
        clock.now += 60
        XCTAssertFalse(detector.recordFailure(host: "pinned.example.com"))
        clock.now += 60
        XCTAssertTrue(detector.recordFailure(host: "pinned.example.com"), "third failure reports")
        XCTAssertEqual(detector.failureCount(host: "pinned.example.com"), 0, "history resets after reporting")
        XCTAssertFalse(detector.recordFailure(host: "pinned.example.com"))
    }

    func testFailuresOutsideWindowDoNotCount() {
        let clock = Clock()
        let detector = PinningDetector(threshold: 3, window: 600, now: { clock.now })
        XCTAssertFalse(detector.recordFailure(host: "a.test"))
        clock.now += 400
        XCTAssertFalse(detector.recordFailure(host: "a.test"))
        clock.now += 300 // first failure is now 700 s old
        XCTAssertFalse(detector.recordFailure(host: "a.test"))
        XCTAssertEqual(detector.failureCount(host: "a.test"), 2)
        clock.now += 10
        XCTAssertTrue(detector.recordFailure(host: "a.test"))
    }

    func testHostsAreCountedSeparatelyAndSuccessResets() {
        let clock = Clock()
        let detector = PinningDetector(threshold: 2, window: 600, now: { clock.now })
        XCTAssertFalse(detector.recordFailure(host: "a.test"))
        XCTAssertFalse(detector.recordFailure(host: "b.test"))
        detector.recordSuccess(host: "a.test")
        XCTAssertFalse(detector.recordFailure(host: "a.test"))
        XCTAssertTrue(detector.recordFailure(host: "b.test"))
    }
}

final class AutoBypassStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("testkit-autobypass-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeStore() -> AutoBypassStore {
        AutoBypassStore(appGroup: AppGroupStore(directory: directory))
    }

    func testAddDedupesAndPersists() throws {
        let store = makeStore()
        XCTAssertEqual(store.load(), [])
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        try store.add(host: "API.Example.com", date: first)
        try store.add(host: "api.example.com", date: first.addingTimeInterval(10))
        try store.add(host: "other.test", date: first.addingTimeInterval(5))

        let reloaded = makeStore().load()
        XCTAssertEqual(reloaded.map(\.host), ["other.test", "api.example.com"])
        XCTAssertEqual(reloaded.last?.date, first.addingTimeInterval(10))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(TestKitConstants.FileName.autoBypass).path
        ))
    }

    func testCapDropsOldest() throws {
        let store = makeStore()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0...TestKitConstants.autoBypassMaxEntries {
            try store.add(host: "h\(index).test", date: base.addingTimeInterval(Double(index)))
        }
        let entries = store.load()
        XCTAssertEqual(entries.count, 500)
        XCTAssertEqual(entries.first?.host, "h1.test", "the oldest entry was dropped")
        XCTAssertEqual(entries.last?.host, "h500.test")
    }

    func testRemoveAndRemoveAll() throws {
        let store = makeStore()
        try store.add(host: "a.test", date: Date())
        try store.add(host: "b.test", date: Date())
        try store.remove(host: "A.TEST")
        XCTAssertEqual(store.load().map(\.host), ["b.test"])
        try store.removeAll()
        XCTAssertEqual(store.load(), [])
    }

    func testRuntimeTreatsAutoBypassHostsAsBypassed() {
        let settings = InspectSettings(inspectDomains: ["example.com"], bypassDomains: [])
        let runtime = ProxyRuntime(matchTable: MatchTable(entries: []), settings: settings, recorder: nil)
        XCTAssertTrue(runtime.shouldDecrypt(host: "pinned.example.com"))
        runtime.setAutoBypassHosts(["Pinned.Example.com"])
        XCTAssertFalse(runtime.shouldDecrypt(host: "pinned.example.com"))
        XCTAssertTrue(runtime.isBypassed(host: "pinned.example.com"))
        XCTAssertTrue(runtime.shouldDecrypt(host: "api.example.com"), "exact host only")
        XCTAssertTrue(runtime.isBypassed(host: "www.apple.com"), "the Apple floor still applies")
    }
}
