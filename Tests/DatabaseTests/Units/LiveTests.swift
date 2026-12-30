@testable import Database
import Foundation
import Testing

/// `fetch(_:live:)`, behind `@Record`: values whose relationships read what they refer to now. On the main thread, as views are.
@MainActor @Suite struct LiveTests {
    typealias Author = ReferencesTests.Author
    typealias Book = ReferencesTests.Book
    typealias Tag = ReferencesTests.Tag
    typealias Person = ReferencesTests.Person
    typealias Watch = MainContextTests.Watch

    let database: Database
    let context: Database.Context
    let book: Book = Book(title: "Emma")

    init() throws {
        database = try Database()
        context = database.mainContext
        context.insert([book, Book(title: "Persuasion")])
        context.insert(Author(id: 1, name: "Ann"), into: book.author)
        context.insert([Tag(id: "fiction"), Tag(id: "classic")], into: book.tags)
    }

    private func live() throws -> Book { try #require(context.fetch(Book.self, live: book.id)) }

    @Test(arguments: [false, true]) func readsWhatEachRefersTo(isSaved: Bool) throws {
        if isSaved { try context.save() }
        let live: Book = try live()
        #expect(live.title == "Emma" && live.author?.name == "Ann" && live.tags.map(\.id) == ["fiction", "classic"])
        // At any depth, from both sides, and where that comes back around.
        #expect(live.author?.books.first?.tags.last?.books.first?.author?.name == "Ann")
        // Others are as before, also those fetched through it.
        #expect(context.fetch(Book.self, id: book.id)?.author == nil && context.fetch(Book.self).allSatisfy { $0.author == nil && $0.tags.isEmpty })
        #expect(context.fetch(live.author)?.books.isEmpty == true && context.fetch(live.tags).allSatisfy(\.books.isEmpty))
        #expect(context.fetch(Book.self, live: UUID()) == nil)
    }

    /// More than are read one by one.
    @Test(arguments: [false, true]) func readsManyLive(isSaved: Bool) throws {
        context.insert((0..<20).map { (id: Int) -> Tag in Tag(id: "\(id)") }, into: book.tags)
        if isSaved { try context.save() }
        let tags: [Tag] = try live().tags
        #expect(tags.map(\.id) == ["fiction", "classic"] + (0..<20).map(String.init))
        #expect(tags.allSatisfy { (tag: Tag) -> Bool in tag.books.map(\.title) == ["Emma"] })
    }

    /// The same copy, as a relationship changes. What it stores stays as fetched.
    @Test func followsEachChange() throws {
        let live: Book = try live()
        context.insert(Author(id: 1, name: "Ann B"))
        #expect(live.author?.name == "Ann B")
        context.insert(Author(id: 2, name: "Bob"), into: live.author)
        #expect(live.author?.name == "Bob" && context.fetch(book.author)?.name == "Bob")
        context.remove(Author(id: 2), from: live.author)
        context.delete(Tag.self, id: "fiction")
        #expect(live.author == nil && live.tags.map(\.id) == ["classic"])
        context.insert(Book(id: book.id, title: "Edited"))
        #expect(live.title == "Emma")
        context.rollback()
        #expect(live.author == nil && live.tags.isEmpty)
    }

    @Test func tellsWhoReads() throws {
        try context.save()
        func isTold(of read: @escaping (Book) -> Void, by change: () throws -> Void) throws -> Bool {
            let watch: Watch = try Watch { read(try live()) }
            try change()
            return watch.isTold
        }
        #expect(try isTold(of: { _ = $0.author?.name }) { context.insert(Author(id: 1, name: "Edited")) })
        #expect(try isTold(of: { _ = $0.tags }) { context.insert(Tag(id: "new"), into: book.tags) })
        #expect(try isTold(of: { _ = $0.author?.books.map(\.title) }) { context.insert(Book(id: book.id, title: "Edited")) })
        // Not of what it does not read.
        #expect(try !isTold(of: { _ = $0.title }) { context.insert(Author(id: 1, name: "Again")) })
        #expect(try !isTold(of: { _ = $0.tags }) { context.insert(Author(id: 1, name: "Once more")) })
        #expect(try !isTold(of: { _ = $0.author }) { context.insert(Tag(id: "other")) })
        // Two deep, by the other side.
        let author: Author = try #require(context.fetch(Author.self, id: 1))
        #expect(try isTold(of: { _ = $0.author?.books }) { context.insert(Book(title: "Sanditon"), into: author.books) })
    }

    /// Named and not read, so counting decodes none.
    @Test func isNamedAsAnyOther() throws {
        let live: Book = try live()
        #expect(context.fetchCount(live.tags) == 2 && context.fetch(live.tags).count == 2 && context.fetch(live.author)?.id == 1)
        #expect(context.fetch(Book.self, id: book.id, including: \.author)?.author?.name == "Ann")
        // An edited copy inserts as itself alone.
        var edited: Book = live
        edited.title = "Edited"
        context.insert(edited)
        #expect(try self.live().title == "Edited" && live.tags.count == 2 && live.author?.name == "Ann")
    }

    /// `context.fetch(book.author?.books)`, from a book that has its author, one that does not, and a live one.
    @Test func fetchesThroughOthers() throws {
        let another: Book = Book(title: "Sanditon")
        context.insert(another)
        let none: [Book] = context.fetch(another.author?.books)
        #expect(none.isEmpty)
        context.insert(Author(id: 1, name: "Ann"), into: another.author)
        let included: Book = try #require(context.fetch(Book.self, id: book.id, including: \.author))
        let live: Book = try live()
        for book: Book in [book, included, live] {
            let books: [Book] = context.fetch(book.author?.books, including: \.tags)
            #expect(books.map(\.title) == ["Emma", "Sanditon"] && books[0].tags.count == 2 && books[0].author == nil)
        }
        let forced: [Book] = context.fetch(live.author!.books)
        #expect(forced.count == 2)
        // Whoever reads is told of a change at each step.
        let watch: Watch = try Watch { _ = context.fetch(book.author?.books) }
        context.insert(Author(id: 2), into: book.author)
        let after: [Book] = context.fetch(book.author?.books)
        #expect(watch.isTold && after.map(\.title) == ["Emma"])
    }

    /// As an optional `@Record` does, which keeps only where its author is.
    @Test(arguments: [false, true]) func readsAndRelatesAtAPlace(isSaved: Bool) throws {
        if isSaved { try context.save() }
        let live: Book = try live()
        let place: Database.Relationship.Place = try #require(Database.Relationship.place { () -> Author? in live.author })
        // The same one from any copy of the book, whatever it refers to now.
        let named: Database.Relationship.Place = try #require(Database.Relationship.place { () -> Author? in book.author })
        #expect(place.id == named.id && place.side == named.side)
        func author() -> Author? { context.fetch(at: place) }
        #expect(author()?.name == "Ann" && author()?.books.first?.tags.count == 2)

        context.insert(Author(id: 2, name: "Bob"), at: place)
        #expect(author()?.name == "Bob" && live.author?.id == 2)
        context.insert(nil as Author?, at: place)
        context.insert(nil as Author?, at: place)
        #expect(author() == nil && live.author == nil && context.fetchCount(Author.self) == 2)
        context.insert(Author(id: 1, name: "Ann B"), at: place)
        #expect(author()?.name == "Ann B" && live.tags.count == 2)

        // Nothing comes to a book that is gone, nor to one never inserted.
        context.delete(Book.self, id: book.id)
        context.insert(Author(id: 3), at: place)
        #expect(author() == nil && context.fetch(Author.self, id: 3) == nil && context.fetch(Book.self, id: book.id) == nil)
        let unknown: Database.Relationship.Place? = Database.Relationship.place { () -> Author? in Book(title: "New").author }
        #expect(unknown == nil)
    }

    /// A parent that only names the author for its child is not told of it, and the child is.
    @Test func namingAPlaceReadsNothing() throws {
        let live: Book = try live()
        let place: Database.Relationship.Place = try #require(Database.Relationship.place { () -> Author? in live.author })
        // Nor is one that only asks whether there is one, until there is another or none.
        func isAskerTold(by change: () -> Void) throws -> Bool {
            let watch: Watch = try Watch { _ = context.fetch(at: place, isFollowed: false) as Author? }
            change()
            return watch.isTold
        }
        #expect(try !isAskerTold { context.insert(Author(id: 1, name: "Edited once")) })
        #expect(try isAskerTold { context.insert(Author(id: 3), at: place) })
        #expect(try isAskerTold { context.delete(Author.self, id: 3) })
        #expect(try isAskerTold { context.insert(Author(id: 1, name: "Ann"), at: place) })
        func told(by change: () -> Void) throws -> [Bool] {
            let parent: Watch = try Watch { _ = Database.Relationship.place { () -> Author? in live.author } }
            let child: Watch = try Watch { _ = context.fetch(at: place) as Author? }
            change()
            return [parent.isTold, child.isTold]
        }
        #expect(try told { context.insert(Author(id: 1, name: "Edited")) } == [false, true])
        #expect(try told { context.insert(Author(id: 2), at: place) } == [false, true])
        #expect(try told { context.insert(nil as Author?, at: place) } == [false, true])
        #expect(try told { context.insert(Tag(id: "other")) } == [false, false])
    }

    /// As `$note.tags` lists them, for rows that each read their own.
    @Test(arguments: [false, true]) func listsWithoutFollowingEach(isSaved: Bool) throws {
        if isSaved { try context.save() }
        let ann: Author = try #require(live().author)
        let other: Book = Book(title: "Sanditon")
        context.insert(other, into: ann.books)
        func isTold(by change: () -> Void) throws -> Bool {
            let watch: Watch = try Watch { _ = context.fetch(listing: { () -> [Book] in ann.books }) }
            change()
            return watch.isTold
        }
        #expect(context.fetch(listing: { () -> [Book] in ann.books })?.map(\.title) == ["Emma", "Sanditon"])
        #expect(context.fetch(listing: { () -> [Book] in Array(ann.books.prefix(1)) })?.map(\.title) == ["Emma"])
        #expect(context.fetch(listing: { () -> [Book] in ann.books.filter { (book: Book) -> Bool in book.title == "Emma" } }) == nil)
        #expect(try !isTold { context.insert(Book(id: other.id, title: "Edited")) })
        #expect(try isTold { context.insert(Book(title: "New"), into: ann.books) })
        #expect(try isTold { context.remove(other, from: ann.books) })
        #expect(try isTold { context.delete(Book.self, id: book.id) })
        #expect(try isTold { context.rollback() })
    }

    @Test func isUnlikeOneThatIsNot() throws {
        let plain: Book = try #require(context.fetch(Book.self, id: book.id))
        #expect(try live() == live() && live() != plain && plain == context.fetch(Book.self, id: book.id))
        let other: Database.Context = Database.Context(database)
        try context.save()
        #expect(try live() != other.fetch(Book.self, live: book.id))
    }

    @Test func readsThroughItsOwnContext() throws {
        try context.save()
        let sheet: Database.Context = Database.Context(database)
        let live: Book = try #require(sheet.fetch(Book.self, live: book.id))
        sheet.insert(Author(id: 1, name: "In the sheet"))
        #expect(try live.author?.name == "In the sheet" && self.live().author?.name == "Ann")
    }

    /// It never keeps its context.
    @Test func readsNothingOnceItsContextIsGone() throws {
        try context.save()
        var other: Database.Context? = Database.Context(database)
        weak let context: Database.Context? = other
        let live: Book = try #require(other?.fetch(Book.self, live: book.id))
        #expect(live.author != nil)
        other = nil
        #expect(context == nil && live.author == nil && live.tags.isEmpty)
    }

    @Test func refersToItsOwnType() {
        context.insert(Person(id: 1))
        let one: Person = context.fetch(Person.self, id: 1)!
        context.insert([Person(id: 1), Person(id: 2)], into: one.follows)
        let live: Person? = context.fetch(Person.self, live: 1)
        #expect(live?.follows.map(\.id) == [1, 2] && live?.follows.first?.follows.last?.followers.map(\.id) == [1])
    }
}
