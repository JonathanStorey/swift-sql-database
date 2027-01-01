#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
@testable import Database
import Foundation
import Synchronization
import Testing

/// Sorts by a value read through `@Reference`, each against Swift's own `sorted(using:)` of the same values fetched with what they refer to.
@Suite struct RelatedSortTests {
    typealias Author = RelatedPredicateTests.Author
    typealias Book = RelatedPredicateTests.Book
    typealias Passport = RelatedPredicateTests.Passport
    typealias Person = RelatedPredicateTests.Person
    typealias Publisher = RelatedPredicateTests.Publisher

    struct Seller: Codable, Identifiable, Sendable {
        var id: UUID = UUID()
        var price: Decimal
        var since: Date
        var rating: Double?
        var code: UUID = UUID()
    }

    struct Item: Codable, Identifiable, Sendable {
        var id: Int
        @Reference var seller: Seller?
    }

    /// Checks that `context` lists the books by `sort` as Swift does, all of them and the first few, each way round.
    private static func check(in context: Database.Context, where predicate: Predicate<Book>? = nil, _ location: SourceLocation = #_sourceLocation, by sort: (SortOrder) -> SortDescriptor<Book>) {
        for order: SortOrder in [.forward, .reverse] {
            // A tie goes to the pages, which no two books share.
            let sorting: [SortDescriptor<Book>] = [sort(order), SortDescriptor(\.pages)]
            let expected: [Int] = context.fetch(Book.self, where: predicate, including: \.author, \.editor).sorted(using: sorting).map(\.pages)
            #expect(expected.count > 5, sourceLocation: location)
            #expect(context.fetch(Book.self, where: predicate, sortedBy: sorting).map(\.pages) == expected, sourceLocation: location)
            for limit: Int in [1, 7] {
                #expect(context.fetch(Book.self, where: predicate, sortedBy: sorting, limit: limit).map(\.pages) == Array(expected.prefix(limit)), sourceLocation: location)
            }
        }
    }

    @Test(arguments: [false, true]) func asSwiftSorts(isDrafted: Bool) throws {
        let database: Database = try RelatedPredicateTests.library(isDrafted: isDrafted)
        // Of a context that has used no type yet, too.
        for context: Database.Context in [database.mainContext] + (isDrafted ? [] : [Database.Context(database)]) {
            Self.check(in: context) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.author?.name, order: order) }
            Self.check(in: context) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.author?.name, comparator: .lexical, order: order) }
            Self.check(in: context) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.author?.age, order: order) }
            Self.check(in: context) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.author?.nick, order: order) }
            Self.check(in: context) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.author?.address?.city, order: order) }
            Self.check(in: context) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.author?.address?.zip, order: order) }
            Self.check(in: context) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.author?.id, order: order) }
            Self.check(in: context) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.editor?.name, order: order) }
        }
    }

    @Test(arguments: [false, true]) func besideAPredicate(isDrafted: Bool) throws {
        let database: Database = try RelatedPredicateTests.library(isDrafted: isDrafted)
        let context: Database.Context = database.mainContext
        Self.check(in: context, where: #Predicate { $0.pages > 9 }) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.author?.name, order: order) }
        // Through the same relationship, another, and one to many.
        Self.check(in: context, where: #Predicate { ($0.author?.age ?? 0) > 30 }) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.author?.name, order: order) }
        Self.check(in: context, where: #Predicate { $0.editor == nil }) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.author?.name, order: order) }
        Self.check(in: context, where: #Predicate { $0.tags.contains { $0.rank > 2 } }) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.author?.age, order: order) }
    }

    /// Two sorts through relationships, and one after the value's own.
    @Test(arguments: [false, true]) func several(isDrafted: Bool) throws {
        let database: Database = try RelatedPredicateTests.library(isDrafted: isDrafted)
        let context: Database.Context = database.mainContext
        for sorting: [SortDescriptor<Book>] in [
            [SortDescriptor(\.author?.name, order: .reverse), SortDescriptor(\.editor?.age), SortDescriptor(\.pages)],
            [SortDescriptor(\.title), SortDescriptor(\.author?.age, order: .reverse), SortDescriptor(\.pages)]
        ] {
            let expected: [Int] = context.fetch(Book.self, including: \.author, \.editor).sorted(using: sorting).map(\.pages)
            #expect(context.fetch(Book.self, sortedBy: sorting).map(\.pages) == expected)
            #expect(context.fetch(Book.self, sortedBy: sorting, limit: 9).map(\.pages) == Array(expected.prefix(9)))
        }
    }

    /// Through one relationship after another.
    @Test(arguments: [false, true]) func further(isDrafted: Bool) throws {
        let database: Database = try RelatedPredicateTests.library(isDrafted: isDrafted)
        let context: Database.Context = database.mainContext
        typealias Row = (book: Book, publisher: Publisher?, owner: Author?)
        let rows: [Row] = context.fetch(Book.self).map { (book: Book) -> Row in
            let publisher: Publisher? = context.fetch(book.author).flatMap { (author: Author) -> Publisher? in context.fetch(author.publisher) }
            return (book: book, publisher: publisher, owner: publisher.flatMap { (publisher: Publisher) -> Author? in context.fetch(publisher.owner) })
        }
        #expect(Set(rows.map(\.owner?.name)).count > 1)
        let pages: SortDescriptor<Row> = SortDescriptor(\.book.pages)
        #expect(context.fetch(Book.self, sortedBy: [SortDescriptor(\.author?.publisher?.name), SortDescriptor(\.pages)]).map(\.pages)
            == rows.sorted(using: [SortDescriptor(\.publisher?.name), pages]).map(\.book.pages))
        #expect(context.fetch(Book.self, sortedBy: [SortDescriptor(\.author?.publisher?.id.number, order: .reverse), SortDescriptor(\.pages)]).map(\.pages)
            == rows.sorted(using: [SortDescriptor(\.publisher?.id.number, order: .reverse), pages]).map(\.book.pages))
        #expect(context.fetch(Book.self, sortedBy: [SortDescriptor(\.author?.publisher?.owner?.name), SortDescriptor(\.pages)]).map(\.pages)
            == rows.sorted(using: [SortDescriptor(\.owner?.name), pages]).map(\.book.pages))
    }

    /// A decimal past 15 digits, a date, a `Double` and a `UUID`.
    @Test func everyKindOfValue() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let prices: [String] = ["1.10", "12345678901234567890.2", "12345678901234567890.1", "9", "-3"]
        for (index, price): (Int, String) in prices.enumerated() {
            let item: Item = Item(id: index)
            context.insert(item)
            context.insert(Seller(price: try #require(Decimal(string: price)), since: Date(timeIntervalSinceReferenceDate: Double(-index)), rating: index == 2 ? nil : 0.5 - Double(index)), into: item.seller)
        }
        context.insert(Item(id: 9))
        for _: Int in 0..<2 {
            let items: [Item] = context.fetch(Item.self, including: \.seller)
            for sort: SortDescriptor<Item> in [SortDescriptor(\.seller?.price), SortDescriptor(\.seller?.since, order: .reverse), SortDescriptor(\.seller?.rating), SortDescriptor(\.seller?.code)] {
                let sorting: [SortDescriptor<Item>] = [sort, SortDescriptor(\.id)]
                #expect(context.fetch(Item.self, sortedBy: sorting).map(\.id) == items.sorted(using: sorting).map(\.id))
            }
            try context.save()
        }
    }

    /// A relationship of the type with itself, and one declared by the other type alone.
    @Test func eitherSide() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let people: [Person] = (0..<6).map { (id: Int) -> Person in Person(id: Double(id), name: "\(9 - id)") }
        people.forEach { (person: Person) -> Void in context.insert(person) }
        // Related from the person, and from the passport.
        for index: Int in 0..<4 {
            let passport: Passport = Passport(id: "\(index)", country: ["US", "CA", "FR", "BE"][index])
            context.insert(passport)
            if index % 2 == 0 { context.insert(passport, into: people[index].passport) } else { context.insert(people[index], into: passport.owner) }
        }
        for _: Int in 0..<2 {
            #expect(context.fetch(Person.self, sortedBy: [SortDescriptor(\.passport?.country), SortDescriptor(\.id)]).map(\.id) == [4, 5, 3, 1, 2, 0])
            #expect(context.fetch(Passport.self, sortedBy: [SortDescriptor(\.owner?.name)]).map(\.id) == ["3", "2", "1", "0"])
            try context.save()
        }
    }

    /// A list on screen moves as what it sorts by is edited, linked, unlinked and deleted, before any save.
    @Test func followsEdits() throws {
        let database: Database = try RelatedPredicateTests.library(isDrafted: false)
        let context: Database.Context = database.mainContext
        let sorting: [SortDescriptor<Book>] = [SortDescriptor(\.author?.name), SortDescriptor(\.pages)]
        func check(_ location: SourceLocation = #_sourceLocation) {
            let expected: [Int] = context.fetch(Book.self, including: \.author).sorted(using: sorting).map(\.pages)
            #expect(context.fetch(live: Book.self, where: nil, sortedBy: sorting, limit: nil).map(\.pages) == expected, sourceLocation: location)
            #expect(context.fetch(Book.self, sortedBy: sorting, limit: 8).map(\.pages) == Array(expected.prefix(8)), sourceLocation: location)
        }
        check()
        let book: Book = try #require(context.fetch(Book.self, where: #Predicate { $0.author != nil }).first)
        var author: Author = try { () throws -> Author in let author: Author? = context.fetch(book.author); return try #require(author) }()
        for name: String in ["zz", "", "Mia"] { author.name = name; context.insert(author); check() }
        context.remove(author, from: book.author); check()
        context.insert(author, into: book.author); check()
        context.delete(Author.self, id: author.id); check()
        try context.save(); check()
        context.rollback(); check()
    }

    /// The newest of two sorts, and one that refers to a missing value sorts as `nil`, as a fetch finds none.
    @Test func unsettledRelationships() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let books: [Book] = (0..<4).map { (index: Int) -> Book in Book(title: "\(index)", pages: index) }
        books.forEach { (book: Book) -> Void in context.insert(book) }
        for (id, name): (Int, String) in [(5, "Ann"), (6, "Zoë")] { context.insert(Author(id: id, name: name, age: 30)) }
        for (index, authors): (Int, [String]) in [["5", "6"], ["6", "5"], ["5", "404"], ["404", "6"]].enumerated() {
            for (added, author): (Int, String) in authors.enumerated() {
                context.insert(Database.Relationship(source: .init(type: Database.tableName(for: Book.self), id: books[index].id.uuidString), property: "author", target: .init(type: Database.tableName(for: Author.self), id: author), timestamp: try! Timestamp(Date(timeIntervalSinceReferenceDate: Double(added)))))
            }
        }
        for _: Int in 0..<2 {
            #expect(context.fetch(Book.self, sortedBy: [SortDescriptor(\.author?.name), SortDescriptor(\.pages)]).map(\.pages) == [2, 1, 0, 3])
            try context.save()
        }
    }

    /// Before any relationship, or any value of the other type, is saved.
    @Test func nothingThere() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let sorting: [SortDescriptor<Book>] = [SortDescriptor(\.author?.publisher?.name), SortDescriptor(\.pages)]
        #expect(context.fetch(Book.self, sortedBy: sorting).isEmpty)
        for pages: Int in [2, 1] { context.insert(Book(title: "", pages: pages)) }
        for _: Int in 0..<2 {
            #expect(context.fetch(Book.self, sortedBy: sorting).map(\.pages) == [1, 2])
            #expect(context.fetch(Book.self, sortedBy: sorting, limit: 1).map(\.pages) == [1])
            try context.save()
        }
    }

    /// No index holds what a sort reads through a relationship, but one still serves the columns before it.
    @Test func indexesEndBeforeARelationship() throws {
        let database: Database = try RelatedPredicateTests.library(isDrafted: false)
        let context: Database.Context = database.mainContext
        for count: Int in 0..<3 {
            _ = context.fetch(Book.self, sortedBy: [SortDescriptor(\.author?.name)], limit: 5)
            _ = context.fetch(Book.self, sortedBy: [SortDescriptor(\.title, comparator: .lexical), SortDescriptor(\.author?.name)], limit: 5)
            context.insert(Book(title: "Saved", pages: 1_000 + count))
            try context.save()
        }
        let indexes: [String] = try database.connection.withLock { (connection: inout Database.Connection) throws -> [String] in
            let statement: OpaquePointer = try connection.statement("SELECT name FROM main.sqlite_schema WHERE type = 'index' AND name LIKE '%(%' ORDER BY name")
            defer { sqlite3_reset(statement) }
            var names: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW { names.append(String(cString: sqlite3_column_text(statement, 0))) }
            return names
        }
        #expect(indexes == ["RelatedPredicateTests.Book((coalesce(ours, theirs) ->> '$.title') COLLATE LEXICAL, id)"])
        Self.check(in: context) { (order: SortOrder) -> SortDescriptor<Book> in SortDescriptor(\.author?.name, order: order) }
    }

    @Test func refused() throws {
        func refuses<T: Codable>(_ sort: SortDescriptor<T>, _ location: SourceLocation = #_sourceLocation) throws {
            var query: PredicateSQL = PredicateSQL(condition: "1")
            let types: [String: Database.Schema] = try { () throws -> [String: Database.Schema] in
                let database: Database = try Database()
                let context: Database.Context = database.mainContext
                _ = context.fetch(Book.self)
                return context.drafts.connection.withLock { (drafts: inout Database.Connection) -> [String: Database.Schema] in drafts.types }
            }()
            #expect(sort.sql(joining: &query, types: types) == nil, sourceLocation: location)
            #expect(query.links.isEmpty, sourceLocation: location)
        }
        try refuses(SortDescriptor(\Book.tags.count))
        try refuses(SortDescriptor(\Book.tags.first?.name))
        try refuses(SortDescriptor(\Book.author?.books.count))
        try refuses(SortDescriptor(\Book.author?.name.count))
        // Its own value, which needs no relationship.
        try refuses(SortDescriptor(\Book.title))
    }
}
