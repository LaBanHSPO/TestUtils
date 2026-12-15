import Foundation

/// Pure validation for the rule editor. Returns localization keys (the app owns
/// the strings), in a stable order and without duplicates. The proxy does not
/// depend on this: it clamps and tolerates bad values on its own, so a rule that
/// slipped past the editor degrades to a no-op instead of a crash.
public enum RuleValidator {
    public enum ErrorKey {
        public static let invalidRegex = "rule.error.invalidRegex"
        public static let statusRange = "rule.error.statusRange"
        public static let delayRange = "rule.error.delayRange"
    }

    /// Error keys for the whole rule; empty when the rule is valid.
    public static func errors(for rule: Rule) -> [String] {
        var keys: [String] = []
        if let path = rule.match.path, path.kind == .regex, !path.value.isEmpty,
           !isValidRegex(path.value) {
            keys.append(ErrorKey.invalidRegex)
        }
        for action in rule.requestActions + rule.responseActions {
            keys.append(contentsOf: errors(for: action))
        }
        var seen = Set<String>()
        return keys.filter { seen.insert($0).inserted }
    }

    /// Error keys for one action.
    public static func errors(for action: RuleAction) -> [String] {
        var keys: [String] = []
        switch action.kind {
        case .replaceBody:
            if action.bodyEdit == .regex, let find = action.find, !find.isEmpty, !isValidRegex(find) {
                keys.append(ErrorKey.invalidRegex)
            }
        case .setStatus:
            if !isValidStatus(action.status) {
                keys.append(ErrorKey.statusRange)
            }
        case .block:
            // Status is optional for block (defaults to 403).
            if let status = action.status, !RuleLimits.statusRange.contains(status) {
                keys.append(ErrorKey.statusRange)
            }
        case .mapLocal:
            if let status = action.mapLocalStatus, !RuleLimits.statusRange.contains(status) {
                keys.append(ErrorKey.statusRange)
            }
        case .delay:
            if let delay = action.delayMs, !RuleLimits.delayRangeMs.contains(delay) {
                keys.append(ErrorKey.delayRange)
            }
        case .addHeader, .replaceHeader, .removeHeader, .mapRemote:
            break
        }
        return keys
    }

    public static func isValidRegex(_ pattern: String) -> Bool {
        (try? NSRegularExpression(pattern: pattern)) != nil
    }

    static func isValidStatus(_ status: Int?) -> Bool {
        guard let status else { return false }
        return RuleLimits.statusRange.contains(status)
    }
}
