import Foundation

/// Commands sent from the app to the extension through
/// `NETunnelProviderSession.sendProviderMessage`, plus the acknowledgement the
/// extension sends back. Messages carry a command name only — never data.
public struct ProviderCommand: Codable, Equatable, Sendable {
    public var name: String
    public var success: Bool?
    public var message: String?

    public init(name: String, success: Bool? = nil, message: String? = nil) {
        self.name = name
        self.success = success
        self.message = message
    }

    public func encoded() -> Data {
        (try? JSONEncoder().encode(self)) ?? Data(name.utf8)
    }

    /// Decodes a command, tolerating a plain UTF-8 command name from older code.
    public static func decode(_ data: Data) -> String? {
        if let command = try? JSONDecoder().decode(ProviderCommand.self, from: data) {
            return command.name
        }
        return String(data: data, encoding: .utf8)
    }

    public static func ack(success: Bool, message: String? = nil) -> ProviderCommand {
        ProviderCommand(name: "ack", success: success, message: message)
    }
}

/// Error codes the app uses to turn a tunnel failure into a readable message.
public enum TunnelErrorCode: Int, Sendable {
    case unknown = 0
    case noEnabledEntries = 1
    case settingsApplyFailed = 2
    case proxyStartFailed = 3
    case certificateMissing = 4

    public var localizationKey: String {
        switch self {
        case .unknown: return "tunnel.error.unknown"
        case .noEnabledEntries: return "tunnel.error.noEnabledEntries"
        case .settingsApplyFailed: return "tunnel.error.settingsApplyFailed"
        case .proxyStartFailed: return "tunnel.error.proxyStartFailed"
        case .certificateMissing: return "tunnel.error.certificateMissing"
        }
    }
}
