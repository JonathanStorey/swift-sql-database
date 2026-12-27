import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning

/// The writer: ``Database/Context/save()`` merges an app's drafts in one transaction, and only a commit that wrote something
/// is one to other connections.
@Suite struct SaveTests {
    /// Whether `body` commits a change to `database`, as another connection sees it.
    func isWritten(_ database: Database, by body: () throws -> Void) throws -> Bool {
        let reader: Database.Context = Database.Context(database)
        func version() throws -> Int64 { try reader.drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Int64 in try drafts.dataVersion(of: "container") } }
        let before: Int64 = try version()
        try body()
        return try version() != before
    }

    // MARK: Saving

    @Test func savesANewValueStampedWithItsSchema() throws {
        let database: Database = try Database()
        let note: Note = Note(id: "n1", title: "Title")
        let context: Database.Context = Database.Context(database)
        context.insert(note)
        try context.save()

        let stored: Database.Row = try #require(try database.fetch(id: try Database.Row.ID(id: note.id), in: "Note"))
        #expect(stored.ours == (try JSONBEncoder().encode(note)))
        #expect(stored.theirs == nil)
        #expect(stored.base == nil)
        #expect(stored.schema == (try Database.Schema(for: Note.self).id))
    }

    @Test func anEditFromAnOlderValueKeepsWhatChangedSince() throws {
        let database: Database = try Database()
        let original: Note = Note(id: "n1", title: "Title", body: "Body")
        let first: Database.Context = Database.Context(database)
        first.insert(original)
        try first.save()

        // Two contexts touch the note before either saves, so both drafts are made from the original.
        let titling: Database.Context = Database.Context(database)
        let bodying: Database.Context = Database.Context(database)
        var titled: Note = original
        titled.title = "New title"
        titling.insert(titled)
        var bodied: Note = original
        bodied.body = "New body"
        bodying.insert(bodied)
        try titling.save()
        // Made from the original, so only the body is this draft's change.
        try bodying.save()

        let stored: Database.Row = try #require(try database.fetch(id: try Database.Row.ID(id: original.id), in: "Note"))
        let value: Data = try #require(stored.value)
        #expect(try JSONBDecoder().decode(Note.self, from: value) == Note(id: "n1", title: "New title", body: "New body"))
    }

    @Test func aFailedDraftRollsTheWholeSaveBackAndIsStamped() throws {
        let database: Database = try Database()
        let original: Note = Note(id: "n1", title: "Title")
        let first: Database.Context = Database.Context(database)
        first.insert(original)
        try first.save()

        // The title edited here, while the server made the body a number, which the merge would hold and the app cannot read.
        let editing: Database.Context = Database.Context(database)
        editing.insert(Note(id: "n1", title: "Edited"))
        let other: Note = Note(id: "n2", title: "Other")
        editing.insert(other)
        try Inbox.receive(#"{"id":"n1","title":"Title","body":"","likes":0}"#, #"{"id":"n1","title":"Title","body":5,"likes":0}"#, id: "n1", in: database)

        #expect(throws: Database.Failure.schemaMismatch) { try editing.save() }
        #expect(try database.fetch(id: try Database.Row.ID(id: other.id), in: "Note") == nil)
        // Every draft is kept, and the one that failed says why.
        let failed: Database.Row? = try editing.drafts.fetch(id: "n1", in: "Note")
        #expect(failed?.failure == .schemaMismatch)
        #expect(try editing.drafts.fetch(id: "n2", in: "Note") != nil)

        // Deleting settles it as the app chooses.
        editing.delete(Note.self, id: "n1")
        #expect(editing.fetch(Note.self, id: "n1") == nil)
        try editing.save()
        #expect(try database.fetch(id: "n1", in: "Note")?.isDeleted == true)
        #expect(try database.fetch(id: "n2", in: "Note") != nil)
    }

    @Test func savesSeveralTypesInOneTransaction() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "Title"))
        context.insert(DatabaseTests.person)
        try context.save()
        #expect(try database.fetch(id: try Database.Row.ID(id: DatabaseTests.person.id), in: "Person") != nil)
        #expect(try database.fetch(id: "n1", in: "Note") != nil)
    }

    @Test func anEmptySaveDoesNothing() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        #expect(try !isWritten(database) { try context.save() })
        // Nor one of a context that knows a type, when nothing waits for it.
        context.insert(Note(id: "n1", title: "Title"))
        try context.save()
        #expect(try !isWritten(database) { try context.save() })
    }

    @Test func aSaveThatChangesNothingWritesNothing() throws {
        let database: Database = try Database()
        let note: Note = Note(id: "n1", title: "Title")
        let context: Database.Context = Database.Context(database)
        context.insert(note)
        #expect(try isWritten(database) { try context.save() })
        let before: Database.Row? = try database.fetch(id: "n1", in: "Note")
        context.insert(note)
        #expect(try !isWritten(database) { try context.save() })
        #expect(try database.fetch(id: "n1", in: "Note") == before)
    }

    /// A save writes the merges that a server left for the types its context knows, and no others.
    @Test func aSaveWritesTheMergesThatWaited() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "Here"))
        try context.save()
        var batch: Database.Batch = Database.Batch()
        batch.insert(json: #"{"id":"n1","title":"There","body":"There","likes":0}"#, type: "Note", id: "n1", tag: Data([1]))
        try database.save(batch)
        #expect(try database.fetch(id: "n1", in: "Note")?.needsMerge == true)
        #expect(try !isWritten(database) { try Database.Context(database).save() })
        #expect(try isWritten(database) { try context.save() })
        let merged: Database.Row = try #require(try database.fetch(id: "n1", in: "Note"))
        #expect(!merged.needsMerge && merged.needsUpload)
        #expect(try merged.decode(Note.self).title == "Here")
    }
}
