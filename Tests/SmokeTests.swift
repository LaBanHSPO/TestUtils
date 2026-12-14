import XCTest
@testable import TestKitShared

final class SmokeTests: XCTestCase {
    func testConstantsAreReadable() {
        XCTAssertFalse(TestKitConstants.appGroupID.isEmpty)
        XCTAssertFalse(TestKitConstants.virtualDNSAddress.isEmpty)
        XCTAssertEqual(TestKitConstants.defaultUpstreamDNS, "1.1.1.1")
    }
}
