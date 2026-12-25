import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning

@Suite struct ContextTests {
    /// A type whose table holds rows that do not decode as it.
    struct Titled: Codable, Identifiable {
        var id: UUID
        var title: String
    }

    /// `Person` as a newer version of the app has it, with a field this one does not know.
    struct NewerPerson: Codable, Identifiable {
        var id: UUID
        var firstName: String
        var lastName: String
        var age: Int
        var isActive: Bool
        var createdAt: Date
        var color: String
    }

    /// `person` as a newer version of the app wrote it, with a color.
    static func newer(_ person: Person) -> NewerPerson {
        NewerPerson(
            id: person.id, firstName: person.firstName, lastName: person.lastName, age: person.age,
            isActive: person.isActive, createdAt: person.createdAt, color: "red"
        )
    }

    @Test func keepsItsContainer() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        #expect(context.container === database)
    }

    @Test func mainContextIsTheSameOnEveryAccess() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        #expect(database.mainContext === context)
        #expect(context.container === database)
        #expect(Database.Context(database) !== context)
    }

    @Test func mainContextMakesNoCycle() throws {
        weak var weakDatabase: Database? = nil
        weak var weakContext: Database.Context? = nil
        do {
            let database: Database = try Database()
            weakDatabase = database
            weakContext = database.mainContext
        }
        #expect(weakDatabase == nil)
        #expect(weakContext == nil)
    }

    @Test func separateContextKeepsItsDatabase() throws {
        weak var weakDatabase: Database? = nil
        let context: Database.Context = try {
            let database: Database = try Database()
            weakDatabase = database
            return Database.Context(database)
        }()
        #expect(weakDatabase != nil)
        #expect(context.container.isOpen)
    }

    @Test func separateContextReleasesItsDatabaseWithIt() throws {
        weak var weakDatabase: Database? = nil
        weak var weakContext: Database.Context? = nil
        do {
            let database: Database = try Database()
            weakDatabase = database
            let context: Database.Context = Database.Context(database)
            weakContext = context
            #expect(context.container === database)
        }
        #expect(weakDatabase == nil)
        #expect(weakContext == nil)
    }

    // MARK: Receiving from a server

    @Test func receivedChangesAreDraftsUntilSaved() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        try context.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        context.insert(token: Data([9]))
        // Written to the context's drafts as it arrived, and not to the database.
        let draft: Database.Row = try #require(try context.drafts.fetch(id: .string("n1"), in: "Note"))
        #expect(draft.tag == Data([1]))
        #expect(draft.ours == nil && draft.base == nil)
        #expect(try database.fetch(id: .string("n1"), in: "Note") == nil)

        try context.save()
        let stored: Database.Row = try #require(try database.fetch(id: .string("n1"), in: "Note"))
        #expect(stored.tag == Data([1]))
        #expect(stored.theirs == draft.theirs)
        #expect(try context.fetchToken() == Data([9]))
        #expect(database.changeCounts.withLock { (counts: inout [String: Int]) -> Int? in counts["Note"] } == 1)

        // Saved drafts are cleared: saving again writes nothing.
        #expect(try context.drafts.fetch(id: .string("n1"), in: "Note") == nil)
        try context.save()
        #expect(database.changeCounts.withLock { (counts: inout [String: Int]) -> Int? in counts["Note"] } == 1)
    }

    @Test func aLaterChangeToARecordReplacesTheDraft() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        try context.insert(json: #"{"id":"n2","title":"Old","body":"","likes":0}"#, id: .string("n2"), tag: Data([1]), type: "Note")
        try context.save()
        try context.insert(json: #"{"id":"n1","title":"First","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        try context.insert(json: #"{"id":"n1","title":"Second","body":"","likes":0}"#, id: .string("n1"), tag: Data([2]), type: "Note")
        try context.delete(id: .string("n2"), tag: Data([3]), type: "Note")
        try context.save()
        let stored: Database.Row = try #require(try database.fetch(id: .string("n1"), in: "Note"))
        #expect(stored.tag == Data([2]))
        #expect(try JSONBDecoder().decode(Note.self, from: try #require(stored.value)).title == "Second")
        #expect(try database.fetch(id: .string("n2"), in: "Note") == nil)
    }

    @Test func aRecordThatIsNotJSONThrowsAsItArrives() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        try context.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        #expect(throws: (any Error).self) {
            try context.insert(json: "not JSON", id: .string("n2"), tag: Data([2]), type: "Note")
        }
        #expect(try context.drafts.fetch(id: .string("n2"), in: "Note") == nil)
        #expect(throws: DatabaseError.self) { try context.delete(id: .string("n3"), tag: Data([3]), type: "_server") }
    }

    @Test func confirmationsAndRefusalsAreDraftsUntilSaved() throws {
        let database: Database = try Database()
        database.mainContext.insert(Note(id: "n1", title: "Title"))
        try database.mainContext.save()
        let pending: Database.Row = try #require(try database.mainContext.fetchPending().first?.row)
        #expect(try database.fetch(id: .string("n1"), in: "Note")?.upload == pending.upload)

        let refusing: Database.Context = Database.Context(database)
        try refusing.insert(failure: .recordTooLarge, uploaded: pending, type: "Note")
        #expect(try database.fetch(id: .string("n1"), in: "Note")?.failure == nil)
        try refusing.save()
        #expect(try database.fetch(id: .string("n1"), in: "Note")?.failure == .recordTooLarge)
        #expect(try database.mainContext.failure(of: Note.self, id: "n1") == .recordTooLarge)

        // The app's answer to the refusal, a smaller value, is a new upload.
        database.mainContext.insert(Note(id: "n1", title: "Short"))
        try database.mainContext.save()
        #expect(try database.mainContext.failure(of: Note.self, id: "n1") == nil)
        let next: Database.Row = try #require(try database.mainContext.fetchPending().first?.row)
        #expect(next.upload?.key != pending.upload?.key)
        let confirming: Database.Context = Database.Context(database)
        try confirming.insert(uploaded: next, tag: Data([1]), type: "Note")
        #expect(try confirming.drafts.fetch(id: .string("n1"), in: "Note")?.upload == next.upload)
        try confirming.save()
        let stored: Database.Row = try #require(try database.fetch(id: .string("n1"), in: "Note"))
        #expect(stored.ours == nil)
        #expect(stored.theirs == next.upload?.sent)
        #expect(stored.tag == Data([1]))
        #expect(stored.failure == nil)
        #expect(stored.upload == nil)
    }

    @Test func rollbackDropsEveryDraftAndToken() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        try context.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        context.insert(token: Data([9]))
        context.rollback()
        #expect(try context.drafts.fetch(id: .string("n1"), in: "Note") == nil)
        try context.save()
        #expect(try database.fetch(id: .string("n1"), in: "Note") == nil)
        #expect(try context.fetchToken() == nil)
        // The context takes the next batch as if new.
        try context.insert(json: #"{"id":"n2","title":"Next","body":"","likes":0}"#, id: .string("n2"), tag: Data([2]), type: "Note")
        try context.save()
        #expect(try database.fetch(id: .string("n2"), in: "Note") != nil)
    }

    // MARK: The app's drafts

    @Test func eachContextHasItsOwnDrafts() throws {
        let database: Database = try Database()
        let first: Database.Context = Database.Context(database)
        let second: Database.Context = Database.Context(database)
        #expect(first.drafts !== second.drafts)
        #expect(first.drafts !== database.mainContext.drafts)
    }

    @Test func firstInsertKeepsTheContainersValueAsBase() throws {
        let database: Database = try Database()
        var person: Person = DatabaseTests.person
        database.mainContext.insert(person)
        try database.mainContext.save()
        let stored: Data? = try database.fetch(id: Database.Row.ID(id: person.id), in: Database.tableName(for: Person.self))?.value
        let context: Database.Context = Database.Context(database)
        person.age += 1
        context.insert(person)
        person.age += 1
        context.insert(person)
        let draft: Database.Row? = try context.drafts.fetch(id: Database.Row.ID(id: person.id), in: Database.tableName(for: Person.self))
        // The first touch keeps the container's value; later inserts change only the draft's own.
        #expect(draft?.base == stored)
        #expect(try draft?.ours == JSONBEncoder().encode(person))
        #expect(draft?.theirs == nil)
        #expect(draft?.tag == nil)
        // The container is untouched until saving.
        #expect(try database.mainContext.fetch(Person.self, id: person.id)?.age == DatabaseTests.person.age)
        try context.save()
        #expect(try database.mainContext.fetch(Person.self, id: person.id)?.age == person.age)
    }

    @Test func insertWithNothingStoredHasNoBase() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        context.insert(DatabaseTests.person)
        let draft: Database.Row? = try context.drafts.fetch(id: Database.Row.ID(id: DatabaseTests.person.id), in: Database.tableName(for: Person.self))
        #expect(draft?.base == nil)
        #expect(try context.fetch(Person.self, id: DatabaseTests.person.id) == DatabaseTests.person)
    }

    @Test func deleteKeepsATombstoneDraft() throws {
        let database: Database = try Database()
        database.mainContext.insert(DatabaseTests.person)
        try database.mainContext.save()
        let context: Database.Context = Database.Context(database)
        context.delete(Person.self, id: DatabaseTests.person.id)
        let draft: Database.Row? = try context.drafts.fetch(id: Database.Row.ID(id: DatabaseTests.person.id), in: Database.tableName(for: Person.self))
        #expect(draft?.ours == Database.Row.tombstone)
        #expect(draft?.base != nil)
        #expect(try context.fetch(Person.self, id: DatabaseTests.person.id) == nil)
        try context.save()
        // Never synced, so the container removes it rather than keep a tombstone.
        #expect(try database.fetch(id: Database.Row.ID(id: DatabaseTests.person.id), in: Database.tableName(for: Person.self)) == nil)
    }

    @Test func savingNothingDoesNothing() throws {
        let database: Database = try Database()
        try Database.Context(database).save()
    }

    // MARK: Reading never writes

    @Test func aReadSettlesInMemoryAndRegisteringStampsTheSchema() throws {
        let database: Database = try Database()
        let person: Person = DatabaseTests.person
        // As a sync download writes it: no schema yet.
        let row: Database.Row = try Database.Row(person)
        try database.insert(row, into: "Person")
        let before: Database.Row? = try database.fetch(id: row.id, in: "Person")
        #expect(try database.mainContext.fetch(Person.self, id: person.id) == person)
        // The read wrote nothing.
        #expect(try database.fetch(id: row.id, in: "Person") == before)
        // Registering settles the table: the type reads every key, so the app's schema describes the row.
        try database.register(Person.self)
        let stored: Database.Row? = try database.fetch(id: row.id, in: "Person")
        #expect(stored?.schema == (try Database.schema(for: Person.self).id))
        #expect(stored?.value == row.value)
        #expect(stored?.failure == nil)
    }

    @Test func readsNilForAMissingTableRowOrTombstone() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let person: Person = DatabaseTests.person
        // No table yet.
        #expect(try context.fetch(Person.self, id: person.id) == nil)
        // A table without that row.
        try database.insert(try Database.Row(person), into: "Person")
        #expect(try context.fetch(Person.self, id: UUID()) == nil)
        // A tombstone, which is not a failure and is left as it is.
        var tombstone: Database.Row = try Database.Row(person)
        tombstone.ours = Database.Row.tombstone
        try database.insert(tombstone, into: "Person")
        #expect(try context.fetch(Person.self, id: person.id) == nil)
        #expect(try context.fetch(Person.self).isEmpty)
        try database.register(Person.self)
        let stored: Database.Row? = try database.fetch(id: tombstone.id, in: "Person")
        #expect(stored?.failure == nil)
        #expect(stored?.schema == nil)
    }

    @Test func aRowWithFieldsTheAppLacksReadsAndKeepsItsOwnSchema() throws {
        let database: Database = try Database()
        let person: Person = DatabaseTests.person
        try database.insert(try Database.Row(ContextTests.newer(person)), into: "Person")
        for _ in 0..<2 {
            #expect(try database.mainContext.fetch(Person.self, id: person.id) == person)
            // The app would drop the color, so its schema is never stamped, and saving carries the color forward.
            try database.register(Person.self)
            let stored: Database.Row? = try database.fetch(id: JSONRepresentation(person.id), in: "Person")
            #expect(stored?.schema == nil)
            #expect(stored?.failure == nil)
        }
    }

    @Test func registeringStampsARowThatDoesNotDecodeAndClearsItOnceItDoes() throws {
        let database: Database = try Database()
        let person: Person = DatabaseTests.person
        let table: String = Database.tableName(for: Titled.self)
        let row: Database.Row = try Database.Row(person)
        try database.insert(row, into: table)
        let before: Database.Row? = try database.fetch(id: row.id, in: table)
        // A read finds nothing it can show, and stamps nothing.
        #expect(try database.mainContext.fetch(Titled.self, id: person.id) == nil)
        #expect(try database.mainContext.fetch(Titled.self).isEmpty)
        #expect(try database.fetch(id: row.id, in: table) == before)
        try database.register(Titled.self)
        let stamped: Database.Row? = try database.fetch(id: row.id, in: table)
        #expect(stamped?.failure == .schemaMismatch)
        // Only the failure changes: the schema, the value, and its time are kept.
        #expect(stamped?.schema == nil)
        #expect(stamped?.value == row.value)
        #expect(stamped?.modified == before?.modified)

        // A value that decodes, as after an app update, clears the stamp at the next launch's registration.
        var fixed: Database.Row = try Database.Row(Titled(id: person.id, title: "Title"))
        fixed.failure = .schemaMismatch
        try database.insert(fixed, into: table)
        #expect(try database.mainContext.fetch(Titled.self, id: person.id)?.title == "Title")
        database.connection.withLock { (connection: inout Database.Connection) -> Void in connection.schemas = [:] }
        try database.register(Titled.self)
        let cleared: Database.Row? = try database.fetch(id: row.id, in: table)
        #expect(cleared?.failure == nil)
        #expect(cleared?.schema == (try Database.schema(for: Titled.self).id))
    }

    @Test func aRowStampedWithTheAppsSchemaThatDoesNotDecodeReadsAsNothing() throws {
        let database: Database = try Database()
        let person: Person = DatabaseTests.person
        let table: String = Database.tableName(for: Titled.self)
        var row: Database.Row = try Database.Row(person)
        row.schema = try Database.schema(for: Titled.self).id
        try database.insert(row, into: table)
        let before: Database.Row? = try database.fetch(id: row.id, in: table)
        #expect(try database.mainContext.fetch(Titled.self, id: person.id) == nil)
        #expect(try database.mainContext.fetch(Titled.self).isEmpty)
        #expect(try database.fetch(id: row.id, in: table) == before)
    }

    @Test func aSettledRowWithAnotherFailureStillReads() throws {
        let database: Database = try Database()
        // An integer id, read back from the ANY column as the same number.
        let order: Order = DatabaseTests.order
        database.mainContext.insert(order)
        try database.mainContext.save()
        let key: Database.Row.ID = try JSONRepresentation(order.id)
        var before: Database.Row = try #require(try database.fetch(id: key, in: "Order"))
        before.failure = .serverValidationFailed
        try database.insert(before, into: "Order")
        #expect(try database.mainContext.fetch(Order.self, id: order.id) == order)
        #expect(try database.mainContext.fetch(Order.self) == [order])
        #expect(try database.fetch(id: key, in: "Order") == before)
    }

    // MARK: Saving the app's values over stored rows

    @Test func savingKeepsFieldsTheAppLacksAndTheSyncState() throws {
        let database: Database = try Database()
        let person: Person = DatabaseTests.person
        // As a sync download writes it: the server's value, its tag, and no schema.
        let downloaded: Database.Row = try Database.Row(synced: ContextTests.newer(person), tag: Data([1]))
        try database.insert(downloaded, into: "Person")

        var edited: Person = try #require(try database.mainContext.fetch(Person.self, id: person.id))
        edited.firstName = "Augusta"
        database.mainContext.insert(edited)
        try database.mainContext.save()

        let stored: Database.Row = try #require(try database.fetch(id: downloaded.id, in: "Person"))
        let saved: NewerPerson = try stored.decode(NewerPerson.self)
        #expect(saved.firstName == "Augusta")
        #expect(saved.color == "red")
        // The carried color is not described by the app's schema, so the row keeps its own.
        #expect(stored.schema == nil)
        // Still tied to the server's version, and now an edit to upload.
        #expect(stored.tag == Data([1]))
        #expect(stored.theirs == downloaded.value)
        #expect(stored.needsUpload)
    }

    @Test func savingRestoresATombstoneAndClearsAFailure() throws {
        let database: Database = try Database()
        let person: Person = DatabaseTests.person
        var tombstone: Database.Row = try Database.Row(person)
        tombstone.ours = Database.Row.tombstone
        tombstone.failure = .deletedOnServer
        try database.insert(tombstone, into: "Person")
        database.mainContext.insert(person)
        try database.mainContext.save()
        let stored: Database.Row = try #require(try database.fetch(id: tombstone.id, in: "Person"))
        #expect(try stored.decode(Person.self) == person)
        #expect(stored.failure == nil)
    }

    @Test func deletingLeavesATombstoneThatKeepsTheSyncState() throws {
        let database: Database = try Database()
        let person: Person = DatabaseTests.person
        // In sync with the server.
        let synced: Database.Row = try Database.Row(synced: person, tag: Data([1]))
        try database.insert(synced, into: "Person")
        database.mainContext.delete(Person.self, id: person.id)
        try database.mainContext.save()
        let stored: Database.Row = try #require(try database.fetch(id: synced.id, in: "Person"))
        #expect(stored.isDeleted)
        #expect(stored.tag == Data([1]))
        #expect(stored.theirs == synced.value)
        #expect(stored.needsUpload)
        #expect(try database.mainContext.fetch(Person.self, id: person.id) == nil)
        // Deleting again writes nothing.
        database.mainContext.delete(Person.self, id: person.id)
        try database.mainContext.save()
        #expect(try database.fetch(id: synced.id, in: "Person") == stored)
    }

    @Test func deletingNothingWritesNothing() throws {
        let database: Database = try Database()
        database.mainContext.delete(Person.self, id: UUID())
        try database.mainContext.save()
        let rows: [Database.Row] = try database.connection.withLock { (connection: inout Database.Connection) throws -> [Database.Row] in
            try connection.fetch(in: "Person")
        }
        #expect(rows.isEmpty)
    }

    @Test func savingOverALocalEditKeepsTheServersVersion() throws {
        let database: Database = try Database()
        let person: Person = DatabaseTests.person
        let server: Database.Row = try Database.Row(synced: person, tag: Data([1]))
        // Edited here since it synced: ours over the server's version.
        var first: Person = person
        first.age = 37
        var edited: Database.Row = server
        edited.ours = try JSONBEncoder().encode(first)
        try database.insert(edited, into: "Person")

        var second: Person = try #require(try database.mainContext.fetch(Person.self, id: person.id))
        #expect(second == first)
        second.age = 38
        database.mainContext.insert(second)
        try database.mainContext.save()
        let stored: Database.Row = try #require(try database.fetch(id: server.id, in: "Person"))
        #expect(try stored.decode(Person.self) == second)
        #expect(stored.theirs == server.theirs)
        #expect(stored.tag == server.tag)
    }

    @Test func savingBackTheServersVersionIsInSync() throws {
        let database: Database = try Database()
        let person: Person = DatabaseTests.person
        let server: Database.Row = try Database.Row(synced: person, tag: Data([1]))
        var edited: Person = person
        edited.age = 37
        var local: Database.Row = server
        local.ours = try JSONBEncoder().encode(edited)
        try database.insert(local, into: "Person")
        // Undoing the edit leaves nothing to upload.
        database.mainContext.insert(person)
        try database.mainContext.save()
        let stored: Database.Row = try #require(try database.fetch(id: server.id, in: "Person"))
        #expect(stored.ours == nil)
        #expect(!stored.needsUpload)
    }

    @Test func savingAgainBeforeSyncingKeepsNoServerVersion() throws {
        let database: Database = try Database()
        let person: Person = DatabaseTests.person
        database.mainContext.insert(person)
        try database.mainContext.save()
        var edited: Person = person
        edited.age = 37
        database.mainContext.insert(edited)
        try database.mainContext.save()
        let stored: Database.Row = try #require(try database.fetch(id: try JSONRepresentation(person.id), in: "Person"))
        #expect(stored.theirs == nil && stored.tag == nil)
        #expect(try stored.decode(Person.self) == edited)
    }

    @Test func deletingALocalEditKeepsTheServersVersion() throws {
        let database: Database = try Database()
        let person: Person = DatabaseTests.person
        let server: Database.Row = try Database.Row(synced: person, tag: Data([1]))
        var edited: Person = person
        edited.age = 37
        var local: Database.Row = server
        local.ours = try JSONBEncoder().encode(edited)
        try database.insert(local, into: "Person")
        database.mainContext.delete(Person.self, id: person.id)
        try database.mainContext.save()
        let stored: Database.Row = try #require(try database.fetch(id: server.id, in: "Person"))
        #expect(stored.isDeleted)
        #expect(stored.theirs == server.theirs)
        #expect(stored.tag == server.tag)
    }

    // MARK: What waits, and what is stuck

    @Test func hasChangesUntilSavedOrRolledBack() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        #expect(!context.hasChanges)
        _ = try context.fetch(Note.self)
        #expect(!context.hasChanges)

        context.insert(Note(id: "n1", title: "Title"))
        #expect(context.hasChanges)
        #expect(!Database.Context(database).hasChanges)
        try context.save()
        #expect(!context.hasChanges)

        context.delete(Note.self, id: "n1")
        #expect(context.hasChanges)
        context.rollback()
        #expect(!context.hasChanges)

        context.insert(token: Data([1]))
        #expect(context.hasChanges)
        try context.save()
        #expect(!context.hasChanges)
    }

    /// As one inserted alone is, each value inserted with others is the app's answer to a failure on its draft.
    @Test func insertingManyAnswersTheirFailures() throws {
        let database: Database = try Database()
        let (app, sync): (Database.Context, Database.Context) = (Database.Context(database), Database.Context(database))
        let notes: [Note] = (0..<3).map { (index: Int) -> Note in Note(id: "n\(index)", title: "Title") }
        app.insert(notes)
        try app.save()
        app.delete(Note.self, id: "n0")
        app.delete(Note.self, id: "n1")
        sync.insert(notes.map { (note: Note) -> Note in Note(id: note.id, title: "Theirs") })
        try sync.save()
        #expect(throws: Database.Failure.localMergeConflict) { try app.save() }
        #expect(try !app.failures(of: Note.self).isEmpty)
        app.insert(notes.map { (note: Note) -> Note in Note(id: note.id, title: "Kept") } + [Note(id: "n3", title: "New")])
        #expect(try app.failures(of: Note.self).isEmpty)
        try app.save()
        #expect(try sync.fetch(Note.self, sortedBy: [SortDescriptor(\.id)]).map(\.title) == ["Kept", "Kept", "Kept", "New"])
    }

    @Test func failuresNameTheDraftASaveCouldNotMerge() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(Note(id: "n1", title: "First"))
        context.insert(Note(id: "n2", title: "Second"))
        try context.save()

        // Deleted here, edited elsewhere: the save throws without saying which note, and `failures(of:)` does.
        context.delete(Note.self, id: "n1")
        context.insert(Note(id: "n2", title: "Fine"))
        let other: Database.Context = Database.Context(database)
        other.insert(Note(id: "n1", title: "Edited"))
        try other.save()
        #expect(throws: Database.Failure.localMergeConflict) { try context.save() }
        #expect(context.hasChanges)
        #expect(try context.failures(of: Note.self) == ["n1": .localMergeConflict])
        #expect(try other.failures(of: Note.self).isEmpty)

        // The app's answer saves, and nothing is stuck.
        context.delete(Note.self, id: "n1")
        #expect(try context.failures(of: Note.self).isEmpty)
        try context.save()
        #expect(try context.failures(of: Note.self).isEmpty)
    }

    /// Refused, unreadable, waiting to merge or deleted elsewhere, registered or not: the plural tells what the
    /// singular does of each id, and writes nothing.
    @Test(arguments: [true, false]) func failuresAgreeWithFailureOfEachID(registered: Bool) throws {
        let database: Database = try Database()
        #expect(try database.mainContext.failures(of: Note.self).isEmpty)
        func received(_ id: String, _ json: String) throws -> Database.Row {
            Database.Row(id: .string(id), schema: nil, modified: Date(), theirs: try JSONBEncoder().encode(parsing: json), tag: Data([1]))
        }
        try database.insert(received("fine", #"{"id":"fine","title":"Fine","body":"","likes":0}"#), into: "Note")
        try database.insert(received("unreadable", #"{"id":"unreadable","title":7}"#), into: "Note")
        try database.insert(received("other", #"{"id":"another","title":"Other","body":"","likes":0}"#), into: "Note")
        // Edited here, deleted on the server, and still waiting to merge.
        var waiting: Database.Row = try received("gone", #"{"id":"gone","title":"Gone","body":"","likes":0}"#)
        waiting.base = waiting.theirs
        waiting.theirs = nil
        waiting.ours = try JSONBEncoder().encode(Note(id: "gone", title: "Edited"))
        try database.insert(waiting, into: "Note")
        var refused: Database.Row = try Database.Row(Note(id: "refused", title: "Refused"))
        refused.failure = .recordTooLarge
        try database.insert(refused, into: "Note")
        if registered { try database.register(Note.self) }

        let context: Database.Context = database.mainContext
        let failures: [String: Database.Failure] = try context.failures(of: Note.self)
        #expect(failures == ["unreadable": .schemaMismatch, "other": .schemaMismatch, "gone": .deletedOnServer, "refused": .recordTooLarge])
        for id: String in ["fine", "unreadable", "other", "gone", "refused", "missing"] {
            #expect(try context.failure(of: Note.self, id: id) == failures[id])
        }
        #expect(!context.hasChanges)
    }

    @Test func failuresKeyEachKindOfID() throws {
        struct Keyed<ID: Codable & Hashable & Sendable>: Codable, Identifiable { var id: ID }
        struct Pair: Codable, Hashable { var a: Int; var b: String }
        func check<ID: Codable & Hashable & Sendable>(_ id: ID) throws {
            let database: Database = try Database()
            var row: Database.Row = try Database.Row(Keyed(id: id))
            row.failure = .permissionDenied
            try database.insert(row, into: Database.tableName(for: Keyed<ID>.self))
            #expect(try database.mainContext.failures(of: Keyed<ID>.self) == [id: .permissionDenied])
        }
        try check(42)
        try check(UInt64.max)
        try check("text")
        try check(UUID())
        try check(Pair(a: 1, b: "x"))

        // A server's id that is not an `Int` names nothing the app could fetch.
        let database: Database = try Database()
        var row: Database.Row = try Database.Row(Keyed(id: "seven"))
        row.failure = .permissionDenied
        try database.insert(row, into: Database.tableName(for: Keyed<Int>.self))
        #expect(try database.mainContext.failures(of: Keyed<Int>.self).isEmpty)
    }

    @Test func aClosedDatabaseHasNoFailuresToRead() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(Note(id: "n1", title: "Title"))
        try database.close()
        #expect(throws: DatabaseError.self) { try context.failures(of: Note.self) }
        #expect(context.hasChanges)
    }
}
