@testable import Database
import Foundation
import Observation
import Testing

/// Who is told of a change before any save, in the context it was made in: of an edit, what read that value by its id, through a
/// relationship or in a list, and of a value or relationship more or less, counts too. ``LiveListTests`` has more of lists.
@MainActor @Suite struct EditObservationTests {
    typealias Watch = MainContextTests.Watch
    typealias Author = DeleteRuleTests.Author
    typealias Book = DeleteRuleTests.Book
    typealias Chapter = DeleteRuleTests.Chapter

    let database: Database
    let context: Database.Context

    init() throws {
        database = try Database()
        context = database.mainContext
        context.insert([Note(id: "n1", title: "Title"), Note(id: "n2", title: "Other")])
        try context.save()
    }

    private func watch(_ id: String, in context: Database.Context? = nil) throws -> Watch {
        let context: Database.Context = context ?? self.context
        return try Watch { _ = context.fetch(Note.self, id: id) }
    }

    @Test func eachEditTellsWhatReadTheValueByItsID() throws {
        let edits: [(Database.Context) -> Void] = [
            { (context: Database.Context) -> Void in context.insert(Note(id: "n1", title: "One")) },
            { (context: Database.Context) -> Void in context.insert([Note(id: "n3", title: "Three"), Note(id: "n1", title: "Many")]) },
            { (context: Database.Context) -> Void in context.delete(Note.self, id: "n1") },
            // Shown as nil now, and then made anew.
            { (context: Database.Context) -> Void in context.insert(Note(id: "n1", title: "Again")) },
        ]
        for edit: (Database.Context) -> Void in edits {
            let reads: [Watch] = [
                try watch("n1"),
                try Watch { _ = context.fetch(Note.self, id: "n1", including: []) },
            ]
            edit(context)
            #expect(reads.allSatisfy { (read: Watch) -> Bool in read.isTold })
        }
        #expect(context.fetch(Note.self, id: "n1")?.title == "Again")
    }

    @Test func nothingElseIsTold() throws {
        let background: Database.Context = Database.Context(database)
        // Another type's value of the same id, which is one more value.
        context.insert(DeleteRuleTests.Tag(id: "n1"))
        let reads: [Watch] = [
            try watch("n1", in: background),
            try watch("n2"),
            try Watch { _ = context.fetch(DeleteRuleTests.Tag.self, id: "n1") },
            try Watch { _ = context.fetch(DeleteRuleTests.Tag.self) },
            try Watch { _ = context.fetchCount(Note.self) },
            try Watch { _ = context.failure(of: Note.self, id: "n2") },
            try Watch { _ = context.failures(of: Note.self) },
            // There were some already.
            try Watch { _ = context.hasChanges },
        ]
        context.insert(Note(id: "n1", title: "Edited"))
        context.insert(Note(id: "n1", title: "Edited again"))
        #expect(!reads.contains { (read: Watch) -> Bool in read.isTold })
        // An edit in another context tells what read there, and not here.
        let here: Watch = try watch("n1")
        background.insert(Note(id: "n1", title: "Elsewhere"))
        #expect(reads[0].isTold && !here.isTold)
    }

    /// As a page of many does, which once crashed in an app built for release alone. `Tests/README.md` says how to run it as one.
    @Test func aViewReadsManyValuesAndLists() throws {
        let page: Watch = try Watch {
            for index: Int in 0..<100 {
                _ = context.fetch(Note.self, id: "n\(index)")
                _ = context.fetch(Note.self, limit: index + 1)
            }
        }
        #expect(!page.isTold)
        context.insert(Note(id: "n1", title: "Edited"))
        #expect(page.isTold)
    }

    /// Of a value more or less, however it came to be a draft, and a list of an edit too.
    @Test func listsAndCountsAreToldOfNewAndDeletedValues() throws {
        let edits: [(edit: () -> Void, isTold: Bool)] = [
            ({ () -> Void in context.insert(Note(id: "n1", title: "Edited")) }, false),
            ({ () -> Void in context.insert(Note(id: "n1", title: "Edited again")) }, false),
            ({ () -> Void in context.insert([Note(id: "n1", title: "Many"), Note(id: "n2", title: "Many")]) }, false),
            ({ () -> Void in context.insert(Note(id: "n3", title: "New")) }, true),
            ({ () -> Void in context.insert(Note(id: "n3", title: "Edited")) }, false),
            // Saved, a draft and new.
            ({ () -> Void in context.delete(Note.self, id: "n2") }, true),
            ({ () -> Void in context.delete(Note.self, id: "n3") }, true),
            ({ () -> Void in context.insert(Note(id: "n2", title: "Again")) }, true),
            ({ () -> Void in context.insert(Note(id: "n2", title: "Edited")) }, false),
            ({ () -> Void in context.insert([Note(id: "n1", title: "Many"), Note(id: "n3", title: "Again")]) }, true),
        ]
        for (index, step): (Int, (edit: () -> Void, isTold: Bool)) in edits.enumerated() {
            let list: Watch = try Watch { _ = context.fetch(Note.self) }
            let count: Watch = try Watch { _ = context.fetchCount(Note.self) }
            step.edit()
            #expect(list.isTold && count.isTold == step.isTold, "Edit \(index)")
        }
    }

    @Test func hasChangesIsToldAsItTurnsTrue() throws {
        let edits: [() -> Void] = [
            { () -> Void in context.insert(Note(id: "n1", title: "Edited")) },
            { () -> Void in context.insert([Note(id: "n1", title: "Edited")]) },
            { () -> Void in context.delete(Note.self, id: "n1") },
            { () -> Void in
                let author: Author = Author(id: 1)
                context.insert(author)
                context.insert(Book(id: "Emma"), into: author.books)
            },
        ]
        for edit: () -> Void in edits {
            let first: Watch = try Watch { _ = context.hasChanges }
            edit()
            #expect(first.isTold && context.hasChanges)
            let next: Watch = try Watch { _ = context.hasChanges }
            edit()
            #expect(!next.isTold)
            context.rollback()
            #expect(next.isTold && !context.hasChanges)
        }
    }

    /// The failure is on the draft from then on, so who shows it is told, and nothing was saved to tell of.
    @Test func aSaveThatFailsTellsEveryRead() throws {
        context.insert(Note(id: "n1", title: "Edited"))
        // A body the app cannot read, so the edit does not merge with it.
        try Inbox.receive(#"{"id":"n1","title":"Title","body":"","likes":0}"#, #"{"id":"n1","title":"Title","body":5,"likes":0}"#, id: "n1", in: database)
        let reads: [Watch] = [
            try Watch { _ = context.failure(of: Note.self, id: "n1") },
            try Watch { _ = context.failures(of: Note.self) },
        ]
        #expect(throws: Database.Failure.schemaMismatch) { try context.save() }
        #expect(reads.allSatisfy { (read: Watch) -> Bool in read.isTold })
        #expect(context.failures(of: Note.self) == ["n1": .schemaMismatch])
    }

    /// A row the app cannot read is in no list, so the app's answer to it adds one.
    @Test func anAnswerToAnUnreadableValueIsOneMore() throws {
        try Inbox.receive(#"{"id":"n9","title":7}"#, id: "n9", in: database)
        let list: Watch = try Watch { #expect(context.fetch(Note.self).count == 2) }
        context.insert(Note(id: "n9", title: "Readable"))
        #expect(list.isTold && context.fetch(Note.self).count == 3)
    }

    /// Neither knows whose it is until the value is inserted.
    @Test func relationshipsOfAValueNotInsertedYetAreToldAsItIs() throws {
        let book: Book = Book(id: "Emma")
        let reads: [Watch] = [
            try Watch { _ = context.fetch(book.author) },
            try Watch { _ = context.fetch(book.tags) },
            try Watch { _ = context.fetchCount(book.tags) },
        ]
        context.insert(book)
        #expect(reads.allSatisfy { (read: Watch) -> Bool in read.isTold })
    }

    /// What is fetched through a relationship follows the values it shows and which they are, and a count of them only how many.
    @Test func relationshipFetchesAreTold() throws {
        let book: Book = Book(id: "Emma")
        let jane: Author = Author(id: 1)
        context.insert(book)
        context.insert(jane)
        let edits: [(edit: () -> Void, isAuthorTold: Bool, areBooksTold: Bool, isCountTold: Bool)] = [
            ({ () -> Void in context.insert(book, into: jane.books) }, true, true, true),
            // Related already.
            ({ () -> Void in context.insert(book) }, true, true, false),
            ({ () -> Void in context.insert(jane) }, true, true, false),
            ({ () -> Void in context.insert(Book(id: "Persuasion")) }, false, false, true),
            ({ () -> Void in context.insert(Book(id: "Persuasion"), into: jane.books) }, true, true, true),
            ({ () -> Void in context.insert(Author(id: 2), into: book.author) }, true, true, true),
            ({ () -> Void in context.remove(book, from: jane.books) }, false, false, false),
            ({ () -> Void in context.delete(Book.self, id: "Persuasion") }, false, true, true),
        ]
        for (index, step): (Int, (edit: () -> Void, isAuthorTold: Bool, areBooksTold: Bool, isCountTold: Bool)) in edits.enumerated() {
            let author: Watch = try Watch { _ = context.fetch(book.author) }
            let books: Watch = try Watch { _ = context.fetch(jane.books) }
            let count: Watch = try Watch { _ = context.fetchCount(jane.books) }
            step.edit()
            #expect(author.isTold == step.isAuthorTold, "Edit \(index)")
            #expect(books.isTold == step.areBooksTold, "Edit \(index)")
            #expect(count.isTold == step.isCountTold, "Edit \(index)")
        }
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

    /// A list is told of an edit of a value its own come with, and without those only of its own.
    @Test func aListIncludingOthersIsToldOfTheirEdits() throws {
        let book: Book = Book(id: "Emma")
        let jane: Author = Author(id: 1)
        context.insert(book)
        context.insert(jane, into: book.author)
        for edit: () -> Void in [{ () -> Void in context.insert(jane) }, { () -> Void in context.remove(jane, from: book.author) }] {
            let list: Watch = try Watch { _ = context.fetch(Book.self, including: \.author) }
            edit()
            #expect(list.isTold)
        }
        let list: Watch = try Watch { _ = context.fetch(Book.self) }
        context.insert(jane)
        #expect(!list.isTold)
    }

    @Test func aRollbackTellsEveryRead() throws {
        context.insert(Note(id: "n1", title: "Edited"))
        let reads: [Watch] = [try watch("n1"), try Watch { _ = context.fetch(Note.self) }, try Watch { _ = context.hasChanges }]
        context.rollback()
        #expect(reads.allSatisfy { (read: Watch) -> Bool in read.isTold })
        #expect(context.fetch(Note.self, id: "n1")?.title == "Title")
    }

    /// A count through another is told of a new value there, and of another one on the way.
    @Test func aCountThroughAnotherIsToldOfBoth() throws {
        let (book, jane): (Book, Author) = (Book(id: "Emma"), Author(id: 1))
        context.insert(book)
        context.insert(jane, into: book.author)
        let added: Watch = try Watch { _ = context.fetchCount(book.author?.books) }
        context.insert(Book(id: "Persuasion"), into: jane.books)
        #expect(added.isTold && context.fetchCount(book.author?.books) == 2)
        let moved: Watch = try Watch { _ = context.fetchCount(book.author?.books) }
        context.insert(Author(id: 2), into: book.author)
        #expect(moved.isTold && context.fetchCount(book.author?.books) == 1)
    }

    /// A view is told of what changes once its `body` ends, so an edit another thread makes while it runs is told of again after it.
    @Test(arguments: [true, false]) func anEditOnAnotherThreadDuringAReadIsTold(isMain: Bool) async throws {
        let edits: [@Sendable (Database.Context) -> Void] = [
            { (context: Database.Context) -> Void in context.insert(Note(id: "n1", title: "Edited")) },
            { (context: Database.Context) -> Void in context.rollback() },
            { (context: Database.Context) -> Void in context.delete(Note.self, id: "n1") },
        ]
        let reads: [(Database.Context) -> Void] = [
            { (context: Database.Context) -> Void in _ = context.fetch(Note.self, id: "n1") },
            { (context: Database.Context) -> Void in _ = context.fetch(Note.self, sortedBy: [SortDescriptor(\.title)]) },
            { (context: Database.Context) -> Void in _ = context.fetchCount(Note.self, where: #Predicate { $0.title == "Title" }) },
            { (context: Database.Context) -> Void in _ = context.hasChanges },
        ]
        let context: Database.Context = isMain ? context : Database.Context(database)
        for read: (Database.Context) -> Void in reads {
            for edit: @Sendable (Database.Context) -> Void in edits {
                let watch: Watch = try Watch {
                    read(context)
                    let edited: DispatchSemaphore = DispatchSemaphore(value: 0)
                    Thread.detachNewThread {
                        edit(context)
                        edited.signal()
                    }
                    edited.wait()
                }
                #expect(!watch.isTold)
                await MainContextTests().turn()
                #expect(watch.isTold)
            }
            context.rollback()
        }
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
