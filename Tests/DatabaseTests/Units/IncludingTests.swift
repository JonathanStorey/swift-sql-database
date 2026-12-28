import Foundation
@testable import Database
import Testing

/// `fetch(_:id:including:)`: a value fetched with the values its relationships refer to.
@Suite struct IncludingTests {
    typealias Author = ReferencesTests.Author
    typealias Book = ReferencesTests.Book
    typealias Tag = ReferencesTests.Tag

    struct Person: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        @Reference var passport: Passport?
    }

    struct Passport: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        @Reference(from: \Person.passport) var owner: Person?
    }

    /// Refers to a type that is not `Equatable`.
    struct Album: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        @References var photos: [Photo]
    }

    struct Photo: Codable, Identifiable, Sendable {
        var id: Int
        var title: String = ""
    }

    let database: Database
    let context: Database.Context
    let book: Book = Book(title: "Emma")

    init() throws {
        database = try Database()
        context = Database.Context(database)
        context.insert(book)
        context.insert(Author(id: 1, name: "Ann"), into: book.author)
        context.insert([Tag(id: "fiction"), Tag(id: "classic")], into: book.tags)
    }

    private func fetch(_ properties: PartialKeyPath<Book>...) throws -> Book { try #require(context.fetch(Book.self, id: book.id, including: properties)) }

    // MARK: What it reads

    @Test(arguments: [false, true]) func readsWhatEachRefersTo(isSaved: Bool) throws {
        if isSaved { try context.save() }
        let both: Book = try #require(context.fetch(Book.self, id: book.id, including: \.author, \.tags))
        #expect(both.title == "Emma" && both.author?.name == "Ann" && both.tags.map(\.id) == ["fiction", "classic"])
        // The same as an array, in any order, with one named twice.
        let shown: [PartialKeyPath<Book>] = [\.tags, \.author, \.tags]
        #expect(context.fetch(Book.self, id: book.id, including: shown) == both)
        // From the other side of each.
        #expect(context.fetch(Author.self, id: 1, including: \.books)?.books.map(\.id) == [book.id])
        #expect(context.fetch(Tag.self, id: "classic", including: \.books)?.books.map(\.id) == [book.id])
    }

    @Test func leavesOutWhatIsNotNamed() throws {
        let author: Book = try fetch(\.author)
        #expect(author.author?.name == "Ann" && author.tags.isEmpty)
        let none: Book = try fetch()
        #expect(none.author == nil && none.tags.isEmpty)
    }

    @Test func aDraftIsReadOverWhatIsSaved() throws {
        try context.save()
        context.insert(Author(id: 1, name: "Anna"))
        context.delete(Tag.self, id: "fiction")
        let edited: Book = try fetch(\.author, \.tags)
        #expect(edited.author?.name == "Anna" && edited.tags.map(\.id) == ["classic"])
        context.rollback()
        let saved: Book = try fetch(\.author, \.tags)
        #expect(saved.author?.name == "Ann" && saved.tags.count == 2)
    }

    @Test func aValueThatRefersToNoneOrIsMissing() throws {
        let other: Book = Book(title: "Persuasion")
        context.insert(other)
        let found: Book = try #require(context.fetch(Book.self, id: other.id, including: \.author, \.tags))
        #expect(found.author == nil && found.tags.isEmpty && found == other)
        #expect(context.fetch(Book.self, id: UUID(), including: \.author) == nil)
        context.delete(Author.self, id: 1)
        let orphan: Book = try fetch(\.author)
        #expect(orphan.author == nil)
    }

    @Test func twoTypesThatReferToEachOther() throws {
        let person: Person = Person(id: 1)
        context.insert(person)
        context.insert(Passport(id: 9), into: person.passport)
        let holder: Person? = context.fetch(Person.self, id: 1, including: \.passport)
        #expect(holder?.passport?.id == 9 && holder?.passport?.owner == nil)
        let passport: Passport? = context.fetch(Passport.self, id: 9, including: \.owner)
        #expect(passport?.owner?.id == 1 && passport?.owner?.passport == nil)
    }

    // MARK: What it leaves as it was

    @Test func thePropertyStillNamesTheRelationship() throws {
        let full: Book = try fetch(\.author)
        #expect(context.fetch(full.author)?.name == "Ann")
        let author: Author = try #require(full.author)
        // An included value knows its own relationships.
        #expect(context.fetch(author.books).map(\.id) == [book.id])
        context.insert(Author(id: 2, name: "Bob"), into: full.author)
        // It is a value, so only another fetch shows the change.
        #expect(full.author?.name == "Ann")
        let changed: Book = try fetch(\.author)
        #expect(changed.author?.name == "Bob")
    }

    @Test func insertingItNeverInsertsWhatItIncludes() throws {
        try context.save()
        let full: Book = try fetch(\.author, \.tags)
        context.insert(Author(id: 1, name: "Anna"))
        try context.save()
        context.insert(full)
        try context.save()
        #expect(context.fetch(Author.self, id: 1)?.name == "Anna")
        let json: String = String(decoding: try JSONEncoder().encode(full), as: UTF8.self)
        #expect(!json.contains("author") && !json.contains("tags"))
    }

    // MARK: Equality

    @Test func twoAreEqualWhenTheyReadTheSame() throws {
        let plain: Book = try fetch()
        let first: Book = try fetch(\.author)
        let second: Book = try fetch(\.author)
        #expect(plain == book && first == second && first != plain)
        context.insert(Author(id: 1, name: "Anna"))
        let renamed: Book = try fetch(\.author)
        #expect(renamed != first)
        #expect(try fetch(\.tags) != first)
    }

    @Test func valuesThatAreNotEquatableCompareByID() throws {
        let album: Album = Album(id: 1)
        context.insert(album)
        context.insert([Photo(id: 1), Photo(id: 2)], into: album.photos)
        let first: Album? = context.fetch(Album.self, id: 1, including: \.photos)
        context.insert(Photo(id: 1, title: "Sea"))
        #expect(context.fetch(Album.self, id: 1, including: \.photos) == first)
        context.remove(Photo(id: 1), from: album.photos)
        #expect(context.fetch(Album.self, id: 1, including: \.photos) != first)
    }
}
