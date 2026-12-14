import XCTest
@testable import TestKitShared

final class HostnameNormalizerTests: XCTestCase {
    func testLowercasesAndStripsOneTrailingDot() {
        XCTAssertEqual(try HostnameNormalizer.normalize("Example.COM."), "example.com")
        XCTAssertEqual(try HostnameNormalizer.normalize("api.example.com"), "api.example.com")
        XCTAssertEqual(try HostnameNormalizer.normalize("  Api.Example.Com  "), "api.example.com")
    }

    func testWildcardPrefixIsNormalized() {
        XCTAssertEqual(try HostnameNormalizer.normalize("*.Example.COM"), "*.example.com")
        XCTAssertEqual(HostnameNormalizer.dnsSuffix(of: "*.example.com"), "example.com")
        XCTAssertEqual(HostnameNormalizer.dnsSuffix(of: "example.com"), "example.com")
    }

    func testIDNBecomesPunycode() {
        XCTAssertEqual(try HostnameNormalizer.normalize("bücher.de"), "xn--bcher-kva.de")
        XCTAssertEqual(try HostnameNormalizer.normalize("BÜCHER.DE."), "xn--bcher-kva.de")
        XCTAssertEqual(try HostnameNormalizer.normalize("*.bücher.de"), "*.xn--bcher-kva.de")
    }

    func testAlreadyEncodedPunycodeStays() {
        XCTAssertEqual(try HostnameNormalizer.normalize("xn--bcher-kva.de"), "xn--bcher-kva.de")
        // Uppercase punycode is folded and re-validated.
        XCTAssertEqual(try HostnameNormalizer.normalize("XN--BCHER-KVA.DE"), "xn--bcher-kva.de")
    }

    func testRejectsInvalidPunycode() {
        XCTAssertThrowsError(try HostnameNormalizer.normalize("xn--zzzzzz.de"))
    }

    func testRejectsBadShapes() {
        XCTAssertThrowsError(try HostnameNormalizer.normalize("")) { error in
            XCTAssertEqual(error as? HostnameError, .empty)
        }
        XCTAssertThrowsError(try HostnameNormalizer.normalize("*")) { error in
            XCTAssertEqual(error as? HostnameError, .invalidWildcard)
        }
        XCTAssertThrowsError(try HostnameNormalizer.normalize("*.com")) { error in
            XCTAssertEqual(error as? HostnameError, .invalidWildcard)
        }
        XCTAssertThrowsError(try HostnameNormalizer.normalize("a.*.b.com")) { error in
            XCTAssertEqual(error as? HostnameError, .invalidWildcard)
        }
        XCTAssertThrowsError(try HostnameNormalizer.normalize("a..b.com")) { error in
            XCTAssertEqual(error as? HostnameError, .emptyLabel)
        }
        XCTAssertThrowsError(try HostnameNormalizer.normalize("-abc.com")) { error in
            XCTAssertEqual(error as? HostnameError, .labelStartsWithHyphen("-abc"))
        }
        XCTAssertThrowsError(try HostnameNormalizer.normalize("abc-.com")) { error in
            XCTAssertEqual(error as? HostnameError, .labelEndsWithHyphen("abc-"))
        }
        XCTAssertThrowsError(try HostnameNormalizer.normalize("under_score.com"))
        XCTAssertThrowsError(try HostnameNormalizer.normalize("exa mple.com"))
    }

    func testLabelAndNameLengthLimits() {
        let label63 = String(repeating: "a", count: 63)
        XCTAssertNoThrow(try HostnameNormalizer.normalize("\(label63).com"))
        let label64 = String(repeating: "a", count: 64)
        XCTAssertThrowsError(try HostnameNormalizer.normalize("\(label64).com")) { error in
            XCTAssertEqual(error as? HostnameError, .labelTooLong)
        }

        // 253 characters of labels joined by dots is the maximum.
        let labels = Array(repeating: label63, count: 3)
        let name252 = labels.joined(separator: ".") + ".ab" // 63*3 + 3 + 2 = 194? no: 189+3+2
        XCTAssertLessThanOrEqual(name252.count, 253)
        XCTAssertNoThrow(try HostnameNormalizer.normalize(name252))

        var longLabels: [String] = []
        for index in 0..<5 {
            longLabels.append("l\(index)" + String(repeating: "x", count: 58))
        }
        let tooLong = longLabels.joined(separator: ".")
        XCTAssertGreaterThan(tooLong.count, 253)
        XCTAssertThrowsError(try HostnameNormalizer.normalize(tooLong)) { error in
            XCTAssertEqual(error as? HostnameError, .tooLong)
        }
    }

    func testIsValidHelper() {
        XCTAssertTrue(HostnameNormalizer.isValid("api.example.com"))
        XCTAssertFalse(HostnameNormalizer.isValid("api..example.com"))
    }
}
