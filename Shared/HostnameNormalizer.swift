import Foundation

/// Errors produced while normalizing/validating a hostname.
public enum HostnameError: Error, Equatable, Sendable {
    case empty
    case tooLong
    case emptyLabel
    case labelTooLong
    case invalidCharacter(String)
    case labelStartsWithHyphen(String)
    case labelEndsWithHyphen(String)
    case invalidWildcard
    case invalidPunycode(String)

    /// Catalog key the UI can localize. Shared code must not own UI strings.
    public var localizationKey: String {
        switch self {
        case .empty: return "hostname.error.empty"
        case .tooLong: return "hostname.error.tooLong"
        case .emptyLabel: return "hostname.error.emptyLabel"
        case .labelTooLong: return "hostname.error.labelTooLong"
        case .invalidCharacter: return "hostname.error.invalidCharacter"
        case .labelStartsWithHyphen: return "hostname.error.labelStartsWithHyphen"
        case .labelEndsWithHyphen: return "hostname.error.labelEndsWithHyphen"
        case .invalidWildcard: return "hostname.error.invalidWildcard"
        case .invalidPunycode: return "hostname.error.invalidPunycode"
        }
    }

    /// Value interpolated into the localized message.
    public var detail: String {
        switch self {
        case .invalidCharacter(let value),
             .labelStartsWithHyphen(let value),
             .labelEndsWithHyphen(let value),
             .invalidPunycode(let value):
            return value
        case .empty, .tooLong, .emptyLabel, .labelTooLong, .invalidWildcard:
            return ""
        }
    }
}

/// Normalizes and validates host names for matching and for `matchDomains`.
///
/// Rules: lowercase, strip exactly one trailing dot, IDN labels become
/// punycode, labels are LDH (1-63 chars, letters/digits/hyphen, no leading or
/// trailing hyphen), the whole name is at most 253 characters, and a wildcard
/// is only allowed as the single leading `*.` label.
public enum HostnameNormalizer {
    static let maxNameLength = 253
    static let maxLabelLength = 63

    public static func normalize(_ raw: String) throws -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { throw HostnameError.empty }
        if name.hasSuffix(".") {
            name.removeLast()
        }
        guard !name.isEmpty else { throw HostnameError.empty }

        var labels = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        var wildcard = false
        if let first = labels.first, first == "*" {
            wildcard = true
            labels.removeFirst()
        }
        guard !labels.isEmpty else { throw HostnameError.invalidWildcard }
        if labels.contains("*") {
            throw HostnameError.invalidWildcard
        }

        var output: [String] = []
        var totalLength = 0
        for label in labels {
            guard !label.isEmpty else { throw HostnameError.emptyLabel }
            guard label.utf8.count <= maxLabelLength else { throw HostnameError.labelTooLong }
            let encoded = try encodeLabel(label)
            guard encoded.utf8.count <= maxLabelLength else { throw HostnameError.labelTooLong }
            totalLength += encoded.utf8.count + 1
            output.append(encoded)
        }
        if totalLength - 1 > maxNameLength {
            throw HostnameError.tooLong
        }

        if wildcard {
            guard output.count >= 2 else { throw HostnameError.invalidWildcard }
            output.insert("*", at: 0)
        }
        return output.joined(separator: ".")
    }

    public static func normalizeOrNil(_ raw: String) -> String? {
        try? normalize(raw)
    }

    public static func isValid(_ raw: String) -> Bool {
        (try? normalize(raw)) != nil
    }

    /// `*.a.com` -> `a.com`; an exact hostname is returned unchanged.
    public static func dnsSuffix(of hostname: String) -> String {
        hostname.hasPrefix("*.") ? String(hostname.dropFirst(2)) : hostname
    }

    // MARK: - Labels

    private static func encodeLabel(_ label: String) throws -> String {
        if label.unicodeScalars.allSatisfy({ $0.isASCII }) {
            for scalar in label.unicodeScalars {
                guard isLDHCharacter(scalar) else {
                    throw HostnameError.invalidCharacter(label)
                }
            }
            if label.hasPrefix("-") { throw HostnameError.labelStartsWithHyphen(label) }
            if label.hasSuffix("-") { throw HostnameError.labelEndsWithHyphen(label) }
            if label.hasPrefix("xn--") {
                // Validate that an already-encoded label is canonical punycode.
                guard let decoded = Punycode.decode(String(label.dropFirst(4))),
                      let reencoded = Punycode.encode(decoded),
                      reencoded == String(label.dropFirst(4))
                else { throw HostnameError.invalidPunycode(label) }
            }
            return label
        }

        // International label: lowercased already, encode to punycode.
        guard let encoded = Punycode.encode(label) else {
            throw HostnameError.invalidPunycode(label)
        }
        let full = "xn--" + encoded
        guard full.utf8.count <= maxLabelLength else { throw HostnameError.labelTooLong }
        for scalar in full.unicodeScalars {
            guard isLDHCharacter(scalar) else { throw HostnameError.invalidCharacter(label) }
        }
        if full.hasSuffix("-") { throw HostnameError.labelEndsWithHyphen(label) }
        return full
    }

    private static func isLDHCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "0"..."9", "-":
            return true
        default:
            return false
        }
    }
}

/// RFC 3492 punycode, implemented in-house because Foundation has no public
/// API and the project takes no dependencies in module 1.
public enum Punycode {
    private static let base: UInt32 = 36
    private static let tMin: UInt32 = 1
    private static let tMax: UInt32 = 26
    private static let skew: UInt32 = 38
    private static let damp: UInt32 = 700
    private static let initialBias: UInt32 = 72
    private static let initialN: UInt32 = 128

    public static func encode(_ input: String) -> String? {
        let scalars = input.unicodeScalars.map { $0.value }
        guard !scalars.isEmpty else { return nil }

        var output: [UInt8] = []
        var basicCount = 0
        for value in scalars where value < 0x80 {
            output.append(UInt8(value))
            basicCount += 1
        }
        // RFC 3492 6.3: the basic code points are followed by a delimiter
        // whenever any basic code point exists.
        if basicCount > 0 {
            output.append(0x2D) // '-'
        }

        var n = initialN
        var delta: UInt32 = 0
        var bias = initialBias
        var handled = basicCount

        while handled < scalars.count {
            guard let next = scalars.filter({ $0 >= n }).min() else { return nil }
            guard let step = multipliedOrNil(next - n, UInt32(handled + 1)),
                  let newDelta = addingOrNil(delta, step)
            else { return nil }
            delta = newDelta
            n = next

            for value in scalars {
                if value < n {
                    guard let incremented = addingOrNil(delta, 1) else { return nil }
                    delta = incremented
                } else if value == n {
                    var q = delta
                    var k = base
                    while true {
                        let threshold = thresholdValue(k: k, bias: bias)
                        if q < threshold { break }
                        let digit = threshold + (q - threshold) % (base - threshold)
                        output.append(digitToBasic(digit))
                        q = (q - threshold) / (base - threshold)
                        k += base
                    }
                    output.append(digitToBasic(q))
                    bias = adapt(delta: delta, numPoints: UInt32(handled + 1), firstTime: handled == basicCount)
                    delta = 0
                    handled += 1
                }
            }

            guard let incremented = addingOrNil(delta, 1), let nextN = addingOrNil(n, 1) else { return nil }
            delta = incremented
            n = nextN
        }

        return String(bytes: output, encoding: .utf8)
    }

    public static func decode(_ input: String) -> String? {
        let bytes = Array(input.utf8)
        guard !bytes.isEmpty else { return nil }

        var output: [UInt32] = []
        var position = 0
        if let delimiter = bytes.lastIndex(of: 0x2D), delimiter > 0 {
            for byte in bytes[0..<delimiter] where byte < 0x80 {
                output.append(UInt32(byte))
            }
            if output.count != delimiter { return nil }
            position = delimiter + 1
        }

        var n = initialN
        var i: UInt32 = 0
        var bias = initialBias

        while position < bytes.count {
            let oldI = i
            var weight: UInt32 = 1
            var k = base

            while true {
                guard position < bytes.count else { return nil }
                guard let digit = basicToDigit(bytes[position]) else { return nil }
                position += 1
                guard let product = multipliedOrNil(digit, weight),
                      let newI = addingOrNil(i, product)
                else { return nil }
                i = newI

                let threshold = thresholdValue(k: k, bias: bias)
                if digit < threshold { break }
                guard let newWeight = multipliedOrNil(weight, base - threshold) else { return nil }
                weight = newWeight
                k += base
            }

            let outputCount = UInt32(output.count) + 1
            bias = adapt(delta: i - oldI, numPoints: outputCount, firstTime: oldI == 0)

            guard let nIncrement = dividingOrNil(i, outputCount),
                  let newN = addingOrNil(n, nIncrement)
            else { return nil }
            n = newN
            i = i % outputCount
            guard Unicode.Scalar(n) != nil else { return nil }
            output.insert(n, at: Int(i))
            guard let incremented = addingOrNil(i, 1) else { return nil }
            i = incremented
        }

        var scalars = String.UnicodeScalarView()
        for value in output {
            guard let scalar = Unicode.Scalar(value) else { return nil }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    // MARK: - Helpers

    private static func thresholdValue(k: UInt32, bias: UInt32) -> UInt32 {
        if k <= bias { return tMin }
        if k >= bias + tMax { return tMax }
        return k - bias
    }

    private static func digitToBasic(_ value: UInt32) -> UInt8 {
        value < 26 ? UInt8(97 + value) : UInt8(48 + (value - 26))
    }

    private static func basicToDigit(_ byte: UInt8) -> UInt32? {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"):
            return UInt32(byte - UInt8(ascii: "a"))
        case UInt8(ascii: "A")...UInt8(ascii: "Z"):
            return UInt32(byte - UInt8(ascii: "A"))
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return UInt32(byte - UInt8(ascii: "0")) + 26
        default:
            return nil
        }
    }

    private static func adapt(delta: UInt32, numPoints: UInt32, firstTime: Bool) -> UInt32 {
        var value = firstTime ? delta / damp : delta / 2
        guard let summed = addingOrNil(value, value / numPoints) else { return initialBias }
        value = summed
        var k: UInt32 = 0
        while value > ((base - tMin) * tMax) / 2 {
            value /= (base - tMin)
            k += base
        }
        guard let product = multipliedOrNil(base, value),
              let divisor = addingOrNil(value, skew),
              let quotient = dividingOrNil(product, divisor),
              let result = addingOrNil(k, quotient)
        else { return k }
        return result
    }

    private static func addingOrNil(_ lhs: UInt32, _ rhs: UInt32) -> UInt32? {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : sum
    }

    private static func multipliedOrNil(_ lhs: UInt32, _ rhs: UInt32) -> UInt32? {
        let (product, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        return overflow ? nil : product
    }

    private static func dividingOrNil(_ lhs: UInt32, _ rhs: UInt32) -> UInt32? {
        guard rhs != 0 else { return nil }
        return lhs / rhs
    }
}
