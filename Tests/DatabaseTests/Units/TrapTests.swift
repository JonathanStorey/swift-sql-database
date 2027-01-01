@testable import Database
import Foundation
import Testing

/// Misuse that stops the app, with a reason that never names the storage. Only a save throws, so everything else that cannot be done
/// is a mistake to fix in the code.
@Suite struct TrapTests {
    struct Author: Codable, Equatable, Identifiable {
        var id: Int
        var name: String = ""
    }

    struct Book: Codable, Equatable, Identifiable {
        struct Label: Codable, Equatable {
            var text: String = ""
            @Reference var designer: Author?
        }

        var id: Int = 1
        var title: String = ""
        var label: Label = Label()
        @Reference var author: Author?
        @Reference var editor: Author?
        @References var readers: [Author]

        var length: Int { title.count }
        var byline: String { "\(title) by \(author?.name ?? "nobody")" }
        /// Which reads a relationship only of some values.
        var credit: String { id > 1 ? editor?.name ?? "" : title }
    }

    struct Tag: Codable, Identifiable {
        var id: String
    }

    /// A database closed under a context that has a book.
    static func closed() throws -> (context: Database.Context, book: Book) {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let book: Book = Book()
        context.insert(book)
        try context.save()
        try database.close()
        return (context, book)
    }

    /// A context with a book that has `count` tags.
    static func tagged(_ count: Int) throws -> (context: Database.Context, book: ReferencesTests.Book) {
        let context: Database.Context = Database.Context(try Database())
        let book: ReferencesTests.Book = ReferencesTests.Book(title: "Emma")
        context.insert(book)
        context.insert((0..<count).map { (id: Int) -> ReferencesTests.Tag in ReferencesTests.Tag(id: "\(id)") }, into: book.tags)
        return (context, book)
    }

    /// Checks that `result`'s process said why, in words an app's developer knows.
    static func check(_ result: ExitTest.Result?, says reason: String, _ location: SourceLocation = #_sourceLocation) {
        let output: String = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(output.contains(reason), "\(output)", sourceLocation: location)
        let line: Substring = output.split(separator: "\n").first { (line: Substring) -> Bool in line.contains(reason) } ?? ""
        // The line begins with the file, whose name the app never sees in a message of its own.
        #expect(!(line.components(separatedBy: "Fatal error: ").last ?? "").localizedCaseInsensitiveContains("sql"), "\(line)", sourceLocation: location)
    }

    // MARK: Opening

    @Test func aNameWithAFolder() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) { _ = try Database("Work/Notes") }
        Self.check(result, says: "can't be the name of a database file")
    }

    // MARK: Fetching

    @Test func aPredicateOfAComputedProperty() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            _ = context.fetch(Book.self, where: #Predicate { $0.length > 2 })
        }
        Self.check(result, says: "which is not stored")
    }

    @Test func aMainContextWhoseDatabaseIsGone() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = try Database().mainContext
            _ = context.fetch(Note.self)
        }
        Self.check(result, says: "Keep the Database for as long as its mainContext is used")
    }

    @Test func aCountByAComputedProperty() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            _ = context.fetchCount(Book.self, where: #Predicate { $0.length > 2 })
        }
        Self.check(result, says: "which is not stored")
    }

    @Test func aSortByARelationshipThatSwiftWouldDo() async throws {
        let count: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = Database.Context(try Database()).fetch(Book.self, sortedBy: [SortDescriptor(\.readers.count)])
        }
        Self.check(count, says: "computes a value from a relationship")
        let computed: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = Database.Context(try Database()).fetch(Book.self, sortedBy: [SortDescriptor(\.byline)])
        }
        Self.check(computed, says: "computes a value from a relationship")
        let mixed: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = Database.Context(try Database()).fetch(Book.self, sortedBy: [SortDescriptor(\.author?.name), SortDescriptor(\.length)])
        }
        Self.check(mixed, says: "along with a value that only Swift can order")
        // Found as it sorts, live too, where reading one would look it up.
        let some: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            context.insert([Book(id: 1), Book(id: 2), Book(id: 3)])
            _ = context.fetch(live: Book.self, where: nil, sortedBy: [SortDescriptor(\.credit)], limit: nil)
        }
        Self.check(some, says: "computes a value from a relationship")
    }

    #if DEBUG
    /// Said once for each sort, in debug builds.
    @Test func aSortThatSwiftDoes() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            for _: Int in 0..<3 { _ = context.fetch(Book.self, sortedBy: [SortDescriptor(\.length)]) }
            _ = context.fetch(Book.self, sortedBy: [SortDescriptor(\.title)])
        }
        let output: String = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(output.components(separatedBy: "Book is sorted in Swift").count == 2, "\(output)")
    }
    #endif

    /// Whatever the first refers to: this one is nil, and the other a value.
    @Test func namingARelationshipThroughAnother() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            context.insert(ReferencesTests.Book(title: "Emma"))
            context.insert([ReferencesTests.Tag](), into: context.fetch(ReferencesTests.Book.self)[0].author?.books.first?.tags ?? [])
        }
        Self.check(result, says: "goes through another relationship")
        let live: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            let book: ReferencesTests.Book = ReferencesTests.Book(title: "Emma")
            context.insert(book)
            context.insert(ReferencesTests.Author(id: 1), into: book.author)
            context.removeAll(from: context.fetch(ReferencesTests.Book.self, live: book.id)!.author!.books)
        }
        Self.check(live, says: "reads 2 relationships")
    }

    struct Person: Codable, Identifiable {
        var id: Int
        @Reference var mentor: Person?
    }

    struct Team: Codable, Identifiable {
        var id: Int
        @Reference var lead: Person?
        @Reference var deputy: Person?
    }

    /// A context with a team, which has the person with id 1 as its lead when it `hasLead`.
    static func team(hasLead: Bool) throws -> (context: Database.Context, team: Team) {
        let context: Database.Context = Database.Context(try Database())
        let team: Team = Team(id: 1)
        context.insert(team)
        if hasLead { context.insert(Person(id: 1), into: team.lead) }
        return (context, team)
    }

    /// A lead's mentor is of the lead's own type, so nothing but the steps tells the two apart.
    @Test func namingARelationshipThroughOneOfItsOwnType() async throws {
        let inserted: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, team): (Database.Context, Team) = try TrapTests.team(hasLead: true)
            context.insert(Person(id: 2), into: team.lead?.mentor)
        }
        Self.check(inserted, says: "reads 2 relationships")
        let insertedWithoutLead: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, team): (Database.Context, Team) = try TrapTests.team(hasLead: false)
            context.insert(Person(id: 2), into: team.lead?.mentor)
        }
        Self.check(insertedWithoutLead, says: "reads 2 relationships")
        let removed: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, team): (Database.Context, Team) = try TrapTests.team(hasLead: true)
            context.remove(Person(id: 1), from: team.lead?.mentor)
        }
        Self.check(removed, says: "reads 2 relationships")
        let either: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, team): (Database.Context, Team) = try TrapTests.team(hasLead: true)
            context.insert(Person(id: 2), into: team.lead ?? team.deputy)
        }
        Self.check(either, says: "reads 2 relationships")
    }

    /// What an optional `@Record` is made with, whose author would be nobody's.
    @Test func placingWhatIsNoRelationship() async throws {
        let none: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = Database.Relationship.place { () -> Person? in nil }
        }
        Self.check(none, says: "is not a @Reference")
        let fetched: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, team): (Database.Context, Team) = try TrapTests.team(hasLead: true)
            let lead: Person? = context.fetch(team.lead)
            _ = Database.Relationship.place { () -> Person? in lead }
        }
        Self.check(fetched, says: "is not a @Reference")
        // Through another of its type, whether that refers to one or not.
        let further: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, team): (Database.Context, Team) = try TrapTests.team(hasLead: false)
            withExtendedLifetime(context) { () -> Void in _ = Database.Relationship.place { () -> Person? in team.lead?.mentor } }
        }
        Self.check(further, says: "reads 2 relationships")
        let live: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, team): (Database.Context, Team) = try TrapTests.team(hasLead: true)
            let live: Team? = context.fetch(Team.self, live: team.id)
            _ = Database.Relationship.place { () -> Person? in live?.lead?.mentor }
        }
        Self.check(live, says: "reads 2 relationships")
    }

    /// One step at a time, each is its own.
    @Test func aRelationshipToOneOfItsOwnType() throws {
        let (context, team): (Database.Context, Team) = try Self.team(hasLead: true)
        // Fetched first each time, as a macro would evaluate what each fetch is only to name.
        let found: Person? = context.fetch(team.lead)
        let lead: Person = try #require(found)
        context.insert(Person(id: 2), into: lead.mentor)
        let mentored: (lead: Int?, mentor: Int?) = (context.fetch(team.lead)?.id, context.fetch(team.lead?.mentor)?.id)
        #expect(mentored == (1, 2))
        context.remove(Person(id: 2), from: lead.mentor)
        let alone: (lead: Int?, mentor: Int?) = (context.fetch(team.lead)?.id, context.fetch(team.lead?.mentor)?.id)
        #expect(alone == (1, nil))
    }

    @Test func fetchingThroughReferencesToMany() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            let person: ReferencesTests.Person = ReferencesTests.Person(id: 1)
            context.insert(person)
            _ = context.fetch(person.follows.first?.followers)
        }
        Self.check(result, says: "is not a relationship itself")
    }

    /// Whatever is made of a relationship, whether it has values or none.
    @Test func givingWhatIsMadeOfARelationship() async throws {
        typealias Book = ReferencesTests.Book
        typealias Tag = ReferencesTests.Tag
        let filtered: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.tagged(0)
            _ = context.fetch(book.tags.filter { (tag: Tag) -> Bool in tag.id == "0" })
        }
        Self.check(filtered, says: "is not a relationship itself")
        let sorted: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.tagged(3)
            _ = context.fetch(book.tags.map { (tag: Tag) -> Tag in tag }.sorted { (left: Tag, right: Tag) -> Bool in left.id > right.id })
        }
        Self.check(sorted, says: "is not a relationship itself")
        let few: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.tagged(3)
            _ = context.fetch(Array(book.tags.prefix(2)))
        }
        Self.check(few, says: "is not a relationship itself")
        let first: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.tagged(3)
            _ = context.fetch(book.tags.first)
        }
        Self.check(first, says: "is not a relationship itself")
        let counted: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.tagged(3)
            _ = context.fetchCount(book.tags.filter { (tag: Tag) -> Bool in tag.id == "0" })
        }
        Self.check(counted, says: "is not a relationship itself")
        let inserted: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.tagged(3)
            context.insert(Tag(id: "new"), into: book.tags.map { (tag: Tag) -> Tag in tag })
        }
        Self.check(inserted, says: "is not a relationship itself")
        // Those that load no values tell these two in debug builds only.
        #if DEBUG
        let countedFew: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.tagged(1)
            _ = context.fetchCount(Array(book.tags.prefix(2)))
        }
        Self.check(countedFew, says: "is not a relationship itself")
        let countedFewThroughAnother: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            let book: ReferencesTests.Book = ReferencesTests.Book(title: "Emma")
            context.insert(book)
            context.insert(ReferencesTests.Author(id: 1), into: book.author)
            _ = context.fetchCount(book.author.map { (author: ReferencesTests.Author) -> [ReferencesTests.Book] in Array(author.books.prefix(2)) })
        }
        Self.check(countedFewThroughAnother, says: "is not a relationship itself")
        let insertedReversed: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.tagged(0)
            context.insert(Tag(id: "new"), into: book.tags.reversed())
        }
        Self.check(insertedReversed, says: "is not a relationship itself")
        let removedFew: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.tagged(3)
            context.remove(Tag(id: "0"), from: Array(book.tags.prefix(2)))
        }
        Self.check(removedFew, says: "is not a relationship itself")
        #endif
    }

    /// They would remove all.
    @Test func removingAllFromAFewOfThem() async throws {
        typealias Book = ReferencesTests.Book
        typealias Tag = ReferencesTests.Tag
        let filtered: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.tagged(3)
            context.removeAll(from: book.tags.filter { (tag: Tag) -> Bool in tag.id == "0" })
        }
        Self.check(filtered, says: "is not a relationship itself")
        let few: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.tagged(3)
            context.removeAll(from: Array(book.tags.prefix(2)))
        }
        Self.check(few, says: "is not a relationship itself")
    }

    @Test func fetchingWhatIsNoRelationshipThroughOneThatIs() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            let book: Book = Book()
            context.insert(book)
            context.insert(Author(id: 1), into: book.author)
            _ = context.fetch(book.author.map { (author: Author) -> Tag in Tag(id: author.name) })
        }
        Self.check(result, says: "is not a relationship itself")
    }

    @Test func includingAPropertyThatIsNoRelationship() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            context.insert(Book())
            _ = context.fetch(Book.self, id: 1, including: \.title)
        }
        Self.check(result, says: "is not a @Reference or @References property")
    }

    @Test func includingAPropertyBeyondARelationship() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            context.insert(Book())
            _ = context.fetch(Book.self, id: 1, including: \.author?.name)
        }
        Self.check(result, says: "is not a @Reference or @References property")
    }

    @Test func aNegativeLimit() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            _ = context.fetch(Book.self, limit: -1)
        }
        Self.check(result, says: "negative limit, -1")
    }

    // MARK: Relationships

    @Test func insertingIntoAValueNotInserted() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            context.insert(Author(id: 1), into: Book().author)
        }
        Self.check(result, says: "Insert the value first.")
    }

    @Test func aCopyInsertedUnderAnotherID() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            let book: Book = Book()
            context.insert(book)
            var copy: Book = book
            copy.id = 2
            context.insert(copy)
            _ = context.fetch(copy.author)
        }
        Self.check(result, says: "copied under another id. Fetch the value again.")
    }

    @Test func aValueThatIsNoProperty() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            let author: Author? = Author(id: 1)
            _ = context.fetch(author)
        }
        Self.check(result, says: "is not a @Reference or @References property")
    }

    @Test func twoPropertiesAtOnce() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            let book: Book = Book()
            context.insert(book)
            _ = context.fetch(book.author ?? book.editor)
        }
        Self.check(result, says: "relationships. Name one")
    }

    // MARK: A closed database

    @Test func fetchingOnceClosed() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, _): (Database.Context, Book) = try TrapTests.closed()
            _ = context.fetch(Book.self, id: 1)
        }
        Self.check(result, says: "The database is closed.")
    }

    @Test func countingOnceClosed() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.closed()
            _ = context.fetchCount(book.readers)
        }
        Self.check(result, says: "The database is closed.")
    }

    @Test func insertingOnceClosed() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.closed()
            context.insert(Author(id: 1), into: book.author)
        }
        Self.check(result, says: "The database is closed.")
    }

    @Test func removingOnceClosed() async throws {
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (context, book): (Database.Context, Book) = try TrapTests.closed()
            context.removeAll(from: book.readers)
        }
        Self.check(result, says: "The database is closed.")
    }
}
