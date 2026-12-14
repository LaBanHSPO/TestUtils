import XCTest
@testable import TestKitShared

final class PunycodeTests: XCTestCase {
    /// RFC 3492 section 7.1 sample strings, confirmed independently with a
    /// reference punycode implementation.
    private let vectors: [(String, String)] = [
        ("bücher", "bcher-kva"),
        ("ليهمابتكلموشعربي؟", "egbpdaj6bu4bxfgehfvwxn"),
        ("他们为什么不说中文", "ihqwcrb4cv8a8dqg056pqjye"),
        ("他們爲什麽不說中文", "ihqwctvzc91f659drss3x8bo0yb"),
        ("Pročprostěnemluvíčesky", "Proprostnemluvesky-uyb24dma41a"),
        ("למההםפשוטלאמדבריםעברית", "4dbcagdahymbxekheh6e0a7fei0b"),
        ("यहलोगहिन्दीक्योंनहींबोलसकतेहैं", "i1baa7eci9glrd9b2ae1bj0hfcgg6iyaf8o0a1dig0cd"),
        ("なぜみんな日本語を話してくれないのか", "n8jok5ay5dzabd5bym9f0cm5685rrjetr6pdxa"),
        ("세계의모든사람들이한국어를이해한다면얼마나좋을까", "989aomsvi5e83db1d2a355cv1e0vak1dwrv93d5xbh15a0dt30a5jpsd879ccm6fea98c"),
        ("почемужеонинеговорятпорусски", "b1abfaaepdrnnbgefbadotcwatmq2g4l"),
        ("PorquénopuedensimplementehablarenEspañol", "PorqunopuedensimplementehablarenEspaol-fmd56a"),
        ("TạisaohọkhôngthểchỉnóitiếngViệt", "TisaohkhngthchnitingVit-kjcr8268qyxafd2f1b9g")
    ]

    func testEncodeMatchesReferenceVectors() {
        for (source, expected) in vectors {
            XCTAssertEqual(Punycode.encode(source), expected, "encode \(source)")
        }
    }

    func testDecodeMatchesReferenceVectors() {
        for (source, encoded) in vectors {
            XCTAssertEqual(Punycode.decode(encoded), source, "decode \(encoded)")
        }
    }

    func testAsciiOnlyUsesDelimiterPerRFC() {
        XCTAssertEqual(Punycode.encode("example"), "example-")
        XCTAssertEqual(Punycode.decode("example-"), "example")
        XCTAssertEqual(Punycode.encode("bücher"), "bcher-kva")
    }
}
