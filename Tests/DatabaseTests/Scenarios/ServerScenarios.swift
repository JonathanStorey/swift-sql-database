@testable import Database
import Foundation
import Synchronization
import Testing

/// Databases that sync through a ``SyncableServer``, with no more than an app and a server's package see.
@Suite struct ServerScenarios {
    struct Author: Codable, Equatable, Identifiable {
        var id: Int
        var name: String
    }

    /// Its ids are text that looks like a number.
    struct Tag: Codable, Equatable, Identifiable {
        var id: String
    }

    struct Book: Codable, Equatable, Identifiable {
        var id: UUID = UUID()
        var title: String
        var pages: Int = 0
        @Reference var author: Author?
        @References var tags: [Tag]
    }

    let service: TestServer = TestServer(limit: 1)
    let ann: Author = Author(id: 7, name: "Ann")
    let bob: Author = Author(id: 8, name: "Bob")

    /// Whether a server keeps relationships as records, or as columns, which may also check the version they are of.
    enum Kind: CaseIterable { case records, columns, checkedColumns }

    private func server(_ kind: Kind) async -> any SyncableServer {
        switch kind {
        case .records: return service
        case .columns: return await ColumnServer(service: service)
        case .checkedColumns:
            service.with { $0.checksColumns = true }
            return await ColumnServer(service: service)
        }
    }

    // MARK: Both kinds of server

    @Test(arguments: Kind.allCases) func twoDevicesConverge(on kind: Kind) async throws {
        let phone: Database = try Database(server: await server(kind))
        let pad: Database = try Database(server: await server(kind))
        let mine: Database.Context = Database.Context(phone)
        let theirs: Database.Context = Database.Context(pad)

        let book: Book = Book(title: "Emma")
        mine.insert(book)
        mine.insert(ann, into: book.author)
        mine.insert([Tag(id: "9"), Tag(id: "10")], into: book.tags)
        mine.insert(bob)
        try await mine.save()
        try await mine.sync()
        try await theirs.sync()
        let read: Book = try #require(theirs.fetch(Book.self, id: book.id))
        #expect(read.title == "Emma")
        #expect(theirs.fetch(read.author) == ann)
        #expect(theirs.fetch(read.tags) == [Tag(id: "9"), Tag(id: "10")])

        // Each changes the same book, and one its author, a tag and the author no one needs any more.
        var edited: Book = read
        edited.pages = 400
        theirs.insert(edited)
        theirs.insert(bob, into: edited.author)
        theirs.remove(Tag(id: "9"), from: edited.tags)
        theirs.insert(Tag(id: "11"), into: edited.tags)
        theirs.delete(Author.self, id: ann.id)
        try await theirs.save()
        var retitled: Book = book
        retitled.title = "Emma, a novel"
        mine.insert(retitled)
        try await mine.save()
        for context: Database.Context in [theirs, mine, theirs, mine] { try await context.sync() }

        for context: Database.Context in [mine, theirs] {
            let last: Book = try #require(context.fetch(Book.self, id: book.id))
            #expect(last.title == "Emma, a novel" && last.pages == 400)
            #expect(context.fetch(last.author) == bob)
            #expect(context.fetch(last.tags) == [Tag(id: "10"), Tag(id: "11")])
            #expect(context.fetch(Author.self) == [bob])
        }

        // Nothing is left to send, and nothing goes back and forth.
        _ = service.log()
        for context: Database.Context in [theirs, mine] { try await context.sync() }
        #expect(service.log().isEmpty)
    }

    /// One upload at a time, each in the order a server with foreign keys needs, which its columns check too.
    @Test(arguments: [Kind.records, .columns]) func uploadsComeInASafeOrder(on kind: Kind) async throws {
        let phone: Database = try Database(server: await server(kind))
        let context: Database.Context = Database.Context(phone)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        try await context.save()
        context.insert(ann, into: book.author)
        try await context.save()
        try await context.sync()
        #expect(service.log().last == "insert author")

        context.delete(Author.self, id: ann.id)
        try await context.save()
        context.insert(bob, into: book.author)
        try await context.save()
        try await context.sync()
        #expect(service.log() == ["insert ServerScenarios.Author", "insert author", "delete author", "delete ServerScenarios.Author"])
    }

    /// A property's list from the server leaves alone what this device added and has not sent.
    @Test func aColumnKeepsWhatIsStillToUpload() async throws {
        let phone: Database = try Database(server: await server(.columns))
        let context: Database.Context = Database.Context(phone)
        let book: Book = Book(title: "Emma")
        context.insert(book)
        context.insert([Tag(id: "a")], into: book.tags)
        try await context.save()
        try await context.sync()
        context.insert(Tag(id: "b"), into: book.tags)
        try await context.save()
        let type: String = "ServerScenarios.Book"
        service.write(#"{"id":"c"}"#, id: "c", type: "ServerScenarios.Tag")
        service.write(service.json(book.id.uuidString, type: type), id: book.id.uuidString, type: type, columns: ["tags": [.init(type: "ServerScenarios.Tag", id: "c")]])
        try await context.sync()
        #expect(Set(context.fetch(book.tags).map(\.id)) == ["b", "c"])
        #expect(service.with { $0.records[.init(type: type, id: book.id.uuidString)]?.columns["tags"]?.map(\.id) } == ["c", "b"])
    }

    /// Three devices write, relate, part, delete and sync at random, over a network that fails, then agree with each other and
    /// have nothing left to send.
    @Test(arguments: Kind.allCases, 1...12 as ClosedRange<UInt64>) func devicesConvergeAtRandom(on kind: Kind, seed: UInt64) async throws {
        var random: SeededGenerator = SeededGenerator(state: seed)
        service.with { $0.faults = SeededGenerator(state: seed) }
        var devices: [(database: Database, context: Database.Context)] = []
        for _ in 0..<3 {
            let database: Database = try Database(server: await server(kind))
            try database.learn(Author.self)
            try database.learn(Tag.self)
            try database.learn(Book.self)
            devices.append((database: database, context: Database.Context(database)))
        }
        let ids: [UUID] = (1...3).map { (index: Int) -> UUID in UUID(uuidString: "00000000-0000-0000-0000-00000000000\(index)")! }
        /// Gives the server's or the app's version of each value that waits for the app: what it shows, or one written anew.
        func resolve(_ context: Database.Context) throws {
            for id: Int in context.failures(of: Author.self).keys.sorted() { context.insert(Author(id: id, name: "Kept")) }
            for id: String in context.failures(of: Tag.self).keys.sorted() { context.insert(Tag(id: id)) }
            for id: UUID in context.failures(of: Book.self).keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                context.insert(context.fetch(Book.self, id: id) ?? Book(id: id, title: "Kept"))
            }
            try context.save()
        }
        /// Every book as the app sees it, with the author and the tags it shows.
        func library(_ context: Database.Context) throws -> [String] {
            try context.fetch(Book.self, sortedBy: [SortDescriptor(\.title), SortDescriptor(\.pages)]).map { (book: Book) throws -> String in
                let tags: [String] = context.fetch(book.tags).map(\.id).sorted()
                return "\(book.id) \(book.title) \(book.pages) \(context.fetch(book.author)?.id ?? 0) \(tags)"
            }.sorted() + context.fetch(Author.self).map { "\($0.id) \($0.name)" }.sorted() + context.fetch(Tag.self).map(\.id).sorted()
        }

        for step: Int in 0..<150 {
            let (database, context): (Database, Database.Context) = devices.randomElement(using: &random)!
            let author: Author = Author(id: Int.random(in: 7...9, using: &random), name: "Author")
            let tag: Tag = Tag(id: ["a", "b", "7"].randomElement(using: &random)!)
            let id: UUID = ids.randomElement(using: &random)!
            try resolve(context)
            var book: Book = context.fetch(Book.self, id: id) ?? Book(id: id, title: "Made at \(step)")
            switch Int.random(in: 0..<14, using: &random) {
            case 0:
                book.title = "Titled at \(step)"
                context.insert(book)
            case 1:
                book.pages += 1
                context.insert(book)
            case 2, 3:
                context.insert(book)
                context.insert(author, into: book.author)
            case 4, 5:
                context.insert(book)
                context.insert(tag, into: book.tags)
            case 6: if let book: Book = context.fetch(Book.self, id: id), let author: Author = context.fetch(book.author) { context.remove(author, from: book.author) }
            case 7: if let book: Book = context.fetch(Book.self, id: id), let tag: Tag = context.fetch(book.tags).first { context.remove(tag, from: book.tags) }
            case 8: context.delete(Author.self, id: author.id)
            case 9: context.delete(Tag.self, id: tag.id)
            case 10: context.delete(Book.self, id: id)
            default: do { try await database.mainContext.sync() } catch is TestServer.Offline {}
            }
            try await context.save()
        }

        service.with { $0.faults = nil }
        for _ in 0..<8 {
            for (database, context): (Database, Database.Context) in devices {
                try await database.mainContext.sync()
                try resolve(context)
            }
        }
        for (database, _): (Database, Database.Context) in devices { try await database.mainContext.sync() }
        let first: [String] = try library(devices[0].context)
        for (_, context): (Database, Database.Context) in devices.dropFirst() { #expect(try library(context) == first) }
        _ = service.log()
        for (database, context): (Database, Database.Context) in devices {
            try await database.mainContext.sync()
            #expect(context.failures(of: Book.self).isEmpty && context.failures(of: Author.self).isEmpty && context.failures(of: Tag.self).isEmpty)
        }
        #expect(service.log().isEmpty)
        #expect(Set(service.live.filter { $0.type == "ServerScenarios.Book" }.map(\.id)) == Set(devices[0].context.fetch(Book.self).map(\.id.uuidString)))
    }

    // MARK: Failures

    /// An answer that is lost ends the sync, and the next sends the same upload, which is not saved twice.
    @Test func aLostAnswerIsAskedForAgain() async throws {
        let phone: Database = try Database(server: service)
        let context: Database.Context = Database.Context(phone)
        context.insert(ann)
        try await context.save()
        service.whileSending { throw TestServer.Offline() }
        await #expect(throws: TestServer.Offline.self) { try await context.sync() }
        try await context.sync()
        #expect(service.log().count == 2)
        #expect(service.with { $0.records.values.map(\.version) } == [1])
        try await context.sync()
        #expect(service.log().isEmpty)
    }

    @Test func aRefusalReachesTheAppAndIsNotSentAgain() async throws {
        let phone: Database = try Database(server: service)
        let context: Database.Context = Database.Context(phone)
        context.insert(ann)
        context.insert(bob)
        try await context.save()
        service.refuseNextSave(of: "7", with: .permissionDenied, type: "ServerScenarios.Author")
        try await context.sync()
        #expect(context.failure(of: Author.self, id: 7) == .permissionDenied)
        #expect(service.json("8", type: "ServerScenarios.Author") != nil)
        _ = service.log()
        try await context.sync()
        #expect(service.log().isEmpty)
    }

    /// Conflicts that never end stop the sync, not the app.
    @Test func endlessConflictsStopTheSync() async throws {
        let phone: Database = try Database(server: service)
        let context: Database.Context = Database.Context(phone)
        context.insert(ann)
        try await context.save()
        service.with { $0.isContested = true }
        try await context.sync()
        #expect(service.log().count == 3)
        service.with { $0.isContested = false }
        try await context.sync()
        #expect(service.log().count == 1)
    }

    /// A server that asks for uploads until there are none gets one that met a conflict once in a pass.
    @Test func aConflictWaitsForTheNextFetch() async throws {
        struct Eager: SyncableServer {
            let service: TestServer
            func fetchChanges(_ session: Database.Session) async throws { try await service.fetchChanges(session) }
            func sendChanges(_ session: Database.Session) async throws {
                while let upload: Database.Upload = try await session.uploads(limit: 1).first {
                    let answer: Database.Upload.Answer = try service.save(upload)
                    try await session.transaction { $0.insert(answer, for: upload) }
                }
            }
        }
        let phone: Database = try Database(server: Eager(service: service))
        let context: Database.Context = Database.Context(phone)
        context.insert(ann)
        context.insert(bob)
        try await context.save()
        service.with { $0.isContested = true }
        try await context.sync()
        #expect(service.log().count == 6)
    }

    // MARK: Transactions

    /// A server a test drives by hand, through its session.
    actor Manual: SyncableServer {
        nonisolated let name: String
        private(set) var session: Database.Session?
        private(set) var starts: Int = 0
        private(set) var syncs: Int = 0
        private var failures: Int
        init(name: String = "Manual", failures: Int = 0) {
            self.name = name
            self.failures = failures
        }
        func start(_ session: Database.Session) async throws {
            starts += 1
            if failures > 0 { failures -= 1; throw TestServer.Offline() }
            self.session = session
        }
        func fetchChanges(_ session: Database.Session) async throws {
            syncs += 1
            try await Task.sleep(for: .milliseconds(20))
        }
        func sendChanges(_ session: Database.Session) async throws {}
    }

    /// A database whose server does nothing, its session, and a context of the app's.
    private func manual() async throws -> (database: Database, session: Database.Session, context: Database.Context) {
        let server: Manual = Manual()
        let database: Database = try Database(server: server)
        try await database.mainContext.sync()
        return (database: database, session: try #require(await server.session), context: Database.Context(database))
    }

    private let author: String = "ServerScenarios.Author"

    @Test func aTransactionSavesAllOrNothing() async throws {
        let (database, session, context): (Database, Database.Session, Database.Context) = try await manual()
        let author: String = author
        await #expect(throws: TestServer.Offline.self) {
            try await session.transaction { (batch: inout Database.Batch) throws -> Void in
                batch.insert(json: #"{"id":7,"name":"Ann"}"#, type: author, id: "7", tag: Data("1".utf8))
                batch.insert(token: Data("1".utf8))
                throw TestServer.Offline()
            }
        }
        // No value can have this type, so there is no row to say so.
        await #expect(throws: DatabaseError.self) {
            try await session.transaction { (batch: inout Database.Batch) throws -> Void in
                batch.insert(json: #"{"id":7,"name":"Ann"}"#, type: author, id: "7", tag: Data("1".utf8))
                batch.delete(type: "_server", id: "1", tag: Data())
            }
        }
        #expect(context.fetch(Author.self).isEmpty)
        #expect(try await session.token == nil)
        _ = database
    }

    /// A record that is not JSON holds up neither its page nor the token. Its row says so, and keeps the value it had until the
    /// server sends another or the app saves its own over it.
    @Test(arguments: ["{", "null", ""]) func anUnreadableRecordIsAFailureOfItsRow(json: String) async throws {
        let (database, session, context): (Database, Database.Session, Database.Context) = try await manual()
        let author: String = author
        try await session.transaction { $0.insert(json: #"{"id":7,"name":"Ann"}"#, type: author, id: "7", tag: Data("1".utf8)) }
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            batch.insert(json: json, type: author, id: "7", tag: Data("2".utf8))
            batch.insert(json: json, type: author, id: "9", tag: Data("2".utf8))
            batch.insert(json: #"{"id":8,"name":"Bob"}"#, type: author, id: "8", tag: Data("2".utf8))
            batch.insert(token: Data("2".utf8))
        }
        #expect(try await session.token == Data("2".utf8))
        #expect(context.failures(of: Author.self) == [7: .invalidData, 9: .invalidData])
        #expect(context.fetch(Author.self, sortedBy: [SortDescriptor(\.id)]) == [ann, bob])
        #expect(try await session.uploads().isEmpty)

        // The app's next save replaces what could not be read, and the same version as before settles it too.
        context.insert(Author(id: 9, name: "Cy"))
        try await context.save()
        let upload: Database.Upload = try #require(try await session.uploads().first)
        #expect(upload.change == .update(json: #"{"id":9,"name":"Cy"}"#, tag: Data("2".utf8)))
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            batch.insert(.saved(tag: Data("3".utf8)), for: upload)
            batch.insert(json: #"{"id":7,"name":"Ann"}"#, type: author, id: "7", tag: Data("3".utf8))
        }
        #expect(try await session.uploads().isEmpty)
        #expect(context.failures(of: Author.self).isEmpty)
        #expect(context.fetchCount(Author.self) == 3)

        // A value with a change of its own keeps it, whether it was sent or not, and sends the app's next one.
        for isSent: Bool in [false, true] {
            context.insert(Author(id: 8, name: "Bobby \(isSent)"))
            try await context.save()
            let sent: [Database.Upload] = isSent ? try await session.uploads() : []
            let tag: Data = Data("4 \(isSent)".utf8)
            try await session.transaction { $0.insert(json: json, type: author, id: "8", tag: tag) }
            if isSent { try await session.transaction { $0.insert(.conflict, for: sent[0]) } }
            #expect(context.fetch(Author.self, id: 8)?.name == "Bobby \(isSent)")
            #expect(context.failure(of: Author.self, id: 8) == .invalidData)
            #expect(try await session.uploads().isEmpty)
            context.insert(Author(id: 8, name: "Robert"))
            try await context.save()
            let next: Database.Upload = try #require(try await session.uploads().first)
            #expect(next.change == .update(json: #"{"id":8,"name":"Robert"}"#, tag: tag))
            try await session.transaction { $0.insert(.saved(tag: Data("5".utf8)), for: next) }
        }

        // One the server never had readable is nothing to give another server.
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            batch.insert(json: json, type: author, id: "10", tag: Data("5".utf8))
        }
        try await session.transaction { $0.removeTags() }
        #expect(try await session.uploads().map(\.id).sorted() == ["7", "8", "9"])
        #expect(context.failures(of: Author.self).isEmpty)
        _ = database
    }

    /// Each refusal is a failure of the row by the same name, as text.
    @Test(arguments: [
        (Database.Upload.Answer.permissionDenied, "permissionDenied"), (.serverValidationFailed, "serverValidationFailed"),
        (.recordTooLarge, "recordTooLarge"), (.serverRejected, "serverRejected"),
    ]) func aRefusalIsKeptAsText(answer: Database.Upload.Answer, text: String) async throws {
        let (database, session, context): (Database, Database.Session, Database.Context) = try await manual()
        context.insert(ann)
        try await context.save()
        let upload: Database.Upload = try #require(try await session.uploads().first)
        try await session.transaction { $0.insert(answer, for: upload) }
        #expect(context.failure(of: Author.self, id: 7)?.rawValue == text)
        #expect(try await session.uploads().isEmpty)
        #expect(context.fetch(Author.self) == [ann])
        _ = database
    }

    /// CloudKit answers a conflict with the version it has, so both are taken at once, in either order.
    @Test(arguments: [true, false]) func aConflictMayBringItsVersion(answerFirst: Bool) async throws {
        let (database, session, context): (Database, Database.Session, Database.Context) = try await manual()
        context.insert(Book(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, title: "Emma", pages: 1))
        try await context.save()
        let first: Database.Upload = try #require(try await session.uploads().first)
        try await session.transaction { $0.insert(.saved(tag: Data("1".utf8)), for: first) }
        context.insert(Book(id: UUID(uuidString: first.id)!, title: "Emma", pages: 2))
        try await context.save()
        let upload: Database.Upload = try #require(try await session.uploads().first)
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            if answerFirst { batch.insert(.conflict, for: upload) }
            batch.insert(json: #"{"id":"\#(upload.id)","title":"Emma, a novel","pages":1}"#, type: upload.type, id: upload.id, tag: Data("2".utf8))
            if !answerFirst { batch.insert(.conflict, for: upload) }
        }
        // A context that knows the type merges it when it saves, as when it syncs.
        try await context.save()
        let book: Book = try #require(context.fetch(Book.self).first)
        #expect(book.title == "Emma, a novel" && book.pages == 2)
        let next: Database.Upload = try #require(try await session.uploads().first)
        guard case .update(_, let tag) = next.change else { Issue.record("Not an update"); return }
        #expect(tag == Data("2".utf8) && next.key != upload.key)
        _ = database
    }

    /// `7` and `"7"` are one text, and one key, in the tables of two types whose ids are a number and a `String`.
    @Test func anIdIsFoundByItsTextAlone() async throws {
        struct Page: Codable, Equatable, Identifiable {
            var number: Int
            var id: Int { number }
        }
        let (database, session, context): (Database, Database.Session, Database.Context) = try await manual()
        try database.learn(Page.self)
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            batch.insert(json: #"{"id":7,"name":"Ann"}"#, type: "ServerScenarios.Author", id: "7", tag: Data("1".utf8))
            batch.insert(json: #"{"id":"7"}"#, type: "ServerScenarios.Tag", id: "7", tag: Data("1".utf8))
        }
        #expect(context.fetch(Author.self, id: 7) == ann)
        #expect(context.fetch(Tag.self, id: "7") == Tag(id: "7"))
        context.insert(Page(number: 3))
        try await context.save()
        let upload: Database.Upload = try #require(try await session.uploads().first)
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            batch.insert(.saved(tag: Data("1".utf8)), for: upload)
            batch.insert(json: #"{"number":4}"#, type: upload.type, id: "4", tag: Data("1".utf8))
        }
        #expect(context.fetch(Page.self, id: 4) == Page(number: 4))
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            for (type, id): (String, String) in [("ServerScenarios.Author", "7"), ("ServerScenarios.Tag", "7"), (upload.type, "4"), (upload.type, "5")] {
                batch.delete(type: type, id: id, tag: Data("2".utf8))
            }
        }
        #expect(context.fetch(Author.self).isEmpty && context.fetch(Tag.self).isEmpty)
        #expect(context.fetch(Page.self) == [Page(number: 3)])
    }

    // MARK: Tokens, tags and names

    @Test func aTokenAndTagsAreForgotten() async throws {
        let (database, session, context): (Database, Database.Session, Database.Context) = try await manual()
        context.insert(ann)
        context.insert(bob)
        try await context.save()
        for upload: Database.Upload in try await session.uploads() {
            try await session.transaction { (batch: inout Database.Batch) throws -> Void in
                batch.insert(.saved(tag: Data("1".utf8)), for: upload)
                batch.insert(token: Data("1".utf8))
            }
        }
        #expect(try await session.uploads().isEmpty)
        #expect(try await session.token == Data("1".utf8))

        let author: String = author
        try await session.transaction { $0.removeTag(type: author, id: "7") }
        #expect(try await session.uploads().map(\.change) == [.insert(json: #"{"id":7,"name":"Ann"}"#)])
        #expect(try await session.token == Data("1".utf8))
        try await session.transaction { $0.removeToken() }
        #expect(try await session.token == nil)

        // A deletion has nothing left to delete, and a token given after the tags are gone is the new server's.
        context.delete(Author.self, id: 8)
        try await context.save()
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            batch.insert(token: Data("2".utf8))
            batch.removeTags()
        }
        #expect(try await session.token == nil)
        #expect(try await session.uploads().map(\.id) == ["7"])
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            batch.removeTags()
            batch.insert(token: Data("3".utf8))
        }
        #expect(try await session.token == Data("3".utf8))
        #expect(context.fetch(Author.self) == [ann])
        _ = database
    }

    /// An app that opens its file with one server, then another, then the first again, keeps its values and gives them to both.
    @Test func theServerMayChangeBetweenLaunches() async throws {
        let url: URL = URL.temporaryDirectory.appending(path: "ServerScenarios-\(UUID().uuidString).db")
        defer { for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let (first, second): (TestServer, TestServer) = (TestServer(name: "first"), TestServer(name: "second"))
        let note: Note = Note(id: "n", title: "Kept", likes: 5)
        let book: Book = Book(title: "Emma")

        func launch(_ service: TestServer, _ edit: (Database.Context) throws -> Void) async throws -> [String] {
            let database: Database = try Database(at: url, server: service)
            let context: Database.Context = Database.Context(database)
            try edit(context)
            try await context.save()
            try await database.mainContext.sync()
            // Each launch reads the same as the app left it.
            #expect(context.fetch(Note.self, id: "n") == note)
            let read: Book = try #require(context.fetch(Book.self, id: book.id))
            #expect(context.fetch(read.author) == ann && context.fetch(read.tags) == [Tag(id: "a")])
            try database.close()
            return service.log()
        }
        let count: Int = try await launch(first) { (context: Database.Context) throws -> Void in
            context.insert(note)
            context.insert(book)
            context.insert(ann, into: book.author)
            context.insert(Tag(id: "a"), into: book.tags)
        }.count
        #expect(count == 6)
        // The same server again sends nothing.
        #expect(try await launch(first) { _ in }.isEmpty)
        #expect(try await launch(second) { _ in }.count == 6)
        #expect(second.json("n") == first.json("n"))
        // Opened with none, it remembers the last.
        try Database(at: url).close()
        #expect(try await launch(second) { _ in }.isEmpty)
        // Back at the first, which has them all, the equal values settle with nothing changed.
        _ = try await launch(first) { _ in }
        #expect(first.with { $0.records.values.allSatisfy { $0.json != nil } })
        #expect(first.json("n") == second.json("n"))
    }

    /// Back at a server that others used meanwhile, with no version in common to merge from, a value that differs is the one here,
    /// and one deleted here meanwhile is back.
    @Test func anEarlierServersValuesMergeWithTheOnesHere() async throws {
        let url: URL = URL.temporaryDirectory.appending(path: "ServerScenarios-\(UUID().uuidString).db")
        defer { for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        func launch(_ server: TestServer, _ edit: (Database.Context) throws -> Void) async throws -> [Note] {
            let database: Database = try Database(at: url, server: server)
            // A merge waits for its type, which nothing else may use in a launch.
            try database.learn(Note.self)
            let context: Database.Context = Database.Context(database)
            try edit(context)
            try await context.save()
            try await database.mainContext.sync()
            defer { try? database.close() }
            return context.fetch(Note.self, sortedBy: [SortDescriptor(\.id)])
        }
        _ = try await launch(service) { $0.insert(Note(id: "a", title: "A", likes: 5)); $0.insert(Note(id: "b", title: "B")) }
        service.write(#"{"id":"a","title":"Elsewhere","body":"","likes":6}"#, id: "a", type: "Note")
        service.write(#"{"id":"c","title":"C","body":"","likes":0}"#, id: "c", type: "Note")
        _ = try await launch(TestServer(name: "second")) { $0.insert(Note(id: "a", title: "Here", likes: 7)); $0.delete(Note.self, id: "b") }
        let notes: [Note] = try await launch(service) { _ in }
        #expect(notes == [Note(id: "a", title: "Here", likes: 7), Note(id: "b", title: "B"), Note(id: "c", title: "C")])
        #expect(service.json("a") == #"{"id":"a","title":"Here","body":"","likes":7}"#)
    }

    struct Plain: SyncableServer {
        func fetchChanges(_ session: Database.Session) async throws {}
        func sendChanges(_ session: Database.Session) async throws {}
    }

    struct Named: SyncableServer {
        let name: String
        func fetchChanges(_ session: Database.Session) async throws {}
        func sendChanges(_ session: Database.Session) async throws {}
    }

    /// Made of servers without a `Mutex`: the Swift 6.2.4 optimizer crashes on Linux where it removes a `TestServer` only its name is read of.
    @MainActor @Test func aServerIsNamedForItsType() {
        #expect(ColumnServer(service: service).name == "ColumnServer")
        #expect(Named(name: "staging").name == "staging")
        #expect(Plain().name == "ServerScenarios.Plain")
    }

    // MARK: Syncing

    @Test func aServerStartsOnceAndAgainOnlyAfterFailing() async throws {
        let server: Manual = Manual(failures: 3)
        let database: Database = try Database(server: server)
        // Opening starts it too, which a sync may wait for or follow.
        var failures: Int = 0
        while failures < 10, await server.session == nil {
            do { try await database.mainContext.sync() } catch is TestServer.Offline { failures += 1 }
        }
        #expect((2...3).contains(failures))
        try await database.mainContext.sync()
        #expect(await server.starts == 4)
    }

    /// A server that syncs from its own functions would wait for itself.
    @Test func aServerCannotSyncWhileItSyncs() async throws {
        final class Nested: SyncableServer {
            let database: Mutex<Database?> = Mutex(nil)
            func fetchChanges(_ session: Database.Session) async throws { try await database.withLock { $0 }?.mainContext.sync() }
            func sendChanges(_ session: Database.Session) async throws {}
        }
        let server: Nested = Nested()
        let database: Database = try Database(server: server)
        server.database.withLock { $0 = database }
        await #expect(throws: DatabaseError.self) { try await database.mainContext.sync() }
        server.database.withLock { $0 = nil }
        try await database.mainContext.sync()
    }

    /// Calls made while a sync runs share the one after it.
    @Test func syncsAreShared() async throws {
        let server: Manual = Manual()
        let database: Database = try Database(server: server)
        try await withThrowingTaskGroup(of: Void.self) { (group: inout ThrowingTaskGroup<Void, any Error>) async throws -> Void in
            for _ in 0..<20 { group.addTask { try await database.mainContext.sync() } }
            try await group.waitForAll()
        }
        #expect(await (1...4).contains(server.syncs))
        let syncs: Int = await server.syncs
        try await database.mainContext.sync()
        #expect(await server.syncs == syncs + 1)
    }

    @Test func syncingNeedsAServer() async throws {
        let database: Database = try Database()
        await #expect(throws: DatabaseError.self) { try await database.mainContext.sync() }
    }

    /// A server that keeps its session keeps no database alive with it.
    @Test func aSessionOutlivesItsDatabase() async throws {
        let server: Manual = Manual()
        weak var gone: Database?
        do {
            let database: Database = try Database(server: server)
            try await database.mainContext.sync()
            gone = database
        }
        let session: Database.Session = try #require(await server.session)
        for _ in 0..<100 where gone != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gone == nil)
        await #expect(throws: DatabaseError.self) { try await session.uploads() }
        await #expect(throws: DatabaseError.self) { try await session.transaction { $0.removeTags() } }
    }
}
