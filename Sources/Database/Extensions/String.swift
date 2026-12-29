import Foundation

extension String {
    /// Compares two texts, as UTF-8, by the scalars of their composed forms: the order Swift's `<` and Foundation's
    /// `String.StandardComparator.lexical` give text that is composed, as nearly all is. Beside an accent stored as a scalar of its own both
    /// contradict themselves, "e\u{301}" being equal to "\u{E9}" and yet not before "\u{E9}a", and an index needs one order to find its rows.
    ///
    ///     "e\u{301}".compareComposed("\u{E9}a")   // .orderedAscending
    static func compareComposed(_ left: UnsafeRawBufferPointer, _ right: UnsafeRawBufferPointer) -> ComparisonResult {
        let shared: Int = Swift.min(left.count, right.count)
        var index: Int = 0
        while index < shared, left[index] == right[index] { index += 1 }
        if index == left.count, index == right.count { return .orderedSame }
        // UTF-8 sorts by its bytes as its scalars do, so the first that differs tells, where composing would not change it.
        if standsAlone(at: index, in: left), standsAlone(at: index, in: right) {
            return index == left.count || index < right.count && left[index] < right[index] ? .orderedAscending : .orderedDescending
        }
        // Taken apart first, as Apple's Foundation leaves a Korean syllable beside a last consonant of its own as it is.
        func composed(_ bytes: UnsafeRawBufferPointer) -> String { String(decoding: bytes, as: UTF8.self).decomposedStringWithCanonicalMapping.precomposedStringWithCanonicalMapping }
        let (first, second): (String, String) = (composed(left), composed(right))
        if first.utf8.elementsEqual(second.utf8) { return .orderedSame }
        return first.utf8.lexicographicallyPrecedes(second.utf8) ? .orderedAscending : .orderedDescending
    }

    /// As that, for two values in memory.
    func compareComposed(_ other: String) -> ComparisonResult {
        var (left, right): (String, String) = (self, other)
        return left.withUTF8 { (left: UnsafeBufferPointer<UInt8>) -> ComparisonResult in
            right.withUTF8 { (right: UnsafeBufferPointer<UInt8>) -> ComparisonResult in Self.compareComposed(UnsafeRawBufferPointer(left), UnsafeRawBufferPointer(right)) }
        }
    }

    /// Scalars from U+0300, the first mark, that are their own composed form and join none before them: the letters of most scripts, and
    /// emoji. They only save the work of composing text, so a script that is not here is slower and no less right.
    static let composed: [ClosedRange<UInt32>] = [
        0x0388...0x0481, 0x048A...0x052F, 0x05D0...0x05EA, 0x0620...0x064A, 0x0904...0x0928, 0x092A...0x0930, 0x0932...0x0933, 0x0935...0x0939, 0x093D...0x094C,
        0x0E01...0x0E37, 0x0E3F...0x0E47, 0x1E00...0x1EFF, 0x2010...0x2027, 0x2030...0x205E, 0x20A0...0x20C0, 0x3001...0x3029, 0x3041...0x3096, 0x30A0...0x30FF,
        0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7A3, 0xFE0F...0xFE0F, 0xFF01...0xFF9D, 0x1F000...0x1FAFF,
    ]

    /// Whether composing `bytes`, UTF-8, leaves the scalar that holds the byte at `index` as it is, whatever comes before: it and the next one
    /// are ``composed``, or the text ends.
    private static func standsAlone(at index: Int, in bytes: UnsafeRawBufferPointer) -> Bool {
        var index: Int = index
        while index > 0, index < bytes.count, bytes[index] & 0xC0 == 0x80 { index -= 1 }
        for _: Int in 0..<2 where index < bytes.count {
            let byte: UInt32 = UInt32(bytes[index])
            if byte < 0x80 { index += 1; continue }
            let count: Int = byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
            guard index + count <= bytes.count else { return false }
            var scalar: UInt32 = byte & (0x7F >> UInt32(count))
            for next: Int in index + 1 ..< index + count { scalar = scalar << 6 | UInt32(bytes[next] & 0x3F) }
            guard scalar < 0x300 || composed.contains(where: { (range: ClosedRange<UInt32>) -> Bool in range.contains(scalar) }) else { return false }
            index += count
        }
        return true
    }
}
