import Foundation

/// A line the parser could not use, reported with its 1-based line number.
public struct SkippedHostsLine: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case missingAddress
        case missingHostname
        case invalidAddress(String)
        case invalidHostname(String)
        case duplicateHostname(String)

        /// Catalog key the UI localizes.
        public var localizationKey: String {
            switch self {
            case .missingAddress: return "hosts.import.skip.missingAddress"
            case .missingHostname: return "hosts.import.skip.missingHostname"
            case .invalidAddress: return "hosts.import.skip.invalidAddress"
            case .invalidHostname: return "hosts.import.skip.invalidHostname"
            case .duplicateHostname: return "hosts.import.skip.duplicateHostname"
            }
        }

        /// Values to interpolate into the localized message.
        public var arguments: [String] {
            switch self {
            case .missingAddress, .missingHostname: return []
            case .invalidAddress(let value), .invalidHostname(let value), .duplicateHostname(let value):
                return [value]
            }
        }
    }

    public let lineNumber: Int
    public let text: String
    public let reason: Reason

    public init(lineNumber: Int, text: String, reason: Reason) {
        self.lineNumber = lineNumber
        self.text = text
        self.reason = reason
    }
}

public struct HostsParseResult: Equatable, Sendable {
    public var entries: [HostEntry]
    public var skipped: [SkippedHostsLine]

    public init(entries: [HostEntry] = [], skipped: [SkippedHostsLine] = []) {
        self.entries = entries
        self.skipped = skipped
    }
}

/// `/etc/hosts` format import and export.
///
/// Import understands `#` comments (whole line and inline), several hostnames
/// per line, IPv6 lines, and blank lines. A hostname that appears on both an
/// IPv4 and an IPv6 line merges into one entry. Every unusable line is reported
/// with its line number instead of failing the whole import.
public enum HostsFileCodec {
    public static func parse(_ text: String) -> HostsParseResult {
        var entries: [HostEntry] = []
        var indexByHostname: [String: Int] = [:]
        var skipped: [SkippedHostsLine] = []

        let lines = text.components(separatedBy: .newlines)
        for (offset, rawLine) in lines.enumerated() {
            let lineNumber = offset + 1
            let content: String
            if let hashIndex = rawLine.firstIndex(of: "#") {
                content = String(rawLine[rawLine.startIndex..<hashIndex])
            } else {
                content = rawLine
            }
            let trimmed = content.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            let tokens = trimmed
                .split(whereSeparator: { $0 == " " || $0 == "\t" })
                .map(String.init)
            guard let address = tokens.first else { continue }
            guard tokens.count >= 2 else {
                skipped.append(SkippedHostsLine(
                    lineNumber: lineNumber,
                    text: rawLine,
                    reason: .missingHostname
                ))
                continue
            }

            let isIPv4 = IPValidator.isValidIPv4(address)
            let isIPv6 = IPValidator.isValidIPv6(address)
            guard isIPv4 || isIPv6 else {
                skipped.append(SkippedHostsLine(
                    lineNumber: lineNumber,
                    text: rawLine,
                    reason: .invalidAddress(address)
                ))
                continue
            }

            for rawHost in tokens.dropFirst() {
                guard let hostname = HostnameNormalizer.normalizeOrNil(rawHost) else {
                    skipped.append(SkippedHostsLine(
                        lineNumber: lineNumber,
                        text: rawLine,
                        reason: .invalidHostname(rawHost)
                    ))
                    continue
                }

                if let index = indexByHostname[hostname] {
                    var entry = entries[index]
                    if isIPv6 {
                        if entry.ipv6OrNil == nil {
                            entry.ipv6 = address
                            entries[index] = entry
                        } else {
                            skipped.append(SkippedHostsLine(
                                lineNumber: lineNumber,
                                text: rawLine,
                                reason: .duplicateHostname(hostname)
                            ))
                        }
                    } else {
                        if !entry.hasIPv4 {
                            entry.ipv4 = address
                            entries[index] = entry
                        } else {
                            skipped.append(SkippedHostsLine(
                                lineNumber: lineNumber,
                                text: rawLine,
                                reason: .duplicateHostname(hostname)
                            ))
                        }
                    }
                } else {
                    let entry = HostEntry(
                        hostname: hostname,
                        ipv4: isIPv4 ? address : "",
                        ipv6: isIPv6 ? address : nil
                    )
                    entries.append(entry)
                    indexByHostname[hostname] = entries.count - 1
                }
            }
        }

        return HostsParseResult(entries: entries, skipped: skipped)
    }

    /// Exports in hosts format. The note becomes a comment above the entry.
    public static func export(_ entries: [HostEntry]) -> String {
        var lines: [String] = [
            "# TestKit hosts export",
            "# <ipv4 or ipv6> <hostname>",
            ""
        ]
        for entry in entries {
            let note = entry.note.trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty {
                for noteLine in note.components(separatedBy: .newlines) {
                    lines.append("# \(noteLine)")
                }
            }
            if let ipv4 = entry.ipv4OrNil {
                lines.append("\(ipv4) \(entry.hostname)")
            }
            if let ipv6 = entry.ipv6OrNil {
                lines.append("\(ipv6) \(entry.hostname)")
            }
            if entry.ipv4OrNil == nil && entry.ipv6OrNil == nil {
                lines.append("# (no address) \(entry.hostname)")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }
}
