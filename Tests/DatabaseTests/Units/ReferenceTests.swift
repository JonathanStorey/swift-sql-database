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
    static func relationships(_ database: Database) throws -> [Database.Relationship] {
        Database.Context(database).fetch(Database.Relationship.self)
    }

    /// A new value made in a second context on the same thread, as in a sheet: the first shows it, with its author, only once it is saved.
    @MainActor @Test(arguments: [true, false]) func aNewValueWaitsInItsOwnContext(isSaved: Bool) throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(Author(id: 1, name: "Jane"))
        context.insert(Author(id: 2, name: "Not saved"))
        do {
            let sheet: Database.Context = Database.Context(database)
            let book: Book = Book(title: "")
            sheet.insert(book)
            sheet.insert(Author(id: 3, name: "Ann"), into: book.author)
            sheet.insert(Book(id: book.id, title: "Emma"))
            #expect(sheet.fetchCount(Book.self) == 1 && sheet.fetchCount(Author.self) == 1)
            #expect(context.fetch(Book.self).isEmpty && context.fetchCount(Author.self) == 2)
            if isSaved { try sheet.save() }
        }
        let books: [Book] = context.fetch(Book.self, including: \.author)
        #expect(books.map(\.title) == (isSaved ? ["Emma"] : []) && books.map(\.author?.name) == (isSaved ? ["Ann"] : []))
        #expect(context.hasChanges && Database.Context(database).fetchCount(Author.self) == (isSaved ? 1 : 0))
    }

    // MARK: Linking

    @Test func aNewValueRefersToNothing() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(book)
        #expect(context.fetch(book.author) == nil)
        #expect(book.author == nil)
    }

    @Test func linksAnInsertedValue() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        #expect(context.fetch(book.author) == Self.ann)
        #expect(context.fetch(book.editor) == nil)
        // The author came along, and nothing is in the database until the save.
        #expect(context.fetch(Author.self, id: 1) == Self.ann)
        #expect(try Self.relationships(database).isEmpty)
        try context.save()
        #expect(context.fetch(book.author) == Self.ann)
        #expect(try Self.relationships(database).count == 1)
        #expect(!context.hasChanges)
    }

    @Test func aFetchedValueKnowsItsRelationships() throws {
        let database: Database = try Database()
        let writer: Database.Context = Database.Context(database)
        let emma: Book = Book(title: "Emma")
        writer.insert(emma)
        writer.insert(Self.ann, into: emma.author)
        writer.insert(Self.bob, into: emma.editor)
        let book: Book = Book(title: "Persuasion")
        writer.insert(book)
        writer.insert(Self.bob, into: book.author)
        try writer.save()

        let reader: Database.Context = Database.Context(database)
        let one: Book = try #require(reader.fetch(Book.self, id: emma.id))
        #expect(reader.fetch(one.author) == Self.ann)
        #expect(reader.fetch(one.editor) == Self.bob)
        let listed: [Book] = reader.fetch(Book.self, sortedBy: [SortDescriptor(\.title)])
        #expect(try listed.map { (book: Book) throws -> String? in reader.fetch(book.author)?.name } == ["Ann", "Bob"])
        let filtered: [Book] = reader.fetch(Book.self, where: #Predicate { $0.title == "Persuasion" })
        #expect(try filtered.map { (book: Book) throws -> String? in reader.fetch(book.author)?.name } == ["Bob"])
        // A row read from a draft knows as well.
        reader.insert(one)
        let drafted: Book = try #require(reader.fetch(Book.self, id: emma.id))
        #expect(reader.fetch(drafted.editor) == Self.bob)
    }

    @Test func aValueMadeWithATargetIsLinkedOnce() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        context.insert(Self.bob, into: book.author)
        // Inserting the same value again edits it, and does not link its first author again.
        var edited: Book = book
        edited.title = "Emma, revised"
        context.insert(edited)
        #expect(context.fetch(book.author) == Self.bob)
        try context.save()
        #expect(try Self.relationships(database).count == 1)
        #expect(context.fetch(Book.self, id: book.id)?.title == "Emma, revised")
    }

    @Test func linkingAnotherReplacesTheFirst() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        try context.save()
        context.insert(Self.bob, into: book.author)
        #expect(context.fetch(book.author) == Self.bob)
        #expect(Database.Context(database).fetch(book.author) == Self.ann)
        try context.save()
        #expect(Database.Context(database).fetch(book.author) == Self.bob)
        #expect(try Self.relationships(database).count == 1)
        // Neither author was deleted.
        #expect(context.fetchCount(Author.self) == 2)
    }

    @Test func linkingTheSameTargetAgainChangesNothing() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        try context.save()
        context.insert(Self.ann, into: book.author)
        #expect(!context.hasChanges)
    }

    @Test func linkingAnEditedTargetSavesTheEdit() throws {
        let context: Database.Context = Database.Context(try Database())
        context.insert(Self.ann)
        try context.save()
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Author(id: 1, name: "Ann Smith"), into: book.author)
        #expect(context.fetch(book.author)?.name == "Ann Smith")
        try context.save()
        #expect(context.fetch(book.author)?.name == "Ann Smith")
    }

    @Test func aDeletedTargetIsInsertedAgainWhenLinked() throws {
        let context: Database.Context = Database.Context(try Database())
        context.insert(Self.ann)
        try context.save()
        context.delete(Author.self, id: 1)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        try context.save()
        #expect(context.fetch(book.author) == Self.ann)
    }

    // MARK: Through others

    /// `context.fetchCount(note.author?.books)`, as `context.fetch(note.author?.books)` reads them.
    @Test(arguments: [false, true]) func countingThroughOthers(isSaved: Bool) throws {
        typealias Author = ReferencesTests.Author
        typealias Book = ReferencesTests.Book
        let context: Database.Context = Database.Context(try Database())
        let (ann, emma): (Author, Book) = (Author(id: 1), Book(title: "Emma"))
        context.insert(emma)
        #expect(context.fetchCount(emma.author?.books) == 0 && context.fetchCount(emma.author?.books ?? []) == 0)
        context.insert(ann, into: emma.author)
        #expect(context.fetchCount(emma.author?.books) == 1)
        context.insert([Book(title: "Persuasion"), Book(title: "Lady Susan")], into: ann.books)
        if isSaved { try context.save() }
        #expect(context.fetchCount(emma.author?.books) == 3 && context.fetchCount(emma.author!.books) == 3)
        // From one that has its author, and from a live one, as a view has.
        let included: Book = try #require(context.fetch(Book.self, id: emma.id, including: \.author))
        let live: Book = try #require(context.fetch(Book.self, live: emma.id))
        #expect(context.fetchCount(included.author?.books) == 3 && context.fetchCount(live.author?.books) == 3)
        // Of an author with no books but this one, and then of none.
        context.insert(Author(id: 2), into: emma.author)
        #expect(context.fetchCount(emma.author?.books) == 1 && context.fetchCount(included.author?.books) == 1)
        context.delete(Author(id: 2))
        #expect(context.fetchCount(emma.author?.books) == 0)
        // Not inserted yet.
        #expect(context.fetchCount(Book(title: "New").author?.books) == 0)
    }

    /// `context.fetch(note.author?.city)`: each step is a `@Reference`, of the same type as the last here, so nothing but the values tells
    /// where it ends.
    @Test(arguments: [false, true]) func fetchingThroughOthers(isSaved: Bool) throws {
        let context: Database.Context = Database.Context(try Database())
        let folders: [Folder] = ["a", "b", "c"].map { (id: String) -> Folder in Folder(id: id) }
        context.insert(folders)
        context.insert(folders[1], into: folders[0].parent)
        context.insert(folders[2], into: folders[1].parent)
        if isSaved { try context.save() }
        let folder: Folder = try #require(context.fetch(Folder.self, id: "a"))
        #expect(context.fetch(folder.parent)?.id == "b" && context.fetch(folder.parent?.parent)?.id == "c")
        #expect(context.fetch(folder.parent?.parent?.parent) == nil && context.fetch(folder.parent?.parent?.parent?.parent) == nil)
        // What it returns reads as any other fetched value does.
        #expect(context.fetch(Folder(id: "new").parent?.parent) == nil && context.fetch(folder.parent?.parent)?.parent == nil)
        // The same from one that has its parent, also once that is another.
        let included: Folder = try #require(context.fetch(Folder.self, id: "a", including: \.parent))
        #expect(context.fetch(included.parent?.parent)?.id == "c" && context.fetch(included.parent!.parent)?.id == "c")
        context.insert(folders[2], into: folders[0].parent)
        #expect(context.fetch(included.parent?.parent) == nil && context.fetch(included.parent)?.id == "c")
        // And from a live one, as a view has.
        context.insert(folders[1], into: folders[2].parent)
        let live: Folder = try #require(context.fetch(Folder.self, live: "a"))
        #expect(context.fetch(live.parent?.parent)?.id == "b" && context.fetch(live.parent!.parent)?.id == "b")
    }

    @Test func fetchingThroughAnotherType() {
        let context: Database.Context = Database.Context(try! Database())
        let france: Country = Country(id: "France")
        context.insert(france)
        #expect(context.fetch(france.capital?.country) == nil)
        context.insert(City(id: "Paris"), into: france.capital)
        #expect(context.fetch(france.capital?.country) == nil)
        context.insert(france, into: context.fetch(france.capital)!.country)
        #expect(context.fetch(france.capital?.country)?.id == "France" && context.fetch(france.capital?.country?.capital)?.id == "Paris")
        #expect(context.fetch(france.capital?.country, including: \.capital)?.capital?.id == "Paris")
    }

    // MARK: Removing

    @Test func removesTheTargetItRefersTo() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        context.insert(Self.ann, into: book.editor)
        try context.save()
        // Bob is not its author, so nothing changes.
        context.remove(Self.bob, from: book.author)
        #expect(!context.hasChanges)
        context.remove(Self.ann, from: book.author)
        #expect(context.fetch(book.author) == nil)
        try context.save()
        #expect(context.fetch(book.author) == nil)
        #expect(context.fetch(book.editor) == Self.ann)
        #expect(context.fetch(Author.self, id: 1) == Self.ann)
        #expect(try Self.relationships(database).count == 1)
    }

    @Test func aLinkMadeAndRemovedBeforeSavingLeavesNoRow() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        context.remove(Self.ann, from: book.author)
        #expect(context.fetch(book.author) == nil)
        try context.save()
        #expect(try Self.relationships(database).isEmpty)
        #expect(try !database.fetchPending().contains { (type: String, _: Database.Row) -> Bool in type == Database.Relationship.table })
    }

    @Test func rollbackDropsLinks() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        try context.save()
        context.insert(Self.bob, into: book.author)
        context.rollback()
        #expect(context.fetch(book.author) == Self.ann)
        #expect(context.fetch(Author.self, id: 2) == nil)
    }

    // MARK: Both sides

    /// A pair whose second side names the first, and a chain whose two sides are in one type.
    struct Person: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        var name: String = ""
        @Reference var passport: Passport?
        @Reference var spare: Passport?
    }

    struct Passport: Codable, Equatable, Identifiable, Sendable {
        /// Names and an order that differ from the properties', which the pairing must not mistake.
        enum CodingKeys: String, CodingKey {
            case spareOwner = "second", owner = "holder", id
        }
        var id: String
        @Reference(from: \Person.passport) var owner: Person?
        @Reference(from: \Person.spare) var spareOwner: Person?
    }

    struct Page: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        @Reference var next: Page?
        @Reference(from: \Page.next) var previous: Page?
    }

    /// A database with people 1 to 3 and passports "a" to "c" saved, and what each side of the pair shows.
    struct Pair {
        let database: Database
        let context: Database.Context
        let people: [Person] = (1...3).map { (id: Int) -> Person in Person(id: id) }
        let passports: [Passport] = ["a", "b", "c"].map { (id: String) -> Passport in Passport(id: id) }

        init() throws {
            database = try Database()
            context = Database.Context(database)
            for person: Person in people { context.insert(person) }
            for passport: Passport in passports { context.insert(passport) }
            try context.save()
        }

        /// Checks that person `n` holds the nth of `held`, and that every passport says the same from its side.
        func expect(_ held: [String?], sourceLocation: SourceLocation = #_sourceLocation) throws {
            #expect(try people.map { (person: Person) throws -> String? in context.fetch(person.passport)?.id } == held, sourceLocation: sourceLocation)
            let owners: [Int?] = passports.map { (passport: Passport) -> Int? in held.firstIndex(of: passport.id).map { (index: Int) -> Int in index + 1 } }
            #expect(try passports.map { (passport: Passport) throws -> Int? in context.fetch(passport.owner)?.id } == owners, sourceLocation: sourceLocation)
        }
    }

    @Test func aTypeTellsItsOtherSides() throws {
        let relationships: Database.Relationship.Properties = try Database.Relationship.properties(of: Passport.self)
        let person: String = Database.tableName(for: Person.self)
        #expect(relationships.mapValues(\.inverse) == ["holder": "passport", "second": "spare"])
        #expect(relationships.values.allSatisfy { (reference: Database.Relationship.Properties.Value) -> Bool in reference.target == person })
        #expect(try Database.Relationship.properties(of: Person.self).mapValues(\.inverse) == ["passport": nil, "spare": nil])
        #expect(try Database.Relationship.properties(of: Page.self).mapValues(\.inverse) == ["next": nil, "previous": "next"])
    }

    @Test(arguments: [true, false]) func bothSidesShowALinkMadeFromEither(isFirst: Bool) throws {
        let pair: Pair = try Pair()
        if isFirst {
            pair.context.insert(pair.passports[0], into: pair.people[0].passport)
        } else {
            pair.context.insert(pair.people[0], into: pair.passports[0].owner)
        }
        try pair.expect(["a", nil, nil])
        try pair.context.save()
        try pair.expect(["a", nil, nil])
        #expect(pair.context.fetch(pair.people[0].spare) == nil)
        #expect(pair.context.fetch(pair.passports[0].spareOwner) == nil)
        // The source is the side without `from:`, whichever made it.
        let relationships: [Database.Relationship] = try Self.relationships(pair.database)
        #expect(relationships.map(\.source.id) == ["1"])
        #expect(relationships.map(\.property) == ["passport"])
        // Linking the two again, from either side, makes nothing.
        pair.context.insert(pair.passports[0], into: pair.people[0].passport)
        pair.context.insert(pair.people[0], into: pair.passports[0].owner)
        #expect(!pair.context.hasChanges)
    }

    @Test(arguments: [true, false], [true, false]) func linkingTakesFromBothFormerPartners(isFirst: Bool, isSaved: Bool) throws {
        let pair: Pair = try Pair()
        pair.context.insert(pair.passports[0], into: pair.people[0].passport)
        pair.context.insert(pair.passports[1], into: pair.people[1].passport)
        if isSaved { try pair.context.save() }
        if isFirst {
            pair.context.insert(pair.passports[1], into: pair.people[0].passport)
        } else {
            pair.context.insert(pair.people[0], into: pair.passports[1].owner)
        }
        try pair.expect(["b", nil, nil])
        try pair.context.save()
        try pair.expect(["b", nil, nil])
        #expect(try Self.relationships(pair.database).count == 1)
    }

    @Test(arguments: [true, false]) func eitherSideRemovesTheLink(isFirst: Bool) throws {
        let pair: Pair = try Pair()
        pair.context.insert(pair.passports[0], into: pair.people[0].passport)
        try pair.context.save()
        // Not the one it refers to, so nothing.
        pair.context.remove(pair.people[1], from: pair.passports[0].owner)
        try pair.expect(["a", nil, nil])
        if isFirst {
            pair.context.remove(pair.passports[0], from: pair.people[0].passport)
        } else {
            pair.context.remove(pair.people[0], from: pair.passports[0].owner)
        }
        try pair.expect([nil, nil, nil])
        try pair.context.save()
        #expect(try Self.relationships(pair.database).isEmpty)
    }

    @Test(arguments: [true, false]) func aNewValueLinksFromEitherSide(isFirst: Bool) throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        if isFirst {
            let person: Person = Person(id: 1)
            context.insert(person)
            context.insert(Passport(id: "a"), into: person.passport)
        } else {
            let passport: Passport = Passport(id: "a")
            context.insert(passport)
            context.insert(Person(id: 1), into: passport.owner)
        }
        try context.save()
        let person: Person = try #require(context.fetch(Person.self, id: 1))
        let passport: Passport = try #require(context.fetch(Passport.self, id: "a"))
        #expect(context.fetch(person.passport)?.id == "a")
        #expect(context.fetch(passport.owner)?.id == 1)
        #expect(try Self.relationships(database).count == 1)
    }

    @Test(arguments: [true, false]) func deletingEitherSideClearsTheOther(isFirst: Bool) throws {
        let pair: Pair = try Pair()
        pair.context.insert(pair.passports[0], into: pair.people[0].passport)
        try pair.context.save()
        if isFirst { pair.context.delete(Person.self, id: 1) } else { pair.context.delete(Passport.self, id: "a") }
        try pair.context.save()
        #expect(pair.context.fetch(pair.people[0].passport) == nil)
        #expect(pair.context.fetch(pair.passports[0].owner) == nil)
        #expect(try Self.relationships(pair.database).isEmpty)
    }

    @Test func twoPropertiesOfOneTypeAreTheTwoSides() throws {
        let context: Database.Context = Database.Context(try Database())
        let pages: [Page] = (0..<4).map { (id: Int) -> Page in Page(id: id) }
        for page: Page in pages { context.insert(page) }
        context.insert(pages[1], into: pages[0].next)
        context.insert(pages[1], into: pages[2].previous)
        try context.save()
        #expect(try pages.map { (page: Page) throws -> Int? in context.fetch(page.next)?.id } == [1, 2, nil, nil])
        #expect(try pages.map { (page: Page) throws -> Int? in context.fetch(page.previous)?.id } == [nil, 0, 1, nil])
        // Page 3 follows 0 now, so 1 follows none.
        context.insert(pages[0], into: pages[3].previous)
        #expect(try pages.map { (page: Page) throws -> Int? in context.fetch(page.next)?.id } == [3, 2, nil, nil])
        #expect(try pages.map { (page: Page) throws -> Int? in context.fetch(page.previous)?.id } == [nil, nil, 1, 0])
        // One may follow itself.
        context.insert(pages[2], into: pages[2].next)
        try context.save()
        #expect(context.fetch(pages[2].next)?.id == 2)
        #expect(context.fetch(pages[2].previous)?.id == 2)
        #expect(context.fetch(pages[1].next) == nil)
    }

    /// Links an app saved while each side stood alone are one relationship once it adds `from:`, whichever side made them.
    @Test(arguments: [true, false]) func linksSavedBeforeFromStillCount(isFirst: Bool) throws {
        let pair: Pair = try Pair()
        let person: Database.Relationship.End = Database.Relationship.End(type: Database.tableName(for: Person.self), id: "1")
        let passport: Database.Relationship.End = Database.Relationship.End(type: Database.tableName(for: Passport.self), id: "a")
        // As a type with a plain `@Reference` saves it: from its own property, to a value with none.
        let source: Database.Relationship.End = isFirst ? person : passport
        let target: Database.Relationship.End = isFirst ? passport : person
        pair.context.insert(Database.Relationship(source: source, property: isFirst ? "passport" : "holder", target: target, timestamp: try! Timestamp(Date(timeIntervalSince1970: 0))))
        try pair.context.save()
        try pair.expect(["a", nil, nil])
        pair.context.insert(pair.people[1], into: pair.passports[0].owner)
        try pair.context.save()
        try pair.expect([nil, "a", nil])
        #expect(try Self.relationships(pair.database).count == 1)
    }

    /// Two devices can leave several links on one property. Both sides show the same one, and the next change ends them all.
    @Test func bothSidesAgreeWhenLinksCompete() throws {
        let pair: Pair = try Pair()
        func add(_ person: Int, _ passport: String, at seconds: Double) {
            let source: Database.Relationship.End = Database.Relationship.End(type: Database.tableName(for: Person.self), id: "\(person)")
            let target: Database.Relationship.End = Database.Relationship.End(type: Database.tableName(for: Passport.self), id: passport)
            pair.context.insert(Database.Relationship(source: source, property: "passport", target: target, timestamp: try! Timestamp(Date(timeIntervalSince1970: seconds))))
        }
        add(1, "a", at: 1)
        add(2, "a", at: 2)
        add(2, "b", at: 3)
        try pair.context.save()
        // The first two lost to a later link at one end or the other.
        try pair.expect([nil, "b", nil])
        pair.context.insert(pair.passports[0], into: pair.people[2].passport)
        try pair.context.save()
        try pair.expect([nil, "b", "a"])
        #expect(try Self.relationships(pair.database).count == 2)
    }

    struct Stranger: Codable, Identifiable, Sendable {
        var id: Int
        @Reference(from: \Person.passport) var owner: Person?
    }

    struct Twice: Codable, Identifiable, Sendable {
        var id: Int
        @Reference var other: Twice?
        @Reference(from: \Twice.other) var one: Twice?
        @Reference(from: \Twice.other) var two: Twice?
    }

    struct Left: Codable, Identifiable, Sendable {
        var id: Int
        @Reference(from: \Right.left) var right: Right?
    }

    struct Right: Codable, Identifiable, Sendable {
        var id: Int
        @Reference(from: \Left.right) var left: Left?
    }

    struct Unmarked: Codable, Identifiable, Sendable {
        var id: Int
        var best: Author?
    }

    struct Marked: Codable, Identifiable, Sendable {
        var id: Int
        @Reference(from: \Unmarked.best) var of: Unmarked?
    }

    struct Silent: Codable, Identifiable, Sendable {
        enum CodingKeys: String, CodingKey { case id }
        var id: Int
        @Reference var owner: Person?
    }

    @Test func aReferenceItsTypeLeavesOutThrows() throws {
        #expect(throws: DatabaseError.self) { try Database.Relationship.properties(of: Silent.self) }
    }

    /// Its nested struct holds a reference, which no context knows, beside a pair of its own.
    struct Desk: Codable, Identifiable, Sendable {
        var id: Int
        var label: Shelf.Label
        @Reference var next: Desk?
        @Reference(from: \Desk.next) var previous: Desk?
    }

    @Test func aNestedReferenceLeavesThePairAlone() throws {
        #expect(try Database.Relationship.properties(of: Desk.self).mapValues(\.inverse) == ["next": nil, "previous": "next"])
    }

    @Test func aFromThatDoesNotMatchThrows() throws {
        // `Person.passport` refers to a `Passport`, not to a `Stranger`.
        #expect(throws: DatabaseError.self) { try Database.Relationship.properties(of: Stranger.self) }
        #expect(throws: DatabaseError.self) { try Database.Relationship.properties(of: Twice.self) }
        #expect(throws: DatabaseError.self) { try Database.Relationship.properties(of: Left.self) }
        #expect(throws: DatabaseError.self) { try Database.Relationship.properties(of: Marked.self) }
    }

    /// Links, unlinks, deletions, saves and rollbacks from either side at random, against the pairs they should leave.
    @Test(arguments: 0..<20 as Range<UInt64>) func randomPairsMatchAModel(seed: UInt64) throws {
        var random: SeededGenerator = SeededGenerator(state: seed)
        let pair: Pair = try Pair()
        var model: [String?] = [nil, nil, nil]
        var saved: [String?] = model
        for _ in 0..<150 {
            let person: Int = Int.random(in: 0..<3, using: &random)
            let passport: Passport = pair.passports.randomElement(using: &random)!
            switch Int.random(in: 0..<8, using: &random) {
            case 0..<4:
                if Bool.random(using: &random) {
                    pair.context.insert(passport, into: pair.people[person].passport)
                } else {
                    pair.context.insert(pair.people[person], into: passport.owner)
                }
                model = model.map { (held: String?) -> String? in held == passport.id ? nil : held }
                model[person] = passport.id
            case 4, 5:
                if Bool.random(using: &random) {
                    pair.context.remove(passport, from: pair.people[person].passport)
                } else {
                    pair.context.remove(pair.people[person], from: passport.owner)
                }
                if model[person] == passport.id { model[person] = nil }
            case 6:
                try pair.context.save()
                saved = model
            default:
                pair.context.rollback()
                model = saved
            }
            try pair.expect(model)
        }
        try pair.context.save()
        #expect(try Self.relationships(pair.database).count == model.compactMap { $0 }.count)
    }

    // MARK: Contexts

    @Test func aHeldLinkShowsOnlyInItsContext() throws {
        let database: Database = try Database()
        let one: Database.Context = Database.Context(database)
        let two: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        one.insert(book)
        one.insert(Self.ann, into: book.author)
        try one.save()
        two.insert(Self.bob, into: book.author)
        #expect(one.fetch(book.author) == Self.ann)
        #expect(two.fetch(book.author) == Self.bob)
        one.remove(Self.ann, from: book.author)
        try one.save()
        #expect(two.fetch(book.author) == Self.bob)
        try two.save()
        #expect(one.fetch(book.author) == Self.bob)
        #expect(try Self.relationships(database).count == 1)
    }

    @Test func theLastOfTwoContextsToLinkWins() throws {
        let database: Database = try Database()
        let one: Database.Context = Database.Context(database)
        let two: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        one.insert(book)
        try one.save()
        one.insert(Self.ann, into: book.author)
        two.insert(Self.bob, into: book.author)
        try two.save()
        try one.save()
        for context: Database.Context in [one, two] { #expect(context.fetch(book.author) == Self.bob) }
        // Removing it does not bring the other back.
        one.remove(Self.bob, from: book.author)
        try one.save()
        #expect(two.fetch(book.author) == nil)
        #expect(try Self.relationships(database).isEmpty)
    }

    // MARK: Deleting

    @Test func deletingTheTargetClearsTheReference() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        try context.save()
        context.delete(Author.self, id: 1)
        #expect(context.fetch(book.author) == nil)
        try context.save()
        #expect(try Self.relationships(database).isEmpty)
        #expect(context.fetch(Book.self, id: book.id) != nil)
        // An author made later with the same id is another author.
        context.insert(Self.ann)
        try context.save()
        #expect(context.fetch(book.author) == nil)
    }

    @Test func deletingTheSourceDeletesItsLinksAlone() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let emma: Book = Book(title: "Emma")
        let persuasion: Book = Book(title: "Persuasion")
        context.insert(emma)
        context.insert(Self.ann, into: emma.author)
        context.insert(Self.bob, into: emma.editor)
        context.insert(persuasion)
        context.insert(Self.ann, into: persuasion.author)
        try context.save()
        context.delete(Book.self, id: emma.id)
        try context.save()
        #expect(try Self.relationships(database).count == 1)
        #expect(context.fetch(persuasion.author) == Self.ann)
        #expect(context.fetchCount(Author.self) == 2)
    }

    @Test func deletingOneTypeKeepsLinksToTheSameIDOfAnother() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let ticket: Ticket = Ticket(id: UUID())
        let book: Book = Book(id: ticket.id, title: "Emma")
        context.insert(ticket)
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        try context.save()
        context.delete(Ticket.self, id: ticket.id)
        try context.save()
        #expect(context.fetch(book.author) == Self.ann)
    }

    @Test func aLinkToAValueDeletedBeforeItsSaveIsDropped() throws {
        let database: Database = try Database()
        let one: Database.Context = Database.Context(database)
        let two: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        one.insert(book)
        one.insert(Self.ann)
        try one.save()
        two.insert(Self.ann, into: book.author)
        one.delete(Author.self, id: 1)
        try one.save()
        try two.save()
        #expect(two.fetch(book.author) == nil)
        #expect(try Self.relationships(database).isEmpty)
    }

    @Test func aLinkFromAValueNeverSavedIsDropped() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        context.delete(Book.self, id: book.id)
        try context.save()
        #expect(try Self.relationships(database).isEmpty)
        #expect(context.fetch(Author.self, id: 1) == Self.ann)
    }

    // MARK: Types and ids

    @Test func aTypeRefersToItself() throws {
        let context: Database.Context = Database.Context(try Database())
        let root: Folder = Folder(id: "root")
        let child: Folder = Folder(id: "child")
        let made: Folder = Folder(id: "grandchild")
        context.insert(made)
        context.insert(child, into: made.parent)
        context.insert(root, into: child.parent)
        try context.save()
        let grandchild: Folder = try #require(context.fetch(Folder.self, id: "grandchild"))
        let parent: Folder = try #require(context.fetch(grandchild.parent) as Folder?)
        #expect(parent.id == "child")
        #expect(context.fetch(parent.parent)?.id == "root")
        let grandparent: Folder = try #require(context.fetch(parent.parent) as Folder?)
        #expect(context.fetch(grandparent.parent) == nil)
        // A folder may even be its own parent.
        context.insert(root, into: root.parent)
        try context.save()
        #expect(context.fetch(root.parent)?.id == "root")
        context.delete(Folder.self, id: "root")
        try context.save()
        #expect(context.fetch(parent.parent) == nil)
    }

    @Test func twoTypesReferToEachOther() throws {
        let context: Database.Context = Database.Context(try Database())
        let france: Country = Country(id: "France")
        let paris: City = City(id: "Paris")
        context.insert(paris)
        context.insert(france, into: paris.country)
        context.insert(paris, into: france.capital)
        try context.save()
        #expect(context.fetch(france.capital)?.id == "Paris")
        #expect(context.fetch(paris.country)?.id == "France")
    }

    @Test func anIDOfSeveralValuesLinks() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let seat: Seat = Seat(id: Seat.ID(row: 12, letter: "A"), price: 40.5)
        let ticket: Ticket = Ticket()
        context.insert(ticket)
        context.insert(seat, into: ticket.seat)
        #expect(context.fetch(ticket.seat) == seat)
        try context.save()
        #expect(context.fetch(ticket.seat) == seat)
        context.remove(seat, from: ticket.seat)
        #expect(context.fetch(ticket.seat) == nil)
        context.rollback()
        context.delete(Seat.self, id: seat.id)
        try context.save()
        #expect(try Self.relationships(database).isEmpty)
    }

    @Test(arguments: ["", "12", "-3", "{", "{\"row\":1}", "[1]", "O'Hara \"Ω\"", "6C0C0A2E-6D0E-4B3C-9A36-0D9D7E3C9B51"])
    func anyTextIDLinks(id: String) throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let child: Folder = Folder(id: "child")
        context.insert(child)
        context.insert(Folder(id: id), into: child.parent)
        try context.save()
        #expect(context.fetch(child.parent)?.id == id)
        context.delete(Folder.self, id: id)
        try context.save()
        #expect(try Self.relationships(database).isEmpty)
    }

    @Test(arguments: [0, -7, Int.max, Int.min]) func anyWholeNumberIDLinks(id: Int) throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Author(id: id, name: "Ann"), into: book.author)
        try context.save()
        #expect(context.fetch(book.author)?.id == id)
    }

    // MARK: The value is untouched

    @Test func theJSONNeverHoldsAReference() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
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
        #expect(try Database.Schema(for: Book.self).json == Database.Schema(for: PlainBook.self).json)
        #expect(try !Database.Schema(for: Book.self).relationships.isEmpty)
        #expect(try Database.Schema(for: PlainBook.self).relationships.isEmpty)
        #expect(try Database.Schema(for: Database.Relationship.self).relationships.isEmpty)
    }

    @Test func linkingLeavesTheValueUnchanged() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann)
        try context.save()
        let before: Database.Row? = try database.fetch(id: Database.Row.ID(id: book.id), in: Database.tableName(for: Book.self))
        context.insert(Self.ann, into: book.author)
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
        let book: Book = try #require(context.fetch(Book.self, id: id))
        context.insert(Self.ann, into: book.author)
        try context.save()
        #expect(context.fetch(book.author) == Self.ann)
    }


    // MARK: Misuse

    @Test func aValueNoContextKnowsRefersToNone() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        #expect(context.fetch(book.author) == nil)
        context.remove(Self.ann, from: book.author)
        #expect(!context.hasChanges)
        // One read by another decoder is not known either.
        let decoded: Book = try JSONDecoder().decode(Book.self, from: JSONEncoder().encode(book))
        #expect(context.fetch(decoded.author) == nil)
    }

    @Test func aCopyUnderAnotherIDHasItsOwnOnceFetched() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        var copy: Book = book
        copy.id = UUID()
        context.insert(copy)
        let fetched: [Book] = try [copy.id, book.id].map { (id: UUID) throws -> Book in try #require(context.fetch(Book.self, id: id)) }
        #expect(context.fetch(fetched[0].author) == nil)
        #expect(context.fetch(fetched[1].author) == Self.ann)
    }

    // MARK: Storage

    /// Each lookup searches one index by all it asks for, and reads what it needs there, never a link's row.
    @Test func linksAreFoundThroughTheirIndexesAlone() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(Self.ann, into: book.author)
        // Both in the drafts and, after the save, in the database.
        for database: Database in [context.drafts, context.container] {
            // Either index finds a pair by both of its ends.
            let pair: [String] = ["source (source.id=? AND property=? AND source.type=? AND target.id=?)", "target (target.id=? AND property=? AND source.type=? AND source.id=?)"]
            for (queries, searches): (Database.Relationship.Queries, [String]) in [
                (Database.Relationship.queries[0], ["source (source.id=? AND property=? AND source.type=?)"]),
                (Database.Relationship.queries[1], ["target (target.id=? AND property=? AND source.type=?)"]),
                (Database.Relationship.pairs[0], pair),
                (Database.Relationship.pairs[1], pair)
            ] {
                try database.connection.withLock { (connection: inout Database.Connection) throws -> Void in
                    let plan: OpaquePointer = try connection.statement("EXPLAIN QUERY PLAN \(queries.own)")
                    try #require(sqlite3_step(plan) == SQLITE_ROW)
                    let found: String = String(cString: sqlite3_column_text(plan, 3))
                    sqlite3_reset(plan)
                    #expect(searches.contains { found.hasSuffix("INDEX \(Database.Relationship.table).\($0)") }, "\(found)")

                    // The steps SQLite takes: cursor 0 is the table, and no step reads a column through it.
                    let steps: OpaquePointer = try connection.statement("EXPLAIN \(queries.own)")
                    var cursors: [Int32] = []
                    while sqlite3_step(steps) == SQLITE_ROW {
                        if String(cString: sqlite3_column_text(steps, 1)) == "Column" { cursors.append(sqlite3_column_int(steps, 2)) }
                    }
                    sqlite3_reset(steps)
                    #expect(!cursors.isEmpty && !cursors.contains(0), "\(cursors)")
                }
            }
            try context.save()
        }
    }

    /// The id is the same on every device and version, or each would keep its own row. It covers all but the date.
    @Test func theIDIsTheChecksumOfBothEnds() throws {
        let book: Database.Relationship.End = Database.Relationship.End(type: "Book", id: "b")
        let ann: Database.Relationship.End = Database.Relationship.End(type: "Author", id: "a")
        let written: Database.Relationship = Database.Relationship(source: book, property: "author", target: ann, timestamp: try! Timestamp(Date(timeIntervalSince1970: 0)))
        #expect(written.id == Database.Relationship(source: book, property: "author", target: ann).id)
        #expect(written.id.uuidString == "FA445A6F-9796-48CF-DC41-B38C125E9F44")
        let others: [Database.Relationship] = [
            Database.Relationship(source: ann, property: "author", target: book),
            Database.Relationship(source: book, property: "editor", target: ann),
            Database.Relationship(source: Database.Relationship.End(type: "Book", id: "ba"), property: "uthor", target: ann),
            Database.Relationship(source: book, property: "author", target: Database.Relationship.End(type: "Author", id: "A")),
        ]
        #expect(Set(others.map(\.id) + [written.id]).count == 5)
        // The later of two versions wins, but one only one side changed is that side's.
        let later: Database.Relationship = Database.Relationship(source: book, property: "author", target: ann, timestamp: try! Timestamp(Date(timeIntervalSince1970: 1)))
        #expect(written.merging(with: later).timestamp == later.timestamp)
        #expect(later.merging(with: written).timestamp == later.timestamp)
        #expect(written.merging(with: later, from: later).timestamp == written.timestamp)
    }

    @Test func linksSurviveClosingTheFile() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).db")
        defer { for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let id: UUID = UUID()
        do {
            let database: Database = try Database(at: url)
            let context: Database.Context = Database.Context(database)
            let emma: Book = Book(id: id, title: "Emma")
            context.insert(emma)
            context.insert(Self.ann, into: emma.author)
            try context.save()
            try database.close()
        }
        let context: Database.Context = Database.Context(try Database(at: url))
        let book: Book = try #require(context.fetch(Book.self, id: id))
        #expect(context.fetch(book.author) == Self.ann)
    }

    @Test func contextsOnManyThreadsLinkTheirOwnValues() async throws {
        let database: Database = try Database()
        try await withThrowingTaskGroup(of: Void.self) { (group: inout ThrowingTaskGroup<Void, any Error>) in
            for worker: Int in 0..<8 {
                group.addTask {
                    let context: Database.Context = Database.Context(database)
                    for number: Int in 0..<20 {
                        let author: Author = Author(id: worker * 100 + number, name: "\(worker)")
                        let book: Book = Book(title: "\(author.id)")
                        context.insert(book)
                        context.insert(author, into: book.author)
                        try context.save()
                        #expect(context.fetch(book.author) == author)
                    }
                }
            }
            try await group.waitForAll()
        }
        let context: Database.Context = Database.Context(database)
        let books: [Book] = context.fetch(Book.self)
        #expect(books.count == 160)
        for book: Book in books { #expect(context.fetch(book.author).map { (author: Author) -> String in "\(author.id)" } == book.title) }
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
                context.insert(author, into: book.author)
                shown[book.id] = author.id
            case 5, 6:
                context.remove(author, from: book.author)
                if shown[book.id] == author.id { shown[book.id] = nil }
            case 7:
                // Inserted again before a save or after it, by the author itself or for a book, it has no links.
                context.delete(Author.self, id: author.id)
                shown = shown.filter { (_, id: Int) -> Bool in id != author.id }
                if Bool.random(using: &random) { context.insert(author) }
            case 8:
                try context.save()
                saved = shown
            default:
                context.rollback()
                shown = saved
            }
            for book: Book in books { #expect(context.fetch(book.author)?.id == shown[book.id]) }
        }
        try context.save()
        #expect(try Self.relationships(database).count == shown.count)
    }
}

private extension ReferenceTests.Book {
    var hashAuthor: Int { _author.hashValue }
}
