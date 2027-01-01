import Foundation
@testable import Database
import Testing
import Versioning

/// What deleting a value does to those it refers to, by each `DeleteRule`, on one device.
@Suite struct DeleteRuleTests {
    /// Owns its books, which own their chapters. Its pen is one-sided.
    struct Author: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        @References(deleteRule: .cascade) var books: [Book]
        @Reference(deleteRule: .nullify) var pen: Tag?
    }

    struct Book: Codable, Equatable, Identifiable, Sendable {
        var id: String
        @Reference(from: \Author.books) var author: Author?
        @References(deleteRule: .cascade) var chapters: [Chapter]
        @References(deleteRule: .deleteOrphans) var tags: [Tag]
        @Reference(deleteRule: .deleteOrphans) var cover: Cover?
    }

    struct Chapter: Codable, Equatable, Identifiable, Sendable {
        var id: UUID = UUID()
        @Reference(from: \Book.chapters) var book: Book?
        @References(deleteRule: .deleteOrphans) var tags: [Tag]
    }

    /// Refers back to its books, not to its chapters or its authors. What it is `like` is one-sided.
    struct Tag: Codable, Equatable, Identifiable, Sendable {
        var id: String
        @References(from: \Book.tags) var books: [Book]
        @References var like: [Tag]
    }

    /// Its artist goes with the last cover.
    struct Cover: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        @Reference(deleteRule: .deleteOrphans) var artist: Tag?
    }

    /// A tree, and with a loop made by hand, a ring.
    struct Folder: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        @References(deleteRule: .cascade) var folders: [Folder]
        @Reference(from: \Folder.folders) var parent: Folder?
    }

    struct Person: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        @Reference(deleteRule: .cascade) var passport: Passport?
    }

    struct Passport: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        @Reference(from: \Person.passport) var owner: Person?
    }

    /// Refers to its notes, which refer back, and is kept in boxes.
    struct Topic: Codable, Identifiable, Sendable {
        var id: Int
        @References var notes: [Note]
    }

    struct Note: Codable, Identifiable, Sendable {
        var id: Int
        @References(from: \Topic.notes) var topics: [Topic]
    }

    struct Box: Codable, Identifiable, Sendable {
        var id: Int
        @References(deleteRule: .deleteOrphans) var topics: [Topic]
    }

    let database: Database
    let context: Database.Context

    init() throws {
        database = try Database()
        context = Database.Context(database)
    }

    /// The ids of every value of `type` that is saved.
    func ids<T: Codable & Identifiable>(_ type: T.Type) throws -> Set<T.ID> where T.ID: Codable {
        Set(Database.Context(database).fetch(type).map(\.id))
    }

    func relationships() throws -> Int { Database.Context(database).fetchCount(Database.Relationship.self) }

    // MARK: Rules

    @Test func nullifyKeepsTheOther() throws {
        let author: Author = Author(id: 1)
        context.insert(author)
        context.insert(Tag(id: "quill"), into: author.pen)
        try context.save()
        context.delete(Author.self, id: 1)
        try context.save()
        #expect(try ids(Tag.self) == ["quill"])
        #expect(try relationships() == 0)
    }

    /// The books go, their chapters after them, and then the tags nothing else has.
    @Test func cascadeRunsEachRuleInTurn() throws {
        let shared: Tag = Tag(id: "shared")
        let (ann, bob): (Author, Author) = (Author(id: 1), Author(id: 2))
        let (a, c, chapter): (Book, Book, Chapter) = (Book(id: "a"), Book(id: "c"), Chapter())
        context.insert([ann, bob])
        context.insert([a, Book(id: "b")], into: ann.books)
        context.insert(c, into: bob.books)
        context.insert([chapter, Chapter()], into: a.chapters)
        context.insert(Tag(id: "a"), into: a.tags)
        context.insert([Tag(id: "chapter"), shared], into: chapter.tags)
        context.insert(shared, into: c.tags)
        try context.save()
        #expect(try ids(Book.self) == ["a", "b", "c"])
        #expect(try ids(Tag.self) == ["shared", "chapter", "a"])
        context.delete(Author.self, id: 1)
        // The books and the chapters go at once, and the tags only they had as the save starts.
        #expect(context.fetch(Book.self).map(\.id) == ["c"])
        #expect(context.fetchCount(Chapter.self) == 0)
        #expect(context.fetchCount(Tag.self) == 3)
        #expect(context.fetchCount(Database.Relationship.self) == 2)
        #expect(try ids(Book.self).count == 3)
        try context.save()
        #expect(try ids(Author.self) == [2])
        #expect(try ids(Book.self) == ["c"])
        #expect(try ids(Chapter.self).isEmpty)
        #expect(try ids(Tag.self) == ["shared"])
        #expect(try relationships() == 2)
        context.delete(Author.self, id: 2)
        try context.save()
        #expect(try ids(Tag.self).isEmpty)
        #expect(try relationships() == 0)
    }

    @Test func cascadeFollowsAPair() throws {
        let person: Person = Person(id: 1)
        context.insert(person)
        context.insert(Passport(id: 1), into: person.passport)
        let other: Person = Person(id: 2)
        context.insert(other)
        context.insert(Passport(id: 2), into: other.passport)
        try context.save()
        // The rule is the person's: a passport takes nobody with it.
        context.delete(Passport.self, id: 2)
        try context.save()
        #expect(try ids(Person.self) == [1, 2])
        context.delete(Person.self, id: 1)
        try context.save()
        #expect(try ids(Passport.self).isEmpty)
    }

    /// Nothing is deleted by taking a value out of a property that cascades, nor by giving it to another.
    @Test func cascadeLeavesWhatWasTakenOut() throws {
        let (ann, bob): (Author, Author) = (Author(id: 1), Author(id: 2))
        context.insert(ann)
        context.insert(bob)
        context.insert([Book(id: "a"), Book(id: "b"), Book(id: "c")], into: ann.books)
        try context.save()
        context.remove(Book(id: "a"), from: ann.books)
        try context.save()
        #expect(try ids(Book.self) == ["a", "b", "c"])
        // Moved in the save that deletes the author.
        context.insert(Book(id: "b"), into: bob.books)
        context.delete(Author.self, id: 1)
        try context.save()
        #expect(try ids(Book.self) == ["a", "b"])
        #expect(context.fetch(bob.books).map(\.id) == ["b"])
    }

    @Test func cascadeEndsInARing() throws {
        let folders: [Folder] = (0..<50).map { (id: Int) -> Folder in Folder(id: id) }
        for folder: Folder in folders { context.insert(folder) }
        for (folder, inner): (Folder, Folder) in zip(folders, folders.dropFirst()) { context.insert(inner, into: folder.folders) }
        context.insert(folders[0], into: folders[49].folders)
        // One in itself.
        let own: Folder = Folder(id: 99)
        context.insert(own)
        context.insert(own, into: own.folders)
        try context.save()
        context.delete(Folder.self, id: 20)
        context.delete(Folder.self, id: 99)
        try context.save()
        #expect(try ids(Folder.self).isEmpty)
        #expect(try relationships() == 0)
    }

    @Test func orphansGoWhenTakenOut() throws {
        let (book, cover): (Book, Cover) = (Book(id: "a"), Cover(id: 1))
        let other: Book = Book(id: "b")
        context.insert(book)
        context.insert([Tag(id: "one"), Tag(id: "two"), Tag(id: "three")], into: book.tags)
        context.insert(cover, into: book.cover)
        context.insert(Tag(id: "artist"), into: cover.artist)
        context.insert(other)
        context.insert([Tag(id: "two")], into: other.tags)
        try context.save()
        for id: String in ["one", "two"] { context.remove(Tag(id: id), from: book.tags) }
        #expect(try ids(Tag.self).count == 4)
        try context.save()
        #expect(try ids(Tag.self) == ["two", "three", "artist"])
        // Taken out from the tag's side, which has no rule of its own.
        let three: Tag = try #require(context.fetch(Tag.self, id: "three"))
        context.remove(book, from: three.books)
        // Another cover takes the first one's place, and its artist goes with that.
        context.insert(Cover(id: 2), into: book.cover)
        try context.save()
        #expect(try ids(Tag.self) == ["two"])
        #expect(try ids(Cover.self) == [2])
        #expect(try ids(Book.self) == ["a", "b"])
    }

    /// What a save leaves is what counts, whatever happened on the way there.
    /// Removing all of a property runs the rule of each: orphans go, and what cascades stays.
    @Test func removingAllDeletesOnlyOrphans() throws {
        let (author, book, other): (Author, Book, Book) = (Author(id: 1), Book(id: "a"), Book(id: "b"))
        context.insert(author)
        context.insert([book, other], into: author.books)
        context.insert([Tag(id: "alone"), Tag(id: "shared")], into: book.tags)
        context.insert(Tag(id: "shared"), into: other.tags)
        try context.save()
        context.removeAll(from: book.tags)
        context.removeAll(from: author.books)
        try context.save()
        #expect(try ids(Tag.self) == ["shared"])
        #expect(try ids(Book.self) == ["a", "b"])
    }

    /// A book deleted by its author's rule, and given back among others, stays with them.
    @Test func aDeletedOneAmongSeveralRunsItsRules() throws {
        let (author, gone, kept): (Author, Book, Book) = (Author(id: 1), Book(id: "gone"), Book(id: "kept"))
        context.insert(author)
        context.insert([gone, kept], into: author.books)
        try context.save()
        context.delete(Author.self, id: 1)
        context.insert(author)
        context.insert([Book(id: "new"), kept], into: author.books)
        try context.save()
        #expect(try ids(Book.self) == ["kept", "new"])
        #expect(context.fetch(author.books).map(\.id) == ["new", "kept"])
    }

    @Test func orphansAreFoundWhenTheSaveEnds() throws {
        let tag: Tag = Tag(id: "moved")
        let (a, b): (Book, Book) = (Book(id: "a"), Book(id: "b"))
        context.insert(a)
        context.insert(b)
        context.insert(tag, into: a.tags)
        try context.save()
        context.remove(tag, from: a.tags)
        context.insert(tag, into: b.tags)
        try context.save()
        #expect(try ids(Tag.self) == ["moved"])
        // Out and in again.
        context.remove(tag, from: b.tags)
        context.insert(tag, into: b.tags)
        try context.save()
        #expect(try ids(Tag.self) == ["moved"])
        // Given to a book in the save that deletes the book it is in, and then to one that save deletes too.
        context.insert(tag, into: a.tags)
        context.delete(Book.self, id: "b")
        try context.save()
        #expect(try ids(Tag.self) == ["moved"])
        context.insert(b)
        context.insert(tag, into: b.tags)
        context.delete(Book.self, id: "a")
        context.delete(Book.self, id: "b")
        try context.save()
        #expect(try ids(Tag.self).isEmpty)
        #expect(try relationships() == 0)
    }

    /// A tag never related, or only taken out of a draft, is no orphan.
    @Test func onlyWhatWasSavedIsLetGo() throws {
        let book: Book = Book(id: "a")
        context.insert(book)
        context.insert(Tag(id: "alone"))
        try context.save()
        context.insert(Tag(id: "new"), into: book.tags)
        context.remove(Tag(id: "new"), from: book.tags)
        context.remove(Tag(id: "alone"), from: book.tags)
        try context.save()
        #expect(try ids(Tag.self) == ["alone", "new"])
    }

    /// A tag's one-sided relationships do not keep it, but another's do, and so does its own once that one refers back.
    @Test func whatKeepsAValue() throws {
        let tags: [Tag] = ["liked", "likes", "both"].map { (id: String) -> Tag in Tag(id: id) }
        for tag: Tag in tags { context.insert(tag) }
        let book: Book = Book(id: "a")
        context.insert(book)
        context.insert(tags, into: book.tags)
        context.insert(tags[0], into: tags[1].like)
        // Itself does not count.
        context.insert(tags[2], into: tags[2].like)
        try context.save()
        for tag: Tag in tags { context.remove(tag, from: book.tags) }
        try context.save()
        // "likes" went, and with it what kept "liked", which no rule let go of last.
        #expect(try ids(Tag.self).isEmpty)

        // A chapter's tag, which does not refer back to it, stays for the chapter.
        let chapter: Chapter = Chapter()
        context.insert(chapter)
        context.insert([tags[0]], into: chapter.tags)
        context.insert(tags[0], into: book.tags)
        try context.save()
        context.delete(Book.self, id: "a")
        try context.save()
        #expect(try ids(Tag.self) == ["liked"])
        #expect(try ids(Chapter.self) == [chapter.id])
    }

    /// What a value refers to keeps it when that refers back, as either side shows the relationship.
    @Test func whatRefersBackKeepsAValue() throws {
        let note: Note = Note(id: 1)
        let (box, topic): (Box, Topic) = (Box(id: 1), Topic(id: 1))
        context.insert(box)
        context.insert([topic, Topic(id: 2)], into: box.topics)
        context.insert(note, into: topic.notes)
        try context.save()
        context.delete(Box.self, id: 1)
        try context.save()
        #expect(try ids(Topic.self) == [1])
        #expect(context.fetch(note.topics).map(\.id) == [1])
    }

    /// Two devices gave one book to different authors, and all of it arrived before the app used any of the types. The book is
    /// the last one's, so it does not go with the first.
    @Test func cascadeLeavesWhatAnotherAuthorWasGivenSince() throws {
        typealias End = Database.Relationship.End
        let (authors, books): (String, String) = (Database.tableName(for: Author.self), Database.tableName(for: Book.self))
        let server: Inbox = Inbox(database)
        for id: Int in 1...2 {
            try server.insert(json: "{\"id\": \(id)}", id: Database.Row.ID(id: id), tag: Data([1]), type: authors)
            let relationship: Database.Relationship = Database.Relationship(source: End(type: authors, id: "\(id)"), property: "books", target: End(type: books, id: "a"), timestamp: try! Timestamp(Date(timeIntervalSinceReferenceDate: Double(id))))
            try server.insert(json: String(decoding: JSONEncoder().encode(relationship), as: UTF8.self), id: relationship.id.uuidString, tag: Data([1]), type: Database.Relationship.table)
        }
        server.insert(json: "{\"id\": \"a\"}", id: "a", tag: Data([1]), type: books)
        try server.save()
        context.delete(Author.self, id: 1)
        try context.save()
        #expect(try ids(Book.self) == ["a"])
        #expect(try relationships() == 1)
        context.delete(Author.self, id: 2)
        try context.save()
        #expect(try ids(Book.self).isEmpty)
    }

    /// A book a server sent under another's name cannot be deleted. It stays, waiting for the app, and the author's deletion saves.
    @Test func cascadeLeavesWhatAServerNamedWrong() throws {
        let author: Author = Author(id: 1)
        context.insert(author)
        context.insert([Book(id: "a"), Book(id: "b")], into: author.books)
        try context.save()
        let (server, books): (Inbox, String) = (Inbox(database), Database.tableName(for: Book.self))
        server.insert(json: #"{"id":"a"}"#, id: "a", tag: Data([1]), type: books)
        server.insert(json: #"{"id":"another"}"#, id: "a", tag: Data([2]), type: books)
        try server.save()
        context.delete(Author.self, id: 1)
        try context.save()
        #expect(try ids(Author.self).isEmpty)
        #expect(try ids(Book.self) == ["a"])
        #expect(try relationships() == 0)
    }

    /// Made, related and deleted between saves, an author takes the books as one saved first does.
    @Test func aValueNeverSavedStillHasItsRules() throws {
        context.insert(Book(id: "a"))
        try context.save()
        let author: Author = Author(id: 1)
        context.insert(author)
        context.insert(Book(id: "a"), into: author.books)
        context.insert(Book(id: "b"), into: author.books)
        context.delete(Author.self, id: 1)
        try context.save()
        #expect(try ids(Book.self).isEmpty)
        #expect(try relationships() == 0)
    }

    /// A value, or several at once, goes as one by its id does: by its rules, with no regard to what else the value given holds.
    @Test(arguments: [false, true]) func deletingValuesRunsTheirRules(isSaved: Bool) throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let authors: [Author] = (1...3).map { (id: Int) -> Author in Author(id: id) }
        context.insert(authors)
        for author: Author in authors { context.insert([Book(id: "\(author.id)a"), Book(id: "\(author.id)b")], into: author.books) }
        if isSaved { try context.save() }
        context.delete([Author]())
        #expect(context.fetchCount(Author.self) == 3 && context.fetchCount(Book.self) == 6)
        // The second goes with the first author, and is given again.
        let book: Book = Book(id: "1a")
        context.delete(Author(id: 1))
        context.delete([book, book])
        #expect(context.fetch(Author.self, sortedBy: [SortDescriptor(\.id)]).map(\.id) == [2, 3] && context.fetchCount(Book.self) == 4)
        context.rollback()
        #expect(context.fetchCount(Author.self) == (isSaved ? 3 : 0) && context.fetchCount(Book.self) == (isSaved ? 6 : 0))
        guard isSaved else { return }
        context.delete(Array(authors[1...]))
        #expect(context.fetch(Author.self).map(\.id) == [1] && Set(context.fetch(Book.self).map(\.id)) == ["1a", "1b"])
        try context.save()
        let other: Database.Context = Database.Context(database)
        #expect(other.fetch(Author.self).map(\.id) == [1] && other.fetchCount(Book.self) == 2)
    }

    @Test func rollingBackDeletesNothing() throws {
        let author: Author = Author(id: 1)
        context.insert(author)
        context.insert([Book(id: "a")], into: author.books)
        try context.save()
        context.delete(Author.self, id: 1)
        #expect(context.fetchCount(Book.self) == 0)
        context.rollback()
        #expect(context.fetch(author.books).map(\.id) == ["a"])
        try context.save()
        #expect(context.fetch(author.books).map(\.id) == ["a"])
    }

    /// A save that fails for another reason deletes nothing.
    @Test func aFailedSaveRunsNoRule() throws {
        let ann: Author = Author(id: 1)
        context.insert(ann)
        context.insert([Book(id: "a")], into: ann.books)
        context.insert(Cover(id: 1))
        try context.save()
        context.insert(Named(id: 1, name: "one"))
        try context.save()
        let late: Database.Context = Database.Context(database)
        late.insert(Named(id: 1, name: "two"))
        late.delete(Author.self, id: 1)
        let server: Inbox = Inbox(database)
        server.insert(json: #"{"id":7,"name":"another"}"#, id: "1", tag: Data([1]), type: Database.tableName(for: Named.self))
        try server.save()
        #expect(throws: Database.Failure.schemaMismatch) { try late.save() }
        #expect(try ids(Book.self) == ["a"])
        #expect(try ids(Author.self) == [1])
        #expect(try relationships() == 1)
    }

    struct Named: Codable, Identifiable, Sendable { var id: Int; var name: String }

    /// A launch that has used only the author's type still knows what the books' types say.
    @Test func rulesRunInALaunchThatNeverUsedTheOtherTypes() async throws {
        try await Scenarios.onFile { (url: URL) async throws -> Void in
            try { () throws -> Void in
                let first: Database = try Database(at: url)
                let context: Database.Context = Database.Context(first)
                let (author, book, chapter, cover): (Author, Book, Chapter, Cover) = (Author(id: 1), Book(id: "a"), Chapter(), Cover(id: 1))
                context.insert(author)
                context.insert(book, into: author.books)
                context.insert(chapter, into: book.chapters)
                context.insert(cover, into: book.cover)
                context.insert(Tag(id: "x"), into: chapter.tags)
                context.insert(Tag(id: "y"), into: cover.artist)
                try context.save()
                try first.close()
            }()
            let database: Database = try Database(at: url)
            let context: Database.Context = Database.Context(database)
            context.delete(Author.self, id: 1)
            try await context.save()
            #expect(context.fetchCount(Book.self) == 0)
            #expect(context.fetchCount(Chapter.self) == 0)
            #expect(context.fetchCount(Tag.self) == 0)
            #expect(context.fetchCount(Cover.self) == 0)
            #expect(context.fetchCount(Database.Relationship.self) == 0)
        }
    }

    /// A context that never used the type of the value it is given still runs that type's rule.
    @Test func anotherContextTakesAValueOut() async throws {
        try await Scenarios.onFile { (url: URL) async throws -> Void in
            try { () throws -> Void in
                let first: Database = try Database(at: url)
                let context: Database.Context = Database.Context(first)
                let old: Cover = Cover(id: 1)
                context.insert(old)
                context.insert(Tag(id: "artist"), into: old.artist)
                try context.save()
                try first.close()
            }()
            let database: Database = try Database(at: url)
            let (one, two): (Database.Context, Database.Context) = (Database.Context(database), Database.Context(database))
            let cover: Cover = try #require(one.fetch(Cover.self, id: 1))
            two.remove(Tag(id: "artist"), from: cover.artist)
            try await two.save()
            #expect(one.fetch(Tag.self, id: "artist") == nil)
            #expect(one.fetch(Cover.self, id: 1) != nil)
        }
    }

    /// A relationship saved before the app had both sides starts at the side that has the `from:` now.
    @Test func rulesFollowARelationshipOlderThanFrom() throws {
        context.insert(Author(id: 1))
        context.insert(Book(id: "a"))
        context.insert(Tag(id: "x"))
        typealias End = Database.Relationship.End
        let book: End = End(type: Database.tableName(for: Book.self), id: "a")
        context.insert(Database.Relationship(source: book, property: "author", target: End(type: Database.tableName(for: Author.self), id: "1")))
        context.insert(Database.Relationship(source: End(type: Database.tableName(for: Tag.self), id: "x"), property: "books", target: book))
        try context.save()
        #expect(try relationships() == 2)
        context.delete(Author.self, id: 1)
        try context.save()
        #expect(try ids(Book.self).isEmpty)
        #expect(try ids(Tag.self).isEmpty)
        #expect(try relationships() == 0)
    }

    /// A book edited, and one made, in the save that deletes their author.
    @Test func anEditInTheSameSaveGoesWithTheValue() throws {
        let author: Author = Author(id: 1)
        context.insert(author)
        context.insert([Book(id: "a")], into: author.books)
        try context.save()
        context.insert(Book(id: "a"))
        context.insert(Book(id: "b"))
        context.insert(Book(id: "b"), into: author.books)
        context.delete(Author.self, id: 1)
        try context.save()
        #expect(try ids(Book.self).isEmpty)
        #expect(!context.hasChanges)
    }

    // MARK: Declaring

    struct Shared: Codable, Identifiable, Sendable {
        var id: Int
        @References(deleteRule: .cascade) var tags: [Tag]
    }

    struct Many: Codable, Identifiable, Sendable {
        var id: Int
        @References(deleteRule: .cascade) var others: [Other]
    }

    struct Other: Codable, Identifiable, Sendable {
        var id: Int
        @References(from: \Many.others) var many: [Many]
    }

    struct Mixed: Codable, Identifiable, Sendable {
        var id: Int
        @References var plain: [Tag]
        @References(deleteRule: .deleteOrphans) var tags: [Tag]
    }

    @Test func aTypeSaysItsRules() throws {
        let book: Database.Relationship.Properties = try Database.Relationship.properties(of: Book.self)
        #expect(book.mapValues(\.deleteRule) == ["author": .nullify, "chapters": .cascade, "tags": .deleteOrphans, "cover": .deleteOrphans])
        #expect(try Database.Relationship.properties(of: Folder.self).mapValues(\.deleteRule) == ["folders": .cascade, "parent": .nullify])
        #expect(try Database.Relationship.properties(of: Person.self).mapValues(\.deleteRule) == ["passport": .cascade])
        #expect(try Database.Relationship.properties(of: Mixed.self).mapValues(\.deleteRule) == ["plain": .nullify, "tags": .deleteOrphans])
    }

    struct Label: Codable, Identifiable, Sendable { var id: String }
    struct Parcel: Codable, Identifiable, Sendable {
        var id: Int
        @References(deleteRule: .deleteOrphans) var labels: [Label]
    }

    struct Crate: Codable, Identifiable, Sendable {
        var id: Int
        @Reference(deleteRule: .deleteOrphans) var label: Label?
    }

    /// A rule holds in a context that never used the type declaring it, and is only handed a value another context has: one it made, or
    /// one it fetched.
    @Test(arguments: [false, true]) func aRuleHoldsInAnotherContext(isFetched: Bool) throws {
        let database: Database = try Database()
        let first: Database.Context = Database.Context(database)
        var parcel: Parcel = Parcel(id: 1)
        var crate: Crate = Crate(id: 1)
        first.insert(parcel)
        first.insert(crate)
        first.insert([Label(id: "red"), Label(id: "blue"), Label(id: "green")], into: parcel.labels)
        first.insert(Label(id: "old"), into: crate.label)
        try first.save()
        if isFetched {
            parcel = try #require(first.fetch(Parcel.self, id: 1))
            crate = try #require(first.fetch(Crate.self, id: 1))
        }
        let second: Database.Context = Database.Context(database)
        second.remove(Label(id: "red"), from: parcel.labels)
        second.insert(Label(id: "new"), into: crate.label)
        try second.save()
        #expect(Set(second.fetch(Label.self).map(\.id)) == ["blue", "green", "new"])
        let third: Database.Context = Database.Context(database)
        third.removeAll(from: parcel.labels)
        try third.save()
        #expect(third.fetch(Label.self).map(\.id) == ["new"])
    }

    /// Only a value with one owner may go with it.
    @Test func cascadeNeedsOneOwner() throws {
        for type: any Decodable.Type in [Shared.self, Many.self] {
            let error: DatabaseError? = #expect(throws: DatabaseError.self) { _ = try Database.Relationship.properties(of: type) }
            #expect(error?.message.contains("must belong to one") == true)
        }
    }

    // MARK: Deleted and inserted again

    /// Its relationships end from both sides, saved or not, while those made since stay.
    @Test(arguments: [true, false], [true, false]) func aValueInsertedAgainStartsWithNoRelationships(isSaved: Bool, isTogether: Bool) throws {
        let (quill, fiction): (Tag, Tag) = (Tag(id: "quill"), Tag(id: "fiction"))
        let topic: Topic = Topic(id: 1)
        context.insert(topic)
        context.insert([Note(id: 1), Note(id: 2)], into: topic.notes)
        let ann: Author = Author(id: 1)
        context.insert(ann)
        context.insert(quill, into: ann.pen)
        let tag: Tag = Tag(id: "other")
        context.insert(tag)
        context.insert([quill], into: tag.like)
        if isSaved { try context.save() }
        context.delete(Topic.self, id: 1)
        context.delete(Author.self, id: 1)
        context.delete(Tag.self, id: "quill")
        let again: Topic = Topic(id: 1)
        if isTogether { context.insert([again]) } else { context.insert(again) }
        context.insert(Note(id: 2), into: again.notes)
        let later: Author = Author(id: 1)
        context.insert(later)
        context.insert(fiction, into: later.pen)
        context.insert(quill)
        for _ in 0..<2 {
            #expect(context.fetch(again.notes).map(\.id) == [2])
            // A value fetched before names the same property.
            #expect(context.fetch(topic.notes).map(\.id) == [2])
            #expect(context.fetchCount(Note.self, where: #Predicate { $0.topics.isEmpty }) == 1)
            let author: Author = try #require(context.fetch(Author.self, id: 1))
            #expect(context.fetch(author.pen)?.id == "fiction")
            let other: Tag = try #require(context.fetch(Tag.self, id: "other"))
            #expect(context.fetch(other.like).isEmpty)
            try context.save()
        }
        #expect(try relationships() == 2)
    }

    /// Each rule runs as if the deletion had been saved first.
    @Test func aValueInsertedAgainRunsItsRules() throws {
        let (ann, bob, a, c): (Author, Author, Book, Book) = (Author(id: 1), Author(id: 2), Book(id: "a"), Book(id: "c"))
        context.insert([ann, bob])
        context.insert([a, Book(id: "kept")], into: ann.books)
        context.insert(c, into: bob.books)
        context.insert(Chapter(), into: a.chapters)
        context.insert([Tag(id: "alone"), Tag(id: "shared")], into: a.tags)
        context.insert(Tag(id: "shared"), into: c.tags)
        try context.save()
        context.delete(Author.self, id: 1)
        let author: Author = Author(id: 1)
        context.insert(author)
        #expect(context.fetch(author.books).isEmpty)
        context.insert(Book(id: "kept"), into: author.books)
        try context.save()
        #expect(try ids(Author.self) == [1, 2])
        #expect(try ids(Book.self) == ["kept", "c"])
        #expect(try ids(Chapter.self).isEmpty)
        #expect(try ids(Tag.self) == ["shared"])
        #expect(try relationships() == 3)
    }

    /// A folder in itself, and in the one it holds.
    @Test func aRingInsertedAgainKeepsTheValue() throws {
        let (one, two): (Folder, Folder) = (Folder(id: 1), Folder(id: 2))
        context.insert([one, two])
        context.insert(two, into: one.folders)
        context.insert(one, into: two.folders)
        context.insert(Folder(id: 3))
        let three: Folder = try #require(context.fetch(Folder.self, id: 3))
        context.insert(three, into: three.folders)
        try context.save()
        for id: Int in [1, 3] {
            context.delete(Folder.self, id: id)
            context.insert(Folder(id: id))
        }
        try context.save()
        #expect(try ids(Folder.self) == [1, 3])
        #expect(try relationships() == 0)
    }

    @Test func rollbackTakesTheDeletionBack() throws {
        let author: Author = Author(id: 1)
        context.insert(author)
        context.insert([Book(id: "a")], into: author.books)
        try context.save()
        context.delete(Author.self, id: 1)
        context.insert(Author(id: 1))
        context.rollback()
        #expect(context.fetch(author.books).map(\.id) == ["a"])
        // An edit after it is an edit.
        context.insert(author)
        try context.save()
        #expect(context.fetch(author.books).map(\.id) == ["a"])
        #expect(try relationships() == 1)
    }

    /// Values deleted and inserted again in one save leave what they do with a save between, whatever is changed next.
    @Test(arguments: 1...20 as ClosedRange<UInt64>) func insertingAgainIsAsAfterASave(seed: UInt64) throws {
        var random: SeededGenerator = SeededGenerator(state: seed)
        let other: Database.Context = Database.Context(try Database())
        for step: Int in 0..<60 {
            var deleted: [(isAuthor: Bool, number: Int)] = []
            for _ in 0..<Int.random(in: 0...3, using: &random) { deleted.append((isAuthor: Bool.random(using: &random), number: Int.random(in: 0..<5, using: &random))) }
            var changes: [(kind: Int, author: Int, book: Int, tag: Int)] = []
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                // One cover at most: a cover let go of before any save had it is no orphan, and here a save may have.
                let kind: Int = Int.random(in: 0..<(changes.contains { $0.kind == 3 } ? 3 : 4), using: &random)
                changes.append((kind: kind, author: Int.random(in: 0..<5, using: &random), book: Int.random(in: 0..<5, using: &random), tag: Int.random(in: 0..<4, using: &random)))
            }
            for context: Database.Context in [context, other] {
                for (isAuthor, number): (Bool, Int) in deleted {
                    if isAuthor { context.delete(Author.self, id: number) } else { context.delete(Book.self, id: "b\(number)") }
                }
                if context === other { try context.save() }
                for (isAuthor, number): (Bool, Int) in deleted {
                    if isAuthor { context.insert(Author(id: number)) } else { context.insert(Book(id: "b\(number)")) }
                }
                for (kind, author, book, tag): (Int, Int, Int, Int) in changes {
                    let (author, book): (Author, Book) = (Author(id: author), Book(id: "b\(book)"))
                    context.insert(book)
                    switch kind {
                    case 0:
                        context.insert(author)
                        context.insert(book, into: author.books)
                    case 1: context.insert(Tag(id: "t\(tag)"), into: book.tags)
                    case 2: context.insert(Chapter(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(tag)))), into: book.chapters)
                    default: context.insert(Cover(id: tag), into: book.cover)
                    }
                }
                try context.save()
            }
            func seen(_ context: Database.Context) throws -> [Set<String>] {
                [Set(context.fetch(Author.self).map { "\($0.id)" }), Set(context.fetch(Book.self).map(\.id)), Set(context.fetch(Chapter.self).map { "\($0.id)" }),
                 Set(context.fetch(Tag.self).map(\.id)), Set(context.fetch(Cover.self).map { "\($0.id)" }), Set(context.fetch(Database.Relationship.self).map { "\($0.id)" })]
            }
            #expect(try seen(context) == seen(other), "step \(step)")
        }
    }

    /// Its book goes with the author at once, so inserted since it stays, as a new one with only what it is given since.
    @Test(arguments: 0..<5 as Range<Int>) func whatIsMadeAfterADeletionStays(way: Int) throws {
        let (author, gone, book): (Author, Book, Book) = (Author(id: 1), Book(id: "gone"), Book(id: "a"))
        context.insert(author)
        context.insert([gone, book], into: author.books)
        context.insert(Chapter(), into: gone.chapters)
        context.insert(Tag(id: "t"), into: book.tags)
        try context.save()
        context.delete(Author.self, id: 1)
        switch way {
        case 0:
            context.insert(book)
            context.insert(Author(id: 1))
        case 1:
            // Never put back, the author still leaves it.
            context.insert(book)
        case 2:
            context.insert(book)
            context.insert(Author(id: 1), into: book.author)
        case 3: context.insert(Author(id: 1), into: book.author)
        default:
            context.insert(book, into: author.books)
            context.insert(Author(id: 1))
        }
        #expect(context.fetch(book.author)?.id == (way >= 2 ? 1 : nil))
        // What a book refers to that is gone, and not inserted again, does not save.
        let isRelated: Bool = way == 2 || way == 4
        try context.save()
        #expect(context.fetch(book.author)?.id == (isRelated ? 1 : nil))
        #expect(try ids(Author.self) == (way == 1 ? [] : [1]))
        #expect(try ids(Book.self) == (way == 3 ? [] : ["a"]))
        #expect(try ids(Chapter.self).isEmpty)
        #expect(try ids(Tag.self).isEmpty)
        #expect(try relationships() == (isRelated ? 1 : 0))
    }

    /// What is given to a book that went with its author stays without it, and a book given to something is inserted again.
    @Test(arguments: [true, false], 0..<3 as Range<Int>) func whatIsRelatedAfterADeletionStartsOver(isBack: Bool, way: Int) throws {
        let (book, chapter, tag): (Book, Chapter, Tag) = (Book(id: "a"), Chapter(), Tag(id: "t"))
        let author: Author = Author(id: 1)
        context.insert(author)
        context.insert([Book(id: "gone")], into: author.books)
        context.insert(tag)
        context.insert(book, into: author.books)
        context.insert(chapter, into: book.chapters)
        try context.save()
        context.delete(Author.self, id: 1)
        switch way {
        case 0: context.insert(Chapter(), into: book.chapters)
        case 1: context.insert(chapter, into: book.chapters)
        default: context.insert(book, into: tag.books)
        }
        if isBack { context.insert(Author(id: 1)) }
        try context.save()
        #expect(try ids(Book.self) == (way == 2 ? ["a"] : []))
        #expect(try ids(Chapter.self).count == (way == 2 ? 0 : 1))
        #expect(try ids(Chapter.self).contains(chapter.id) == (way == 1))
        #expect(context.fetch(book.author) == nil)
        #expect(context.fetchCount(book.tags) == (way == 2 ? 1 : 0))
        #expect(try relationships() == (way == 2 ? 1 : 0))
    }

    /// So does an orphan, let go of with the value or by the app, but not one inserted before that.
    @Test(arguments: [true, false], [true, false]) func anOrphanInsertedSinceStays(isRemoved: Bool, isBefore: Bool) throws {
        let book: Book = Book(id: "a")
        context.insert(book)
        context.insert([Tag(id: "t")], into: book.tags)
        context.insert(Cover(id: 1), into: book.cover)
        try context.save()
        let insert: () -> Void = {
            context.insert(Tag(id: "t"))
            context.insert(Cover(id: 1))
        }
        if isBefore { insert() }
        if isRemoved {
            context.remove(Tag(id: "t"), from: book.tags)
            context.remove(Cover(id: 1), from: book.cover)
        } else {
            context.delete(Book.self, id: "a")
        }
        if !isBefore { insert() }
        if !isRemoved { context.insert(book) }
        try context.save()
        #expect(try ids(Tag.self) == (isBefore ? [] : ["t"]))
        #expect(try ids(Cover.self) == (isBefore ? [] : [1]))
        #expect(try relationships() == 0)
    }

    /// Deletions and changes in any order leave what they do with a save after each deletion, whether or not what was deleted comes back.
    @Test(arguments: 1...20 as ClosedRange<UInt64>) func aDeletionIsAsASavedOne(seed: UInt64) throws {
        var random: SeededGenerator = SeededGenerator(state: seed)
        let other: Database.Context = Database.Context(try Database())
        // Known to a context, so that their properties can be named without inserting them again.
        let known: Database.Context = Database.Context(try Database())
        let (authors, books): ([Author], [Book]) = ((0..<4).map { (id: Int) -> Author in Author(id: id) }, (0..<4).map { (id: Int) -> Book in Book(id: "b\(id)") })
        let chapters: [Chapter] = (0..<4).map { (id: UInt8) -> Chapter in Chapter(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, id))) }
        known.insert(authors)
        known.insert(books)
        for step: Int in 0..<40 {
            // Both start the same.
            for context: Database.Context in [context, other] {
                for author: Author in context.fetch(Author.self) { context.delete(Author.self, id: author.id) }
                for book: Book in context.fetch(Book.self) { context.delete(Book.self, id: book.id) }
                for chapter: Chapter in context.fetch(Chapter.self) { context.delete(Chapter.self, id: chapter.id) }
                for tag: Tag in context.fetch(Tag.self) { context.delete(Tag.self, id: tag.id) }
                try context.save()
            }
            let owners: [Int] = (0..<4).map { (_: Int) -> Int in Int.random(in: 0..<2, using: &random) }
            var changes: [(kind: Int, author: Int, book: Int, part: Int)] = []
            for _ in 0..<Int.random(in: 2...8, using: &random) {
                let kind: Int = Int.random(in: 0..<10, using: &random)
                changes.append((kind: kind, author: Int.random(in: 0..<3, using: &random), book: Int.random(in: 0..<4, using: &random), part: Int.random(in: 0..<4, using: &random)))
            }
            for context: Database.Context in [context, other] {
                context.insert(authors)
                for (index, book): (Int, Book) in books.enumerated() {
                    context.insert(book, into: authors[owners[index]].books)
                    context.insert(chapters[index], into: book.chapters)
                    context.insert(Tag(id: "t\(index / 2)"), into: book.tags)
                }
                try context.save()
                for (kind, author, book, part): (Int, Int, Int, Int) in changes {
                    switch kind {
                    case 0: context.delete(Author.self, id: author)
                    case 1, 2: context.delete(Book.self, id: books[book].id)
                    case 3: context.insert(authors[author])
                    case 4: context.insert(books[book])
                    case 5: context.insert(chapters[part])
                    case 6: context.insert(Tag(id: "t\(part)"))
                    case 7: context.insert(books[book], into: authors[author].books)
                    // What is related to a book that is gone waits for the app to insert it again, but only until a save.
                    case 8, 9: guard context.fetch(Book.self, id: books[book].id) != nil else { break }
                        if kind == 8 { context.insert(authors[author], into: books[book].author) } else { context.insert(chapters[part], into: books[book].chapters) }
                    default: break
                    }
                    if context === other, kind < 3 { try context.save() }
                }
                try context.save()
            }
            func seen(_ context: Database.Context) throws -> Set<String> {
                Set(context.fetch(Author.self).map { "author \($0.id)" } + context.fetch(Book.self).map(\.id) + context.fetch(Chapter.self).map { "chapter \($0.id.uuid.15)" } + context.fetch(Tag.self).map(\.id))
            }
            func related(_ context: Database.Context) throws -> Set<UUID> { Set(context.fetch(Database.Relationship.self).map(\.id)) }
            #expect(try seen(context) == seen(other), "step \(step), owners \(owners), \(changes)")
            #expect(try related(context) == related(other), "step \(step), owners \(owners), \(changes)")
        }
    }

    // MARK: At random

    /// Authors, books, chapters, tags and covers changed at random, several changes a save, against a plain model.
    @Test(arguments: 1...20 as ClosedRange<UInt64>) func rulesAgreeWithAModel(seed: UInt64) throws {
        var random: SeededGenerator = SeededGenerator(state: seed)
        var authors: Set<Int> = [], books: Set<String> = [], tags: Set<String> = []
        var authorOf: [String: Int] = [:]
        var tagged: Set<[String]> = []
        var saved: Set<[String]> = []
        for step: Int in 0..<300 {
            let author: Int = Int.random(in: 0..<4, using: &random)
            let book: String = "b\(Int.random(in: 0..<6, using: &random))"
            let tag: String = "t\(Int.random(in: 0..<5, using: &random))"
            switch Int.random(in: 0..<12, using: &random) {
            case 0..<3:
                let value: Author = Author(id: author)
                context.insert(value)
                context.insert(Book(id: book), into: value.books)
                authors.insert(author); books.insert(book); authorOf[book] = author
            case 3..<6:
                let value: Book = Book(id: book)
                context.insert(value)
                context.insert(Tag(id: tag), into: value.tags)
                books.insert(book); tags.insert(tag); tagged.insert([book, tag])
            case 6:
                guard let value: Book = context.fetch(Book.self, id: book) else { continue }
                context.remove(Tag(id: tag), from: value.tags)
                tagged.remove([book, tag])
            case 7:
                guard let value: Author = context.fetch(Author.self, id: author) else { continue }
                context.remove(Book(id: book), from: value.books)
                if authorOf[book] == author { authorOf[book] = nil }
            default:
                // The save, with a deletion before some, as one made earlier hides what a relationship then finds.
                var gone: Set<String> = []
                if Bool.random(using: &random) {
                    context.delete(Author.self, id: author)
                    authors.remove(author)
                    for (book, owner): (String, Int) in authorOf where owner == author { gone.insert(book) }
                }
                if Int.random(in: 0..<4, using: &random) == 0 {
                    context.delete(Book.self, id: book)
                    gone.insert(book)
                }
                try context.save()
                books.subtract(gone)
                for book: String in gone { authorOf[book] = nil }
                let left: Set<[String]> = tagged.filter { (pair: [String]) -> Bool in !gone.contains(pair[0]) }
                // Let go of by this save: a relationship saved before, or one of a deleted book.
                for pair: [String] in saved.union(tagged).subtracting(left) where saved.contains(pair) || gone.contains(pair[0]) {
                    if !left.contains(where: { $0[1] == pair[1] }) { tags.remove(pair[1]) }
                }
                tagged = left
                saved = left
                #expect(try ids(Author.self) == authors, "step \(step)")
                #expect(try ids(Book.self) == books, "step \(step)")
                #expect(try ids(Tag.self) == tags, "step \(step)")
                #expect(try relationships() == authorOf.count + tagged.count, "step \(step)")
                guard try ids(Tag.self) == tags, try ids(Book.self) == books else { return }
            }
        }
    }
}
