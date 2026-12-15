import Foundation

/// Keys injected into both Info.plists from `Config/Base.xcconfig`.
/// Everything placeholder-like (bundle ids, App Group, Keychain group) is read
/// from there, so the string is written exactly once in the project.
public enum TestKitInfoKey {
    public static let appBundleID = "TKAppBundleID"
    public static let extensionBundleID = "TKProviderBundleID"
    public static let appGroupID = "TKAppGroupID"
    public static let keychainAccessGroup = "TKKeychainAccessGroup"
}

private enum InfoPlistValue {
    static func string(_ key: String, fallback: String) -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty
        else { return fallback }
        return value
    }
}

/// Single place for every constant shared by the app and the extension.
public enum TestKitConstants {
    // MARK: Identity

    public static var appBundleID: String {
        InfoPlistValue.string(TestKitInfoKey.appBundleID, fallback: "com.labanhspo.testkit")
    }

    public static var extensionBundleID: String {
        InfoPlistValue.string(TestKitInfoKey.extensionBundleID, fallback: "com.labanhspo.testkit.PacketTunnel")
    }

    public static var appGroupID: String {
        InfoPlistValue.string(TestKitInfoKey.appGroupID, fallback: "group.com.labanhspo.testkit")
    }

    public static var keychainAccessGroup: String {
        InfoPlistValue.string(TestKitInfoKey.keychainAccessGroup, fallback: "com.labanhspo.testkit.shared")
    }

    /// `NETunnelProviderManager` configuration display name.
    public static let vpnConfigurationName = "TestKit"
    /// `NEVPNProtocol.serverAddress` placeholder; the tunnel is local.
    public static let vpnServerAddress = "TestKit"

    // MARK: DNS tunnel

    /// Virtual DNS server the tunnel advertises to the system.
    public static let virtualDNSAddress = "198.18.0.1"
    /// Virtual interface address of the tunnel (no traffic is routed through it).
    public static let tunnelAddress = "198.18.0.2"
    /// Only this host route is added; the default route is never captured.
    public static let virtualDNSRoute = "198.18.0.1/32"
    public static let dnsPort: UInt16 = 53
    public static let tunnelMTU = 1500
    public static let defaultUpstreamDNS = "1.1.1.1"
    public static let dnsTTL: UInt32 = 60
    /// In-flight upstream queries allowed at the same time.
    public static let maxConcurrentForwarders = 64
    public static let forwarderTimeoutSeconds: TimeInterval = 3
    public static let queryLogCapacity = 200
    public static let queryLogFlushInterval: TimeInterval = 2

    // MARK: Proxy tunnel (module 2)

    public static let proxyPort: UInt16 = 9090
    public static let bodyCaptureLimitBytes = 1_048_576
    public static let cacheMaxBytes = 200 * 1_024 * 1_024
    public static let retentionDays = 3
    public static let maxProxyConnections = 128
    public static let proxyIdleTimeoutSeconds: TimeInterval = 60
    /// Pinning auto-bypass: this many client-side TLS handshake failures for
    /// one host inside the window add the host to `auto-bypass.json`.
    public static let pinningFailureThreshold = 3
    public static let pinningFailureWindowSeconds: TimeInterval = 600
    public static let autoBypassMaxEntries = 500

    // MARK: App Group files

    public enum FileName {
        public static let profiles = "profiles.json"
        public static let activeProfile = "active-profile.json"
        public static let settings = "settings.json"
        public static let queryLog = "query-log.json"
        public static let captureDatabase = "capture.sqlite"
        public static let rootCertificate = "ca.cer"
        public static let inspectSettings = "inspect-settings.json"
        public static let autoBypass = "auto-bypass.json"
        public static let ruleSets = "rule-sets.json"
        public static let bodiesDirectory = "bodies"
        public static let mapLocalDirectory = "MapLocal"
    }

    // MARK: Darwin notifications (extension -> app)

    public enum Notification {
        public static let logUpdated = "com.pan.testkit.log-updated"
        public static let sessionsUpdated = "com.pan.testkit.sessions-updated"
        public static let captureStateChanged = "com.pan.testkit.capture-state-changed"
        /// A host was added to `auto-bypass.json` after repeated TLS handshake
        /// failures (likely certificate pinning).
        public static let autoBypassAdded = "com.pan.testkit.auto-bypass-added"
    }

    // MARK: Provider commands (app -> extension via sendProviderMessage)

    public enum Command {
        public static let reload = "reload"
        public static let clearLogs = "clearLogs"
        public static let clearCapture = "clearCapture"
        public static let pause = "pause"
        public static let resume = "resume"
        public static let wipe = "wipe"
    }

    // MARK: Logging

    public static let tunnelLogSubsystem = "com.pan.testkit.tunnel"
    public static let appLogSubsystem = "com.pan.testkit.app"
    /// NSError domain used for errors that cross the app/extension boundary.
    public static let tunnelErrorDomain = "com.pan.testkit.tunnel"
}
