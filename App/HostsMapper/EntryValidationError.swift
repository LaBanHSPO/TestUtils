import Foundation
import TestKitShared

/// App-owned validation error.
///
/// Why not throw the shared errors directly? A hosted unit-test bundle links
/// `TestKitShared` a second time, so errors created by app code cannot be
/// downcast to the shared enum inside the test bundle. Mapping to an app-owned
/// type keeps the UI and the tests simple, and the mapping lives in one place.
enum EntryValidationError: Error, Equatable {
    case invalidHostname(String)
    case invalidIPv4(String)
    case invalidIPv6(String)
    case missingAddress(String)
    case duplicateHostnames([String])
    case unknown

    init(_ error: Error) {
        switch error {
        case let shared as ProfileValidationError:
            switch shared {
            case .invalidHostname(let value): self = .invalidHostname(value)
            case .invalidIPv4(let value): self = .invalidIPv4(value)
            case .invalidIPv6(let value): self = .invalidIPv6(value)
            case .missingAddress(let value): self = .missingAddress(value)
            case .duplicateHostnames(let names): self = .duplicateHostnames(names)
            }
        case let hostnameError as HostnameError:
            self = .invalidHostname(hostnameError.detail.isEmpty ? "hostname" : hostnameError.detail)
        default:
            self = .unknown
        }
    }

    var localizationKey: String {
        switch self {
        case .invalidHostname: return "profile.error.invalidHostname"
        case .invalidIPv4: return "profile.error.invalidIPv4"
        case .invalidIPv6: return "profile.error.invalidIPv6"
        case .missingAddress: return "profile.error.missingAddress"
        case .duplicateHostnames: return "profile.error.duplicateHostnames"
        case .unknown: return "common.error.unknown"
        }
    }

    var detail: String {
        switch self {
        case .invalidHostname(let value),
             .invalidIPv4(let value),
             .invalidIPv6(let value),
             .missingAddress(let value):
            return value
        case .duplicateHostnames(let names):
            return names.joined(separator: ", ")
        case .unknown:
            return ""
        }
    }
}
