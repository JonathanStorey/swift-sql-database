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

/// Predicates that read through `@Reference` and `@References`, each against the same test written with the context's own fetch of
/// the relationship, over ids of every kind, both sides, drafts, and what a server sends.
@Suite struct RelatedPredicateTests {
    struct Address: Codable, Equatable, Sendable {
        var city: String
        var zip: Int?
    }

    /// Ids of every kind a row keeps: a number, a `UUID`, text that looks like a number, an object, and one above `Int64.max`.
    struct Author: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        var name: String
        var age: Int
        var nick: String?
        var isActive: Bool = true
        var address: Address?
        @Reference var publisher: Publisher?
        @References(from: \Book.author) var books: [Book]
    }

    struct Book: Codable, Equatable, Identifiable, Sendable {
        var id: UUID = UUID()
        var title: String
        var pages: Int
        var words: [String] = []
        @Reference var author: Author?
        @Reference var editor: Author?
        @References var tags: [Tag]
        @Reference(from: \Shelf.books) var shelf: Shelf?
    }

    struct Tag: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var name: String
        var rank: Int = 0
        @References(from: \Book.tags) var books: [Book]
    }

    struct Publisher: Codable, Equatable, Identifiable, Sendable {
        struct Key: Codable, Hashable, Sendable {
            var country: String
            var number: Int
        }
        var id: Key
        var name: String
        @Reference var owner: Author?
    }

    struct Shelf: Codable, Equatable, Identifiable, Sendable {
        var id: UInt64
        var name: String
        @References var books: [Book]
    }

    struct Person: Codable, Equatable, Identifiable, Sendable {
        var id: Double
        var name: String
        @Reference var passport: Passport?
        @References var follows: [Person]
        @References(from: \Person.follows) var followers: [Person]
    }

    struct Passport: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var country: String
        @Reference(from: \Person.passport) var owner: Person?
    }

    static let names: [String] = ["Ann", "Bo", "café", "cafe\u{301}", "Zoë", ""]

    /// A library whose relationships are drawn at random, saved, with some then changed in drafts when `isDrafted`.
    static func library(isDrafted: Bool, seed: UInt64 = 7) throws -> Database {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        var seed: UInt64 = seed
        func next(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return Int(seed >> 33) % bound
        }
        let publishers: [Publisher] = (0..<4).map { Publisher(id: Publisher.Key(country: ["CA", "US"][$0 % 2], number: $0), name: names[$0]) }
        let authors: [Author] = (0..<12).map { Author(id: $0, name: names[$0 % 6], age: 20 + $0 * 5, nick: $0 % 3 == 0 ? nil : names[$0 % 5], isActive: $0 % 2 == 0, address: $0 % 4 == 0 ? nil : Address(city: names[$0 % 3], zip: $0 % 4 == 1 ? nil : $0)) }
        let tags: [Tag] = (0..<8).map { Tag(id: $0 < 4 ? "\($0)" : "tag \($0)", name: names[$0 % 6], rank: $0) }
        let shelves: [Shelf] = (0..<4).map { Shelf(id: UInt64.max - UInt64($0), name: names[$0]) }
        let books: [Book] = (0..<40).map { Book(title: names[$0 % 6], pages: $0, words: $0 % 2 == 0 ? [names[$0 % 6]] : []) }
        func relate() throws {
            for author: Author in authors where next(3) > 0 { context.insert(publishers[next(4)], into: author.publisher) }
            for publisher: Publisher in publishers where next(2) > 0 { context.insert(authors[next(12)], into: publisher.owner) }
            for book: Book in books {
                if next(4) > 0 { context.insert(authors[next(12)], into: book.author) }
                if next(4) == 0 { context.insert(authors[next(12)], into: book.editor) }
                if next(3) > 0 { context.insert(shelves[next(4)], into: book.shelf) }
                for _: Int in 0..<next(4) { context.insert(tags[next(8)], into: book.tags) }
            }
        }
        publishers.forEach { context.insert($0) }
        authors.forEach { context.insert($0) }
        tags.forEach { context.insert($0) }
        shelves.forEach { context.insert($0) }
        books.forEach { context.insert($0) }
        try relate()
        try context.save()
        guard isDrafted else { return database }
        // Moved, removed, edited, deleted and new, none saved.
        for book: Book in books where next(3) == 0 { context.insert(authors[next(12)], into: book.author) }
        for book: Book in books where next(3) == 0 { context.remove(tags[next(8)], from: book.tags) }
        context.insert(Author(id: 3, name: "Ann", age: 99))
        context.insert(Tag(id: "2", name: "Ann", rank: 50))
        context.delete(Author.self, id: 5)
        context.delete(Tag.self, id: "tag 6")
        context.delete(Book.self, id: books[1].id)
        let new: Book = Book(title: "New", pages: 100)
        context.insert(new)
        context.insert(authors[4], into: new.author)
        context.insert([tags[1], Tag(id: "new", name: "New")], into: new.tags)
        return database
    }

    /// Checks that `predicate` selects the values of `T` that `test` accepts, and counts as many.
    static func check<T: Codable & Identifiable & Sendable>(_ predicate: Predicate<T>, in context: Database.Context, _ location: SourceLocation = #_sourceLocation, where test: (T) throws -> Bool) throws where T.ID: Codable {
        let expected: Set<T.ID> = Set(try context.fetch(T.self).filter(test).map(\.id))
        let found: [T.ID] = context.fetch(T.self, where: predicate).map(\.id)
        #expect(Set(found) == expected, "\(found.count) for \(expected.count)", sourceLocation: location)
        #expect(found.count == expected.count, sourceLocation: location)
        #expect(context.fetchCount(T.self, where: predicate) == expected.count, sourceLocation: location)
    }

    /// Counts compared every way with none, one and more, which are listed together, each value's own, or not at all.
    @Test(arguments: [false, true]) func counts(isDrafted: Bool) throws {
        let database: Database = try Self.library(isDrafted: isDrafted)
        let context: Database.Context = database.mainContext
        for number: Int in [-1, 0, 1, 2, 5] {
            func tags(_ book: Book) throws -> Int { context.fetch(book.tags).count }
            try Self.check(#Predicate<Book> { $0.tags.count == number }, in: context) { try tags($0) == number }
            try Self.check(#Predicate<Book> { $0.tags.count != number }, in: context) { try tags($0) != number }
            try Self.check(#Predicate<Book> { $0.tags.count < number }, in: context) { try tags($0) < number }
            try Self.check(#Predicate<Book> { $0.tags.count <= number }, in: context) { try tags($0) <= number }
            try Self.check(#Predicate<Book> { $0.tags.count > number }, in: context) { try tags($0) > number }
            try Self.check(#Predicate<Book> { $0.tags.count >= number }, in: context) { try tags($0) >= number }
            try Self.check(#Predicate<Book> { number < $0.tags.count }, in: context) { try number < tags($0) }
            try Self.check(#Predicate<Book> { number == $0.tags.count }, in: context) { try number == tags($0) }
            try Self.check(#Predicate<Book> { !($0.tags.count > number) || $0.pages < 9 }, in: context) { try !(tags($0) > number) || $0.pages < 9 }
            try Self.check(#Predicate<Book> { $0.title == "Ann" && $0.tags.count > number }, in: context) { try $0.title == "Ann" && tags($0) > number }
            // The books of an author, only the newest of whom counts, and those of a shelf, seen from the other side.
            try Self.check(#Predicate<Author> { $0.books.count > number }, in: context) { context.fetch($0.books).count > number }
            try Self.check(#Predicate<Shelf> { $0.books.count <= number }, in: context) { context.fetch($0.books).count <= number }
            try Self.check(#Predicate<Tag> { $0.books.count >= number }, in: context) { context.fetch($0.books).count >= number }
            try Self.check(#Predicate<Shelf> { $0.books.contains { $0.tags.count > number } }, in: context) { try context.fetch($0.books).contains { try tags($0) > number } }
            try Self.check(#Predicate<Book> { ($0.author?.books.count ?? 0) > number }, in: context) { (context.fetch($0.author).map { context.fetch($0.books).count } ?? 0) > number }
            let sorted: [UUID] = try context.fetch(Book.self, sortedBy: [SortDescriptor(\.pages)]).filter { try tags($0) > number }.prefix(4).map(\.id)
            for _: Int in 0..<2 {
                #expect(context.fetch(Book.self, where: #Predicate { $0.tags.count > number }, sortedBy: [SortDescriptor(\.pages)], limit: 4).map(\.id) == sorted)
                if !isDrafted { context.insert(Author(id: 0, name: "Ann", age: 20)); try context.save() }
            }
        }
    }

    /// A relationship under an id that no relationship has, as only a server can write, is none, however it is read.
    @Test func aRelationshipUnderAnotherIDIsNone() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let book: Book = Book(title: "Emma", pages: 1)
        context.insert(book)
        context.insert(Tag(id: "a", name: "A"))
        try context.save()
        let relationship: Database.Relationship = Database.Relationship(
            source: .init(type: Database.tableName(for: Book.self), id: book.id.uuidString), property: "tags", target: .init(type: Database.tableName(for: Tag.self), id: "a"))
        let json: String = String(decoding: try JSONEncoder().encode(relationship), as: UTF8.self)
        for (id, count): (String, Int) in [("not-a-uuid", 0), ("sixteen-letters!", 0), (relationship.id.uuidString, 1)] {
            var batch: Database.Batch = Database.Batch()
            batch.insert(json: json, type: Database.Relationship.table, id: id, tag: Data([1]))
            try database.save(batch)
            let tags: [Tag] = context.fetch(book.tags)
            let counted: Int = context.fetchCount(book.tags)
            #expect(tags.count == count)
            #expect(counted == count)
            #expect(context.fetchCount(Book.self, where: #Predicate { $0.tags.count == 1 }) == count)
            #expect(context.fetchCount(Book.self, where: #Predicate { $0.tags.contains { $0.name == "A" } }) == count)
        }
    }

    /// A value's own id, of every kind, which finds its row, beside tests of what it refers to.
    @Test(arguments: [false, true]) func ids(isDrafted: Bool) throws {
        let database: Database = try Self.library(isDrafted: isDrafted)
        let context: Database.Context = database.mainContext
        func check<T: Codable & Identifiable & Sendable>(_ type: T.Type, _ one: (T.ID) -> Predicate<T>, _ others: (T.ID) -> Predicate<T>, _ some: ([T.ID]) -> Predicate<T>, none: T.ID) throws where T.ID: Codable {
            let ids: [T.ID] = context.fetch(type).map(\.id)
            for id: T.ID in ids.prefix(5) + [none] {
                try Self.check(one(id), in: context) { $0.id == id }
                try Self.check(others(id), in: context) { $0.id != id }
            }
            for list: [T.ID] in [[], [none], Array(ids.prefix(3)) + [none], ids] { try Self.check(some(list), in: context) { list.contains($0.id) } }
        }
        try check(Author.self, { id in #Predicate { $0.id == id } }, { id in #Predicate { $0.id != id } }, { ids in #Predicate { ids.contains($0.id) } }, none: 99)
        try check(Book.self, { id in #Predicate { id == $0.id } }, { id in #Predicate { !($0.id == id) } }, { ids in #Predicate { ids.contains($0.id) } }, none: UUID())
        try check(Tag.self, { id in #Predicate { $0.id == id } }, { id in #Predicate { $0.id != id } }, { ids in #Predicate { ids.contains($0.id) } }, none: "é")
        try check(Shelf.self, { id in #Predicate { $0.id == id } }, { id in #Predicate { $0.id != id } }, { ids in #Predicate { ids.contains($0.id) } }, none: 1)
        for index: Int in 0..<3 { context.insert(Person(id: Double(index) / 2, name: "\(index)")) }
        try check(Person.self, { id in #Predicate { $0.id == id } }, { id in #Predicate { $0.id != id } }, { ids in #Predicate { ids.contains($0.id) } }, none: 7)
        // Equal as Swift compares text, whose rows' keys differ.
        context.insert(Tag(id: "caf\u{e9}", name: "One"))
        context.insert(Tag(id: "cafe\u{301}", name: "Two"))
        let (cafe, cafes): (String, [String]) = ("café", ["café", "0"])
        #expect(Set(context.fetch(Tag.self, where: #Predicate { $0.id == cafe }).map(\.name)) == ["One", "Two"])
        #expect(context.fetchCount(Tag.self, where: #Predicate { cafes.contains($0.id) }) == 3)

        let books: [Book] = context.fetch(Book.self)
        let (tag, some): (Tag, [UUID]) = (Tag(id: "1", name: ""), books.prefix(20).map(\.id))
        for book: Book in books.prefix(12) {
            let id: UUID = book.id
            try Self.check(#Predicate<Book> { $0.id == id && $0.author == nil }, in: context) { $0.id == id && context.fetch($0.author) == nil }
            try Self.check(#Predicate<Book> { $0.tags.contains(tag) && $0.id == id }, in: context) { $0.id == id && context.fetch($0.tags).contains { $0.id == "1" } }
            try Self.check(#Predicate<Book> { $0.id == id || $0.tags.count == 2 }, in: context) { $0.id == id || context.fetch($0.tags).count == 2 }
            try Self.check(#Predicate<Author> { $0.books.contains { $0.id == id } }, in: context) { context.fetch($0.books).contains { $0.id == id } }
        }
        try Self.check(#Predicate<Book> { some.contains($0.id) && !$0.tags.isEmpty }, in: context) { some.contains($0.id) && !context.fetch($0.tags).isEmpty }
        try Self.check(#Predicate<Author> { $0.books.contains { some.contains($0.id) } }, in: context) { context.fetch($0.books).contains { some.contains($0.id) } }
        try Self.check(#Predicate<Author> { $0.books.allSatisfy { some.contains($0.id) } }, in: context) { context.fetch($0.books).allSatisfy { some.contains($0.id) } }
    }

    /// Relationships as a server can leave them before a save settles them: two of a side that refers to one value, where only the
    /// newest counts though its value has not arrived, and one pair related from both sides.
    @Test func unsettledRelationships() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let books: [Book] = (0..<4).map { Book(title: "\($0)", pages: $0) }
        books.forEach { context.insert($0) }
        context.insert(Author(id: 5, name: "Ann", age: 30))
        context.insert(Tag(id: "a", name: "A"))
        // Drafts are tested one by one, so only saved values are listed.
        try context.save()
        func relate(_ source: (type: String, id: String), _ property: String, _ target: (type: String, id: String), added: Double) {
            context.insert(Database.Relationship(source: .init(type: source.type, id: source.id), property: property, target: .init(type: target.type, id: target.id), timestamp: try! Timestamp(Date(timeIntervalSinceReferenceDate: added))))
        }
        let (book, author, tag): (String, String, String) = (Database.tableName(for: Book.self), Database.tableName(for: Author.self), Database.tableName(for: Tag.self))
        // The missing author's id sorts before and after the other's, and is the older and the newer.
        for (index, missing, isNewest): (Int, String, Bool) in [(0, "1", true), (1, "9", true), (2, "1", false), (3, "9", false)] {
            let id: String = books[index].id.uuidString
            relate((book, id), "author", (author, "5"), added: 2)
            relate((book, id), "author", (author, missing), added: isNewest ? 3 : 1)
            relate((book, id), "tags", (tag, "a"), added: 1)
            if index < 2 { relate((tag, "a"), "books", (book, id), added: 1) }
        }
        #expect(books.map { context.fetch($0.author)?.id } == [nil, nil, 5, 5])
        try Self.check(#Predicate<Book> { $0.author == nil }, in: context) { $0.pages < 2 }
        try Self.check(#Predicate<Book> { $0.author != nil }, in: context) { $0.pages >= 2 }
        try Self.check(#Predicate<Book> { $0.tags.count == 1 }, in: context) { _ in true }
        try Self.check(#Predicate<Book> { $0.tags.count > 1 }, in: context) { _ in false }
    }

    /// Asking for a value by its id reads its row and asks for no index, as the table has one.
    @Test func anIDNeedsNoIndex() throws {
        let database: Database = try Self.library(isDrafted: false)
        let context: Database.Context = database.mainContext
        let id: UUID = try #require(context.fetch(Book.self, limit: 1).first).id
        let ids: [UUID] = [id]
        for _: Int in 0..<2 {
            #expect(context.fetch(Book.self, where: #Predicate { $0.id == id && $0.pages >= 0 }).count == 1)
            #expect(context.fetch(Book.self, where: #Predicate { ids.contains($0.id) }).count == 1)
            #expect(context.fetch(Author.self, where: #Predicate { $0.books.contains { $0.id == id } }).count <= 1)
        }
        // Beside an id each relationship is tested alone, and one in a relationship's own test leaves its list.
        #expect(try PredicateSQL(#Predicate<Author> { $0.id == 1 && $0.books.count > 2 }, on: Database.Connection.document).choices.isEmpty)
        #expect(try PredicateSQL(#Predicate<Author> { $0.books.contains { $0.id == id } }, on: Database.Connection.document).choices.count == 1)
        #expect(!database.indexes.withLock { (requests: inout Database.IndexRequests) -> Bool in requests.asked.keys.contains { $0.contains("'$.id'") } })
    }

    @Test(arguments: [false, true]) func toOne(isDrafted: Bool) throws {
        let database: Database = try Self.library(isDrafted: isDrafted)
        let context: Database.Context = database.mainContext
        func author(_ book: Book) throws -> Author? { context.fetch(book.author) }
        // The second time through its indexes, once saved.
        for pass: Int in 0..<2 {
            for id: Int in 0..<12 {
                // Stale, so only its id can match.
                let ann: Author = Author(id: id, name: "Stale", age: 0)
                try Self.check(#Predicate<Book> { $0.author == ann }, in: context) { try author($0)?.id == id }
                try Self.check(#Predicate<Book> { $0.author != ann }, in: context) { try author($0)?.id != id }
                try Self.check(#Predicate<Book> { ann == $0.author }, in: context) { try author($0)?.id == id }
                try Self.check(#Predicate<Book> { $0.author?.id == id }, in: context) { try author($0)?.id == id }
                try Self.check(#Predicate<Book> { !($0.author?.id == id) && $0.pages > 5 }, in: context) { try author($0)?.id != id && $0.pages > 5 }
            }
            for name: String in Self.names {
                try Self.check(#Predicate<Book> { $0.author?.name == name }, in: context) { try author($0)?.name == name }
                try Self.check(#Predicate<Book> { $0.author?.name != name }, in: context) { try author($0)?.name != name }
                try Self.check(#Predicate<Book> { $0.author?.nick == name }, in: context) { try author($0)?.nick == name }
                try Self.check(#Predicate<Book> { $0.author?.address?.city == name }, in: context) { try author($0)?.address?.city == name }
                try Self.check(#Predicate<Book> { $0.author?.publisher?.name == name }, in: context) { try author($0).flatMap { context.fetch($0.publisher) }?.name == name }
                try Self.check(#Predicate<Book> { ($0.author?.name ?? "Ann") == name }, in: context) { try author($0)?.name ?? "Ann" == name }
            }
            let none: Author? = nil
            try Self.check(#Predicate<Book> { $0.author == nil }, in: context) { try author($0) == nil }
            try Self.check(#Predicate<Book> { $0.author != nil }, in: context) { try author($0) != nil }
            try Self.check(#Predicate<Book> { $0.author == none }, in: context) { try author($0) == nil }
            try Self.check(#Predicate<Book> { $0.author?.nick == nil }, in: context) { try author($0)?.nick == nil }
            try Self.check(#Predicate<Book> { $0.author?.nick != nil }, in: context) { try author($0)?.nick != nil }
            try Self.check(#Predicate<Book> { $0.author?.address?.zip == nil }, in: context) { try author($0)?.address?.zip == nil }
            try Self.check(#Predicate<Book> { $0.author?.publisher == nil }, in: context) { try author($0).flatMap { context.fetch($0.publisher) } == nil }
            try Self.check(#Predicate<Book> { ($0.author?.name ?? "?") == $0.title }, in: context) { try author($0)?.name == $0.title }
            try Self.check(#Predicate<Book> { $0.author?.name == $0.editor?.name }, in: context) { try author($0)?.name == context.fetch($0.editor)?.name }
            try Self.check(#Predicate<Book> { ($0.author?.age ?? 0) > 40 }, in: context) { try author($0)?.age ?? 0 > 40 }
            try Self.check(#Predicate<Book> { ($0.author?.age ?? 50) > 40 }, in: context) { try author($0)?.age ?? 50 > 40 }
            try Self.check(#Predicate<Book> { $0.author?.isActive == true }, in: context) { try author($0)?.isActive == true }
            try Self.check(#Predicate<Book> { $0.author?.isActive ?? false }, in: context) { try author($0)?.isActive ?? false }
            try Self.check(#Predicate<Book> { $0.author?.isActive ?? true }, in: context) { try author($0)?.isActive ?? true }
            try Self.check(#Predicate<Book> { if let author = $0.author { author.age > 40 && author.isActive } else { false } }, in: context) { try author($0).map { $0.age > 40 && $0.isActive } ?? false }
            try Self.check(#Predicate<Book> { book in if let author = book.author { author.age > book.pages } else { true } }, in: context) { book in try author(book).map { $0.age > book.pages } ?? true }
            try Self.check(#Predicate<Book> { $0.author?.name.contains("n") == true }, in: context) { try author($0)?.name.contains("n") == true }
            try Self.check(#Predicate<Book> { $0.author?.name.count == 4 }, in: context) { try author($0)?.name.count == 4 }
            try Self.check(#Predicate<Book> { $0.author?.name == "Ann" || $0.pages < 3 }, in: context) { try author($0)?.name == "Ann" || $0.pages < 3 }
            try Self.check(#Predicate<Author> { $0.publisher?.owner?.name == "Bo" }, in: context) { context.fetch($0.publisher).flatMap { context.fetch($0.owner) }?.name == "Bo" }
            if pass == 0 { try context.save() }
        }
    }

    @Test(arguments: [false, true]) func toMany(isDrafted: Bool) throws {
        let database: Database = try Self.library(isDrafted: isDrafted)
        let context: Database.Context = database.mainContext
        func tags(_ book: Book) throws -> [Tag] { context.fetch(book.tags) }
        for pass: Int in 0..<2 {
            for id: String in (0..<8).map({ $0 < 4 ? "\($0)" : "tag \($0)" }) + ["new"] {
                let tag: Tag = Tag(id: id, name: "Stale")
                try Self.check(#Predicate<Book> { $0.tags.contains(tag) }, in: context) { try tags($0).contains { $0.id == id } }
                try Self.check(#Predicate<Book> { !$0.tags.contains(tag) }, in: context) { try !tags($0).contains { $0.id == id } }
                try Self.check(#Predicate<Book> { $0.tags.contains { $0 == tag } }, in: context) { try tags($0).contains { $0.id == id } }
                try Self.check(#Predicate<Book> { $0.tags.contains { $0 != tag } }, in: context) { try tags($0).contains { $0.id != id } }
                try Self.check(#Predicate<Book> { $0.tags.contains { $0.id == id } }, in: context) { try tags($0).contains { $0.id == id } }
                try Self.check(#Predicate<Book> { $0.tags.contains { $0 == tag || $0.name == "Bo" } }, in: context) { try tags($0).contains { $0.id == id || $0.name == "Bo" } }
            }
            for name: String in Self.names {
                try Self.check(#Predicate<Book> { $0.tags.contains { $0.name == name } }, in: context) { try tags($0).contains { $0.name == name } }
                try Self.check(#Predicate<Book> { $0.tags.allSatisfy { $0.name == name } }, in: context) { try tags($0).allSatisfy { $0.name == name } }
                try Self.check(#Predicate<Shelf> { $0.books.contains { $0.author?.name == name } }, in: context) { context.fetch($0.books).contains { context.fetch($0.author)?.name == name } }
                try Self.check(#Predicate<Tag> { $0.books.contains { $0.tags.contains { $0.name == name } } }, in: context) { try context.fetch($0.books).contains { try tags($0).contains { $0.name == name } } }
            }
            try Self.check(#Predicate<Book> { $0.tags.isEmpty }, in: context) { try tags($0).isEmpty }
            try Self.check(#Predicate<Book> { !$0.tags.isEmpty }, in: context) { try !tags($0).isEmpty }
            try Self.check(#Predicate<Book> { $0.tags.count == 2 }, in: context) { try tags($0).count == 2 }
            try Self.check(#Predicate<Author> { $0.books.count > 2 }, in: context) { context.fetch($0.books).count > 2 }
            try Self.check(#Predicate<Author> { $0.books.isEmpty }, in: context) { context.fetch($0.books).isEmpty }
            try Self.check(#Predicate<Book> { $0.tags.contains { $0.rank > 2 && $0.rank < 5 } }, in: context) { try tags($0).contains { $0.rank > 2 && $0.rank < 5 } }
            // Tests that also read the value the relationship is of.
            try Self.check(#Predicate<Book> { book in book.tags.contains { $0.name == book.title } }, in: context) { book in try tags(book).contains { $0.name == book.title } }
            try Self.check(#Predicate<Book> { book in book.tags.allSatisfy { $0.rank < book.pages } }, in: context) { book in try tags(book).allSatisfy { $0.rank < book.pages } }
            try Self.check(#Predicate<Book> { book in book.words.contains { word in book.tags.contains { $0.name == word } } }, in: context) { book in try book.words.contains { word in try tags(book).contains { $0.name == word } } }
            try Self.check(#Predicate<Author> { author in author.books.contains { book in book.tags.contains { $0.rank * 5 > author.age && $0.rank < book.pages } } }, in: context) { author in
                try context.fetch(author.books).contains { book in try tags(book).contains { $0.rank * 5 > author.age && $0.rank < book.pages } }
            }
            // From the side with `from:`, which the relationship ends at.
            try Self.check(#Predicate<Book> { $0.shelf?.name == "Bo" }, in: context) { context.fetch($0.shelf)?.name == "Bo" }
            let shelf: Shelf = Shelf(id: .max - 1, name: "")
            try Self.check(#Predicate<Book> { $0.shelf == shelf }, in: context) { context.fetch($0.shelf)?.id == shelf.id }
            try Self.check(#Predicate<Book> { $0.shelf == nil }, in: context) { context.fetch($0.shelf) == nil }
            if pass == 0 { try context.save() }
        }
    }

    @Test func sortedAndLimited() throws {
        for isDrafted: Bool in [false, true] {
            let database: Database = try Self.library(isDrafted: isDrafted)
            let context: Database.Context = database.mainContext
            for name: String in ["Ann", "Bo"] {
                let all: [Book] = context.fetch(Book.self, sortedBy: [SortDescriptor(\.pages, order: .reverse)])
                let expected: [Book] = all.filter { context.fetch($0.tags).contains { $0.name == name } }
                for _: Int in 0..<3 {
                    #expect(context.fetch(Book.self, where: #Predicate { $0.tags.contains { $0.name == name } }, sortedBy: [SortDescriptor(\.pages, order: .reverse)], limit: 5).map(\.id) == expected.prefix(5).map(\.id))
                    let extra: Book = Book(title: "Extra", pages: -1)
                    context.insert(extra)
                    try context.save()
                    context.delete(Book.self, id: extra.id)
                    try context.save()
                }
            }
        }
    }

    /// Whichever way a page is read, by listing what the test selects or by walking the sort, it is the same page.
    @Test(arguments: [false, true]) func eitherDirection(isDrafted: Bool) throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let (common, rare): (Tag, Tag) = (Tag(id: "common", name: "Common"), Tag(id: "rare", name: "Rare"))
        let books: [Book] = (0..<400).map { (index: Int) -> Book in Book(title: "\(index)", pages: index &* 37 % 400) }
        for (index, book): (Int, Book) in books.enumerated() {
            context.insert(book)
            context.insert((index % 4 == 0 ? [common] : []) + (index % 80 == 0 ? [rare] : []), into: book.tags)
        }
        try context.save()
        let sort: [SortDescriptor<Book>] = [SortDescriptor(\.pages, order: .reverse)]
        let tags: String = PredicateSQL.shown((type: Database.tableName(for: Book.self), property: "tags", isToOne: false))
        func isWalking() -> Bool {
            context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Bool in drafts.statements.keys.contains { $0.contains("LIMIT") && $0.contains("EXISTS (SELECT 1 FROM \(tags) AS l0") } }
        }
        // Twice asks for the index of the sort, and the save makes it.
        for _: Int in 0..<2 { #expect(context.fetch(Book.self, where: #Predicate { $0.tags.contains(common) }, sortedBy: sort, limit: 3).count == 3) }
        #expect(!isWalking())
        context.insert(rare, into: books[1].tags)
        try context.save()
        if isDrafted {
            context.insert(common, into: books[399].tags)
            context.remove(common, from: books[4].tags)
            let new: Book = Book(title: "New", pages: 1_000)
            context.insert(new)
            context.insert([common, rare], into: new.tags)
        }
        let all: [Book] = context.fetch(Book.self, sortedBy: sort)
        for tag: Tag in [rare, common] {
            let expected: [UUID] = all.filter { context.fetch($0.tags).contains { $0.id == tag.id } }.map(\.id)
            let others: [UUID] = all.filter { !context.fetch($0.tags).contains { $0.id == tag.id } }.map(\.id)
            let name: String = tag.name
            for limit: Int in [0, 1, 3, 20, 99, 400, 1_000] {
                #expect(context.fetch(Book.self, where: #Predicate { $0.tags.contains(tag) }, sortedBy: sort, limit: limit).map(\.id) == Array(expected.prefix(limit)))
                #expect(context.fetch(Book.self, where: #Predicate { $0.tags.contains { $0.name == name } }, sortedBy: sort, limit: limit).map(\.id) == Array(expected.prefix(limit)))
                #expect(context.fetch(Book.self, where: #Predicate { !$0.tags.contains(tag) }, sortedBy: sort, limit: limit).map(\.id) == Array(others.prefix(limit)))
                if tag == rare, limit == 3, !isDrafted { #expect(context.fetch(Book.self, where: #Predicate { $0.tags.contains(tag) }, limit: limit).count == 3) }
            }
        }
        #expect(isWalking())
    }

    /// The second fetch through a relationship asks for an index on what it tests of the other type, and the next save makes it.
    @Test func otherTypeIsIndexed() throws {
        let database: Database = try Self.library(isDrafted: false)
        let context: Database.Context = database.mainContext
        func indexes() throws -> [String] {
            try database.connection.withLock { (connection: inout Database.Connection) throws -> [String] in
                let statement: OpaquePointer = try connection.statement("SELECT name FROM main.sqlite_schema WHERE type = 'index' AND name LIKE '%(%' ORDER BY name")
                defer { sqlite3_reset(statement) }
                var names: [String] = []
                while sqlite3_step(statement) == SQLITE_ROW { names.append(String(cString: sqlite3_column_text(statement, 0))) }
                return names
            }
        }
        let author: String = "RelatedPredicateTests.Author"
        for count: Int in 1...2 {
            _ = context.fetch(Book.self, where: #Predicate { $0.author?.name == "Ann" })
            _ = context.fetchCount(Shelf.self, where: #Predicate { $0.books.contains { ($0.author?.age ?? 0) > 40 && $0.title == "Ann" } })
            context.insert(Tag(id: "\(count)", name: "Saved"))
            try context.save()
            #expect(try indexes() == (count == 1 ? [] : [
                "\(author)((coalesce(ours, theirs) ->> '$.age'))",
                "\(author)((coalesce(ours, theirs) ->> '$.name') COLLATE SWIFT)",
                "RelatedPredicateTests.Book((coalesce(ours, theirs) ->> '$.title') COLLATE SWIFT)"
            ]))
        }
        #expect(context.fetch(Book.self, where: #Predicate { $0.author?.name == "Ann" }).count > 0)
    }

    /// A change to the other type that waits in the container to merge, as one downloaded by a launch that had not used it does, is
    /// read merged.
    @Test func aWaitingMergeIsReadMerged() throws {
        let database: Database = try Database()
        let server: Inbox = Inbox(database)
        var author: Author = Author(id: 1, name: "Theirs", age: 40)
        func download(tag: String) throws {
            try server.insert(json: String(decoding: JSONEncoder().encode(author), as: UTF8.self), id: "1", tag: Data(tag.utf8), type: Database.tableName(for: Author.self))
            try server.save()
        }
        try download(tag: "1")
        let app: Database.Context = Database.Context(database)
        let book: Book = Book(title: "One", pages: 1)
        app.insert(book)
        app.insert(author, into: book.author)
        app.insert(Author(id: 1, name: "Ours", age: 40))
        try app.save()
        SyncTests().forget(in: database)
        author.age = 50
        try download(tag: "2")

        let context: Database.Context = Database.Context(database)
        #expect(context.fetch(Book.self, where: #Predicate { if let author = $0.author { author.name == "Ours" && author.age == 50 } else { false } }) == [book])
        #expect(context.fetchCount(Book.self, where: #Predicate { $0.author?.age == 40 }) == 0)
        #expect(context.fetchCount(Book.self, where: #Predicate { $0.author?.age == 50 }) == 1)
    }

    /// One to one, and a type that refers to itself, whose two sides differ only by property.
    @Test func ownTypeAndPairs() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let people: [Person] = (0..<6).map { Person(id: Double($0) + ($0 % 2 == 0 ? 0 : 0.5), name: Self.names[$0]) }
        for (index, person): (Int, Person) in people.enumerated() {
            context.insert(person)
            context.insert(people[(index + 1) % 6], into: person.follows)
            if index % 2 == 0 { context.insert(people[(index + 3) % 6], into: person.follows) }
            if index < 4 { context.insert(Passport(id: "\(index)", country: index % 2 == 0 ? "CA" : "US"), into: person.passport) }
        }
        for _: Int in 0..<2 {
            for person: Person in people {
                try Self.check(#Predicate<Person> { $0.follows.contains(person) }, in: context) { context.fetch($0.follows).contains { $0.id == person.id } }
                try Self.check(#Predicate<Person> { $0.followers.contains(person) }, in: context) { context.fetch($0.followers).contains { $0.id == person.id } }
                try Self.check(#Predicate<Person> { $0.followers.count == 2 }, in: context) { context.fetch($0.followers).count == 2 }
                try Self.check(#Predicate<Passport> { $0.owner == person }, in: context) { context.fetch($0.owner)?.id == person.id }
            }
            try Self.check(#Predicate<Person> { $0.passport?.country == "CA" }, in: context) { context.fetch($0.passport)?.country == "CA" }
            // Taken from one person by another.
            context.insert(Passport(id: "0", country: "CA"), into: people[5].passport)
            try Self.check(#Predicate<Person> { $0.passport?.country == "CA" }, in: context) { context.fetch($0.passport)?.country == "CA" }
            try context.save()
        }
    }

    /// Before any relationship, or any value of the other type, is saved.
    @Test func nothingThere() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let tag: Tag = Tag(id: "a", name: "A")
        #expect(context.fetch(Book.self, where: #Predicate { $0.tags.isEmpty }).isEmpty)
        let book: Book = Book(title: "One", pages: 1)
        context.insert(book)
        for _: Int in 0..<2 {
            #expect(context.fetch(Book.self, where: #Predicate { $0.tags.isEmpty && $0.author == nil }) == [book])
            #expect(context.fetch(Book.self, where: #Predicate { $0.tags.contains(tag) || $0.author?.name == "A" }) == [])
            try context.save()
        }
        context.insert(tag, into: book.tags)
        #expect(context.fetch(Book.self, where: #Predicate { $0.tags.contains(tag) }) == [book])
    }

    @Test func refused() throws {
        func refuses<T: Codable & Identifiable & Sendable>(_ predicate: Predicate<T>, _ location: SourceLocation = #_sourceLocation) where T.ID: Codable {
            #expect(throws: DatabaseError.self, sourceLocation: location) { try PredicateSQL(predicate, on: Database.Connection.document) }
        }
        refuses(#Predicate<Book> { $0.author == $0.editor })
        refuses(#Predicate<Book> { $0.author!.name == "Ann" })
        refuses(#Predicate<Book> { $0.tags[0].name == "Ann" })
        refuses(#Predicate<Book> { $0.tags.first?.name == "Ann" })
        let tags: [Tag] = []
        refuses(#Predicate<Book> { $0.tags == tags })
    }
}
