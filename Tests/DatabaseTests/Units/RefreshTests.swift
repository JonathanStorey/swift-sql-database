@testable import Database
import Foundation
import Testing
import Versioning

private extension Database.Context {
    /// The value with `id` once every draft is refreshed.
    func refresh<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) throws -> T? where T.ID: Encodable {
        try refresh()
        return try fetch(type, id: id)
    }
}

/// Refreshing a context: its drafts merged with what others saved since, without saving them. The main context does so
/// after every save, on the main thread, so these use one that is not, and holds still in between.
@Suite struct RefreshTests {
    /// A database holding `note`, a context, and another context that saves beside it.
    func saved(_ note: Note = Note(id: "n1", title: "Groceries", body: "Milk", likes: 3)) throws -> (database: Database, context: Database.Context, other: Database.Context) {
        let database: Database = try Database()
        database.mainContext.insert(note)
        try database.mainContext.save()
        return (database: database, context: Database.Context(database), other: Database.Context(database))
    }

    @Test func editedFieldsStayAndTheRestAreTheSavedOnes() throws {
        let (database, context, other): (Database, Database.Context, Database.Context) = try saved()
        context.insert(Note(id: "n1", title: "Groceries", body: "Milk, eggs", likes: 3))
        other.insert(Note(id: "n1", title: "Shopping", body: "Milk", likes: 3))
        try other.save()
        // A draft holds still until it is refreshed.
        #expect(try context.fetch(Note.self, id: "n1")?.title == "Groceries")

        let merged: Note = Note(id: "n1", title: "Shopping", body: "Milk, eggs", likes: 3)
        #expect(try context.refresh(Note.self, id: "n1") == merged)
        #expect(try context.fetch(Note.self) == [merged])
        // Nothing reached the database, and the draft is made from what is saved now.
        #expect(context.hasChanges)
        #expect(try other.fetch(Note.self, id: "n1")?.body == "Milk")
        let draft: Database.Row = try #require(try context.drafts.fetch(id: .string("n1"), in: "Note"))
        #expect(try JSONBDecoder().decode(Note.self, from: try #require(draft.base)).title == "Shopping")

        // Refreshing again changes nothing.
        try context.refresh()
        #expect(try context.drafts.fetch(id: .string("n1"), in: "Note") == draft)
        try context.save()
        #expect(try other.fetch(Note.self, id: "n1") == merged)
        _ = database
    }

    @Test func theSameFieldKeepsTheDraftsValue() throws {
        let (database, context, other): (Database, Database.Context, Database.Context) = try saved()
        context.insert(Note(id: "n1", title: "Mine", body: "Milk", likes: 3))
        other.insert(Note(id: "n1", title: "Theirs", body: "Milk", likes: 3))
        try other.save()
        #expect(try context.refresh(Note.self, id: "n1")?.title == "Mine")
        try context.save()
        #expect(try other.fetch(Note.self, id: "n1")?.title == "Mine")
        _ = database
    }

    /// One like here, two elsewhere, then one more here on the refreshed value: each counts once.
    @Test func likesAfterARefreshCountOnce() throws {
        let (database, context, other): (Database, Database.Context, Database.Context) = try saved()
        context.insert(Note(id: "n1", title: "Groceries", body: "Milk", likes: 4))
        other.insert(Note(id: "n1", title: "Groceries", body: "Milk", likes: 5))
        try other.save()
        var note: Note = try #require(try context.refresh(Note.self, id: "n1"))
        #expect(note.likes.rawValue == 6)
        note.likes.rawValue += 1
        context.insert(note)
        try context.save()
        #expect(try other.fetch(Note.self, id: "n1")?.likes.rawValue == 7)
        _ = database
    }

    @Test func anEditOfAValueDeletedSinceStaysAndRestoresIt() throws {
        let (database, context, other): (Database, Database.Context, Database.Context) = try saved()
        let edited: Note = Note(id: "n1", title: "Still needed", body: "Milk", likes: 3)
        context.insert(edited)
        other.delete(Note.self, id: "n1")
        try other.save()
        #expect(try context.refresh(Note.self, id: "n1") == edited)
        #expect(try context.failures(of: Note.self).isEmpty)
        try context.save()
        #expect(try other.fetch(Note.self, id: "n1") == edited)
        _ = database
    }

    @Test func aDeletionOfAValueEditedSinceStaysAndSaysWhy() throws {
        let (database, context, other): (Database, Database.Context, Database.Context) = try saved()
        context.delete(Note.self, id: "n1")
        context.insert(Note(id: "n2", title: "Beside it"))
        other.insert(Note(id: "n1", title: "Edited", body: "Milk", likes: 3))
        try other.save()
        try context.refresh()
        #expect(try context.fetch(Note.self, id: "n1") == nil)
        #expect(try context.failures(of: Note.self) == ["n1": .localMergeConflict])
        #expect(throws: Database.Failure.localMergeConflict) { try context.save() }

        // Deleting again is the app's answer, and saves.
        context.delete(Note.self, id: "n1")
        try context.refresh()
        #expect(try context.failures(of: Note.self).isEmpty)
        try context.save()
        #expect(try other.fetch(Note.self).map(\.id) == ["n2"])
        _ = database
    }

    @Test func aFailureClearsOnceTheMergeSucceeds() throws {
        let (database, context, other): (Database, Database.Context, Database.Context) = try saved()
        context.delete(Note.self, id: "n1")
        other.insert(Note(id: "n1", title: "Edited", body: "Milk", likes: 3))
        try other.save()
        try context.refresh()
        #expect(try context.failure(of: Note.self, id: "n1") == .localMergeConflict)
        other.delete(Note.self, id: "n1")
        try other.save()
        // Deleted on both sides now: nothing is left to save.
        try context.refresh()
        #expect(try context.failures(of: Note.self).isEmpty)
        #expect(!context.hasChanges)
        _ = database
    }

    @Test func aDraftThatChangesNothingIsDropped() throws {
        let (database, context, other): (Database, Database.Context, Database.Context) = try saved()
        let edited: Note = Note(id: "n1", title: "Shopping", body: "Milk", likes: 3)
        context.insert(edited)
        other.insert(edited)
        try other.save()
        #expect(try context.refresh(Note.self, id: "n1") == edited)
        #expect(!context.hasChanges)
        // With no draft, the context follows each commit again.
        other.insert(Note(id: "n1", title: "Later", body: "Milk", likes: 3))
        try other.save()
        #expect(try context.fetch(Note.self, id: "n1")?.title == "Later")
        #expect(try context.fetch(Note.self).map(\.title) == ["Later"])
        // And drafts work as before.
        context.insert(Note(id: "n1", title: "Last", body: "Milk", likes: 3))
        #expect(context.hasChanges)
        try context.save()
        #expect(try other.fetch(Note.self, id: "n1")?.title == "Last")
        _ = database
    }

    @Test func aValueWithNoDraftIsReadAsItIsSaved() throws {
        let (database, context, other): (Database, Database.Context, Database.Context) = try saved()
        try context.refresh()
        #expect(try context.refresh(Note.self, id: "missing") == nil)
        #expect(try context.refresh(Note.self, id: "n1")?.title == "Groceries")
        #expect(!context.hasChanges)
        // A new value nothing else knows stays as it is.
        let new: Note = Note(id: "n2", title: "New")
        context.insert(new)
        try context.refresh()
        #expect(try context.refresh(Note.self, id: "n2") == new)
        #expect(context.hasChanges)
        _ = (database, other)
    }

    @Test func refreshingEveryTypeAndLeavingTheServersChanges() throws {
        let (database, context, other): (Database, Database.Context, Database.Context) = try saved()
        let person: Person = DatabaseTests.person
        other.insert(person)
        try other.save()
        var mine: Person = person
        mine.age = 99
        context.insert(mine)
        context.insert(Note(id: "n1", title: "Groceries", body: "Mine", likes: 3))
        try context.insert(json: #"{"id":"n9","title":"Received","body":"","likes":0}"#, id: .string("n9"), tag: Data([1]), type: "Note")
        let received: Database.Row? = try context.drafts.fetch(id: .string("n9"), in: "Note")
        var theirs: Person = person
        theirs.lastName = "Renamed"
        other.insert(theirs)
        other.insert(Note(id: "n1", title: "Shopping", body: "Milk", likes: 3))
        try other.save()

        try context.refresh()
        theirs.age = 99
        #expect(try context.fetch(Person.self, id: person.id) == theirs)
        #expect(try context.fetch(Note.self, id: "n1") == Note(id: "n1", title: "Shopping", body: "Mine", likes: 3))
        #expect(try context.drafts.fetch(id: .string("n9"), in: "Note") == received)
        _ = database
    }

    /// A field only a newer app knows stays in a draft merged with it, and the saved row is not taken for one this app's
    /// type reads whole, whatever the draft is made from by then.
    @Test func aFieldTheTypeDoesNotReadSurvivesARefreshedDraft() throws {
        for isDeleted: Bool in [false, true] {
            let database: Database = try Database()
            let (context, other): (Database.Context, Database.Context) = (Database.Context(database), Database.Context(database))
            try other.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: Data([0]), type: "Note")
            try other.save()
            context.insert(Note(id: "n1", title: "Edited"))
            try other.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0,"color":"red"}"#, id: .string("n1"), tag: Data([1]), type: "Note")
            try other.save()
            try context.refresh()
            if isDeleted {
                try other.delete(id: .string("n1"), tag: Data([2]), type: "Note")
                try other.save()
                try context.refresh()
            }
            try context.save()
            let row: Database.Row = try #require(try database.fetch(id: .string("n1"), in: "Note"))
            #expect(row.schema == nil)
            #expect(try row.json?.contains(#""color":"red""#) == true)
        }
    }

    @Test func aClosedDatabaseCannotRefresh() throws {
        let (database, context, _): (Database, Database.Context, Database.Context) = try saved()
        context.insert(Note(id: "n1", title: "Edited"))
        try database.close()
        #expect(throws: DatabaseError.self) { try context.refresh() }
        #expect(throws: DatabaseError.self) { try context.refresh(Note.self, id: "n1") }
        #expect(context.hasChanges)
    }

    /// Two contexts edit one note at random, each its own field and the shared likes, refreshing whenever: no edit is
    /// lost, no like is counted twice, and a refresh never shows anything but what saving then stores.
    @Test(arguments: [2, 17, 40, 71] as [UInt64]) func randomRefreshesLoseAndDoubleNothing(seed: UInt64) throws {
        var random: SeededGenerator = SeededGenerator(state: seed)
        let (database, first, second): (Database, Database.Context, Database.Context) = try saved(Note(id: "n1", title: "Title"))
        var expected: Note = Note(id: "n1", title: "Title")
        for step: Int in 0..<400 {
            let isFirst: Bool = Bool.random(using: &random)
            let context: Database.Context = isFirst ? first : second
            switch Int.random(in: 0..<6, using: &random) {
            case 0, 1:
                var note: Note = try #require(try context.fetch(Note.self, id: "n1"))
                if isFirst { note.title = "Title \(step)" } else { note.body = "Body \(step)" }
                context.insert(note)
                if isFirst { expected.title = note.title } else { expected.body = note.body }
            case 2, 3:
                var note: Note = try #require(try context.fetch(Note.self, id: "n1"))
                note.likes.rawValue += 1
                context.insert(note)
                expected.likes.rawValue += 1
            case 4:
                let shown: Note? = try context.refresh(Note.self, id: "n1")
                if Bool.random(using: &random) {
                    try context.save()
                    #expect(try Database.Context(database).fetch(Note.self, id: "n1") == shown, "Seed \(seed), step \(step)")
                }
            default: try context.save()
            }
        }
        try first.save()
        try second.save()
        #expect(try first.fetch(Note.self, id: "n1") == expected, "Seed \(seed)")
    }
}
