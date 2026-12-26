import Foundation

/// Pure-Swift, memory-safe decoder for macOS Messages `message.attributedBody` BLOBs.
///
/// Avoids deprecated/unsafe `NSUnarchiver` Objective-C class instantiation by parsing
/// the NeXTSTEP `streamtyped` binary format directly (with a `bplist00` fallback).
public enum AttributedBodyDecoder {
    private static let streamTypedHeader = Data([
        0x04, 0x0b, 0x73, 0x74, 0x72, 0x65, 0x61, 0x6d,
        0x74, 0x79, 0x70, 0x65, 0x64
    ]) // \x04\x0bstreamtyped
    private static let nsStringUTF8Marker = Data([0x84, 0x01, 0x2b]) // 0x84 0x01 '+'
    private static let nsStringCStringMarker = Data([0x84, 0x01, 0x2a]) // 0x84 0x01 '*'
    private static let bplistHeader = Data("bplist00".utf8)

    /// Extracts plain UTF-8 message text from `attributedBody`, stripping inline
    /// attachment object-replacement characters (`U+FFFC`).
    public static func decode(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }

        let raw: String?
        if data.starts(with: streamTypedHeader) {
            raw = decodeStreamTyped(data)
        } else if data.starts(with: bplistHeader) {
            raw = decodeBinaryPlist(data)
        } else {
            raw = nil
        }

        guard let text = raw else { return nil }
        return sanitize(text)
    }

    /// Cleans inline attachment placeholders (`\u{FFFC}`) and control artifacts.
    public static func sanitize(_ text: String) -> String? {
        let stripped = text
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "\u{FFFD}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? nil : stripped
    }

    private static func decodeStreamTyped(_ data: Data) -> String? {
        let bytes = Array(data)
        guard bytes.count > streamTypedHeader.count else { return nil }

        // Locate the NSString / NSMutableString class marker first so we start scanning
        // right before the root NSAttributedString's string payload and never accidentally
        // pick up earlier metadata bytes.
        let nsStringToken = Array("NSString".utf8)
        let searchStart: Int
        if let nsStringRange = findSubsequence(nsStringToken, in: bytes, from: streamTypedHeader.count) {
            searchStart = nsStringRange.upperBound
        } else {
            searchStart = streamTypedHeader.count
        }

        // Primary format used by NSString in streamtyped: `0x84 0x01 0x2b <length> <utf8-bytes> 0x86`
        if let text = extractStringAfterMarker(Array(nsStringUTF8Marker), in: bytes, from: searchStart) {
            return text
        }

        // Secondary format (`*` C-string): `0x84 0x01 0x2a <length> <utf8-bytes>`
        if let text = extractStringAfterMarker(Array(nsStringCStringMarker), in: bytes, from: searchStart) {
            return text
        }

        return nil
    }

    private static func extractStringAfterMarker(
        _ marker: [UInt8],
        in bytes: [UInt8],
        from startIndex: Int
    ) -> String? {
        var cursor = startIndex
        while let markerRange = findSubsequence(marker, in: bytes, from: cursor) {
            let lengthStart = markerRange.upperBound
            if let (length, payloadStart) = readTypedStreamLength(in: bytes, at: lengthStart),
               length >= 0,
               payloadStart <= bytes.count,
               length <= bytes.count - payloadStart {
                let payloadEnd = payloadStart + length
                // In valid NSString streamtyped archives, the string payload is immediately
                // followed by `0x86` (end-of-object marker) or end of stream.
                let validTerminator = (payloadEnd == bytes.count) || (bytes[payloadEnd] == 0x86)
                if validTerminator {
                    let slice = Data(bytes[payloadStart..<payloadEnd])
                    if let decoded = String(data: slice, encoding: .utf8) {
                        return decoded
                    }
                }
            }
            cursor = markerRange.lowerBound + 1
        }
        return nil
    }

    /// Decodes a NeXTSTEP typedstream unsigned length integer.
    /// - `0x00...0x7f`: 1-byte literal length (0..127)
    /// - `0x81`: 2-byte little-endian unsigned integer
    /// - `0x82`: 4-byte little-endian unsigned integer
    /// - `0x83`: 8-byte little-endian unsigned integer
    private static func readTypedStreamLength(in bytes: [UInt8], at index: Int) -> (length: Int, nextIndex: Int)? {
        guard index < bytes.count else { return nil }
        let tag = bytes[index]

        if tag <= 0x7f {
            return (Int(tag), index + 1)
        }

        switch tag {
        case 0x81:
            guard index + 2 < bytes.count else { return nil }
            let value = UInt16(bytes[index + 1]) | (UInt16(bytes[index + 2]) << 8)
            return (Int(value), index + 3)
        case 0x82:
            guard index + 4 < bytes.count else { return nil }
            let value =
                UInt32(bytes[index + 1]) |
                (UInt32(bytes[index + 2]) << 8) |
                (UInt32(bytes[index + 3]) << 16) |
                (UInt32(bytes[index + 4]) << 24)
            guard let length = Int(exactly: value) else { return nil }
            return (length, index + 5)
        case 0x83:
            guard index + 8 < bytes.count else { return nil }
            var value: UInt64 = 0
            for shift in 0..<8 {
                value |= UInt64(bytes[index + 1 + shift]) << UInt64(shift * 8)
            }
            guard let length = Int(exactly: value) else { return nil }
            return (length, index + 9)
        default:
            return nil
        }
    }

    private static func findSubsequence(
        _ needle: [UInt8],
        in haystack: [UInt8],
        from startIndex: Int
    ) -> Range<Int>? {
        guard !needle.isEmpty, startIndex >= 0, startIndex + needle.count <= haystack.count else {
            return nil
        }
        let lastPossible = haystack.count - needle.count
        var i = startIndex
        while i <= lastPossible {
            var matched = true
            for j in 0..<needle.count {
                if haystack[i + j] != needle[j] {
                    matched = false
                    break
                }
            }
            if matched {
                return i..<(i + needle.count)
            }
            i += 1
        }
        return nil
    }

    /// Fallback for NSKeyedArchiver binary plist blobs (rare, defensive).
    private static func decodeBinaryPlist(_ data: Data) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any],
              let objects = plist["$objects"] as? [Any] else {
            return nil
        }

        // In keyed archives of NSAttributedString, the primary text string appears near the
        // start of `$objects` as a plain String (after "$null").
        for item in objects {
            if let dict = item as? [String: Any],
               let nsString = dict["NS.string"] as? String {
                return nsString
            }
        }
        for item in objects {
            if let str = item as? String, str != "$null", !str.hasPrefix("__kIM"), !str.hasPrefix("NS") {
                return str
            }
        }
        return nil
    }
}
