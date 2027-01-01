import Foundation

// An app needs only `import Database` for this one. `Timestamp` makes an id that no other device makes, and that sorts in the order
// values were made:
//
//     struct Note: Codable, Identifiable {
//         var id: Timestamp = Timestamp()
//         var title: String
//     }
//
//     let newest: [Note] = context.fetch(Note.self, sortedBy: [SortDescriptor(\.id, order: .reverse)], limit: 20)
//     let made: Date? = newest.first?.id.date
@_exported public import struct Versioning.Timestamp

extension Timestamp {
    /// The same moment, in the place `count` after this one: each has the same date, and sorts after the one before.
    func advanced(by count: Int) -> Timestamp {
        var bytes: uuid_t = rawValue.uuid
        withUnsafeMutableBytes(of: &bytes) { (bytes: UnsafeMutableRawBufferPointer) -> Void in
            // The random bits come last, where there is room for more than any list has.
            let last: UInt64 = UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            bytes.storeBytes(of: (last &+ UInt64(count)).bigEndian, toByteOffset: 8, as: UInt64.self)
        }
        return Timestamp(rawValue: UUID(uuid: bytes)) ?? self
    }
}
