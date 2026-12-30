@testable import Database
import Foundation
import Testing
import Versioning

/// What `Documentation/Merging.md` says of two contexts that edit one note: `first` saves before `later` does.
@MainActor @Suite struct MergingGuideTests {
    struct Step: Codable, Identifiable, Equatable {
        var id: String
        var text: String
        var isDone: Bool = false
    }

    struct Place: Codable, Equatable {
        var city: String = "Oslo"
        var street: String = "First Street"
    }

    struct Likes: RawRepresentable, Codable, Mergeable, Equatable {
        var rawValue: Int

        func merging(with theirs: Likes, from base: Likes) throws(MergeConflict) -> Likes {
            try merging(with: theirs, from: base, using: .rawValue(.sum()))
        }
    }

    struct Prose: RawRepresentable, Codable, Mergeable, Equatable {
        var rawValue: String

        func merging(with theirs: Prose, from base: Prose) throws(MergeConflict) -> Prose {
            try merging(with: theirs, from: base, using: .rawValue(.byWord(favoring: .ours)))
        }
    }

    struct Stubborn: RawRepresentable, Codable, Mergeable, Equatable {
        var rawValue: Int

        func merging(with theirs: Stubborn, from base: Stubborn) throws(MergeConflict) -> Stubborn { throw MergeConflict() }
    }

    struct Note: Codable, Identifiable, Equatable {
        var id: String = "note"
        var title: String = "Groceries"
        var isPinned: Bool = false
        var tags: Set<String> = ["home"]
        var lines: [String] = ["Milk", "Eggs", "Bread"]
        var steps: [Step] = [Step(id: "a", text: "Buy"), Step(id: "b", text: "Cook")]
        var prices: [String: Int] = ["milk": 2]
        var place: Place = Place()
        var likes: Likes = Likes(rawValue: 10)
        var body: Prose = Prose(rawValue: "Buy milk and eggs today")
        var stubborn: Stubborn = Stubborn(rawValue: 0)
    }

    /// The note after both edits are saved.
    private func merged(first: (inout Note) -> Void, later: (inout Note) -> Void) throws -> Note {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        context.insert(Note())
        try context.save()
        var note: Note = try #require(context.fetch(Note.self, id: "note"))
        first(&note)
        context.insert(note)
        note = try #require(other.fetch(Note.self, id: "note"))
        later(&note)
        other.insert(note)
        try context.save()
        try other.save()
        return try #require(Database.Context(database).fetch(Note.self, id: "note"))
    }

    @Test func fields() throws {
        let both: Note = try merged { $0.title = "Shopping" } later: { $0.isPinned = true }
        #expect(both.title == "Shopping" && both.isPinned)
        #expect(try merged { $0.title = "Groceries today" } later: { $0.title = "My groceries" }.title == "My groceries")
        let moved: Note = try merged { $0.place.city = "Bergen" } later: { $0.place.street = "Second Street" }
        #expect(moved.place == Place(city: "Bergen", street: "Second Street"))
    }

    @Test func collections() throws {
        #expect(try merged { $0.tags.insert("food") } later: { $0.tags = ["work"] }.tags == ["food", "work"])
        #expect(try merged { $0.prices["eggs"] = 3 } later: { $0.prices["milk"] = 1 }.prices == ["milk": 1, "eggs": 3])
        #expect(try merged { $0.lines.append("Tea") } later: { $0.lines.insert("Jam", at: 0) }.lines == ["Jam", "Milk", "Eggs", "Bread", "Tea"])
        #expect(try merged { $0.lines.append("Tea") } later: { $0.lines.append("Jam") }.lines == ["Milk", "Eggs", "Bread", "Jam", "Tea"])
        #expect(try merged { $0.lines.remove(at: 0) } later: { $0.lines[2] = "Rye" }.lines == ["Eggs", "Rye"])
        #expect(try merged { $0.lines[1] = "6 eggs" } later: { $0.lines[1] = "12 eggs" }.lines == ["Milk", "12 eggs", "Bread"])
    }

    @Test func steps() throws {
        let steps: [Step] = try merged { $0.steps[0].isDone = true } later: {
            $0.steps[0].text = "Buy food"
            $0.steps.append(Step(id: "c", text: "Eat"))
        }.steps
        #expect(steps == [Step(id: "a", text: "Buy food", isDone: true), Step(id: "b", text: "Cook"), Step(id: "c", text: "Eat")])
        #expect(try merged { $0.steps.remove(at: 0) } later: { $0.steps[0].text = "Buy food" }.steps.map(\.text) == ["Buy food", "Cook"])
        #expect(try merged { $0.steps[0].text = "Buy food" } later: { $0.steps.remove(at: 0) }.steps.map(\.text) == ["Buy food", "Cook"])
    }

    @Test func mergeables() throws {
        #expect(try merged { $0.likes.rawValue += 2 } later: { $0.likes.rawValue += 5 }.likes.rawValue == 17)
        let body: Prose = try merged { $0.body.rawValue = "Buy oat milk and eggs today" } later: { $0.body.rawValue = "Buy milk and eggs tomorrow" }.body
        #expect(body.rawValue == "Buy oat milk and eggs tomorrow")
        #expect(try merged { $0.stubborn.rawValue = 1 } later: { $0.stubborn.rawValue = 2 }.stubborn.rawValue == 2)
    }

    /// The later save decides between a deletion and an edit.
    @Test(arguments: [true, false]) func deletions(isDeletedFirst: Bool) throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        context.insert(Note())
        try context.save()
        var note: Note = try #require(other.fetch(Note.self, id: "note"))
        note.title = "Edited"
        other.insert(note)
        context.delete(Note.self, id: "note")
        for context: Database.Context in isDeletedFirst ? [context, other] : [other, context] { try context.save() }
        #expect(Database.Context(database).fetch(Note.self, id: "note")?.title == (isDeletedFirst ? "Edited" : nil))
    }
}
