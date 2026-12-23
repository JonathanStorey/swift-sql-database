#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning

/// `@Reference`: which value a relationship belongs to, linking, replacing and removing, what deletions do to links, and
/// that the values themselves never change.
@Suite struct ReferenceTests {
    struct Author: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        var name: String
    }

    struct Book: Codable, Equatable, Identifiable, Sendable {
        var id: UUID = UUID()
        var title: String
        @Reference var author: Author?
        @Reference var editor: Author?
    }

    /// `Book` as it would be with no relationship.
    struct PlainBook: Codable, Identifiable {
        var id: UUID
        var title: String
    }

    /// Refers to its own type.
    struct Folder: Codable, Identifiable, Sendable {
        var id: String
        @Reference var parent: Folder?
    }

    /// Refer to each other.
    struct Country: Codable, Identifiable, Sendable {
        var id: String
        @Reference var capital: City?
    }

    struct City: Codable, Identifiable, Sendable {
        var id: String
        @Reference var country: Country?
    }

    /// An id made of two values.
    struct Seat: Codable, Equatable, Identifiable, Sendable {
        struct ID: Codable, Hashable, Sendable {
            var row: Int
            var letter: String
        }
        var id: ID
        var price: Double
    }

    struct Ticket: Codable, Identifiable, Sendable {
        var id: UUID = UUID()
        @Reference var seat: Seat?
    }

    /// A relationship on a struct nested in the stored value.
    struct Shelf: Codable, Identifiable, Sendable {
        struct Label: Codable, Sendable {
            var text: String
            @Reference var author: Author?
        }
        var id: Int
        var label: Label
    }

    static let ann: Author = Author(id: 1, name: "Ann")
    static let bob: Author = Author(id: 2, name: "Bob")

    /// Every link `database` holds, deleted ones left out.
    static func links(_ database: Database) throws -> [Database.Link] {
        try Database.Context(database).fetch(Database.Link.self)
    }

    // MARK: Linking

    @Test func aNewValueRefersToNothing() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(book)
        #expect(try context.fetch(book.author) == nil)
        #expect(book.author == nil)
    }

    @Test func linksAnInsertedValue() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        try context.insert(Self.ann, into: book.author)
        #expect(try context.fetch(book.author) == Self.ann)
        #expect(try context.fetch(book.editor) == nil)
        // The author came along, and nothing is in the database until the save.
        #expect(try context.fetch(Author.self, id: 1) == Self.ann)
        #expect(try Self.links(database).isEmpty)
        try context.save()
        #expect(try context.fetch(book.author) == Self.ann)
        #expect(try Self.links(database).count == 1)
        #expect(!context.hasChanges)
    }

    @Test func aFetchedValueKnowsItsRelationships() throws {
        let database: Database = try Database()
        let writer: Database.Context = Database.Context(database)
        let emma: Book = Book(title: "Emma", author: Self.ann, editor: Self.bob)
        writer.insert(emma)
        writer.insert(Book(title: "Persuasion", author: Self.bob))
        try writer.save()

        let reader: Database.Context = Database.Context(database)
        let one: Book = try #require(try reader.fetch(Book.self, id: emma.id))
        #expect(try reader.fetch(one.author) == Self.ann)
        #expect(try reader.fetch(one.editor) == Self.bob)
        let listed: [Book] = try reader.fetch(Book.self, sortedBy: [SortDescriptor(\.title)])
        #expect(try listed.map { (book: Book) throws -> String? in try reader.fetch(book.author)?.name } == ["Ann", "Bob"])
        let filtered: [Book] = try reader.fetch(Book.self, where: #Predicate { $0.title == "Persuasion" })
        #expect(try filtered.map { (book: Book) throws -> String? in try reader.fetch(book.author)?.name } == ["Bob"])
        // A row read from a draft knows as well.
        reader.insert(one)
        let drafted: Book = try #require(try reader.fetch(Book.self, id: emma.id))
        #expect(try reader.fetch(drafted.editor) == Self.bob)
    }

    @Test func aValueMadeWithATargetIsLinkedOnce() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma", author: Self.ann)
        context.insert(book)
        try context.insert(Self.bob, into: book.author)
        // Inserting the same value again edits it, and does not link its first author again.
        var edited: Book = book
        edited.title = "Emma, revised"
        context.insert(edited)
        #expect(try context.fetch(book.author) == Self.bob)
        try context.save()
        #expect(try Self.links(database).count == 1)
        #expect(try context.fetch(Book.self, id: book.id)?.title == "Emma, revised")
    }

    @Test func linkingAnotherReplacesTheFirst() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma", author: Self.ann)
        context.insert(book)
        try context.save()
        try context.insert(Self.bob, into: book.author)
        #expect(try context.fetch(book.author) == Self.bob)
        #expect(try Database.Context(database).fetch(book.author) == Self.ann)
        try context.save()
        #expect(try Database.Context(database).fetch(book.author) == Self.bob)
        #expect(try Self.links(database).count == 1)
        // Neither author was deleted.
        #expect(try context.fetchCount(Author.self) == 2)
    }

    @Test func linkingTheSameTargetAgainChangesNothing() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma", author: Self.ann)
        context.insert(book)
        try context.save()
        try context.insert(Self.ann, into: book.author)
        #expect(!context.hasChanges)
    }

    @Test func linkingAnOldCopyKeepsTheTargetsEdits() throws {
        let context: Database.Context = Database.Context(try Database())
        context.insert(Author(id: 1, name: "Ann Smith"))
        try context.save()
        let book: Book = Book(title: "Emma", author: Self.ann)
        context.insert(book)
        #expect(try context.fetch(book.author)?.name == "Ann Smith")
        try context.save()
        #expect(try context.fetch(book.author)?.name == "Ann Smith")
    }

    @Test func aDeletedTargetIsInsertedAgainWhenLinked() throws {
        let context: Database.Context = Database.Context(try Database())
        context.insert(Self.ann)
        try context.save()
        context.delete(Author.self, id: 1)
        let book: Book = Book(title: "Emma", author: Self.ann)
        context.insert(book)
        try context.save()
        #expect(try context.fetch(book.author) == Self.ann)
    }

    // MARK: Removing

    @Test func removesTheTargetItRefersTo() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma", author: Self.ann, editor: Self.ann)
        context.insert(book)
        try context.save()
        // Bob is not its author, so nothing changes.
        try context.remove(Self.bob, from: book.author)
        #expect(!context.hasChanges)
        try context.remove(Self.ann, from: book.author)
        #expect(try context.fetch(book.author) == nil)
        try context.save()
        #expect(try context.fetch(book.author) == nil)
        #expect(try context.fetch(book.editor) == Self.ann)
        #expect(try context.fetch(Author.self, id: 1) == Self.ann)
        #expect(try Self.links(database).count == 1)
    }

    @Test func aLinkMadeAndRemovedBeforeSavingLeavesNoRow() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma", author: Self.ann)
        context.insert(book)
        try context.remove(Self.ann, from: book.author)
        #expect(try context.fetch(book.author) == nil)
        try context.save()
        #expect(try Self.links(database).isEmpty)
        #expect(try !Database.Context(database).fetchPending().contains { (type: String, _: Database.Row) -> Bool in type == Database.Link.table })
    }

    @Test func rollbackDropsLinks() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma", author: Self.ann)
        context.insert(book)
        try context.save()
        try context.insert(Self.bob, into: book.author)
        context.rollback()
        #expect(try context.fetch(book.author) == Self.ann)
        #expect(try context.fetch(Author.self, id: 2) == nil)
    }

    // MARK: Contexts

    @Test func aHeldLinkShowsOnlyInItsContext() throws {
        let database: Database = try Database()
        let one: Database.Context = Database.Context(database)
        let two: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma", author: Self.ann)
        one.insert(book)
        try one.save()
        try two.insert(Self.bob, into: book.author)
        #expect(try one.fetch(book.author) == Self.ann)
        #expect(try two.fetch(book.author) == Self.bob)
        try one.remove(Self.ann, from: book.author)
        try one.save()
        #expect(try two.fetch(book.author) == Self.bob)
        try two.save()
        #expect(try one.fetch(book.author) == Self.bob)
        #expect(try Self.links(database).count == 1)
    }

    @Test func theLastOfTwoContextsToLinkWins() throws {
        let database: Database = try Database()
        let one: Database.Context = Database.Context(database)
        let two: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        one.insert(book)
        try one.save()
        try one.insert(Self.ann, into: book.author)
        try two.insert(Self.bob, into: book.author)
        try two.save()
        try one.save()
        for context: Database.Context in [one, two] { #expect(try context.fetch(book.author) == Self.bob) }
        // Removing it does not bring the other back.
        try one.remove(Self.bob, from: book.author)
        try one.save()
        #expect(try two.fetch(book.author) == nil)
        #expect(try Self.links(database).isEmpty)
    }

    // MARK: Deleting

    @Test func deletingTheTargetClearsTheReference() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma", author: Self.ann)
        context.insert(book)
        try context.save()
        context.delete(Author.self, id: 1)
        #expect(try context.fetch(book.author) == nil)
        try context.save()
        #expect(try Self.links(database).isEmpty)
        #expect(try context.fetch(Book.self, id: book.id) != nil)
        // An author made later with the same id is another author.
        context.insert(Self.ann)
        try context.save()
        #expect(try context.fetch(book.author) == nil)
    }

    @Test func deletingTheSourceDeletesItsLinksAlone() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let emma: Book = Book(title: "Emma", author: Self.ann, editor: Self.bob)
        let persuasion: Book = Book(title: "Persuasion", author: Self.ann)
        context.insert(emma)
        context.insert(persuasion)
        try context.save()
        context.delete(Book.self, id: emma.id)
        try context.save()
        #expect(try Self.links(database).count == 1)
        #expect(try context.fetch(persuasion.author) == Self.ann)
        #expect(try context.fetchCount(Author.self) == 2)
    }

    @Test func deletingOneTypeKeepsLinksToTheSameIDOfAnother() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let ticket: Ticket = Ticket(id: UUID())
        let book: Book = Book(id: ticket.id, title: "Emma", author: Self.ann)
        context.insert(ticket)
        context.insert(book)
        try context.save()
        context.delete(Ticket.self, id: ticket.id)
        try context.save()
        #expect(try context.fetch(book.author) == Self.ann)
    }

    @Test func aLinkToAValueDeletedBeforeItsSaveIsDropped() throws {
        let database: Database = try Database()
        let one: Database.Context = Database.Context(database)
        let two: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        one.insert(book)
        one.insert(Self.ann)
        try one.save()
        try two.insert(Self.ann, into: book.author)
        one.delete(Author.self, id: 1)
        try one.save()
        try two.save()
        #expect(try two.fetch(book.author) == nil)
        #expect(try Self.links(database).isEmpty)
    }

    @Test func aLinkFromAValueNeverSavedIsDropped() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma", author: Self.ann)
        context.insert(book)
        context.delete(Book.self, id: book.id)
        try context.save()
        #expect(try Self.links(database).isEmpty)
        #expect(try context.fetch(Author.self, id: 1) == Self.ann)
    }

    // MARK: Types and ids

    @Test func aTypeRefersToItself() throws {
        let context: Database.Context = Database.Context(try Database())
        let root: Folder = Folder(id: "root")
        let child: Folder = Folder(id: "child", parent: root)
        context.insert(Folder(id: "grandchild", parent: child))
        try context.save()
        let grandchild: Folder = try #require(try context.fetch(Folder.self, id: "grandchild"))
        let parent: Folder = try #require(try context.fetch(grandchild.parent))
        #expect(parent.id == "child")
        // Inserting the grandchild inserted its parent, and with it the parent's own.
        #expect(try context.fetch(parent.parent)?.id == "root")
        #expect(try context.fetch(try #require(try context.fetch(parent.parent)).parent)?.id == nil)
        // A folder may even be its own parent.
        try context.insert(root, into: root.parent)
        try context.save()
        #expect(try context.fetch(root.parent)?.id == "root")
        context.delete(Folder.self, id: "root")
        try context.save()
        #expect(try context.fetch(parent.parent) == nil)
    }

    @Test func twoTypesReferToEachOther() throws {
        let context: Database.Context = Database.Context(try Database())
        let france: Country = Country(id: "France")
        let paris: City = City(id: "Paris", country: france)
        context.insert(paris)
        try context.insert(paris, into: france.capital)
        try context.save()
        #expect(try context.fetch(france.capital)?.id == "Paris")
        #expect(try context.fetch(paris.country)?.id == "France")
    }

    @Test func anIDOfSeveralValuesLinks() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let seat: Seat = Seat(id: Seat.ID(row: 12, letter: "A"), price: 40.5)
        let ticket: Ticket = Ticket(seat: seat)
        context.insert(ticket)
        #expect(try context.fetch(ticket.seat) == seat)
        try context.save()
        #expect(try context.fetch(ticket.seat) == seat)
        try context.remove(seat, from: ticket.seat)
        #expect(try context.fetch(ticket.seat) == nil)
        context.rollback()
        context.delete(Seat.self, id: seat.id)
        try context.save()
        #expect(try Self.links(database).isEmpty)
    }

    @Test(arguments: ["", "12", "-3", "{", "{\"row\":1}", "[1]", "O'Hara \"Ω\"", "6C0C0A2E-6D0E-4B3C-9A36-0D9D7E3C9B51"])
    func anyTextIDLinks(id: String) throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let child: Folder = Folder(id: "child", parent: Folder(id: id))
        context.insert(child)
        try context.save()
        #expect(try context.fetch(child.parent)?.id == id)
        context.delete(Folder.self, id: id)
        try context.save()
        #expect(try Self.links(database).isEmpty)
    }

    @Test(arguments: [0, -7, Int.max, Int.min]) func anyWholeNumberIDLinks(id: Int) throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma", author: Author(id: id, name: "Ann"))
        context.insert(book)
        try context.save()
        #expect(try context.fetch(book.author)?.id == id)
    }

    // MARK: The value is untouched

    @Test func theJSONNeverHoldsAReference() throws {
        let book: Book = Book(title: "Emma", author: Self.ann)
        let encoder: JSONEncoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(book), as: UTF8.self) == #"{"id":"\#(book.id.uuidString)","title":"Emma"}"#)
        #expect(try JSONBEncoder().encode(book) == JSONBEncoder().encode(PlainBook(id: book.id, title: "Emma")))
        let decoded: Book = try JSONDecoder().decode(Book.self, from: encoder.encode(book))
        #expect(decoded == book && decoded.hashAuthor == book.hashAuthor)
        // JSON that holds the key anyway, as a server may write it, reads as well.
        let extra: Data = Data(#"{"id":"\#(book.id.uuidString)","title":"Emma","author":{"id":1}}"#.utf8)
        #expect(try JSONDecoder().decode(Book.self, from: extra) == book)
    }

    @Test func theSchemaIsThatOfTheTypeWithoutIt() throws {
        #expect(try Database.schema(for: Book.self).schema == Database.schema(for: PlainBook.self).schema)
        #expect(try Database.schema(for: Book.self).hasReferences)
        #expect(try !Database.schema(for: PlainBook.self).hasReferences)
        #expect(try !Database.schema(for: Database.Link.self).hasReferences)
    }

    @Test func linkingLeavesTheValueUnchanged() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann)
        try context.save()
        let before: Database.Row? = try database.fetch(id: Database.Row.ID(id: book.id), in: Database.tableName(for: Book.self))
        try context.insert(Self.ann, into: book.author)
        try context.save()
        #expect(try database.fetch(id: Database.Row.ID(id: book.id), in: Database.tableName(for: Book.self)) == before)
    }

    @Test func addingAReferenceToAStoredTypeKeepsItsValues() throws {
        // The table a version of the app without the relationship wrote.
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let id: UUID = UUID()
        let plain: Database.Row = try Database.Row(PlainBook(id: id, title: "Emma"))
        try database.connection.withLock { (connection: inout Database.Connection) throws -> Void in
            try connection.insert(plain, into: Database.tableName(for: Book.self))
        }
        let book: Book = try #require(try context.fetch(Book.self, id: id))
        try context.insert(Self.ann, into: book.author)
        try context.save()
        #expect(try context.fetch(book.author) == Self.ann)
    }

    @Test func aPredicateOnAReferenceThrows() throws {
        let context: Database.Context = Database.Context(try Database())
        context.insert(Book(title: "Emma", author: Self.ann))
        try context.save()
        #expect(throws: (any Error).self) { try context.fetch(Book.self, where: #Predicate { $0.author == nil }) }
    }

    // MARK: Misuse

    @Test func aValueNoContextKnowsThrows() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma", author: Self.ann)
        #expect(throws: DatabaseError.self) { try context.fetch(book.author) }
        #expect(throws: DatabaseError.self) { try context.insert(Self.bob, into: book.author) }
        #expect(throws: DatabaseError.self) { try context.remove(Self.ann, from: book.author) }
        #expect(!context.hasChanges)
        // One read by another decoder is not known either.
        let decoded: Book = try JSONDecoder().decode(Book.self, from: JSONEncoder().encode(book))
        #expect(throws: DatabaseError.self) { try context.fetch(decoded.author) }
    }

    @Test func aCopyUnderAnotherIDThrowsUntilFetched() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(book)
        try context.insert(Self.ann, into: book.author)
        var copy: Book = book
        copy.id = UUID()
        context.insert(copy)
        #expect(throws: DatabaseError.self) { try context.fetch(copy.author) }
        #expect(throws: DatabaseError.self) { try context.fetch(book.author) }
        #expect(try context.fetch(try #require(try context.fetch(Book.self, id: copy.id)).author) == nil)
        #expect(try context.fetch(try #require(try context.fetch(Book.self, id: book.id)).author) == Self.ann)
    }

    @Test func anExpressionThatIsNotOneReferenceThrows() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(book)
        let author: Author? = Self.ann
        #expect(throws: DatabaseError.self) { try context.fetch(author) }
        #expect(throws: DatabaseError.self) { try context.fetch(book.author ?? book.editor) }
        #expect(throws: CancellationError.self) { try context.fetch({ () throws -> Author? in throw CancellationError() }()) }
        // A relationship of a value nested in another has no value of its own to belong to.
        let shelf: Shelf = Shelf(id: 1, label: Shelf.Label(text: "A"))
        context.insert(shelf)
        #expect(throws: DatabaseError.self) { try context.fetch(shelf.label.author) }
    }

    @Test func aClosedDatabaseThrows() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma", author: Self.ann)
        context.insert(book)
        try database.close()
        #expect(throws: DatabaseError.self) { try context.fetch(book.author) }
        #expect(throws: DatabaseError.self) { try context.insert(Self.bob, into: book.author) }
        #expect(throws: DatabaseError.self) { try context.remove(Self.ann, from: book.author) }
    }

    // MARK: Storage

    @Test func linksAreFoundThroughTheirIndexes() throws {
        let context: Database.Context = Database.Context(try Database())
        context.insert(Book(title: "Emma", author: Self.ann))
        // Both in the drafts and, after the save, in the database.
        for connection: Database in [context.drafts, context.container] {
            for side: String in ["source", "target"] {
                let plan: String = try connection.connection.withLock { (connection: inout Database.Connection) throws -> String in
                    let sql: String = #"EXPLAIN QUERY PLAN SELECT id FROM main."\#(Database.Link.table)" WHERE (\#(Database.Connection.document) ->> '$.\#(side).id') = ?1"#
                    let statement: OpaquePointer = try connection.statement(sql)
                    defer { sqlite3_reset(statement) }
                    return sqlite3_step(statement) == SQLITE_ROW ? String(cString: sqlite3_column_text(statement, 3)) : ""
                }
                #expect(plan.contains("USING INDEX \(Database.Link.table).\(side)"), "\(plan)")
            }
            try context.save()
        }
    }

    @Test func linksSurviveClosingTheFile() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).db")
        defer { for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let id: UUID = UUID()
        do {
            let database: Database = try Database(at: url)
            let context: Database.Context = Database.Context(database)
            context.insert(Book(id: id, title: "Emma", author: Self.ann))
            try context.save()
            try database.close()
        }
        let context: Database.Context = Database.Context(try Database(at: url))
        let book: Book = try #require(try context.fetch(Book.self, id: id))
        #expect(try context.fetch(book.author) == Self.ann)
    }

    @Test func contextsOnManyThreadsLinkTheirOwnValues() async throws {
        let database: Database = try Database()
        try await withThrowingTaskGroup(of: Void.self) { (group: inout ThrowingTaskGroup<Void, any Error>) in
            for worker: Int in 0..<8 {
                group.addTask {
                    let context: Database.Context = Database.Context(database)
                    for number: Int in 0..<20 {
                        let author: Author = Author(id: worker * 100 + number, name: "\(worker)")
                        let book: Book = Book(title: "\(author.id)", author: author)
                        context.insert(book)
                        try context.save()
                        #expect(try context.fetch(book.author) == author)
                    }
                }
            }
            try await group.waitForAll()
        }
        let context: Database.Context = Database.Context(database)
        let books: [Book] = try context.fetch(Book.self)
        #expect(books.count == 160)
        for book: Book in books { #expect(try context.fetch(book.author).map { (author: Author) -> String in "\(author.id)" } == book.title) }
    }

    /// Random links, removals, deletions and saves on two contexts, against a dictionary of what each book should refer to.
    @Test(arguments: 0..<20 as Range<UInt64>) func randomChangesMatchAModel(seed: UInt64) throws {
        var random: SeededGenerator = SeededGenerator(state: seed)
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let books: [Book] = (0..<6).map { (number: Int) -> Book in Book(title: "\(number)") }
        for book: Book in books { context.insert(book) }
        try context.save()
        var saved: [UUID: Int] = [:]
        var shown: [UUID: Int] = [:]
        for _ in 0..<200 {
            let book: Book = books.randomElement(using: &random)!
            let author: Author = Author(id: Int.random(in: 0..<5, using: &random), name: "A")
            switch Int.random(in: 0..<10, using: &random) {
            case 0..<5:
                try context.insert(author, into: book.author)
                shown[book.id] = author.id
            case 5, 6:
                try context.remove(author, from: book.author)
                if shown[book.id] == author.id { shown[book.id] = nil }
            case 7:
                // A deletion is saved at once: until then, inserting the author again would keep its links.
                context.delete(Author.self, id: author.id)
                shown = shown.filter { (_, id: Int) -> Bool in id != author.id }
                try context.save()
                saved = shown
            case 8:
                try context.save()
                saved = shown
            default:
                context.rollback()
                shown = saved
            }
            for book: Book in books { #expect(try context.fetch(book.author)?.id == shown[book.id]) }
        }
        try context.save()
        #expect(try Self.links(database).count == shown.count)
    }
}

private extension ReferenceTests.Book {
    var hashAuthor: Int { _author.hashValue }
}
