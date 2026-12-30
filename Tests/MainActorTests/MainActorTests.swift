import Foundation
import Database
import Testing

/// An app's plain structs, in a module that is main-actor isolated by default. Most of what this tests is that it compiles.
@Suite struct MainActorTests {
    /// Kept, as a context does not keep its database.
    let database: Database
    let context: Database.Context
    let dune: Book = Book(title: "Dune", pages: 600, note: "good", published: Date(timeIntervalSince1970: 0), cover: Size(width: 3, height: 4),
                          chapters: [Chapter(title: "Arrakis", pages: 200), Chapter(title: "Muad'Dib", pages: 400)], words: ["spice", "worm"], scores: ["critics": 9])
    let emma: Book = Book(title: "Emma", pages: 300, size: Size(width: 9, height: 9), format: .paperback, words: ["spice"])

    init() async throws {
        database = try Database()
        context = database.mainContext
        context.insert([dune, emma])
        context.insert(Author(name: "Frank"), into: dune.author)
        context.insert([Tag(name: "fiction"), Tag(name: "classic")], into: dune.tags)
        context.insert(Tag(name: "fiction"), into: emma.tags)
        try await context.save()
    }

    private func titles(_ predicate: Predicate<Fields<Book>>) -> Set<String> { Set(context.fetch(Book.self, where: predicate).map(\.title)) }

    @Test func aBookComesWithWhatItRefersTo() throws {
        let book: Book = try #require(context.fetch(Book.self, id: dune.id, including: \.author, \.tags))
        #expect(book.author?.name == "Frank" && book.tags.map(\.name) == ["fiction", "classic"])
    }

    @Test func relationshipsReadFromBothSides() throws {
        // Fetched outside `#expect`, which would read the property before the context can name it.
        let author: Author? = context.fetch(dune.author)
        let frank: Author = try #require(author)
        let written: [Book] = context.fetch(frank.books)
        let tags: [Tag] = context.fetch(dune.tags)
        let fiction: Tag = try #require(tags.first { (tag: Tag) -> Bool in tag.name == "fiction" })
        let shared: Int = context.fetchCount(fiction.books)
        #expect(frank.name == "Frank")
        #expect(written.map(\.title) == ["Dune"])
        #expect(Set(tags.map(\.name)) == ["fiction", "classic"])
        #expect(shared == 2)
    }

    @Test func predicatesReadProperties() {
        let title: String = "Dune"
        #expect(titles(#Predicate { $0.title == title }) == ["Dune"])
        #expect(titles(#Predicate { $0.pages < 400 && !$0.title.isEmpty }) == ["Emma"])
        #expect(titles(#Predicate { $0.size.width == 9 }) == ["Emma"])
        #expect(titles(#Predicate { $0.title.count == 4 }) == ["Dune", "Emma"])
        #expect(titles(#Predicate { $0.note == nil }) == ["Emma"])
        #expect(titles(#Predicate { $0.note?.contains("oo") == true }) == ["Dune"])
        // Long enough that a compiler weighing two functions at each property would give up on it.
        #expect(titles(#Predicate { $0.pages == 600 && ($0.title == title || $0.pages >= 5) || $0.title.contains("mm") }) == ["Dune", "Emma"])
        #expect(context.fetchCount(Book.self, where: #Predicate { $0.pages > 500 }) == 1)
    }

    @Test func predicatesReadRelationships() {
        #expect(titles(#Predicate { $0.author?.name == "Frank" }) == ["Dune"])
        #expect(titles(#Predicate { $0.tags.contains { $0.name == "classic" } }) == ["Dune"])
        #expect(titles(#Predicate { $0.tags.count == 1 }) == ["Emma"])
        #expect(titles(#Predicate { ($0.author?.name ?? "Jane") == "Jane" }) == ["Emma"])
    }

    @Test func predicatesCompareWholeValues() throws {
        let author: Author? = context.fetch(dune.author)
        let classic: Tag = Tag(name: "classic")
        let size: Size = Size(width: 9, height: 9)
        #expect(titles(#Predicate { $0.author == author }) == ["Dune"])
        #expect(titles(#Predicate { $0.author == nil }) == ["Emma"])
        #expect(titles(#Predicate { $0.tags.contains(classic) }) == ["Dune"])
        #expect(titles(#Predicate { $0.size == size }) == ["Emma"])
    }

    @Test func predicatesReadNestedValues() {
        #expect(titles(#Predicate { $0.cover?.width == 3 }) == ["Dune"])
        #expect(titles(#Predicate { $0.cover!.height == 4 }) == ["Dune"])
        #expect(titles(#Predicate { $0.cover == nil }) == ["Emma"])
        #expect(titles(#Predicate { $0.chapters.contains { $0.pages > 300 && $0.title.contains("Dib") } }) == ["Dune"])
        #expect(titles(#Predicate { $0.chapters.allSatisfy { $0.pages > 300 } }) == ["Emma"])
        #expect(titles(#Predicate { $0.words[0] == "spice" && $0.chapters.count == 2 }) == ["Dune"])
        #expect(titles(#Predicate { $0.chapters.first?.pages == 200 }) == ["Dune"])
        #expect(titles(#Predicate { $0.chapters.isEmpty }) == ["Emma"])
        #expect(titles(#Predicate { $0.words.contains("worm") }) == ["Dune"])
        #expect(titles(#Predicate { $0.words.contains { $0.count == 4 } }) == ["Dune"])
        #expect(titles(#Predicate { $0.words.count == 1 }) == ["Emma"])
        #expect(titles(#Predicate { $0.scores["critics"] == 9 }) == ["Dune"])
        #expect(titles(#Predicate { ($0.note ?? "none") == "none" }) == ["Emma"])
        #expect(titles(#Predicate { $0.format.rawValue == "paperback" }) == ["Emma"])
    }

    /// Kept in a variable, as a view would.
    @Test func predicatesAreKept() {
        let long: Predicate<Fields<Book>> = #Predicate { $0.pages > 500 }
        #expect(titles(long) == ["Dune"])
        #expect(titles(#Predicate<Fields<Book>> { $0.pages > 500 }) == ["Dune"])
    }

    @Test func sortsReadProperties() {
        func titles(_ sort: SortDescriptor<Book>...) -> [String] { context.fetch(Book.self, sortedBy: sort).map(\.title) }
        #expect(titles(SortDescriptor(\.title, order: .reverse)) == ["Emma", "Dune"])
        #expect(titles(SortDescriptor(\.pages)) == ["Emma", "Dune"])
        #expect(titles(SortDescriptor(\.note), SortDescriptor(\.title)) == ["Emma", "Dune"])
        #expect(titles(SortDescriptor(\.title)) == ["Dune", "Emma"])
        #expect(titles(SortDescriptor(\.title, comparator: .lexical)) == ["Dune", "Emma"])
        #expect(titles(SortDescriptor(\.note, comparator: .lexical, order: .reverse)) == ["Dune", "Emma"])
        #expect(titles(SortDescriptor(\.published, order: .reverse)) == ["Dune", "Emma"])
    }

    /// As in a button's action.
    @Test func aSaveNeedsNoAsync() {
        context.insert(Book(title: "New", pages: 1))
        context.save()
        #expect(!context.hasChanges)

        var isSaved: Bool = false
        context.insert(Book(title: "Newer", pages: 1))
        context.save { result in
            if case .success = result { isSaved = true }
        }
        #expect(isSaved && !context.hasChanges)
    }

    @Test func editsAndDeletionsSave() async throws {
        var edited: Book = try #require(context.fetch(Book.self, id: emma.id))
        edited.title = "Persuasion"
        context.insert(edited)
        context.delete(Book.self, id: dune.id)
        try await context.save()
        #expect(context.fetch(Book.self).map(\.title) == ["Persuasion"])
        #expect(context.failures(of: Book.self).isEmpty)
    }
}
