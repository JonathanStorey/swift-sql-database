import Foundation

// Exported, so that an app that uses a `Timestamp` as an id needs only `import Database`.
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
