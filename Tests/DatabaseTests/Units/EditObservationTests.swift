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
