import CryptoKit
import Foundation

extension UUID {
    /// A version 7 UUID (RFC 9562): the Unix time in milliseconds, then random bits. Marfa takes an item ID
    /// only in this form, so a memo keeps its ID when its library moves into Marfa.
    static func v7(at date: Date = .now) -> UUID {
        var generator = SystemRandomNumberGenerator()
        return v7(at: date, bits: (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// A version 7 UUID whose other bits come from `name`, so the same time and name always give the same ID.
    static func v7(at date: Date, naming name: String) -> UUID {
        v7(at: date, bits: Array(SHA256.hash(data: Data(name.utf8)).prefix(16)))
    }

    private static func v7(at date: Date, bits: [UInt8]) -> UUID {
        var bytes = bits
        let milliseconds = UInt64(max(0, (date.timeIntervalSince1970 * 1000).rounded(.down)))
        for index in 0..<6 { bytes[index] = UInt8(truncatingIfNeeded: milliseconds >> (8 * (5 - index))) }
        bytes[6] = bytes[6] & 0x0F | 0x70
        bytes[8] = bytes[8] & 0x3F | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    var isVersion7: Bool { uuid.6 >> 4 == 7 && uuid.8 >> 6 == 0b10 }

    /// The ID as Marfa writes it: lowercase.
    var marfaID: String { uuidString.lowercased() }
}
