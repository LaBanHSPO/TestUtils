import XCTest
@testable import TestKitShared

final class ProfileValidatorTests: XCTestCase {
    func testAcceptsValidProfile() {
        let profile = Profile(name: "Staging", entries: [
            HostEntry(hostname: "api.example.com", ipv4: "10.0.0.7", ipv6: "2001:db8::1"),
            HostEntry(hostname: "*.wild.example.com", ipv4: "10.0.0.8")
        ])
        XCTAssertNoThrow(try ProfileValidator.validate(profile))
    }

    func testRejectsDuplicatesAcrossNormalizedForms() {
        let profile = Profile(name: "Dup", entries: [
            HostEntry(hostname: "API.example.com.", ipv4: "10.0.0.1"),
            HostEntry(hostname: "api.example.com", ipv4: "10.0.0.2")
        ])
        XCTAssertThrowsError(try ProfileValidator.validate(profile)) { error in
            guard case ProfileValidationError.duplicateHostnames(let names)? = error as? ProfileValidationError else {
                return XCTFail("expected duplicateHostnames, got \(error)")
            }
            XCTAssertEqual(names, ["api.example.com"])
        }
    }

    func testRejectsDuplicateWildcards() {
        let duplicates = ProfileValidator.duplicateHostnames(in: [
            HostEntry(hostname: "*.bücher.de", ipv4: "10.0.0.1"),
            HostEntry(hostname: "*.xn--bcher-kva.de", ipv4: "10.0.0.2")
        ])
        XCTAssertEqual(duplicates, ["*.xn--bcher-kva.de"])
    }

    func testAllowsSameNameInDifferentProfiles() {
        let first = Profile(name: "A", entries: [HostEntry(hostname: "api.example.com", ipv4: "10.0.0.1")])
        let second = Profile(name: "B", entries: [HostEntry(hostname: "api.example.com", ipv4: "10.0.0.2")])
        XCTAssertNoThrow(try ProfileValidator.validate(first))
        XCTAssertNoThrow(try ProfileValidator.validate(second))
    }

    func testRejectsInvalidAddresses() {
        XCTAssertThrowsError(try ProfileValidator.validate(entries: [
            HostEntry(hostname: "a.example.com", ipv4: "999.1.1.1")
        ])) { error in
            XCTAssertEqual(error as? ProfileValidationError, .invalidIPv4("999.1.1.1"))
        }
        XCTAssertThrowsError(try ProfileValidator.validate(entries: [
            HostEntry(hostname: "a.example.com", ipv4: "10.0.0.1", ipv6: "not-v6")
        ])) { error in
            XCTAssertEqual(error as? ProfileValidationError, .invalidIPv6("not-v6"))
        }
        XCTAssertThrowsError(try ProfileValidator.validate(entries: [
            HostEntry(hostname: "a.example.com", ipv4: "")
        ])) { error in
            XCTAssertEqual(error as? ProfileValidationError, .missingAddress("a.example.com"))
        }
    }

    func testRejectsInvalidHostname() {
        XCTAssertThrowsError(try ProfileValidator.validate(entries: [
            HostEntry(hostname: "bad..name", ipv4: "10.0.0.1")
        ])) { error in
            XCTAssertEqual(error as? ProfileValidationError, .invalidHostname("bad..name"))
        }
    }

    func testLocalizationKeysExist() {
        XCTAssertEqual(
            ProfileValidationError.duplicateHostnames(["a"]).localizationKey,
            "profile.error.duplicateHostnames"
        )
        XCTAssertEqual(SkippedHostsLine.Reason.invalidAddress("x").localizationKey,
                       "hosts.import.skip.invalidAddress")
        XCTAssertEqual(HostnameError.empty.localizationKey, "hostname.error.empty")
    }

    func testProfilesDocumentActiveProfileFallback() {
        let first = Profile(name: "First")
        let second = Profile(name: "Second")
        var document = ProfilesDocument(profiles: [first, second], activeProfileID: second.id)
        XCTAssertEqual(document.activeProfile?.name, "Second")
        document.activeProfileID = UUID() // stale id
        XCTAssertEqual(document.activeProfile?.name, "First")
        document.activeProfileID = nil
        XCTAssertEqual(document.activeProfile?.name, "First")
    }

    func testDocumentDecodesOlderJSONWithoutSettings() throws {
        let json = """
        {"profiles": [], "activeProfileID": null}
        """.data(using: .utf8)!
        let document = try JSONDecoder().decode(ProfilesDocument.self, from: json)
        XCTAssertEqual(document.settings.upstreamDNS, "1.1.1.1")
        XCTAssertTrue(document.profiles.isEmpty)
    }

    func testSettingsCodableRoundTrip() throws {
        var document = ProfilesDocument.defaultDocument()
        document.settings.upstreamDNS = "8.8.8.8"
        let data = try JSONEncoder().encode(document)
        let decoded = try JSONDecoder().decode(ProfilesDocument.self, from: data)
        XCTAssertEqual(decoded, document)
    }
}
