import Foundation
@testable import Database
import Testing
import Versioning

/// What a type's ids are made of, learned from the type so that rows are checked without it.
@Suite struct IdentityTests {
    struct Note: Codable, Identifiable {
        var id: UUID
        var title: String
    }

    /// Its id is a field under another name.
    struct Tag: Codable, Identifiable {
        var id: String { name }
        var name: String
        var hue: Double
    }

    struct Line: Codable, Identifiable {
        var section: Int
        var number: Int
        var isDraft: Bool
        var text: String
        var id: String { "\(isDraft ? "draft" : "final")-\(section)-\(number)" }
    }

    struct Page: Codable, Identifiable {
        var id: Int
        var lines: [Line]
    }

    struct Plain: Codable {
        var text: String
    }

    @Test func aStoredIdIsItsField() throws {
        let identity: Database.Identity = Database.Identity(for: Note.self)
        let id: UUID = UUID()
        #expect(identity.isIdentifiable)
        #expect(identity.root == ["id"])
        #expect(identity.matches(["id": .string(id.uuidString), "title": "A"], id: .string(id.text)))
        #expect(!identity.matches(["id": .string(UUID().uuidString), "title": "A"], id: .string(id.text)))
    }

    @Test func anIdThatIsAnotherFieldIsFoundThere() {
        let identity: Database.Identity = Database.Identity(for: Tag.self)
        #expect(identity.root == ["name"])
        #expect(identity.matches(["name": "red", "hue": 0], id: "red"))
        #expect(!identity.matches(["name": "blue", "hue": 0], id: "red"))
    }

    /// A number written another way is the same id.
    @Test func numbersCompareByValue() {
        let identity: Database.Identity = Database.Identity(for: Page.self)
        #expect(identity.matches(["id": .number("7.0"), "lines": []], id: .number("7")))
        #expect(!identity.matches(["id": "7", "lines": []], id: .number("7")))
    }

    /// A value without its id is not another record's: whether it reads at all is for the schema to say.
    @Test func aMissingIdIsNoMismatch() {
        #expect(Database.Identity(for: Note.self).matches([:], id: "anything"))
    }

    @Test func aComputedIdIsKnownByWhatItIsMadeOf() throws {
        let identity: Database.Identity = Database.Identity(for: Page.self)
        let components: [JSONRepresentation.Path] = try #require(identity.elements["Line"] ?? nil)
        #expect(Set(components) == [["section"], ["number"], ["isDraft"]])
        let line: JSONRepresentation = ["section": 1, "number": 2, "isDraft": false, "text": "A"]
        var edited: JSONRepresentation = line
        edited[["text"]] = "B"
        #expect(identity.id(of: line, anchor: "Line") == identity.id(of: edited, anchor: "Line"))
        edited[["isDraft"]] = true
        #expect(identity.id(of: line, anchor: "Line") != identity.id(of: edited, anchor: "Line"))
    }

    @Test func aTypeWithoutIdsHasNone() {
        let identity: Database.Identity = Database.Identity(for: Plain.self)
        #expect(!identity.isIdentifiable)
        #expect(identity.elements.isEmpty)
        #expect(identity.matches(["text": "A"], id: "anything"))
    }

    struct Record: Codable, Identifiable {
        enum CodingKeys: String, CodingKey { case key = "remote_key", shelf }
        var key: String
        var shelf: Int
        var id: String { "record-\(shelf)/" + key }
    }

    /// Its id is no field and no text of its fields.
    struct Hashed: Codable, Identifiable {
        var name: String
        var id: Int { name.utf8.reduce(0) { ($0 &* 31) &+ Int($1) } }
    }

    @Test func textMadeOfFieldsIsSpelledFromThem() {
        let identity: Database.Identity = Database.Identity(for: Record.self)
        #expect(identity.root == nil)
        #expect(identity.template == [.text("record-"), .field(["shelf"]), .text("/"), .field(["remote_key"])])
        #expect(identity.verifies)
        #expect(identity.matches(["remote_key": "a", "shelf": 3], id: "record-3/a"))
        #expect(identity.matches(["remote_key": "a", "shelf": .number("3.0")], id: "record-3/a"))
        #expect(!identity.matches(["remote_key": "b", "shelf": 3], id: "record-3/a"))
    }

    /// An id its JSON cannot tell is left for its type to check, and no row of it is stamped without the type.
    @Test func anIdNoFieldTellsIsNotVerified() {
        let identity: Database.Identity = Database.Identity(for: Hashed.self)
        #expect(identity.root == nil && identity.template == nil)
        #expect(!identity.verifies)
        #expect(identity.matches(["name": "a"], id: .number("1")))
    }
}
