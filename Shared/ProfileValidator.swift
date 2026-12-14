import Foundation

public enum ProfileValidationError: Error, Equatable, Sendable {
    case duplicateHostnames([String])
    case invalidHostname(String)
    case invalidIPv4(String)
    case invalidIPv6(String)
    case missingAddress(String)

    /// Catalog key the UI localizes; arguments are joined for display.
    public var localizationKey: String {
        switch self {
        case .duplicateHostnames: return "profile.error.duplicateHostnames"
        case .invalidHostname: return "profile.error.invalidHostname"
        case .invalidIPv4: return "profile.error.invalidIPv4"
        case .invalidIPv6: return "profile.error.invalidIPv6"
        case .missingAddress: return "profile.error.missingAddress"
        }
    }

    /// Human-readable detail used inside localized format strings.
    public var detail: String {
        switch self {
        case .duplicateHostnames(let names): return names.joined(separator: ", ")
        case .invalidHostname(let value): return value
        case .invalidIPv4(let value): return value
        case .invalidIPv6(let value): return value
        case .missingAddress(let hostname): return hostname
        }
    }
}

/// Cross-entry validation. Single-entry validation lives in `HostEntryValidator`
/// so the editor can show field-level errors.
public enum ProfileValidator {
    /// Duplicate hostnames inside one profile, in first-seen order.
    public static func duplicateHostnames(in entries: [HostEntry]) -> [String] {
        var seen = Set<String>()
        var duplicates: [String] = []
        var reported = Set<String>()
        for entry in entries {
            let name = HostnameNormalizer.normalizeOrNil(entry.hostname) ?? entry.hostname
            if seen.contains(name) {
                if !reported.contains(name) {
                    duplicates.append(name)
                    reported.insert(name)
                }
            } else {
                seen.insert(name)
            }
        }
        return duplicates
    }

    public static func validate(entries: [HostEntry]) throws {
        for entry in entries {
            try HostEntryValidator.validate(entry)
        }
        let duplicates = duplicateHostnames(in: entries)
        if !duplicates.isEmpty {
            throw ProfileValidationError.duplicateHostnames(duplicates)
        }
    }

    public static func validate(_ profile: Profile) throws {
        try validate(entries: profile.entries)
    }
}

/// Field-level validation for one entry, reused by the editor and by the
/// profile-level validator.
public enum HostEntryValidator {
    public static func validate(_ entry: HostEntry) throws {
        guard let normalized = HostnameNormalizer.normalizeOrNil(entry.hostname) else {
            throw ProfileValidationError.invalidHostname(entry.hostname)
        }
        _ = normalized
        if entry.hasIPv4, !IPValidator.isValidIPv4(entry.ipv4) {
            throw ProfileValidationError.invalidIPv4(entry.ipv4)
        }
        if let ipv6 = entry.ipv6OrNil, !IPValidator.isValidIPv6(ipv6) {
            throw ProfileValidationError.invalidIPv6(ipv6)
        }
        if !entry.hasAnyAddress {
            throw ProfileValidationError.missingAddress(entry.hostname)
        }
    }
}
