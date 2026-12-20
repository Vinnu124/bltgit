import Foundation

/// Git's pkt-line framing: a 4-digit hex length prefix (which counts itself)
/// followed by that many bytes minus four, with `0000` as a flush marker.
public enum PktLine {

    /// The flush packet, `"0000"`, which ends a phase of the protocol.
    public static let flush = Data("0000".utf8)

    /// Largest total packet size the 4-hex-digit prefix can express.
    public static let maxPacketLength = 0xFFFF

    /// Largest payload that fits in one packet.
    public static let maxPayloadLength = maxPacketLength - 4

    // MARK: - Encoding

    /// Frames `data` as a single pkt-line.
    ///
    /// - Throws: ``BltGitError/protocolViolation(_:)`` if the payload is too
    ///   large for one packet. The original code formatted the length with
    ///   `String(format: "%04x", length)` and did not check the bound, so a
    ///   payload of 65532 bytes or more produced a *five* digit prefix. The
    ///   receiver would then read the first four digits as the length, treat the
    ///   fifth as payload, and every subsequent packet on the connection would
    ///   be misframed — a silent stream corruption rather than an error.
    public static func encode(_ data: Data) throws -> Data {
        guard data.count <= maxPayloadLength else {
            throw BltGitError.protocolViolation(
                "pkt-line payload of \(data.count) bytes exceeds the \(maxPayloadLength) byte maximum")
        }
        var packet = Data(capacity: data.count + 4)
        packet.append(contentsOf: String(format: "%04x", data.count + 4).utf8)
        packet.append(data)
        return packet
    }

    /// Frames `string` as a single pkt-line.
    public static func encode(_ string: String) throws -> Data {
        try encode(Data(string.utf8))
    }

    /// Frames `string` as one or more pkt-lines, splitting on UTF-8 boundaries
    /// if it is too long for a single packet.
    ///
    /// Used for peer-supplied text such as commit subjects, which bltgit does
    /// not control the length of.
    public static func encodeChunked(_ string: String) -> [Data] {
        let bytes = Data(string.utf8)
        guard bytes.count > maxPayloadLength else {
            // Cannot throw: the guard proves the payload fits.
            return [(try? encode(bytes)) ?? flush]
        }
        var packets: [Data] = []
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            let end = bytes.index(offset, offsetBy: maxPayloadLength, limitedBy: bytes.endIndex)
                ?? bytes.endIndex
            if let packet = try? encode(Data(bytes[offset..<end])) {
                packets.append(packet)
            }
            offset = end
        }
        return packets
    }

    // MARK: - Decoding

    /// Reads one pkt-line from `stream`.
    ///
    /// - Returns: the payload, or `nil` for a flush packet.
    public static func decodeFrom(stream: DataStream) async throws -> Data? {
        let lengthData = try await stream.read(count: 4)
        let length = try decodeLength(lengthData)

        switch length {
        case 0:
            return nil                      // flush-pkt
        case 1, 2, 3:
            // 0001/0002 are delim/response-end markers in protocol v2, which
            // bltgit does not speak; 0003 is not defined at all.
            throw BltGitError.protocolViolation("unsupported pkt-line marker \(length)")
        case 4:
            return Data()                   // empty but well-formed packet
        default:
            return try await stream.read(count: length - 4)
        }
    }

    /// Parses a 4-byte hex length prefix.
    ///
    /// Strict about what it accepts: `Int(_:radix:)` tolerates a leading `+` or
    /// `-`, so `"+12f"` and `"-001"` both parsed as numbers under the old code.
    /// A negative length then fell through the `length <= 4` guard and a
    /// positive signed one shifted the whole stream by a byte.
    public static func decodeLength(_ data: Data) throws -> Int {
        guard data.count == 4 else {
            throw BltGitError.protocolViolation("truncated pkt-line length prefix")
        }
        var value = 0
        for byte in data {
            let digit: Int
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = Int(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = Int(byte - UInt8(ascii: "a")) + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = Int(byte - UInt8(ascii: "A")) + 10
            default:
                let shown = String(decoding: data, as: UTF8.self)
                throw BltGitError.protocolViolation(
                    "pkt-line length prefix \"\(GitNames.truncatedForLog(shown, limit: 8))\" is not hex")
            }
            value = value << 4 | digit
        }
        return value
    }
}
