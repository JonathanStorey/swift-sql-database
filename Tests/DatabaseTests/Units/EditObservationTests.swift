@testable import Database
import Foundation
import Observation
import Testing

/// Who is told of an edit before any save: only what read that value by its id, in the context it was made in.
@MainActor @Suite struct EditObservationTests {
    typealias Watch = MainContextTests.Watch
    typealias Author = DeleteRuleTests.Author
    typealias Book = DeleteRuleTests.Book
    typealias Chapter = DeleteRuleTests.Chapter

    let database: Database
    let context: Database.Context
    /// An id whose observers share no registrar with those of "n1".
    let other: String = (0...).lazy.map { (index: Int) -> String in "other \(index)" }.first { (id: String) -> Bool in (id.hashValue ^ "n1".hashValue) & 255 != 0 }!

    init() throws {
        database = try Database()
        context = database.mainContext
        context.insert([Note(id: "n1", title: "Title"), Note(id: other, title: "Other")])
        try context.save()
    }

    private func watch(_ id: String, in context: Database.Context? = nil) throws -> Watch {
        let context: Database.Context = context ?? self.context
        return try Watch { _ = context.fetch(Note.self, id: id) }
    }

    @Test func eachEditTellsWhatReadTheValueByItsID() throws {
        let edits: [(Database.Context) -> Void] = [
            { (context: Database.Context) -> Void in context.insert(Note(id: "n1", title: "One")) },
            { (context: Database.Context) -> Void in context.insert([Note(id: "n2", title: "Two"), Note(id: "n1", title: "Many")]) },
            { (context: Database.Context) -> Void in context.delete(Note.self, id: "n1") },
            // Shown as nil now, and then made anew.
            { (context: Database.Context) -> Void in context.insert(Note(id: "n1", title: "Again")) },
        ]
        for edit: (Database.Context) -> Void in edits {
            let reads: [Watch] = [
                try watch("n1"),
                try Watch { _ = context.fetch(Note.self, id: "n1", including: []) },
                try Watch { _ = context.failure(of: Note.self, id: "n1") },
            ]
            edit(context)
            #expect(reads.allSatisfy { (read: Watch) -> Bool in read.isTold })
        }
        #expect(context.fetch(Note.self, id: "n1")?.title == "Again")
    }

    @Test func nothingElseIsTold() throws {
        let background: Database.Context = Database.Context(database)
        let reads: [Watch] = [
            try watch(other),
            try watch("n1", in: background),
            try Watch { _ = context.fetch(Note.self) },
            try Watch { _ = context.fetchCount(Note.self) },
            try Watch { _ = context.failures(of: Note.self) },
        ]
        context.insert(Note(id: "n1", title: "Edited"))
        context.delete(Note.self, id: "n1")
        #expect(!reads.contains { (read: Watch) -> Bool in read.isTold })
        // An edit in another context tells what read there, and not here.
        let here: Watch = try watch("n1")
        background.insert(Note(id: "n1", title: "Elsewhere"))
        #expect(reads[1].isTold && !here.isTold)
    }

    @Test func aValueThatDoesNotExistYetIsToldOfItsInsert() throws {
        let missing: Watch = try watch("new")
        context.insert(Note(id: "new", title: "New"))
        #expect(missing.isTold)
    }

    @Test func aDeletionTellsOfAllItsRulesDelete() throws {
        let author: Author = Author(id: 1)
        let book: Book = Book(id: "Emma")
        let chapter: Chapter = Chapter()
        context.insert(author)
        context.insert(book, into: author.books)
        context.insert(chapter, into: book.chapters)
        let reads: [Watch] = [
            try Watch { _ = context.fetch(Author.self, id: 1) },
            try Watch { _ = context.fetch(Book.self, id: "Emma") },
            try Watch { _ = context.fetch(Chapter.self, id: chapter.id) },
        ]
        context.delete(Author.self, id: 1)
        #expect(reads.allSatisfy { (read: Watch) -> Bool in read.isTold })
        #expect(context.fetch(Chapter.self, id: chapter.id) == nil)
    }

    @Test func aValueInsertedIntoARelationshipIsTold() throws {
        let author: Author = Author(id: 1)
        context.insert(author)
        let one: Watch = try Watch { _ = context.fetch(Book.self, id: "Emma") }
        context.insert(Book(id: "Emma"), into: author.books)
        #expect(one.isTold)
        let several: Watch = try Watch { _ = context.fetch(Book.self, id: "Emma") }
        context.insert([Book(id: "Persuasion"), Book(id: "Emma")], into: author.books)
        #expect(several.isTold)
    }

    /// Each edit tells a book fetched with its author and tags, whether it changes one of those or which they are, from either side.
    @Test func aValueIsToldOfEditsOfAllItIncludes() throws {
        typealias Tag = DeleteRuleTests.Tag
        let book: Book = Book(id: "Emma")
        let jane: Author = Author(id: 1)
        let anne: Author = Author(id: 2)
        let old: Tag = Tag(id: "old")
        let new: Tag = Tag(id: "new")
        context.insert(book)
        context.insert([jane, anne])
        context.insert(jane, into: book.author)
        context.insert(old, into: book.tags)
        try context.save()
        /// The author's id and those of the tags.
        func fetch() -> (author: Int?, tags: [String]) {
            let book: Book? = context.fetch(Book.self, id: "Emma", including: \.author, \.tags)
            return (author: book?.author?.id, tags: book?.tags.map(\.id) ?? [])
        }
        let edits: [(edit: () -> Void, author: Int?, tags: [String])] = [
            ({ () -> Void in context.insert(jane) }, 1, ["old"]),
            ({ () -> Void in context.insert(old) }, 1, ["old"]),
            ({ () -> Void in context.insert(book) }, 1, ["old"]),
            ({ () -> Void in context.insert(anne, into: book.author) }, 2, ["old"]),
            ({ () -> Void in context.insert(book, into: jane.books) }, 1, ["old"]),
            ({ () -> Void in context.remove(book, from: jane.books) }, nil, ["old"]),
            ({ () -> Void in context.insert(new, into: book.tags) }, nil, ["old", "new"]),
            ({ () -> Void in context.remove(old, from: book.tags) }, nil, ["new"]),
            ({ () -> Void in context.delete(Tag.self, id: "new") }, nil, []),
            ({ () -> Void in context.insert([old, new], into: book.tags) }, nil, ["old", "new"]),
            ({ () -> Void in context.removeAll(from: book.tags) }, nil, []),
        ]
        for (index, step): (Int, (edit: () -> Void, author: Int?, tags: [String])) in edits.enumerated() {
            let read: Watch = try Watch { _ = fetch() }
            step.edit()
            #expect(read.isTold, "Edit \(index)")
            let found: (author: Int?, tags: [String]) = fetch()
            #expect(found.author == step.author && found.tags == step.tags, "Edit \(index)")
        }
    }

    /// An author fetched with its books is told as it loses one, whichever way that happens.
    @Test func bothEndsOfAMovedRelationshipAreTold() throws {
        let book: Book = Book(id: "Emma")
        let jane: Author = Author(id: 1)
        let anne: Author = Author(id: 2)
        context.insert(book)
        context.insert([jane, anne])
        let moves: [() -> Void] = [
            { () -> Void in context.insert(anne, into: book.author) },
            { () -> Void in context.insert(book, into: anne.books) },
            { () -> Void in context.remove(jane, from: book.author) },
            { () -> Void in context.removeAll(from: jane.books) },
        ]
        for (index, move): (Int, () -> Void) in moves.enumerated() {
            context.insert(jane, into: book.author)
            let loses: Watch = try Watch { _ = context.fetch(Author.self, id: 1, including: \.books) }
            move()
            #expect(loses.isTold, "Move \(index)")
            #expect(context.fetch(Author.self, id: 1, including: \.books)?.books.isEmpty == true, "Move \(index)")
        }
    }

    /// As a list of them does not follow edits of its own values, it follows none of those they come with.
    @Test func aListIncludingOthersWaitsForASave() async throws {
        let book: Book = Book(id: "Emma")
        let jane: Author = Author(id: 1)
        context.insert(book)
        context.insert(jane, into: book.author)
        // The save that made the suite's notes is told before anything is read.
        await MainContextTests().turn()
        let list: Watch = try Watch { _ = context.fetch(Book.self, including: \.author) }
        context.insert(jane)
        context.insert(Author(id: 2), into: book.author)
        #expect(!list.isTold)
        try context.save()
        await MainContextTests().turn()
        #expect(list.isTold)
    }

    @Test func aRollbackTellsEveryRead() throws {
        context.insert(Note(id: "n1", title: "Edited"))
        let reads: [Watch] = [try watch("n1"), try Watch { _ = context.fetch(Note.self) }, try Watch { _ = context.hasChanges }]
        context.rollback()
        #expect(reads.allSatisfy { (read: Watch) -> Bool in read.isTold })
        #expect(context.fetch(Note.self, id: "n1")?.title == "Title")
    }

    /// One told may read at once, on the same thread, so nothing is told while the drafts are held.
    @Test func oneToldMayReadAtOnce() throws {
        nonisolated(unsafe) var titles: [String?] = []
        let context: Database.Context = context
        let edits: [() -> Void] = [
            { () -> Void in context.insert(Note(id: "n1", title: "Edited")) },
            { () -> Void in context.insert([Note(id: "n1", title: "Many")]) },
            { () -> Void in context.delete(Note.self, id: "n1") },
            { () -> Void in context.rollback() },
        ]
        for edit: () -> Void in edits {
            withObservationTracking { _ = context.fetch(Note.self, id: "n1") } onChange: { titles.append(context.fetch(Note.self, id: "n1")?.title) }
            edit()
        }
        #expect(titles == ["Edited", "Many", nil, "Title"])
    }
}
