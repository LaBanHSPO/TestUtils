import XCTest
import TestKitShared

/// The onboarding "Check trust" path must report *not trusted* on a clean
/// Simulator without crashing.
final class CATrustCheckTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("testkit-trust-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testUntrustedRootReportsNotTrusted() throws {
        let authority = try CertificateAuthority.loadOrCreate(
            store: InMemoryCAPrivateKeyStore(),
            appGroup: AppGroupStore(directory: directory)
        )
        XCTAssertFalse(CertificateTrustChecker.isRootTrusted(authority: authority))
    }

    func testMissingRootReturnsNoAuthority() throws {
        let store = InMemoryCAPrivateKeyStore()
        let appGroup = AppGroupStore(directory: directory)
        XCTAssertNil(try CertificateAuthority.load(store: store, appGroup: appGroup))
    }
}
