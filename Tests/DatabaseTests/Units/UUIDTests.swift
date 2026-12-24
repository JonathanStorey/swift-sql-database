import Foundation
@testable import Database
import Testing

/// A `UUID`'s text, read and written without Foundation, against Foundation.
@Suite struct UUIDTests {
    /// Every byte value at every place, then random ones.
    static let uuids: [UUID] = (0...255 as ClosedRange<UInt8>).map { (byte: UInt8) -> UUID in
        UUID(uuid: (byte, byte &+ 1, byte &+ 2, byte &+ 3, byte &+ 4, byte &+ 5, byte &+ 6, byte &+ 7, byte &+ 8, byte &+ 9, byte &+ 10, byte &+ 11, byte &+ 12, byte &+ 13, byte &+ 14, byte &+ 15))
    } + (0..<1_000).map { (_: Int) -> UUID in UUID() }

    static func read(_ text: String, isCaseSensitive: Bool = false) -> UUID? {
        Array(text.utf8).withUnsafeBufferPointer { (utf8: UnsafeBufferPointer<UInt8>) -> UUID? in UUID(utf8: utf8, isCaseSensitive: isCaseSensitive) }
    }

    @Test func readsAndWritesWhatFoundationDoes() {
        for uuid: UUID in Self.uuids {
            #expect(uuid.text == uuid.uuidString)
            #expect(Self.read(uuid.uuidString) == uuid)
            #expect(Self.read(uuid.uuidString, isCaseSensitive: true) == uuid)
            #expect(Self.read(uuid.uuidString.lowercased()) == uuid)
        }
    }

    /// An id spelled in lowercase is another row's, so it is told apart.
    @Test func lowercaseIsAnotherSpelling() {
        #expect(Self.read("e621e1f8-c36c-495a-93fc-0c247a3e6e5f", isCaseSensitive: true) == nil)
        #expect(Self.read("E621E1F8-C36C-495A-93FC-0C247A3E6E5f", isCaseSensitive: true) == nil)
        #expect(Self.read("00000000-0000-0000-0000-000000000000", isCaseSensitive: true) != nil)
    }

    /// Every byte in every place of a UUID's text: read only as a digit, or as a hyphen where one belongs.
    @Test func nothingElseIsRead() {
        let text: [UInt8] = Array("E621E1F8-C36C-495A-93FC-0C247A3E6E5F".utf8)
        for place: Int in text.indices {
            for byte: UInt8 in 0...255 {
                var changed: [UInt8] = text
                changed[place] = byte
                let isRead: Bool = changed.withUnsafeBufferPointer { (utf8: UnsafeBufferPointer<UInt8>) -> Bool in UUID(utf8: utf8) != nil }
                let isHyphen: Bool = [8, 13, 18, 23].contains(place)
                let isDigit: Bool = Character(UnicodeScalar(byte)).isASCII && Character(UnicodeScalar(byte)).isHexDigit
                if isRead != (isHyphen ? byte == UInt8(ascii: "-") : isDigit) { Issue.record("byte \(byte) at \(place)") }
            }
        }
        for text: String in ["", "E621E1F8", "E621E1F8C36C495A93FC0C247A3E6E5F", "E621E1F8-C36C-495A-93FC-0C247A3E6E5", "E621E1F8-C36C-495A-93FC-0C247A3E6E5F0", "{E621E1F8-C36C-495A-93FC-0C247A3E6E5F}"] {
            #expect(Self.read(text) == nil)
        }
    }

    /// The two decoders accept and refuse the same text, escaped or not.
    @Test func decodesWhatJSONDecoderDoes() throws {
        let sqlite: SQLite = SQLite()
        let texts: [String] = [
            #""E621E1F8-C36C-495A-93FC-0C247A3E6E5F""#, #""e621e1f8-c36c-495a-93fc-0c247a3e6e5f""#, #""\u0045621E1F8-C36C-495A-93FC-0C247A3E6E5F""#,
            #""""#, #""not a UUID""#, #""E621E1F8-C36C-495A-93FC-0C247A3E6E5G""#, #""E621E1F8-C36C-495A-93FC-0C247A3E6E5F ""#, "7", "null", "[]",
        ]
        for text: String in texts {
            let expected: [UUID]? = try? JSONDecoder().decode([UUID].self, from: Data("[\(text)]".utf8))
            #expect((try? JSONBDecoder().decode([UUID].self, from: sqlite.jsonb("[\(text)]"))) == expected, "\(text)")
        }
        let encoded: Data = try JSONBEncoder().encode(Self.uuids)
        #expect(try JSONBDecoder().decode([UUID].self, from: encoded) == Self.uuids)
    }
}
