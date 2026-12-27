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
        #expect(identity.root == nil)
        #expect(identity.elements.isEmpty)
        #expect(identity.matches(["text": "A"], id: "anything"))
    }

    /// Ids no one field is: text spelled from fields, and text made by changing one, in ways a value may not show.
    struct Record: Codable, Identifiable {
        var key: String
        var shelf: Int
        var id: String { "record-\(shelf)/" + key }
    }

    struct Slug: Codable, Identifiable {
        var name: String
        var id: String { name.replacingOccurrences(of: " ", with: "-") }
    }

    struct Handle: Codable, Identifiable {
        var name: String
        var id: String { name.trimmingCharacters(in: .whitespaces).lowercased() }
    }

    struct Distance: Codable, Identifiable {
        var offset: Int
        var id: Int { abs(offset) }
    }

    @Test func aChangedFieldIsNotTheID() {
        #expect(Database.Identity(for: Record.self).root == nil)
        #expect(Database.Identity(for: Slug.self).root == nil)
        #expect(Database.Identity(for: Handle.self).root == nil)
        #expect(Database.Identity(for: Distance.self).root == nil)
        // Left for the type to check, not taken for another record's.
        #expect(Database.Identity(for: Slug.self).matches(["name": "dark red"], id: "dark-red"))
    }

    @Test func anIDIsKnownToBeTextOrNot() {
        #expect(Database.Identity(for: Record.self).isText == true)
        #expect(Database.Identity(for: Note.self).isText == true)
        #expect(Database.Identity(for: Distance.self).isText == false)
        #expect(Database.Identity(for: Plain.self).isText == nil)
    }
}
