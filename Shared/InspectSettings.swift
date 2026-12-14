import Foundation

/// Which domains the local proxy handles, plus capture limits. Stored as
/// `inspect-settings.json` in the App Group; the app edits it, the extension
/// reads it on start and on `reload`.
public struct InspectSettings: Codable, Equatable, Sendable {
    /// Domains whose HTTP(S) traffic goes through the local proxy.
    public var inspectDomains: [String]
    /// Tunneled but never decrypted. The Apple floor below is always added by
    /// `effectiveBypassDomains`, even if the user removes it from the UI list.
    public var bypassDomains: [String]
    public var bodyCaptureLimit: Int
    public var cacheMaxBytes: Int
    public var retentionDays: Int
    /// Phase 5+ capture pause switch (pause/resume commands also exist).
    public var captureEnabled: Bool

    public init(
        inspectDomains: [String] = [],
        bypassDomains: [String] = InspectSettings.defaultBypassDomains,
        bodyCaptureLimit: Int = TestKitConstants.bodyCaptureLimitBytes,
        cacheMaxBytes: Int = TestKitConstants.cacheMaxBytes,
        retentionDays: Int = TestKitConstants.retentionDays,
        captureEnabled: Bool = true
    ) {
        self.inspectDomains = inspectDomains
        self.bypassDomains = bypassDomains
        self.bodyCaptureLimit = bodyCaptureLimit
        self.cacheMaxBytes = cacheMaxBytes
        self.retentionDays = retentionDays
        self.captureEnabled = captureEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case inspectDomains, bypassDomains, bodyCaptureLimit, cacheMaxBytes, retentionDays, captureEnabled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        inspectDomains = try container.decodeIfPresent([String].self, forKey: .inspectDomains) ?? []
        bypassDomains = try container.decodeIfPresent([String].self, forKey: .bypassDomains)
            ?? InspectSettings.defaultBypassDomains
        bodyCaptureLimit = try container.decodeIfPresent(Int.self, forKey: .bodyCaptureLimit)
            ?? TestKitConstants.bodyCaptureLimitBytes
        cacheMaxBytes = try container.decodeIfPresent(Int.self, forKey: .cacheMaxBytes)
            ?? TestKitConstants.cacheMaxBytes
        retentionDays = try container.decodeIfPresent(Int.self, forKey: .retentionDays)
            ?? TestKitConstants.retentionDays
        captureEnabled = try container.decodeIfPresent(Bool.self, forKey: .captureEnabled) ?? true
    }

    /// Apple domains are never decrypted, by policy. This is a hard floor: the
    /// extension always bypasses them, even if the user deletes them in the UI.
    public static let appleFloorDomains: [String] = [
        "apple.com",
        "icloud.com",
        "mzstatic.com",
        "apple-cloudkit.com",
        "cdn-apple.com",
        "itunes.apple.com",
        "push.apple.com"
    ]

    public static let defaultBypassDomains: [String] = appleFloorDomains

    /// Normalized inspect suffixes, deduplicated. Wildcards lose their `*.`.
    public var normalizedInspectDomains: [String] {
        Self.normalizeDomains(inspectDomains)
    }

    /// User bypass plus the Apple floor, normalized and deduplicated.
    public var effectiveBypassDomains: [String] {
        Self.normalizeDomains(bypassDomains + InspectSettings.appleFloorDomains)
    }

    /// True when a hostname matches the inspect list and is not bypassed.
    public func shouldDecrypt(host: String) -> Bool {
        let normalized = HostnameNormalizer.normalizeOrNil(host) ?? host.lowercased()
        guard matchesAny(normalized, domains: normalizedInspectDomains) else { return false }
        return !matchesAny(normalized, domains: effectiveBypassDomains)
    }

    /// True when the hostname is in the bypass list (used for metadata-only
    /// sessions).
    public func isBypassed(host: String) -> Bool {
        let normalized = HostnameNormalizer.normalizeOrNil(host) ?? host.lowercased()
        return matchesAny(normalized, domains: effectiveBypassDomains)
    }

    private func matchesAny(_ host: String, domains: [String]) -> Bool {
        domains.contains { domain in host == domain || host.hasSuffix("." + domain) }
    }

    private static func normalizeDomains(_ domains: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for domain in domains {
            let trimmed = domain.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let normalized = HostnameNormalizer.normalizeOrNil(trimmed)
                ?? trimmed.lowercased().replacingOccurrences(of: "*.", with: "")
            let suffix = HostnameNormalizer.dnsSuffix(of: normalized)
            if seen.insert(suffix).inserted {
                result.append(suffix)
            }
        }
        return result
    }
}
