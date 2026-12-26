import Foundation
@testable import Database
import Testing
import Versioning

/// `@References`: linking, order, removing, both sides of a relationship with many values, counting, and reading many at once.
@Suite struct ReferencesTests {
    struct Author: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        var name: String = ""
        @References var books: [Book]

        /// Not a relationship.
        var none: [Book] { [] }
    }

    struct Book: Codable, Equatable, Identifiable, Sendable {
        var id: UUID = UUID()
        var title: String
        @Reference(from: \Author.books) var author: Author?
        @References var tags: [Tag]
    }

    struct Tag: Codable, Equatable, Identifiable, Sendable {
        var id: String
        @References(from: \Book.tags) var books: [Book]
    }

    /// Many of its own type, seen from both sides.
    struct Person: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        @References var follows: [Person]
        @References(from: \Person.follows) var followers: [Person]
    }

    /// Made anew for each test, as a value learns the context it is inserted in.
    let ann: Author = Author(id: 1, name: "Ann")
    let bob: Author = Author(id: 2, name: "Bob")
    let tags: [Tag] = ["fiction", "classic", "short", "funny"].map { (id: String) -> Tag in Tag(id: id) }

    static func relationships(_ database: Database) throws -> [Database.Relationship] {
        try Database.Context(database).fetch(Database.Relationship.self)
    }

    // MARK: Inserting many

    @Test func insertingManyIsInsertingEach() throws {
        /// What each way to insert leaves, before and after a save.
        func inserted(_ insert: (Database.Context, [Book]) -> Void) throws -> [[String]] {
            let database: Database = try Database()
            let context: Database.Context = Database.Context(database)
            let ids: [UUID] = (0..<4).map { (index: UInt8) -> UUID in UUID(uuid: (index, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) }
            let old: Book = Book(id: ids[0], title: "Old")
            context.insert(old)
            try context.insert(Author(id: 2, name: "Bob"), into: old.author)
            try context.insert([Tag(id: "short")], into: old.tags)
            try context.save()
            // One saved before, new ones, and one given twice, whose last value stays. Each knows its own relationships from then on.
            let books: [Book] = [
                Book(id: ids[0], title: "New"), Book(id: ids[1], title: "First"), Book(id: ids[2], title: "Second"),
                Book(id: ids[3], title: "Once"), Book(id: ids[3], title: "Twice"),
            ]
            insert(context, books)
            for book: Book in books.prefix(2) { try context.insert(Author(id: 1, name: "Ann"), into: book.author) }
            try context.insert([Tag(id: "fiction"), Tag(id: "classic")], into: books[1].tags)
            try context.insert(Tag(id: "fiction"), into: books[2].tags)
            try context.insert(Author(id: 2, name: "Bob"), into: books[4].author)
            func shown() throws -> [String] {
                try ids.map { (id: UUID) -> String in
                    let book: Book = try #require(try context.fetch(Book.self, id: id))
                    return try "\(book.title) \(context.fetch(book.author)?.name ?? "-") \(context.fetch(book.tags).map(\.id))"
                }
            }
            let drafted: [String] = try shown()
            try context.save()
            return try [drafted, shown()]
        }
        let each: [[String]] = try inserted { (context: Database.Context, books: [Book]) -> Void in for book: Book in books { context.insert(book) } }
        #expect(each[0] == ["New Ann [\"short\"]", "First Ann [\"fiction\", \"classic\"]", "Second - [\"fiction\"]", "Twice Bob []"])
        #expect(each[1] == each[0])
        #expect(try inserted { (context: Database.Context, books: [Book]) -> Void in context.insert(books) } == each)
    }

    /// Hundreds at once, related from the other side, keep the order of their lists.
    @Test func insertingManyKeepsTheirLists() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let books: [Book] = (0..<500).map { (index: Int) -> Book in Book(title: "Book \(index)") }
        let authors: [Author] = (0..<2).map { (index: Int) -> Author in Author(id: index, name: "Author \(index)") }
        context.insert(authors)
        for author: Author in authors { try context.insert(books.filter { $0.title.hasSuffix("\(author.id)") }, into: author.books) }
        context.insert(books)
        #expect(context.hasChanges)
        try context.save()
        #expect(try context.fetchCount(Book.self) == books.count)
        for id: Int in 0..<2 {
            let author: Author = try #require(try context.fetch(Author.self, id: id))
            #expect(try context.fetch(author.books).map(\.title) == stride(from: id, to: books.count, by: 10).map { "Book \($0)" })
        }
        // Rolled back, they take their relationships with them.
        let people: [Person] = (0..<2).map { (index: Int) -> Person in Person(id: index) }
        context.insert(people)
        for person: Person in people { try context.insert(Person(id: 9), into: person.follows) }
        #expect(try context.fetchCount(Person.self, where: #Predicate { $0.follows.count == 1 }) == 2)
        context.rollback()
        #expect(try !context.hasChanges && context.fetchCount(Person.self) == 0)
        #expect(try Self.relationships(database).count == 100)
    }

    /// A relationship says nothing on its own, so a list of them is a list of nulls, and all are equal.
    @Test func relationshipsAloneAreNull() throws {
        let one: [Reference<Author>] = [Reference(), Reference(deleteRule: .cascade)]
        let many: [References<Tag>] = [References(deleteRule: .cascade)]
        #expect(try JSONRepresentation(one) == .array([.null, .null]))
        #expect(try JSONRepresentation(many) == .array([.null]))
        #expect(try JSONDecoder().decode([Reference<Author>].self, from: Data("[null,null]".utf8)) == one)
        #expect(try JSONDecoder().decode([References<Tag>].self, from: Data("[null]".utf8)) == many)
        #expect(Set(one).count == 1 && Set(many + [References()]).count == 1)
    }

    @Test func insertingNoneChangesNothing() throws {
        let context: Database.Context = Database.Context(try Database())
        context.insert([Tag]())
        #expect(!context.hasChanges)
    }

    // MARK: Counting

    /// SQLite counts by a relationship's text, so an id that looks like another kind of key is still found by its own.
    @Test func countingFindsEveryKindOfID() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        let id: UUID = UUID()
        // Stored as text, except one spelled as a `UUID` is, which is stored as its bytes.
        let odd: [Tag] = ["7", "1.5", "[1]", "{}", "", "'", "é", id.uuidString, id.uuidString.lowercased()].map { (id: String) -> Tag in Tag(id: id) }
        context.insert(book)
        for tag: Tag in odd { try context.insert(tag, into: book.tags) }
        #expect(try context.fetchCount(book.tags) == odd.count)
        try context.save()
        #expect(!context.hasChanges)
        #expect(try context.fetchCount(book.tags) == odd.count)
        #expect(try context.fetch(book.tags) == odd)
        // With drafts of the values alone, which SQLite still counts: one edited, one deleted.
        context.insert(odd[0])
        context.delete(Tag.self, id: odd[1].id)
        #expect(try context.fetchCount(book.tags) == odd.count - 1)
        context.rollback()

        // An `Int`, looked up one by one.
        let people: [Person] = (0..<3).map { (id: Int) -> Person in Person(id: id) }
        for person: Person in people { context.insert(person) }
        for person: Person in people { try context.insert(person, into: people[0].follows) }
        try context.save()
        #expect(try context.fetchCount(people[0].follows) == 3)
        #expect(try context.fetchCount(people[0].followers) == 1)
    }

    /// A relationship made from either end is one, and one whose value never arrived, or that is no relationship, is none.
    @Test func countingAgreesWithFetching() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(tags[0])
        try context.save()
        #expect(try context.fetchCount(book.tags) == 0)
        typealias End = Database.Relationship.End
        let holder: End = End(type: Database.tableName(for: Book.self), id: book.id.uuidString)
        let kind: String = Database.tableName(for: Tag.self)
        let server: Database.Context = Database.Context(database)
        server.insert(Database.Relationship(source: holder, property: "tags", target: End(type: kind, id: tags[0].id)))
        // As a device that knew only `Tag.books` would have made it.
        server.insert(Database.Relationship(source: End(type: kind, id: tags[0].id), property: "books", target: holder))
        try server.save()
        #expect(try context.fetch(book.tags) == [tags[0]])
        #expect(try context.fetchCount(book.tags) == 1)

        let missing: Database.Relationship = Database.Relationship(source: holder, property: "tags", target: End(type: kind, id: "missing"))
        let json: String = String(decoding: try JSONEncoder().encode(missing), as: UTF8.self)
        try server.insert(json: json, id: .string(missing.id.uuidString), tag: Data([1]), type: Database.Relationship.table)
        try server.insert(json: json, id: .string("no UUID"), tag: Data([1]), type: Database.Relationship.table)
        try server.save()
        #expect(try Self.relationships(database).count > 2)
        #expect(try context.fetch(book.tags) == [tags[0]])
        #expect(try context.fetchCount(book.tags) == 1)
    }

    /// A context remembers that the container has no table yet, until another context's save makes it.
    @Test func aTableMadeByAnotherContextIsSeen() throws {
        let database: Database = try Database()
        let (one, two): (Database.Context, Database.Context) = (Database.Context(database), Database.Context(database))
        let book: Book = Book(title: "Emma")
        one.insert(book)
        for _: Int in 0..<2 {
            #expect(try one.fetch(book.tags).isEmpty)
            #expect(try one.fetchCount(book.tags) == 0)
            #expect(try one.fetch(Tag.self, id: tags[0].id) == nil)
        }
        try one.save()
        #expect(try one.fetch(Tag.self, id: tags[0].id) == nil)
        let same: Book = try #require(try two.fetch(Book.self, id: book.id))
        try two.insert(tags[0], into: same.tags)
        try two.save()
        #expect(try one.fetch(Tag.self, id: tags[0].id) == tags[0])
        #expect(try one.fetch(book.tags) == [tags[0]])
        #expect(try one.fetchCount(book.tags) == 1)
    }

    // MARK: One side

    @Test func aNewValueRefersToNone() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        #expect(throws: DatabaseError.self) { try context.fetch(book.tags) }
        context.insert(book)
        #expect(try context.fetch(book.tags).isEmpty)
        #expect(try context.fetchCount(book.tags) == 0)
    }

    @Test func valuesComeInTheOrderTheyWereAdded() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(book)
        for tag: Tag in tags.prefix(2) { try context.insert(tag, into: book.tags) }
        try context.save()
        for tag: Tag in tags.suffix(2) { try context.insert(tag, into: book.tags) }
        #expect(try context.fetch(book.tags) == tags)
        // One it has already keeps its place, and makes no draft.
        try context.save()
        try context.insert(tags[0], into: book.tags)
        #expect(!context.hasChanges)
        #expect(try context.fetch(book.tags) == tags)
        #expect(book.tags.isEmpty)
        // Removed and added again, it comes last.
        try context.remove(tags[0], from: book.tags)
        #expect(try context.fetch(book.tags) == Array(tags.dropFirst()))
        try context.insert(tags[0], into: book.tags)
        #expect(try context.fetch(book.tags) == tags.dropFirst() + [tags[0]])
        #expect(try context.fetchCount(book.tags) == 4)
    }

    @Test func aValueMadeWithOthersIsLinkedOnce() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        try context.insert(ann, into: book.author)
        try context.insert(tags, into: book.tags)
        context.insert(book)
        #expect(try context.fetch(book.tags) == tags)
        try context.save()
        #expect(try context.fetch(book.tags) == tags)
        #expect(try context.fetchCount(Tag.self) == 4)
        #expect(try Self.relationships(database).count == 5)
    }

    // MARK: Several values

    /// As one at a time: in the order given, each once, the new ones inserted and the others left as they are.
    @Test(arguments: [true, false]) func insertsSeveralInOrder(isSaved: Bool) throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert(tags[1])
        try context.insert(tags[3], into: book.tags)
        if isSaved { try context.save() }
        // One new, one shown, one new given twice, and one the book has.
        try context.insert([tags[2], tags[1], tags[0], tags[2], tags[3]], into: book.tags)
        let expected: [Tag] = [tags[3], tags[2], tags[1], tags[0]]
        #expect(try context.fetch(book.tags) == expected)
        try context.save()
        #expect(try context.fetch(book.tags) == expected)
        #expect(try context.fetchCount(Tag.self) == 4)
        #expect(try Self.relationships(database).count == 4)
        // All there already, they make no draft, and neither does none.
        try context.insert(tags, into: book.tags)
        try context.insert([], into: book.tags)
        try context.remove([], from: book.tags)
        #expect(!context.hasChanges)
        // One added next comes last.
        try context.insert(Tag(id: "last"), into: book.tags)
        #expect(try context.fetch(book.tags) == expected + [Tag(id: "last")])
    }

    /// A thousand added at once are in order, as they are added in less time than a clock may tell apart.
    @Test func insertsManyInOrder() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        let many: [Tag] = (0..<1_000).map { (index: Int) -> Tag in Tag(id: "\(index &* 7_919 % 1_000)") }
        context.insert(book)
        try context.insert(many, into: book.tags)
        #expect(try context.fetch(book.tags) == many)
        try context.save()
        #expect(try context.fetch(book.tags) == many)
        try context.removeAll(from: book.tags)
        #expect(try context.fetchCount(book.tags) == 0)
        try context.save()
        #expect(try context.fetchCount(book.tags) == 0)
        #expect(try context.fetchCount(Tag.self) == 1_000)
    }

    @Test(arguments: [true, false]) func removesSeveralAndAll(isSaved: Bool) throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        let other: Book = Book(title: "Persuasion")
        context.insert([book, other])
        for book: Book in [book, other] { try context.insert(tags, into: book.tags) }
        if isSaved { try context.save() }
        // One given twice, and one it never had.
        try context.remove([tags[2], tags[0], tags[2], Tag(id: "never")], from: book.tags)
        #expect(try context.fetch(book.tags) == [tags[1], tags[3]])
        // From the other side too.
        try context.removeAll(from: tags[1].books)
        #expect(try context.fetch(book.tags) == [tags[3]])
        #expect(try context.fetch(other.tags) == [tags[0], tags[2], tags[3]])
        try context.removeAll(from: book.tags)
        try context.save()
        #expect(try context.fetch(book.tags).isEmpty)
        #expect(try context.fetch(other.tags) == [tags[0], tags[2], tags[3]])
        #expect(try context.fetchCount(Tag.self) == 4)
        #expect(try Self.relationships(database).count == 3)
        try context.removeAll(from: book.tags)
        #expect(!context.hasChanges)
        // Taken back by a rollback.
        try context.removeAll(from: other.tags)
        context.rollback()
        #expect(try context.fetchCount(other.tags) == 3)
    }

    /// A book has one author, so those given to another leave the first, and those are not among what is then removed.
    @Test func severalMoveFromTheirOwner() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let books: [Book] = (0..<3).map { (index: Int) -> Book in Book(title: "\(index)") }
        context.insert([ann, bob])
        try context.insert(books, into: ann.books)
        try context.save()
        try context.insert([books[2], books[0]], into: bob.books)
        #expect(try context.fetch(ann.books) == [books[1]])
        #expect(try context.fetch(bob.books) == [books[2], books[0]])
        try context.removeAll(from: ann.books)
        try context.save()
        #expect(try context.fetch(\.author, of: books) == [books[0].id: bob, books[2].id: bob])
        #expect(try context.fetchCount(Book.self) == 3)
        #expect(try Self.relationships(database).count == 2)
    }

    /// One deleted here and given again among others is back, with the others.
    @Test func severalWithOneDeletedHere() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        let other: Book = Book(title: "Persuasion")
        context.insert([book, other])
        try context.insert(tags[0], into: other.tags)
        try context.save()
        context.delete(Tag.self, id: tags[0].id)
        try context.insert([tags[1], tags[0], tags[2]], into: book.tags)
        for _ in 0..<2 {
            #expect(try context.fetch(book.tags) == [tags[1], tags[0], tags[2]])
            #expect(try context.fetch(other.tags).isEmpty)
            try context.save()
        }
    }

    @Test func severalOfAValueNoContextKnowsThrows() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        #expect(throws: DatabaseError.self) { try context.insert(tags, into: book.tags) }
        #expect(throws: DatabaseError.self) { try context.remove(tags, from: book.tags) }
        #expect(throws: DatabaseError.self) { try context.removeAll(from: book.tags) }
        #expect(!context.hasChanges)
    }

    @Test func removesOnlyTheValueGiven() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        let other: Book = Book(title: "Persuasion")
        context.insert(book)
        try context.insert(Array(tags.prefix(2)), into: book.tags)
        context.insert(other)
        try context.insert(Array(tags.prefix(2)), into: other.tags)
        try context.save()
        // One it does not refer to, so nothing.
        try context.remove(tags[3], from: book.tags)
        #expect(!context.hasChanges)
        try context.remove(tags[0], from: book.tags)
        try context.save()
        #expect(try context.fetch(book.tags) == [tags[1]])
        #expect(try context.fetch(other.tags) == Array(tags.prefix(2)))
        #expect(try context.fetchCount(Tag.self) == 2)
    }

    @Test func theJSONAndSchemaNeverHoldThem() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(book)
        try context.insert(ann, into: book.author)
        try context.insert(tags, into: book.tags)
        let json: String = String(decoding: try JSONEncoder().encode(book), as: UTF8.self)
        #expect(!json.contains("tags") && !json.contains("author"))
        #expect(try JSONDecoder().decode(Book.self, from: Data(json.utf8)) == Book(id: book.id, title: "Emma"))
        #expect(try !Database.schema(for: Book.self).schema.description.contains("tags"))
    }

    // MARK: Both sides

    @Test func aTypeTellsItsOtherSides() throws {
        let book: Database.RelationshipProperties = try Database.relationships(of: Book.self)
        #expect(book.mapValues(\.inverse) == ["author": "books", "tags": nil])
        #expect(book.mapValues(\.isToOne) == ["author": true, "tags": false])
        #expect(try Database.relationships(of: Tag.self).mapValues(\.inverse) == ["books": "tags"])
        #expect(try Database.relationships(of: Person.self).mapValues(\.inverse) == ["follows": nil, "followers": "follows"])
    }

    @Test(arguments: [true, false]) func oneAuthorHasManyBooks(isFirst: Bool) throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let books: [Book] = ["One", "Two", "Three"].map { (title: String) -> Book in Book(title: title) }
        for author: Author in [ann, bob] { context.insert(author) }
        for book: Book in books {
            context.insert(book)
            if isFirst { try context.insert(book, into: ann.books) } else { try context.insert(ann, into: book.author) }
        }
        #expect(try context.fetch(ann.books) == books)
        try context.save()
        #expect(try context.fetch(ann.books) == books)
        for book: Book in books { #expect(try context.fetch(book.author) == ann) }
        // Each book has one author, so giving it to Bob takes it from Ann.
        if isFirst { try context.insert(books[1], into: bob.books) } else { try context.insert(bob, into: books[1].author) }
        for _ in 0..<2 {
            #expect(try context.fetch(ann.books) == [books[0], books[2]])
            #expect(try context.fetch(bob.books) == [books[1]])
            #expect(try context.fetch(books[1].author) == bob)
            #expect(try context.fetchCount(ann.books) == 2)
            try context.save()
        }
        #expect(try Self.relationships(database).count == 3)
        // The link starts at the side without `from:`, whichever made it.
        #expect(try Self.relationships(database).allSatisfy { (relationship: Database.Relationship) -> Bool in relationship.source.type == Database.tableName(for: Author.self) && relationship.property == "books" })
        if isFirst { try context.remove(ann, from: books[0].author) } else { try context.remove(books[0], from: ann.books) }
        try context.save()
        #expect(try context.fetch(ann.books) == [books[2]])
        #expect(try context.fetch(books[0].author) == nil)
    }

    @Test func manyBooksHaveManyTags() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let one: Book = Book(title: "One")
        let two: Book = Book(title: "Two")
        context.insert(one)
        try context.insert(Array(tags.prefix(2)), into: one.tags)
        context.insert(two)
        try context.insert(Array(tags.suffix(3)), into: two.tags)
        for _ in 0..<2 {
            #expect(try context.fetch(tags[1].books) == [one, two])
            #expect(try context.fetch(tags[0].books) == [one])
            try context.save()
        }
        let short: Tag = try #require(try context.fetch(Tag.self, id: "short"))
        try context.insert(one, into: short.books)
        #expect(try context.fetch(one.tags) == Array(tags.prefix(3)))
        try context.remove(two, from: short.books)
        #expect(try context.fetch(two.tags).map(\.id) == ["classic", "funny"])
        try context.save()
        #expect(try Self.relationships(database).count == 5)
    }

    @Test func peopleFollowEachOther() throws {
        let context: Database.Context = Database.Context(try Database())
        let people: [Person] = (0..<3).map { (id: Int) -> Person in Person(id: id) }
        for person: Person in people { context.insert(person) }
        try context.insert(people[1], into: people[0].follows)
        try context.insert(people[0], into: people[1].follows)
        try context.insert(people[2], into: people[1].followers)
        try context.insert(people[2], into: people[2].follows)
        try context.save()
        #expect(try people.map { (person: Person) throws -> [Int] in try context.fetch(person.follows).map(\.id) } == [[1], [0], [1, 2]])
        #expect(try people.map { (person: Person) throws -> [Int] in try context.fetch(person.followers).map(\.id) } == [[1], [0, 2], [2]])
        try context.remove(people[0], from: people[1].followers)
        #expect(try context.fetch(people[0].follows).isEmpty)
        #expect(try context.fetch(people[1].follows) == [people[0]])
    }

    /// Books linked while `Author.books` stood alone, two authors claiming one of them, then `Book.author` was added.
    @Test func linksSavedBeforeFromStillCount() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        for author: Author in [ann, bob] { context.insert(author) }
        context.insert(book)
        for (id, seconds): (Int, Double) in [(1, 1), (2, 2)] {
            let source: Database.Relationship.End = Database.Relationship.End(type: Database.tableName(for: Author.self), id: "\(id)")
            let target: Database.Relationship.End = Database.Relationship.End(type: Database.tableName(for: Book.self), id: book.id.uuidString)
            context.insert(Database.Relationship(source: source, property: "books", target: target, added: Date(timeIntervalSince1970: seconds)))
        }
        #expect(try context.fetch(book.author) == bob)
        try context.save()
        #expect(try Self.relationships(database).count == 1)
        #expect(try context.fetch(book.author) == bob)
        #expect(try context.fetch(bob.books) == [book])
        #expect(try context.fetch(ann.books).isEmpty)
        try context.insert(ann, into: book.author)
        try context.save()
        #expect(try context.fetch(ann.books) == [book])
        #expect(try context.fetch(bob.books).isEmpty)
        #expect(try Self.relationships(database).count == 1)
    }

    struct Plain: Codable, Identifiable, Sendable {
        var id: Int
        @References var tags: [Tag]
        @Reference var author: Author?
    }

    struct Step: Codable, Identifiable, Sendable {
        var id: Int
        @References var next: [Step]
        @References(from: \Step.next) var previous: [Step]
    }

    struct Stranger: Codable, Identifiable, Sendable {
        var id: Int
        @References(from: \Book.tags) var books: [Book]
    }

    struct Unrelated: Codable, Identifiable, Sendable {
        var id: Int
        var none: [Computed] { [] }
    }

    struct Computed: Codable, Identifiable, Sendable {
        var id: Int
        @References(from: \Unrelated.none) var others: [Unrelated]
    }

    @Test func aFromThatNamesNoOtherSideThrows() throws {
        #expect(try Database.relationships(of: Plain.self).mapValues(\.isToOne) == ["tags": false, "author": true])
        #expect(try Database.relationships(of: Step.self).mapValues(\.inverse) == ["next": nil, "previous": "next"])
        #expect(throws: DatabaseError.self) { try Database.relationships(of: Stranger.self) }
        #expect(throws: DatabaseError.self) { try Database.relationships(of: Computed.self) }
    }

    // MARK: Contexts and deletions

    @Test func aHeldLinkShowsOnlyInItsContext() throws {
        let database: Database = try Database()
        let one: Database.Context = Database.Context(database)
        let two: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        one.insert(book)
        for author: Author in [ann, bob] { one.insert(author) }
        try one.insert(ann, into: book.author)
        try one.save()
        try two.insert(bob, into: book.author)
        try two.insert(tags[0], into: book.tags)
        #expect(try one.fetch(ann.books) == [book])
        #expect(try one.fetch(bob.books).isEmpty)
        #expect(try one.fetch(book.tags).isEmpty)
        #expect(try two.fetch(ann.books).isEmpty)
        #expect(try two.fetch(bob.books) == [book])
        two.rollback()
        #expect(try two.fetch(ann.books) == [book])
        #expect(try two.fetch(book.tags).isEmpty)
    }

    /// Two contexts that add one tag make two links, and give one book two authors. A save leaves one of each.
    @Test func aSaveLeavesOneOfCompetingLinks() throws {
        let database: Database = try Database()
        let one: Database.Context = Database.Context(database)
        let two: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        one.insert(book)
        for tag: Tag in tags { one.insert(tag) }
        for author: Author in [ann, bob] { one.insert(author) }
        try one.save()
        for tag: Tag in [tags[0], tags[1]] { try one.insert(tag, into: book.tags) }
        try one.insert(ann, into: book.author)
        for tag: Tag in [tags[2], tags[0]] { try two.insert(tag, into: book.tags) }
        try two.insert(bob, into: book.author)
        try two.save()
        // Unsaved beside those just saved: the later author wins, and the tag both added is one relationship, which moves to its later
        // place once they merge.
        for ids: [String] in [["fiction", "classic", "short"], ["classic", "short", "fiction"]] {
            #expect(try one.fetch(book.tags).map(\.id) == ids)
            #expect(try one.fetchCount(book.tags) == 3)
            #expect(try one.fetch(book.author) == bob)
            #expect(try one.fetch(ann.books).isEmpty)
            #expect(try one.fetch(bob.books) == [book])
            try one.save()
        }
        #expect(try Self.relationships(database).count == 4)
        try two.remove(tags[0], from: book.tags)
        try two.save()
        #expect(try one.fetch(book.tags).map(\.id) == ["classic", "short"])
    }

    @Test func aDeletedValueLeavesEveryList() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        try context.insert(ann, into: book.author)
        try context.insert(tags, into: book.tags)
        try context.save()
        context.delete(Tag.self, id: "classic")
        // Before the save, and after.
        for _ in 0..<2 {
            #expect(try context.fetch(book.tags).map(\.id) == ["fiction", "short", "funny"])
            #expect(try context.fetchCount(book.tags) == 3)
            try context.save()
        }
        #expect(try Self.relationships(database).count == 4)
        context.delete(Book.self, id: book.id)
        try context.save()
        #expect(try context.fetch(ann.books).isEmpty)
        #expect(try Self.relationships(database).isEmpty)
        #expect(try context.fetchCount(Tag.self) == 3)
    }

    @Test func editedValuesShowTheirEdits() throws {
        let context: Database.Context = Database.Context(try Database())
        let book: Book = Book(title: "Emma")
        context.insert(Author(id: 1, name: "Ann"))
        context.insert(book)
        try context.insert(ann, into: book.author)
        try context.save()
        context.insert(Book(id: book.id, title: "Emma, revised"))
        let author: Author = try #require(try context.fetch(Author.self, id: 1))
        #expect(try context.fetch(author.books).map(\.title) == ["Emma, revised"])
        #expect(try context.fetch(\.books, of: [author])[1]?.map(\.title) == ["Emma, revised"])
        // What it returns knows its own relationships.
        let first: Book = try #require(try context.fetch(author.books).first)
        #expect(try context.fetch(first.author)?.id == 1)
    }

    // MARK: Many at once

    @Test func fetchesOneRelationshipOfManyValues() throws {
        let context: Database.Context = Database.Context(try Database())
        let books: [Book] = (0..<20).map { (index: Int) -> Book in Book(title: "\(index)") }
        for (index, book): (Int, Book) in books.enumerated() {
            context.insert(book)
            if index % 4 != 3 { try context.insert([ann, bob][index % 2], into: book.author) }
            try context.insert(Array(tags.prefix(index % 5)), into: book.tags)
            // Some saved, some drafts.
            if index == 9 { try context.save() }
        }
        let authors: [Book.ID: Author] = try context.fetch(\.author, of: books)
        let tagged: [Book.ID: [Tag]] = try context.fetch(\.tags, of: books)
        #expect(authors.count == 15)
        #expect(tagged.count == 20)
        for book: Book in books {
            #expect(try authors[book.id] == context.fetch(book.author))
            #expect(try tagged[book.id] == context.fetch(book.tags))
        }
        #expect(try context.fetch(\.author, of: [Book]()).isEmpty)
        #expect(try context.fetch(\.tags, of: [books[3], books[3]]) == [books[3].id: Array(tags.prefix(3))])
        #expect(throws: DatabaseError.self) { try context.fetch(\.author, of: [books[0], Book(title: "New")]) }
        #expect(throws: DatabaseError.self) { try context.fetch(\.none, of: [ann]) }
    }

    /// Past every size of the query that reads values by id.
    @Test(arguments: [1, 8, 9, 64, 65, 512, 513, 1_100]) func fetchesAnyNumber(count: Int) throws {
        let context: Database.Context = Database.Context(try Database())
        let people: [Person] = (1...count).map { (id: Int) -> Person in Person(id: id) }
        let first: Person = Person(id: 0)
        context.insert(first)
        try context.insert(people, into: first.follows)
        #expect(try context.fetch(first.follows) == people)
        try context.save()
        #expect(try context.fetch(first.follows).map(\.id) == people.map(\.id))
        #expect(try context.fetchCount(first.follows) == count)
        let followers: [Int: [Person]] = try context.fetch(\.followers, of: people)
        #expect(followers.count == count && followers.values.allSatisfy { (followers: [Person]) -> Bool in followers == [first] })
    }

    struct Seat: Codable, Equatable, Identifiable, Sendable {
        struct ID: Codable, Hashable, Sendable {
            var row: Int
            var letter: String
        }
        var id: ID
    }

    struct Label: Codable, Equatable, Identifiable, Sendable {
        var id: String
    }

    struct Big: Codable, Equatable, Identifiable, Sendable {
        var id: UInt64
    }

    struct Hall: Codable, Identifiable, Sendable {
        var id: Int
        @References var seats: [Seat]
        @References var labels: [Label]
        @References var numbers: [Big]
    }

    @Test func idsOfEveryKindAreFound() throws {
        let context: Database.Context = Database.Context(try Database())
        let seats: [Seat] = (0..<12).map { (row: Int) -> Seat in Seat(id: Seat.ID(row: row, letter: "A")) }
        // Text that looks like another kind of id, and a `UUID`, which the database keeps as bytes, beside plain text.
        let labels: [Label] = ["", "12", "-3", "{", "{\"row\":1}", "[1]", "O'Hara \"Ω\"", "6C0C0A2E-6D0E-4B3C-9A36-0D9D7E3C9B51", "1e3"].map { (id: String) -> Label in Label(id: id) }
        let numbers: [Big] = [0, 7, UInt64(Int64.max), UInt64(Int64.max) + 1, .max].map { (id: UInt64) -> Big in Big(id: id) }
        let hall: Hall = Hall(id: 1)
        context.insert(hall)
        try context.insert(seats, into: hall.seats)
        try context.insert(labels, into: hall.labels)
        try context.insert(numbers, into: hall.numbers)
        for _ in 0..<2 {
            #expect(try context.fetch(hall.seats) == seats)
            #expect(try context.fetch(hall.labels) == labels)
            #expect(try context.fetch(hall.numbers) == numbers)
            #expect(try context.fetchCount(hall.seats) == 12)
            #expect(try context.fetchCount(hall.labels) == 9)
            #expect(try context.fetchCount(hall.numbers) == 5)
            try context.save()
        }
    }

    /// A file opened again answers as before, in the same order, and takes more.
    @Test func listsOutliveARelaunch() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let book: Book = Book(title: "Emma")
        do {
            let database: Database = try Database(at: url)
            let context: Database.Context = Database.Context(database)
            context.insert(book)
            try context.insert(ann, into: book.author)
            try context.insert(tags, into: book.tags)
            try context.save()
            try context.remove(tags[1], from: book.tags)
            try context.insert(tags[1], into: book.tags)
            try context.save()
            try database.close()
        }
        let database: Database = try Database(at: url)
        let context: Database.Context = Database.Context(database)
        let reopened: Book = try #require(try context.fetch(Book.self, id: book.id))
        #expect(try context.fetch(reopened.tags).map(\.id) == ["fiction", "short", "funny", "classic"])
        let author: Author = try #require(try context.fetch(reopened.author))
        #expect(try context.fetch(author.books) == [book])
        try context.insert(Tag(id: "new"), into: reopened.tags)
        try context.save()
        #expect(try context.fetch(\.tags, of: [reopened])[book.id]?.map(\.id) == ["fiction", "short", "funny", "classic", "new"])
        #expect(try Self.relationships(database).count == 6)
    }

    /// Two thousand in one list: read, counted, cut short from the other side, and gone with the value that holds it.
    @Test func aLongListIsReadAndDeletedWhole() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        context.insert(ann)
        let books: [Book] = (0..<2_000).map { (index: Int) -> Book in Book(title: "\(index)") }
        for book: Book in books { try context.insert(book, into: ann.books) }
        #expect(try context.fetchCount(ann.books) == 2_000)
        try context.save()
        #expect(try context.fetch(ann.books) == books)
        for book: Book in books.prefix(100) { context.delete(Book.self, id: book.id) }
        #expect(try context.fetchCount(ann.books) == 1_900)
        try context.save()
        #expect(try context.fetch(ann.books) == Array(books.dropFirst(100)))
        #expect(try Self.relationships(database).count == 1_900)
        context.delete(Author.self, id: ann.id)
        try context.save()
        #expect(try Self.relationships(database).isEmpty)
        #expect(try context.fetch(books[200].author) == nil)
        #expect(try context.fetchCount(Book.self) == 1_900)
    }

    /// Contexts on many threads add to, move between and read the same lists at once, and lose nothing.
    @Test func manyThreadsShareTheirLists() throws {
        let database: Database = try Database()
        let first: Database.Context = Database.Context(database)
        first.insert(ann)
        first.insert(bob)
        let shared: Book = Book(title: "Shared")
        first.insert(shared)
        try first.save()
        DispatchQueue.concurrentPerform(iterations: 8) { (thread: Int) -> Void in
            do {
                let context: Database.Context = Database.Context(database)
                let author: Author = try #require(try context.fetch(Author.self, id: 1))
                let other: Author = try #require(try context.fetch(Author.self, id: 2))
                let shared: Book = try #require(try context.fetch(Book.self, id: shared.id))
                for index: Int in 0..<25 {
                    let book: Book = Book(title: "\(thread)-\(index)")
                    try context.insert(book, into: author.books)
                    try context.insert(Tag(id: "\(thread)-\(index)"), into: shared.tags)
                    // One book every thread fights over, and one of its own it moves.
                    try context.insert(index.isMultiple(of: 2) ? author : other, into: shared.author)
                    try context.save()
                    if index.isMultiple(of: 5) { try context.insert(book, into: other.books) }
                    try context.save()
                    let titles: Set<String> = Set(try context.fetch(author.books).map(\.title)).union(try context.fetch(other.books).map(\.title))
                    #expect(titles.isSuperset(of: (0...index).map { (index: Int) -> String in "\(thread)-\(index)" }))
                }
            } catch { Issue.record(error) }
        }
        let own: [Book] = try first.fetch(ann.books).filter { $0.title != "Shared" }
        let moved: [Book] = try first.fetch(bob.books).filter { $0.title != "Shared" }
        #expect(own.count == 160)
        #expect(moved.count == 40)
        #expect(Set((own + moved).map(\.title)).count == 200)
        #expect(try first.fetchCount(shared.tags) == 200)
        #expect(try Set(first.fetch(shared.tags).map(\.id)).count == 200)
        // The book they fought over is on one list, the one it says.
        let author: Author = try #require(try first.fetch(shared.author))
        #expect(try first.fetch(\.books, of: [ann, bob]).filter { $0.value.contains(shared) }.keys.map { $0 } == [author.id])
        // Each save leaves one link of the shared book, so 200 books, 200 tags and that one.
        #expect(try Self.relationships(database).count == 401)
    }

    // MARK: At random

    /// Links, moves, removals, deletions, saves and rollbacks from any side at random, against the lists they should leave.
    @Test(arguments: 0..<20 as Range<UInt64>) func randomChangesMatchAModel(seed: UInt64) throws {
        var random: SeededGenerator = SeededGenerator(state: seed)
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let authors: [Author] = [ann, bob]
        let books: [Book] = (0..<4).map { (index: Int) -> Book in Book(title: "\(index)") }
        for author: Author in authors { context.insert(author) }
        for book: Book in books { context.insert(book) }
        for tag: Tag in tags { context.insert(tag) }
        try context.save()
        // Links in the order they were made: a book by an author, or a tag on a book.
        var written: [(author: Int, book: Int)] = []
        var tagged: [(book: Int, tag: Int)] = []
        var saved: (written: [(author: Int, book: Int)], tagged: [(book: Int, tag: Int)]) = (written, tagged)
        for _ in 0..<150 {
            let author: Int = Int.random(in: 0..<2, using: &random)
            let book: Int = Int.random(in: 0..<4, using: &random)
            let tag: Int = Int.random(in: 0..<4, using: &random)
            let isFirst: Bool = Bool.random(using: &random)
            switch Int.random(in: 0..<10, using: &random) {
            case 0, 1:
                if isFirst { try context.insert(books[book], into: authors[author].books) } else { try context.insert(authors[author], into: books[book].author) }
                if !written.contains(where: { $0 == (author, book) }) {
                    written.removeAll { $0.book == book }
                    written.append((author, book))
                }
            case 2, 3, 4:
                if isFirst { try context.insert(tags[tag], into: books[book].tags) } else { try context.insert(books[book], into: tags[tag].books) }
                if !tagged.contains(where: { $0 == (book, tag) }) { tagged.append((book, tag)) }
            case 5:
                if isFirst { try context.remove(books[book], from: authors[author].books) } else { try context.remove(authors[author], from: books[book].author) }
                written.removeAll { $0 == (author, book) }
            case 6:
                if isFirst { try context.remove(tags[tag], from: books[book].tags) } else { try context.remove(books[book], from: tags[tag].books) }
                tagged.removeAll { $0 == (book, tag) }
            case 7:
                // Saved at once, as a deletion ends its links when it is saved.
                context.delete(Tag.self, id: tags[tag].id)
                try context.save()
                context.insert(Tag(id: tags[tag].id))
                try context.save()
                tagged.removeAll { $0.tag == tag }
                saved = (written, tagged)
            case 8:
                try context.save()
                saved = (written, tagged)
            default:
                context.rollback()
                (written, tagged) = saved
            }
            let byAuthor: [Int: [Book]] = try context.fetch(\.books, of: authors)
            let onBook: [UUID: [Tag]] = try context.fetch(\.tags, of: books)
            for author: Int in 0..<2 {
                let expected: [Book] = written.filter { $0.author == author }.map { books[$0.book] }
                #expect(byAuthor[authors[author].id] == expected)
                #expect(try context.fetch(authors[author].books) == expected)
            }
            for book: Int in 0..<4 {
                #expect(onBook[books[book].id] == tagged.filter { $0.book == book }.map { tags[$0.tag] })
                #expect(try context.fetch(books[book].author) == written.first { $0.book == book }.map { authors[$0.author] })
            }
            for tag: Int in 0..<4 {
                let expected: [Book] = tagged.filter { $0.tag == tag }.map { books[$0.book] }
                #expect(try context.fetch(tags[tag].books) == expected)
                #expect(try context.fetchCount(tags[tag].books) == expected.count)
            }
        }
        try context.save()
        #expect(try Self.relationships(database).count == written.count + tagged.count)
    }
}
