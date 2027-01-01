@testable import Database
import Foundation
import Synchronization
import Testing

/// Who is told of a save, a sync and a rollback, in every context: what reads a value that changed, and no other.
@MainActor @Suite struct SaveObservationTests {
    typealias Watch = MainContextTests.Watch
    typealias Author = LiveListTests.Author
    typealias Book = LiveListTests.Book
    typealias Tag = LiveListTests.Tag

    let database: Database
    let context: Database.Context
    /// Another that a view reads, such as an edit sheet's.
    let sheet: Database.Context

    init() async throws {
        database = try Database()
        context = database.mainContext
        sheet = Database.Context(database)
        context.insert([Note(id: "n1", title: "One"), Note(id: "n2", title: "Two")])
        context.insert(Tag(id: "x"))
        try await context.save()
        await turn()
    }

    private func turn() async { await MainContextTests().turn() }

    /// What reads the first note, and what reads others.
    private func watches(in context: Database.Context) throws -> (first: [Watch], others: [Watch]) {
        // Kept from their second fetch on.
        for _: Int in 0..<2 { _ = (context.fetch(Note.self, where: #Predicate { $0.title == "Two" }), context.fetch(Note.self, sortedBy: [SortDescriptor(\.id)])) }
        return (first: [try Watch { _ = context.fetch(Note.self, id: "n1") }, try Watch { _ = context.fetch(Note.self, sortedBy: [SortDescriptor(\.id)]) }],
                others: [try Watch { _ = context.fetch(Note.self, id: "n2") }, try Watch { _ = context.fetch(Note.self, where: #Predicate { $0.title == "Two" }) }, try Watch { _ = context.fetchCount(Note.self) },
                         try Watch { _ = context.fetch(Tag.self) }, try Watch { _ = context.fetch(Tag.self, id: "x") }, try Watch { _ = context.failures(of: Note.self) }])
    }

    /// Views show the edits already, so only whether anything waits is news.
    @Test func aContextsOwnSaveTellsOnlyThatNothingWaits() async throws {
        for context: Database.Context in [context, sheet] {
            context.insert(Note(id: "n1", title: "Edited \(context === sheet)"))
            // On Linux the main actor is not on the main thread, so an edit is told of twice.
            await turn()
            let (first, others): ([Watch], [Watch]) = try watches(in: context)
            let hasChanges: Watch = try Watch { _ = context.hasChanges }
            try await context.save()
            #expect(hasChanges.isTold && !context.hasChanges)
            await turn()
            #expect(!(first + others).contains { (watch: Watch) -> Bool in watch.isTold })
        }
    }

    @Test func aSaveElsewhereTellsWhatReadsTheValue() async throws {
        let other: Database.Context = Database.Context(database)
        for (index, context): (Int, Database.Context) in [context, sheet].enumerated() {
            let (first, others): ([Watch], [Watch]) = try watches(in: context)
            other.insert(Note(id: "n1", title: "Elsewhere \(index)"))
            try await other.save()
            await turn()
            #expect(first.allSatisfy { (watch: Watch) -> Bool in watch.isTold })
            #expect(!others.contains { (watch: Watch) -> Bool in watch.isTold })
            #expect(context.fetch(Note.self, id: "n1")?.title == "Elsewhere \(index)")
        }
    }

    @Test func aSaveTellsWhatItMergedIn() async throws {
        context.insert(Note(id: "n1", title: "One", body: "Mine"))
        sheet.insert(Note(id: "n1", title: "Elsewhere"))
        let (first, others): ([Watch], [Watch]) = try watches(in: sheet)
        try await context.save()
        // Its draft holds still, though it is told, until its save merges.
        await turn()
        #expect(sheet.fetch(Note.self, id: "n1") == Note(id: "n1", title: "Elsewhere"))
        let merging: Watch = try Watch { _ = sheet.fetch(Note.self, id: "n1") }
        try await sheet.save()
        #expect(merging.isTold && first[0].isTold)
        #expect(sheet.fetch(Note.self, id: "n1") == Note(id: "n1", title: "Elsewhere", body: "Mine"))
        #expect(!others.contains { (watch: Watch) -> Bool in watch.isTold })
    }

    @Test func aRollbackTellsWhatItPutBack() throws {
        context.insert(Note(id: "n1", title: "Edited"))
        let (first, others): ([Watch], [Watch]) = try watches(in: context)
        let hasChanges: Watch = try Watch { _ = context.hasChanges }
        context.rollback()
        #expect((first + [hasChanges]).allSatisfy { (watch: Watch) -> Bool in watch.isTold })
        // All but the count, the third: a rollback does not read whether the container still has the value.
        #expect(others.map(\.isTold) == [false, false, true, false, false, false])
    }

    /// An edit keeps a value that another context has since deleted, until it is taken back.
    @Test func aRollbackTellsOfAValueDeletedMeanwhile() async throws {
        sheet.insert(Note(id: "n2", title: "Edited"))
        context.delete(Note.self, id: "n2")
        try await context.save()
        await turn()
        let count: Watch = try Watch { #expect(sheet.fetchCount(Note.self) == 2) }
        sheet.rollback()
        #expect(count.isTold && sheet.fetchCount(Note.self) == 1)
    }

    /// Another context saves the same edit, which the server refuses: the draft here is dropped, and what it hid shows.
    @Test func aDroppedDraftTellsWhyTheSavedValueIsStuck() async throws {
        context.insert(Note(id: "n1", title: "Same"))
        let watches: [Watch] = [try Watch { _ = context.failure(of: Note.self, id: "n1") }, try Watch { _ = context.failures(of: Note.self) }]
        sheet.insert(Note(id: "n1", title: "Same"))
        try await sheet.save()
        try refuse()
        await turn()
        #expect(!context.hasChanges && context.failure(of: Note.self, id: "n1") == .permissionDenied)
        #expect(watches.allSatisfy { (watch: Watch) -> Bool in watch.isTold })
    }

    /// The same value again answers a refusal, and still waits to be saved after another context saves.
    @Test func anAnswerThatChangesNothingOutlastsAnothersSave() async throws {
        context.insert(Note(id: "n1", title: "Refused"))
        try await context.save()
        try refuse()
        await turn()
        context.insert(Note(id: "n1", title: "Refused"))
        await turn()
        let watches: [Watch] = [try Watch { #expect(context.failure(of: Note.self, id: "n1") == nil) }, try Watch { _ = context.failures(of: Note.self) }]
        sheet.insert(Tag(id: "y"))
        try await sheet.save()
        await turn()
        #expect(context.failure(of: Note.self, id: "n1") == nil && context.hasChanges)
        #expect(!watches.contains { (watch: Watch) -> Bool in watch.isTold })
    }

    /// A value the type cannot read does not count, and a count is told as one comes to be so, or no longer is.
    @Test func aCountIsToldOfAValueTheAppCannotRead() async throws {
        for (rank, title, count): (Int, String, Int) in [(1, "\"a\"", 0), (9, "5", 0), (1, "5", 0), (9, "\"a\"", 1), (9, "5", 0), (9, "\"a\"", 1), (1, "\"a\"", 0)] {
            for _: Int in 0..<2 { _ = context.fetchCount(Book.self, where: #Predicate { $0.rank == 9 }) }
            let watch: Watch = try Watch { _ = context.fetchCount(Book.self, where: #Predicate { $0.rank == 9 }) }
            let before: Int = context.fetchCount(Book.self, where: #Predicate { $0.rank == 9 })
            let inbox: Inbox = Inbox(database)
            inbox.insert(json: #"{"id":1,"title":\#(title),"body":"","rank":\#(rank),"isDone":false,"level":"low"}"#, id: "1", tag: Data([1]), type: Database.tableName(for: Book.self))
            try inbox.save()
            await turn()
            #expect(context.fetchCount(Book.self, where: #Predicate { $0.rank == 9 }) == count)
            #expect(watch.isTold || before == count)
        }
    }

    /// The server refuses the first note as it was saved.
    private func refuse() throws {
        let inbox: Inbox = Inbox(database)
        for (type, row): (String, Database.Row) in try database.fetchPending() where type == "Note" && row.id == "n1" { try inbox.insert(.permissionDenied, for: row, type: type) }
        try inbox.save()
    }

    /// A save that failed left its reason on the draft, and it is gone once a save succeeds, though the value shown stays.
    @Test func aFailureEndsWithTheSaveThatSucceeds() async throws {
        func send(_ id: String) throws {
            let inbox: Inbox = Inbox(database)
            inbox.insert(json: #"{"id":"\#(id)","title":"Theirs","body":"","likes":0}"#, id: "n1", tag: Data(id.utf8), type: "Note")
            try inbox.save()
        }
        try await context.save()
        sheet.insert(Note(id: "n1", title: "Mine"))
        // One that names another record, and then the right one.
        try send("other")
        #expect(throws: Database.Failure.schemaMismatch) { try sheet.save() }
        try send("n1")
        await turn()
        let watches: [Watch] = [try Watch { #expect(sheet.failure(of: Note.self, id: "n1") == .schemaMismatch) }, try Watch { _ = sheet.failures(of: Note.self) }]
        try await sheet.save()
        #expect(sheet.failure(of: Note.self, id: "n1") == nil && sheet.fetch(Note.self, id: "n1")?.title == "Mine")
        #expect(watches.allSatisfy { (watch: Watch) -> Bool in watch.isTold })
    }

    /// Nothing waits once a value is as it was saved.
    @Test func whatIsTypedBackIsNoChange() throws {
        context.insert(Note(id: "n1", title: "One"))
        #expect(!context.hasChanges)
        context.insert(Note(id: "n1", title: "One!"))
        let hasChanges: Watch = try Watch { _ = context.hasChanges }
        context.insert(Note(id: "n1", title: "One"))
        #expect(hasChanges.isTold && !context.hasChanges)
        context.delete(Note.self, id: "n1")
        context.insert(Note(id: "n1", title: "One"))
        #expect(!context.hasChanges && context.fetchCount(Note.self) == 2)
        // Beside another draft, that one stays.
        context.insert(Note(id: "n2", title: "Two!"))
        context.insert(Note(id: "n1", title: "One!"))
        context.insert(Note(id: "n1", title: "One"))
        #expect(context.hasChanges && context.fetch(Note.self, id: "n2")?.title == "Two!")
    }

    /// A refused value or deletion is sent again once the app saves it again, as it is, and is stuck no longer.
    @Test func whatIsRefusedIsSentAgainAsItIs() async throws {
        let answers: [() -> Void] = [
            { () -> Void in context.insert(Note(id: "n1", title: "One")) },
            // The same answer twice, and one typed and taken back, are the same answer.
            { () -> Void in for _: Int in 0..<2 { context.insert(Note(id: "n1", title: "One")) } },
            { () -> Void in for title: String in ["One!", "One"] { context.insert(Note(id: "n1", title: title)) } },
        ]
        func isStuck() -> Bool { context.failure(of: Note.self, id: "n1") == .permissionDenied && context.failures(of: Note.self) == ["n1": .permissionDenied] }
        func answer(_ body: () -> Void) async throws {
            try refuse()
            #expect(isStuck())
            let watch: Watch = try Watch { _ = context.failure(of: Note.self, id: "n1") }
            body()
            #expect(watch.isTold && context.hasChanges && context.failure(of: Note.self, id: "n1") == nil)
            try await context.save()
            await turn()
            #expect(context.failure(of: Note.self, id: "n1") == nil && context.failures(of: Note.self).isEmpty)
            #expect(try database.fetchPending().contains { (pending: (type: String, row: Database.Row)) -> Bool in pending.row.id == "n1" })
        }
        for body: () -> Void in answers { try await answer(body) }
        // Saved by the server, so that a deletion is sent.
        let inbox: Inbox = Inbox(database)
        for (type, row): (String, Database.Row) in try database.fetchPending() where row.id == "n1" { try inbox.insert(.saved(tag: Data([1])), for: row, type: type) }
        try inbox.save()
        context.delete(Note.self, id: "n1")
        try await context.save()
        try await answer { () -> Void in context.delete(Note.self, id: "n1") }
        #expect(context.fetch(Note.self, id: "n1") == nil)
    }

    /// An edit of a value that is stuck answers it, before it is saved.
    @Test func aFailureEndsAsItIsAnswered() async throws {
        try database.learn(Note.self)
        func refuse(_ title: String) throws {
            context.insert(Note(id: "n1", title: title))
            try context.save()
            try self.refuse()
        }
        let answers: [() -> Void] = [{ () -> Void in context.insert(Note(id: "n1", title: "Answer")) }, { () -> Void in context.delete(Note.self, id: "n1") }]
        for (index, answer): (Int, () -> Void) in answers.enumerated() {
            func reads() throws -> [Watch] { [try Watch { _ = context.failure(of: Note.self, id: "n1") }, try Watch { _ = context.failures(of: Note.self) }] }
            var watches: [Watch] = try reads()
            try refuse("Refused \(index)")
            await turn()
            #expect(watches.allSatisfy { (watch: Watch) -> Bool in watch.isTold })
            #expect(context.failures(of: Note.self) == ["n1": .permissionDenied])
            watches = try reads()
            answer()
            #expect(watches.allSatisfy { (watch: Watch) -> Bool in watch.isTold })
            #expect(context.failure(of: Note.self, id: "n1") == nil && context.failures(of: Note.self).isEmpty)
            watches = try reads()
            context.rollback()
            #expect(watches.allSatisfy { (watch: Watch) -> Bool in watch.isTold })
            #expect(context.failure(of: Note.self, id: "n1") == .permissionDenied)
        }
    }

    /// Too many to name, so all are told.
    @Test func aLargeSyncTellsEveryRead() async throws {
        let watch: Watch = try Watch { _ = context.fetch(Tag.self, id: "x") }
        let inbox: Inbox = Inbox(database)
        for index: Int in 0..<1_500 { inbox.insert(json: #"{"id":"s\#(index)","title":"Sent","body":"","likes":0}"#, id: "s\(index)", tag: Data([1]), type: "Note") }
        try inbox.save()
        await turn()
        #expect(watch.isTold && context.fetchCount(Note.self) == 1_502)
    }

    /// A context at work on another thread is told once it is done, and the main thread does not wait for it.
    @Test func aBusyContextIsToldLater() async throws {
        let (held, done): (DispatchSemaphore, DispatchSemaphore) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        let sheet: Database.Context = sheet
        let watch: Watch = try Watch { _ = sheet.fetch(Note.self, id: "n1") }
        Thread.detachNewThread {
            sheet.drafts.connection.withLock { (_: inout Database.Connection) -> Void in
                held.signal()
                done.wait()
            }
        }
        // Not from an async function, which Swift does not allow.
        func wait() { held.wait() }
        wait()
        context.insert(Note(id: "n1", title: "Edited"))
        try await context.save()
        await turn()
        #expect(!watch.isTold)
        done.signal()
        for _: Int in 0..<100 where !watch.isTold { try await Task.sleep(for: .milliseconds(20)) }
        #expect(watch.isTold)
    }

    /// Two devices gave one value to two others. The later has it, and once the server ends that, what reads the earlier is told that it has it back.
    @Test func aValueThatComesBackIsTold() async throws {
        typealias Person = DeleteRuleTests.Person
        typealias Passport = DeleteRuleTests.Passport
        context.insert([1, 2].map { (id: Int) -> Author in Author(id: id, name: "Author", city: "") })
        context.insert(Book(id: 1, title: "Book"))
        context.insert([1, 2].map { (id: Int) -> Person in Person(id: id) })
        context.insert(Passport(id: 1))
        try await context.save()
        /// Has the server give the book to the author with `id`, and the passport to the person, or take them back.
        func send(_ id: Int, isEnded: Bool = false) async throws {
            var batch: Database.Batch = Database.Batch()
            for (source, property, target): (String, String, String) in [(Database.tableName(for: Author.self), "books", Database.tableName(for: Book.self)), (Database.tableName(for: Person.self), "passport", Database.tableName(for: Passport.self))] {
                let relationship: Database.Relationship = Database.Relationship(source: Database.Relationship.End(type: source, id: "\(id)"), property: property, target: Database.Relationship.End(type: target, id: "1"), timestamp: try! Timestamp(Date(timeIntervalSinceReferenceDate: Double(id))))
                if isEnded { batch.delete(type: Database.Relationship.table, id: relationship.id.text, tag: Data([9])) } else { batch.insert(relationship, tag: Data([1])) }
            }
            // By a context that knows neither type, so both relationships stay.
            try database.save(batch)
            await turn()
        }
        try await send(1)
        try await send(2)
        let reads: [() -> Bool] = [
            { () -> Bool in context.fetch(Author.self, id: 1).map { (author: Author) -> [Book] in context.fetch(author.books) }?.isEmpty == false },
            { () -> Bool in context.fetch(Author.self, id: 1, including: \.books)?.books.isEmpty == false },
            { () -> Bool in context.fetch(Person.self, id: 1).flatMap { (person: Person) -> Passport? in context.fetch(person.passport) } != nil },
            { () -> Bool in context.fetch(Person.self, id: 1, including: \.passport)?.passport != nil },
        ]
        let watches: [Watch] = try reads.map { (read: () -> Bool) throws -> Watch in try Watch { #expect(!read()) } }
        try await send(2, isEnded: true)
        for (read, watch): (() -> Bool, Watch) in zip(reads, watches) { #expect(read() && watch.isTold) }
    }

    /// Random edits, saves and rollbacks in three contexts, and a server's changes, against reads of every kind in two of them. Each shows what a query
    /// finds, and was told whenever that is not what it showed.
    @Test func noReadMissesAChange() async throws {
        let writer: Database.Context = Database.Context(database)
        let contexts: [Database.Context] = [context, sheet, writer]
        try database.learn(Author.self, Book.self, Tag.self)
        func book(_ id: Int) -> Book { Book(id: id, title: ["a", "b", "c", "dé"].randomElement()!, rank: Int.random(in: 0..<30), isDone: .random()) }
        func author(_ id: Int) -> Author { Author(id: id, name: ["Ann", "Bob"].randomElement()!, city: ["x", "y"].randomElement()!) }
        context.insert((0..<20).map(book))
        context.insert((0..<4).map(author))
        context.insert(["x", "y", "z"].map { (id: String) -> Tag in Tag(id: id) })
        try await context.save()
        await turn()
        typealias Read = (name: String, context: Database.Context, fetch: () -> [String])
        let reads: [Read] = [context, sheet].flatMap { (context: Database.Context) -> [Read] in
            let more: [(name: String, fetch: () -> [String])] = [
                ("by id", { () -> [String] in (0..<24).map { (id: Int) -> String in "\(String(describing: context.fetch(Book.self, id: id)))" } }),
                ("by id, including", { () -> [String] in (0..<8).map { (id: Int) -> String in context.fetch(Book.self, id: id, including: \.author, \.tags).map { (book: Book) -> String in "\(book.title) \(book.author?.name ?? "-") \(book.tags.map(\.id))" } ?? "-" } }),
                ("live", { () -> [String] in (0..<8).map { (id: Int) -> String in context.fetch(Book.self, live: id).map { (book: Book) -> String in "\(book.title) \(book.author.map { (author: Author) -> [String] in [author.name] + author.books.map(\.title) } ?? []) \(book.tags.map(\.id))" } ?? "-" } }),
                ("author", { () -> [String] in (8..<16).map { (id: Int) -> String in context.fetch(Book.self, id: id).flatMap { (book: Book) -> Author? in context.fetch(book.author) }?.name ?? "-" } }),
                ("books", { () -> [String] in (0..<4).flatMap { (id: Int) -> [String] in context.fetch(Author.self, id: id).map { (author: Author) -> [String] in context.fetch(author.books).map(\.title) } ?? [] } }),
                ("count of tags", { () -> [String] in (0..<8).map { (id: Int) -> String in context.fetch(Book.self, id: id).map { (book: Book) -> String in "\(context.fetchCount(book.tags))" } ?? "-" } }),
                ("count", { () -> [String] in ["\(context.fetchCount(Book.self)) \(context.fetchCount(Author.self))"] }),
                ("filtered count", { () -> [String] in ["\(context.fetchCount(Book.self, where: #Predicate { $0.rank < 15 }))"] }),
                ("failures", { () -> [String] in context.failures(of: Book.self).map { (id: Int, failure: Database.Failure) -> String in "\(id) \(failure)" }.sorted() }),
                ("failure", { () -> [String] in (0..<8).map { (id: Int) -> String in "\(String(describing: context.failure(of: Book.self, id: id)))" } }),
                ("hasChanges", { () -> [String] in ["\(context.hasChanges)"] }),
            ]
            return (LiveListTests.reads(in: context) + more).map { (read: (name: String, fetch: () -> [String])) -> Read in (name: read.name, context: context, fetch: read.fetch) }
        }
        for round: Int in 0..<100 {
            let before: [(shown: [String], watch: Watch)] = try reads.map { (read: Read) throws -> (shown: [String], watch: Watch) in
                var shown: [String] = []
                let watch: Watch = try Watch { shown = read.fetch() }
                return (shown: shown, watch: watch)
            }
            var steps: [String] = []
            for _: Int in 0..<Int.random(in: 1...3) {
                let index: Int = Int.random(in: 0..<3)
                let context: Database.Context = contexts[index]
                let (id, of, step): (Int, Int, Int) = (Int.random(in: 0..<24), Int.random(in: 0..<4), Int.random(in: 0..<24))
                let held: Book? = context.fetch(Book.self, id: id)
                steps.append("\(step) in \(index)")
                switch (step, held) {
                case (0, _): context.delete(Book.self, id: id)
                case (1, _): if .random() { context.delete(Author.self, id: of) }
                case (2, _): context.insert(author(of))
                case (3, let held?): context.insert(author(of), into: held.author)
                case (4, let held?): context.insert(Tag(id: ["x", "y", "z"].randomElement()!), into: held.tags)
                case (5, let held?): context.removeAll(from: held.tags)
                case (6...8, var held?): held.rank += Int.random(in: -1...1); context.insert(held)
                case (9, var held?): held.isDone.toggle(); context.insert(held)
                case (10, _): context.rollback()
                case (11...16, _): _ = try? await context.save()
                case (17...19, _):
                    // A server sends some, one of which the app may not read, deletes one, and answers some uploads.
                    let inbox: Inbox = Inbox(database)
                    let sent: Book = book(id)
                    let title: String = Int.random(in: 0..<4) == 0 ? "5" : "\"\(sent.title)\""
                    inbox.insert(json: #"{"id":\#(id),"title":\#(title),"body":"","rank":\#(sent.rank),"isDone":\#(sent.isDone),"level":"\#(sent.level.rawValue)"}"#, id: "\(id)", tag: Data([UInt8.random(in: 0...255)]), type: Database.tableName(for: Book.self))
                    if .random() { inbox.delete(id: "\((id + 5) % 24)", tag: Data([UInt8.random(in: 0...255)]), type: Database.tableName(for: Book.self)) }
                    for (type, row): (String, Database.Row) in try database.fetchPending(limit: 3) { try inbox.insert(.random() ? .permissionDenied : .saved(tag: Data([UInt8.random(in: 0...255)])), for: row, type: type) }
                    try inbox.save()
                default: context.insert(book(id))
                }
            }
            await turn()
            await turn()
            for (index, read): (Int, Read) in reads.enumerated() {
                let now: (shown: [String], found: [String]) = LiveListTests.read(in: read.context, read.fetch)
                let name: String = "\(read.name) in \(read.context === sheet ? "the sheet" : "the main context"), round \(round), steps \(steps)"
                #expect(now.shown == now.found, "\(name)")
                if read.name == "count" {
                    // As many as a fetch returns, checked by a save or not.
                    #expect(read.context.fetchCount(Book.self) == read.context.fetch(Book.self).count, "\(name)")
                    #expect(read.context.fetchCount(Book.self, where: #Predicate { $0.rank < 15 }) == read.context.fetch(Book.self, where: #Predicate { $0.rank < 15 }).count, "\(name)")
                }
                #expect(before[index].watch.isTold || now.found == before[index].shown, "\(name) was not told, was \(before[index].shown), is \(now.found)")
            }
        }
    }
}
