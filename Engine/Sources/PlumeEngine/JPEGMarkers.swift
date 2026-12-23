import Foundation

/// Marker-level edits of a JPEG stream (ITU-T T.81, annex B: a marker is 0xFF then a code; every marker between SOI
/// and SOS except TEM and RSTn carries a two-byte big-endian length that counts itself).
enum JPEGMarkers {
    /// The APP2 identifier of an embedded ICC profile (ICC.1, annex B.4): "ICC_PROFILE" and a NUL byte.
    static let iccIdentifier = Data("ICC_PROFILE".utf8) + Data([0])

    /// `jpeg` without its APP2 « ICC_PROFILE » segments (all chunks of the profile). Everything else is kept byte for
    /// byte: APP0 (JFIF), APP14 (Adobe: it says how the components are transformed, so removing it would change the
    /// colours), other APP2 segments, the tables, and the scan data from SOS on.
    ///
    /// Any ICC profile ImageIO may embed is useless in a PDF: the image dictionary's /ColorSpace says how the samples
    /// are interpreted (ISO 32000-1, 8.9.5), so it only adds bytes. When the header cannot be parsed (no SOI, a
    /// truncated or invalid segment, no SOS), the input is returned unchanged.
    static func strippingICC(_ jpeg: Data) -> Data {
        let bytes = [UInt8](jpeg)
        guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return jpeg }
        var output = [UInt8]()
        output.reserveCapacity(bytes.count)
        output += [0xFF, 0xD8]
        var index = 2
        var removed = false
        while index < bytes.count {
            guard bytes[index] == 0xFF else { return jpeg }
            // Fill bytes: any number of 0xFF may precede a marker code (T.81, B.1.1.2).
            var codeIndex = index + 1
            while codeIndex < bytes.count, bytes[codeIndex] == 0xFF { codeIndex += 1 }
            guard codeIndex < bytes.count else { return jpeg }
            let code = bytes[codeIndex]
            switch code {
            case 0x00, 0xD8, 0xD9:
                // A stuffed zero, a second SOI or EOI before any scan: not a header we understand.
                return jpeg
            case 0x01, 0xD0...0xD7:
                // TEM and RSTn have no length.
                output += [0xFF, code]
                index = codeIndex + 1
                continue
            default:
                break
            }
            guard codeIndex + 2 < bytes.count else { return jpeg }
            let length = Int(bytes[codeIndex + 1]) << 8 | Int(bytes[codeIndex + 2])
            let end = codeIndex + 1 + length
            guard length >= 2, end <= bytes.count else { return jpeg }
            if code == 0xDA {
                // SOS: the rest (scan data, further tables and scans, EOI) is copied as it is.
                output += [0xFF]
                output += bytes[codeIndex..<bytes.count]
                return removed ? Data(output) : jpeg
            }
            let payload = bytes[(codeIndex + 3)..<end]
            if code == 0xE2, payload.starts(with: iccIdentifier) {
                removed = true
            } else {
                output += [0xFF]
                output += bytes[codeIndex..<end]
            }
            index = end
        }
        return jpeg
    }
}
