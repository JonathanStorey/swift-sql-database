import Foundation

/// A `UUID`'s text, read and written byte by byte. Foundation goes through C's `sscanf` on Linux, and through a `String` that
/// every use allocates, which made a `UUID` the slowest part of reading a value.
extension UUID {
    /// The UUID that `utf8` spells as 8-4-4-4-12 hexadecimal digits, or nil for anything else. Lowercase digits, which
    /// ``text`` never writes, are read only when `isCaseSensitive` is false.
    init?(utf8: UnsafeBufferPointer<UInt8>, isCaseSensitive: Bool = false) {
        guard utf8.count == 36 else { return nil }
        var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let isValid: Bool = withUnsafeMutableBytes(of: &uuid) { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
            var position: Int = 0
            for offset: Int in 0..<16 {
                // A hyphen before bytes 4, 6, 8 and 10.
                if offset == 4 || offset == 6 || offset == 8 || offset == 10 {
                    guard utf8[position] == UInt8(ascii: "-") else { return false }
                    position += 1
                }
                var byte: UInt8 = 0
                for unit: UInt8 in utf8[position..<position + 2] {
                    switch unit {
                    case UInt8(ascii: "0")...UInt8(ascii: "9"): byte = byte << 4 | (unit - UInt8(ascii: "0"))
                    case UInt8(ascii: "A")...UInt8(ascii: "F"): byte = byte << 4 | (unit - UInt8(ascii: "A") + 10)
                    case UInt8(ascii: "a")...UInt8(ascii: "f") where !isCaseSensitive: byte = byte << 4 | (unit - UInt8(ascii: "a") + 10)
                    default: return false
                    }
                }
                bytes[offset] = byte
                position += 2
            }
            return true
        }
        guard isValid else { return nil }
        self.init(uuid: uuid)
    }

    /// The same text as `uuidString`, written straight into the string's own storage.
    var text: String {
        withUnsafeBytes(of: uuid) { (bytes: UnsafeRawBufferPointer) -> String in
            String(unsafeUninitializedCapacity: 36) { (text: UnsafeMutableBufferPointer<UInt8>) -> Int in
                let digits: StaticString = "0123456789ABCDEF"
                var index: Int = 0
                for offset: Int in 0..<16 {
                    let byte: UInt8 = bytes[offset]
                    // 8-4-4-4-12: a hyphen before bytes 4, 6, 8 and 10.
                    if offset == 4 || offset == 6 || offset == 8 || offset == 10 {
                        text[index] = UInt8(ascii: "-")
                        index += 1
                    }
                    text[index] = digits.utf8Start[Int(byte >> 4)]
                    text[index + 1] = digits.utf8Start[Int(byte & 0x0F)]
                    index += 2
                }
                return index
            }
        }
    }
}
