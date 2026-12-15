import XCTest
import TestKitShared

final class MaskingTests: XCTestCase {
    private let mask = Masking.maskedPlaceholder

    func testSensitiveHeaders() {
        for name in ["Authorization", "proxy-authorization", "COOKIE", "Set-Cookie"] {
            XCTAssertTrue(Masking.isSensitiveHeader(name), name)
        }
        XCTAssertFalse(Masking.isSensitiveHeader("Content-Type"))
        XCTAssertEqual(
            Masking.maskedHeader(CapturedHeader(name: "Authorization", value: "Bearer abcdefghijkl")).value,
            "Bearer \(mask)"
        )
    }

    func testQueryParametersAreMaskedCaseInsensitively() {
        let names = ["token", "ACCESS_TOKEN", "api_key", "ApiKey", "key", "Password", "secret", "sig", "Signature"]
        for name in names {
            let masked = Masking.maskQuery(in: "https://e.com/p?a=1&\(name)=s3cr3t&b=2")
            XCTAssertEqual(masked, "https://e.com/p?a=1&\(name)=\(mask)&b=2", name)
        }
    }

    func testQueryMaskingAlsoUsesKeyPattern() {
        XCTAssertEqual(
            Masking.maskQuery(in: "/cb?client_secret=x&refresh_token=y&page=3"),
            "/cb?client_secret=\(mask)&refresh_token=\(mask)&page=3"
        )
    }

    func testQueryMaskingLeavesOtherNamesAndShape() {
        XCTAssertEqual(Masking.maskQuery(in: "https://e.com/p"), "https://e.com/p")
        XCTAssertEqual(Masking.maskQuery(in: "/p?monkey=1&keys=2"), "/p?monkey=1&keys=2")
        XCTAssertEqual(Masking.maskQuery(in: "/p?token=&flag"), "/p?token=&flag")
        XCTAssertEqual(Masking.maskQuery(in: "/p?token=abc#token=frag"), "/p?token=\(mask)#token=frag")
        XCTAssertEqual(Masking.maskQuery(in: "/p?api%5Fkey=abc"), "/p?api%5Fkey=\(mask)")
    }

    func testFormBodyMasking() throws {
        let body = Data("user=bob&password=hunter2&csrf_token=t&remember=1".utf8)
        let masked = try XCTUnwrap(Masking.maskFormBody(body))
        XCTAssertEqual(
            String(decoding: masked, as: UTF8.self),
            "user=bob&password=\(mask)&csrf_token=\(mask)&remember=1"
        )
        XCTAssertNil(Masking.maskFormBody(Data([0xFF, 0xFE])))
    }

    func testMaskBodyPicksFormatByContent() {
        let json = Masking.maskBody(Data(#"{"user":{"password":"p","id":1}}"#.utf8), contentType: "application/json")
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("\"p\""))

        let form = Masking.maskBody(
            Data("password=p".utf8),
            contentType: "application/x-www-form-urlencoded; charset=utf-8"
        )
        XCTAssertEqual(String(decoding: form, as: UTF8.self), "password=\(mask)")

        // Plain text is not parsed as a form without the content type.
        let text = Data("password=p".utf8)
        XCTAssertEqual(Masking.maskBody(text, contentType: "text/plain"), text)
    }
}
