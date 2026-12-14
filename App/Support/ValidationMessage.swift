import Foundation
import TestKitShared

/// Turns a shared validation error into a localized message. The Shared module
/// owns keys, never strings, because the extension has no string catalog.
enum ValidationMessage {
    static func text(for error: Error) -> String {
        if let error = error as? EntryValidationError {
            return format(key: error.localizationKey, detail: error.detail)
        }
        if let error = error as? ProfileValidationError {
            return format(key: error.localizationKey, detail: error.detail)
        }
        if let error = error as? HostnameError {
            return format(key: error.localizationKey, detail: error.detail)
        }
        if let error = error as? SettingsValidationError {
            return format(key: error.localizationKey, detail: error.detail)
        }
        return String(localized: "common.error.unknown")
    }

    private static func format(key: String, detail: String) -> String {
        let format = String(localized: String.LocalizationValue(key))
        return detail.isEmpty ? format : String(format: format, detail)
    }
}
