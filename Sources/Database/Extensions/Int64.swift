extension Int64 {
    /// The integer that `utf8` spells as ``description`` does, or nil for any other text: `007`, `+7` and `-0` are none, as each
    /// would read back as another text.
    init?(canonical utf8: UnsafeBufferPointer<UInt8>) {
        // Most text is told by its first byte: `-` and the digits come before every letter.
        guard let first: UInt8 = utf8.first, first <= UInt8(ascii: "9"), utf8.count <= 20,
              let value: Int64 = Int64(String(decoding: utf8, as: UTF8.self)), value.description.utf8.elementsEqual(utf8) else { return nil }
        self = value
    }
}
