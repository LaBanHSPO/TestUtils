import Foundation
import Security
import XCTest
import TestKitShared

/// Leaf certificate properties: SAN, EKU, KeyUsage, validity window, and that
/// the chain verifies against the root through Security's own verifier.
final class LeafCertTests: XCTestCase {
    private var directory: URL!
    private var store: InMemoryCAPrivateKeyStore!
    private var appGroup: AppGroupStore!
    private var authority: CertificateAuthority!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("testkit-ca-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = InMemoryCAPrivateKeyStore()
        appGroup = AppGroupStore(directory: directory)
        authority = try CertificateAuthority.loadOrCreate(store: store, appGroup: appGroup)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRootIsWrittenToAppGroupAndIsACertificate() throws {
        let data = try XCTUnwrap(
            appGroup.readData(TestKitConstants.FileName.rootCertificate)
        )
        XCTAssertNotNil(SecCertificateCreateWithData(nil, data as CFData))
        XCTAssertTrue(authority.rootCertificateCommonName.hasPrefix("TestKit Root CA "))
        XCTAssertEqual(authority.rootCertificateCommonName.count, "TestKit Root CA ".count + 6)
    }

    func testRootIsMarkedAsCertificateAuthority() {
        let der = [UInt8](authority.rootDER)
        // BasicConstraints extension OID (2.5.29.19) followed by critical=true
        // and cA=TRUE inside the extension value.
        let oid: [UInt8] = [0x06, 0x03, 0x55, 0x1D, 0x13]
        let index = try? XCTUnwrap(find(oid, in: der))
        let position = index ?? -1
        XCTAssertGreaterThan(position, 0)
        let tail = Array(der[position..<min(der.count, position + 20)])
        XCTAssertTrue(containsSequence(tail, [0x01, 0x01, 0xFF]), "missing CA:TRUE in \(tail)")
    }

    func testLeafHasHostnameSAN() throws {
        let leaf = try authority.issueLeaf(hostname: "leaf.testkit.test")
        let der = [UInt8](leaf.certificateDER)
        XCTAssertNotNil(SecCertificateCreateWithData(nil, leaf.certificateDER as CFData))

        let sanOID: [UInt8] = [0x06, 0x03, 0x55, 0x1D, 0x11]
        let position = try XCTUnwrap(find(sanOID, in: der), "no SAN extension")
        let tail = Array(der[position..<min(der.count, position + 96)])
        XCTAssertTrue(containsSequence(tail, [0x82]), "SAN is not a dNSName")
        XCTAssertTrue(containsSequence(tail, Array("leaf.testkit.test".utf8)), "SAN lacks the hostname")
    }

    func testIPAddressLeafUsesIPAddressSAN() throws {
        let leaf = try authority.issueLeaf(hostname: "127.0.0.1")
        let der = [UInt8](leaf.certificateDER)
        let sanOID: [UInt8] = [0x06, 0x03, 0x55, 0x1D, 0x11]
        let position = try XCTUnwrap(find(sanOID, in: der))
        let tail = Array(der[position..<min(der.count, position + 64)])
        XCTAssertTrue(containsSequence(tail, [0x87]), "IP SAN must use GeneralName iPAddress")
    }

    func testLeafHasServerAuthEKUAndDigitalSignature() throws {
        let leaf = try authority.issueLeaf(hostname: "leaf.testkit.test")
        let der = [UInt8](leaf.certificateDER)

        let ekuOID: [UInt8] = [0x06, 0x03, 0x55, 0x1D, 0x25]
        XCTAssertNotNil(find(ekuOID, in: der))
        // serverAuth OID 1.3.6.1.5.5.7.3.1
        XCTAssertNotNil(find([0x06, 0x08, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01], in: der))

        let kuOID: [UInt8] = [0x06, 0x03, 0x55, 0x1D, 0x0F]
        let position = try XCTUnwrap(find(kuOID, in: der))
        let tail = Array(der[position..<min(der.count, position + 24)])
        // digitalSignature: BIT STRING, 7 unused bits, 0x80.
        XCTAssertTrue(containsSequence(tail, [0x03, 0x02, 0x07, 0x80]), "missing digitalSignature KU")
    }

    func testLeafValidityIsAtMost398Days() throws {
        let leaf = try authority.issueLeaf(hostname: "leaf.testkit.test")
        XCTAssertLessThanOrEqual(leaf.validityDays, CertificateAuthority.maximumLeafValidityDays)
        XCTAssertGreaterThan(leaf.validityDays, 300)
        XCTAssertLessThan(leaf.notBefore, Date())
        XCTAssertGreaterThan(leaf.notAfter, Date())
    }

    func testLeafPrivateKeyIsPKCS8DER() throws {
        let leaf = try authority.issueLeaf(hostname: "leaf.testkit.test")
        let der = [UInt8](leaf.privateKeyDER)
        XCTAssertGreaterThan(der.count, 100)
        XCTAssertEqual(der.first, 0x30, "PKCS#8 is a SEQUENCE")
        // Algorithm OID ecPublicKey appears inside the wrapper.
        XCTAssertNotNil(find([0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01], in: der))
    }

    func testChainVerifiesAgainstRootForHostname() throws {
        let hostname = "leaf.testkit.test"
        let leaf = try authority.issueLeaf(hostname: hostname)
        let leafCertificate = try XCTUnwrap(
            SecCertificateCreateWithData(nil, leaf.certificateDER as CFData)
        )
        let rootCertificate = try authority.rootSecCertificate()

        let policy = SecPolicyCreateSSL(true, hostname as CFString)
        var trust: SecTrust?
        XCTAssertEqual(
            SecTrustCreateWithCertificates([leafCertificate] as CFArray, policy, &trust),
            errSecSuccess
        )
        let evaluated = try XCTUnwrap(trust)
        XCTAssertEqual(
            SecTrustSetAnchorCertificates(evaluated, [rootCertificate] as CFArray),
            errSecSuccess
        )
        XCTAssertEqual(SecTrustSetAnchorCertificatesOnly(evaluated, true), errSecSuccess)

        var error: CFError?
        XCTAssertTrue(
            SecTrustEvaluateWithError(evaluated, &error),
            "chain did not verify: \(String(describing: error))"
        )
    }

    func testTrustFailsForDifferentHostname() throws {
        let leaf = try authority.issueLeaf(hostname: "leaf.testkit.test")
        let leafCertificate = try XCTUnwrap(
            SecCertificateCreateWithData(nil, leaf.certificateDER as CFData)
        )
        let rootCertificate = try authority.rootSecCertificate()

        let policy = SecPolicyCreateSSL(true, "other.testkit.test" as CFString)
        var trust: SecTrust?
        XCTAssertEqual(
            SecTrustCreateWithCertificates([leafCertificate] as CFArray, policy, &trust),
            errSecSuccess
        )
        let evaluated = try XCTUnwrap(trust)
        XCTAssertEqual(
            SecTrustSetAnchorCertificates(evaluated, [rootCertificate] as CFArray),
            errSecSuccess
        )
        var error: CFError?
        XCTAssertFalse(SecTrustEvaluateWithError(evaluated, &error))
    }

    func testEachLeafIsDistinct() throws {
        let first = try authority.issueLeaf(hostname: "leaf.testkit.test")
        let second = try authority.issueLeaf(hostname: "leaf.testkit.test")
        XCTAssertNotEqual(first.certificateDER, second.certificateDER)
        XCTAssertNotEqual(first.privateKeyDER, second.privateKeyDER)
    }

    func testLoadReusesTheSameRoot() throws {
        let reloaded = try XCTUnwrap(CertificateAuthority.load(store: store, appGroup: appGroup))
        XCTAssertEqual(reloaded.rootDER, authority.rootDER)
        let leaf = try reloaded.issueLeaf(hostname: "leaf.testkit.test")
        let rootCertificate = try reloaded.rootSecCertificate()
        let leafCertificate = try XCTUnwrap(
            SecCertificateCreateWithData(nil, leaf.certificateDER as CFData)
        )
        let policy = SecPolicyCreateSSL(true, "leaf.testkit.test" as CFString)
        var trust: SecTrust?
        XCTAssertEqual(
            SecTrustCreateWithCertificates([leafCertificate] as CFArray, policy, &trust),
            errSecSuccess
        )
        let unwrapped = try XCTUnwrap(trust)
        SecTrustSetAnchorCertificates(unwrapped, [rootCertificate] as CFArray)
        SecTrustSetAnchorCertificatesOnly(unwrapped, true)
        var error: CFError?
        XCTAssertTrue(
            SecTrustEvaluateWithError(unwrapped, &error),
            "reloaded CA did not verify: \(String(describing: error))"
        )
    }

    // MARK: - Helpers

    private func find(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        for index in 0...(haystack.count - needle.count) {
            if Array(haystack[index..<(index + needle.count)]) == needle {
                return index
            }
        }
        return nil
    }

    private func containsSequence(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        find(needle, in: haystack) != nil
    }
}
