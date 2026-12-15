import Foundation

/// A named set of host entries, e.g. "Staging" or "UAT". Exactly one profile is
/// active at a time; the active profile is what the tunnel applies.
public struct Profile: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var entries: [HostEntry]
    /// Optional rule set applied while this profile is active. nil falls back
    /// to the document's active set, which keeps older JSON decodable.
    public var ruleSetID: UUID?

    public init(
        id: UUID = UUID(),
        name: String,
        entries: [HostEntry] = [],
        ruleSetID: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.entries = entries
        self.ruleSetID = ruleSetID
    }

    public var enabledEntries: [HostEntry] {
        entries.filter { $0.enabled && $0.hasAnyAddress }
    }
}

/// User settings that live with the profiles document in the App Group.
public struct AppSettings: Codable, Equatable, Sendable {
    /// Upstream DNS used for names that the tunnel does not map.
    public var upstreamDNS: String

    public init(upstreamDNS: String = TestKitConstants.defaultUpstreamDNS) {
        self.upstreamDNS = upstreamDNS
    }

    private enum CodingKeys: String, CodingKey {
        case upstreamDNS
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        upstreamDNS = try container.decodeIfPresent(String.self, forKey: .upstreamDNS)
            ?? TestKitConstants.defaultUpstreamDNS
    }
}

/// The whole `profiles.json` document.
public struct ProfilesDocument: Codable, Equatable, Sendable {
    public var profiles: [Profile]
    public var activeProfileID: UUID?
    public var settings: AppSettings

    public init(
        profiles: [Profile] = [],
        activeProfileID: UUID? = nil,
        settings: AppSettings = AppSettings()
    ) {
        self.profiles = profiles
        self.activeProfileID = activeProfileID
        self.settings = settings
    }

    private enum CodingKeys: String, CodingKey {
        case profiles
        case activeProfileID
        case settings
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profiles = try container.decodeIfPresent([Profile].self, forKey: .profiles) ?? []
        activeProfileID = try container.decodeIfPresent(UUID.self, forKey: .activeProfileID)
        settings = try container.decodeIfPresent(AppSettings.self, forKey: .settings) ?? AppSettings()
    }

    /// Active profile, falling back to the first one when the id is stale.
    public var activeProfile: Profile? {
        if let activeProfileID, let match = profiles.first(where: { $0.id == activeProfileID }) {
            return match
        }
        return profiles.first
    }

    /// A fresh document with one empty "Default" profile.
    public static func defaultDocument() -> ProfilesDocument {
        let profile = Profile(name: "Default")
        return ProfilesDocument(profiles: [profile], activeProfileID: profile.id)
    }
}

/// The small document the extension reads: the active profile plus settings.
public struct ActiveProfile: Codable, Equatable, Sendable {
    public var profile: Profile
    public var settings: AppSettings

    public init(profile: Profile, settings: AppSettings) {
        self.profile = profile
        self.settings = settings
    }
}
