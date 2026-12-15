import Compression
import Foundation
import UIKit

/// Display-only body helpers: decompression, JSON pretty printing, hex dump.
/// Nothing here writes to the capture store; bodies are decoded in memory for
/// the detail screen only.
enum BodyContent {
    /// Hard cap for decoded output so a malicious gzip bomb cannot exhaust the
    /// app's memory from the detail screen alone.
    static let maximumDecodedBytes = 16 * 1_024 * 1_024
    static let hexDumpLimit = 64 * 1_024

    /// Decodes gzip/deflate/brotli bodies. Returns the original data when the
    /// encoding is unknown or decoding fails.
    static func decoded(_ data: Data, contentEncoding: String?) -> (data: Data, decoded: Bool) {
        guard let encoding = contentEncoding?.lowercased(), !encoding.isEmpty else {
            return (data, false)
        }
        let bytes = [UInt8](data)
        switch encoding {
        case "gzip", "x-gzip":
            if let inflated = inflateGzip(bytes) {
                return (inflated, true)
            }
        case "deflate":
            if let inflated = inflateRaw(bytes) {
                return (inflated, true)
            }
            // Some servers send a zlib wrapper (2-byte header + adler32).
            if bytes.count > 6, let inflated = inflateRaw(Array(bytes[2..<(bytes.count - 4)])) {
                return (inflated, true)
            }
        case "br":
            if let inflated = inflate(bytes, algorithm: COMPRESSION_BROTLI) {
                return (inflated, true)
            }
        default:
            break
        }
        return (data, false)
    }

    static func prettyJSON(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        guard let pretty = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return nil }
        return String(decoding: pretty, as: UTF8.self)
    }

    static func text(_ data: Data) -> String? {
        guard !data.isEmpty else { return "" }
        guard let string = String(data: data, encoding: .utf8) else { return nil }
        // Reject binary that happens to decode as UTF-8 (control characters).
        let controlCount = string.unicodeScalars.filter {
            $0.value < 0x20 && $0 != "\n" && $0 != "\r" && $0 != "\t"
        }.count
        guard controlCount * 100 < max(1, string.unicodeScalars.count) else { return nil }
        return string
    }

    static func isImage(_ contentType: String?) -> Bool {
        contentType?.lowercased().hasPrefix("image/") == true
    }

    /// Decodes an `application/x-www-form-urlencoded` body into ordered pairs
    /// for the detail screen table. Returns nil for other content types.
    static func formFields(_ data: Data, contentType: String?) -> [(name: String, value: String)]? {
        guard let contentType = contentType?.lowercased(),
              contentType.contains("application/x-www-form-urlencoded"),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        return text
            .split(separator: "&", omittingEmptySubsequences: true)
            .map { pair in
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let name = String(parts.first ?? "").removingPercentEncoding ?? String(parts.first ?? "")
                let rawValue = parts.count > 1 ? String(parts[1]) : ""
                let value = rawValue.replacingOccurrences(of: "+", with: " ")
                    .removingPercentEncoding ?? rawValue
                return (name: name, value: value)
            }
    }

    static func hexDump(_ data: Data, limit: Int = hexDumpLimit) -> String {
        let slice = data.prefix(limit)
        let bytes = [UInt8](slice)
        var lines: [String] = []
        lines.reserveCapacity(bytes.count / 16 + 1)
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + 16, bytes.count)
            let chunk = bytes[offset..<end]
            let hex = chunk.map { String(format: "%02x", $0) }.joined(separator: " ")
            let padded = hex.padding(toLength: 16 * 3 - 1, withPad: " ", startingAt: 0)
            let ascii = chunk.map { byte -> Character in
                byte >= 0x20 && byte < 0x7F ? Character(UnicodeScalar(byte)) : "."
            }
            lines.append(String(format: "%08x  %@  |%@|", offset, padded, String(ascii)))
            offset = end
        }
        if data.count > limit {
            lines.append("… \(data.count - limit) more bytes")
        }
        return lines.joined(separator: "\n")
    }

    static func byteCount(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }

    // MARK: - Inflate

    private static func inflateGzip(_ bytes: [UInt8]) -> Data? {
        guard bytes.count > 18, bytes[0] == 0x1F, bytes[1] == 0x8B else { return nil }
        var offset = 10
        let flags = bytes[3]
        if flags & 0x04 != 0 { // FEXTRA
            guard offset + 2 <= bytes.count else { return nil }
            let extraLength = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + extraLength
        }
        if flags & 0x08 != 0 { // FNAME
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x10 != 0 { // FCOMMENT
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x02 != 0 { offset += 2 } // FHCRC
        guard offset < bytes.count - 8 else { return nil }
        let body = Array(bytes[offset..<(bytes.count - 8)])
        return inflateRaw(body)
    }

    private static func inflateRaw(_ bytes: [UInt8]) -> Data? {
        inflate(bytes, algorithm: COMPRESSION_ZLIB)
    }

    private static func inflate(_ bytes: [UInt8], algorithm: compression_algorithm) -> Data? {
        guard !bytes.isEmpty else { return nil }
        var capacity = max(bytes.count * 4, 64 * 1_024)
        while capacity <= maximumDecodedBytes {
            var destination = [UInt8](repeating: 0, count: capacity)
            let produced = bytes.withUnsafeBufferPointer { source -> Int in
                guard let base = source.baseAddress else { return 0 }
                return destination.withUnsafeMutableBufferPointer { output -> Int in
                    guard let outBase = output.baseAddress else { return 0 }
                    return compression_decode_buffer(
                        outBase,
                        capacity,
                        base,
                        bytes.count,
                        nil,
                        algorithm
                    )
                }
            }
            if produced > 0 {
                return Data(destination[0..<produced])
            }
            capacity *= 4
        }
        return nil
    }
}
