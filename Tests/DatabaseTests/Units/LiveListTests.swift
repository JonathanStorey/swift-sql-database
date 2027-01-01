@testable import Database
import Foundation
import Synchronization
import Testing

/// A list always shows what a query would find now, unsaved edits included, and an edit of what it shows runs none.
@MainActor @Suite struct LiveListTests {
    typealias Watch = MainContextTests.Watch

    struct Author: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        var name: String
        var city: String
        @References(deleteRule: .cascade) var books: [Book]
    }

    struct Tag: Codable, Equatable, Identifiable, Sendable { var id: String }

    struct Book: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        var title: String
        var body: String = ""
        var rank: Int = 0
        var isDone: Bool = false
        var due: Date? = nil
        var level: Level = .low
        @Reference(from: \Author.books) var author: Author?
        @References var tags: [Tag]

        /// Computed, so Swift sorts by it.
        var words: String { body + title }
    }

    enum Level: String, Codable, CaseIterable, Comparable, Sendable {
        case high, low, medium

        static func < (left: Self, right: Self) -> Bool { left == .low && right != .low || left == .medium && right == .high }
    }

    let database: Database
    let context: Database.Context

    init() throws {
        database = try Database()
        context = database.mainContext
    }

    /// What `fetch` shows, and what its query finds now, whose own lists are left as they were.
    static func read<Value>(in context: Database.Context, _ fetch: () -> Value) -> (shown: Value, found: Value) {
        let shown: Value = fetch()
        nonisolated(unsafe) var followed: [Database.Context.Query: any Database.Context.Followed] = [:]
        context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in (followed, drafts.followed) = (drafts.followed, [:]) }
        let found: Value = fetch()
        context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in drafts.followed = followed }
        return (shown: shown, found: found)
    }

    /// How many lists of books the context could show now without a query.
    private var kept: Int {
        context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Int in
            guard let version: Int64 = try? drafts.dataVersion(of: "container") else { return 0 }
            return drafts.followed.values.count { (followed: any Database.Context.Followed) -> Bool in (followed as? Database.Context.List<Book>)?.values(at: version) != nil }
        }
    }

    /// Everything a book shows, with what it was fetched with.
    private static func text(_ book: Book) -> String {
        "\(book.id) \(book.title) \(book.body) \(book.rank) \(book.isDone) \(book.due?.description ?? "-") \(book.author?.name ?? "-") \(book.author?.city ?? "-") \(book.tags.map(\.id))"
    }

    /// Lists and counts of every kind, as text.
    static func reads(in context: Database.Context) -> [(name: String, fetch: () -> [String])] {
        let now: Date = Date(timeIntervalSinceReferenceDate: 4)
        let x: Tag = Tag(id: "x")
        return [
            ("filter and sort", { () -> [String] in context.fetch(Book.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.rank)]).map(text) }),
            ("all, two sorts", { () -> [String] in context.fetch(Book.self, sortedBy: [SortDescriptor(\.title, comparator: .lexical), SortDescriptor(\.id, order: .reverse)]).map(text) }),
            ("filter, reverse, 5", { () -> [String] in context.fetch(Book.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.rank, order: .reverse)], limit: 5).map(text) }),
            ("two sorts, 8", { () -> [String] in context.fetch(Book.self, sortedBy: [SortDescriptor(\.title, comparator: .lexical), SortDescriptor(\.rank)], limit: 8).map(text) }),
            // In no set order.
            ("filter alone", { () -> [String] in context.fetch(Book.self, where: #Predicate { $0.rank > 10 && $0.title < "e" }).map(text).sorted() }),
            ("text or date, 6", { () -> [String] in context.fetch(Book.self, where: #Predicate { $0.title.contains("a") || ($0.due ?? now) < now }, sortedBy: [SortDescriptor(\.due), SortDescriptor(\.id)], limit: 6).map(text) }),
            ("1", { () -> [String] in context.fetch(Book.self, sortedBy: [SortDescriptor(\.rank), SortDescriptor(\.id)], limit: 1).map(text) }),
            ("more than there are", { () -> [String] in context.fetch(Book.self, where: #Predicate { $0.rank < 9 }, sortedBy: [SortDescriptor(\.rank), SortDescriptor(\.id)], limit: 25).map(text) }),
            ("including, 5", { () -> [String] in context.fetch(Book.self, where: #Predicate { $0.rank < 20 }, sortedBy: [SortDescriptor(\.rank)], limit: 5, including: \.author, \.tags).map(text) }),
            ("including", { () -> [String] in context.fetch(Book.self, sortedBy: [SortDescriptor(\.rank), SortDescriptor(\.id)], including: \.author, \.tags).map(text) }),
            ("by the author's name, including", { () -> [String] in context.fetch(Book.self, where: #Predicate { $0.author?.name == "Ann" }, sortedBy: [SortDescriptor(\.rank)], limit: 5, including: \.author).map(text) }),
            ("no author", { () -> [String] in context.fetch(Book.self, where: #Predicate { $0.author == nil }, sortedBy: [SortDescriptor(\.id)]).map(text) }),
            ("tagged and done", { () -> [String] in context.fetch(Book.self, where: #Predicate { $0.isDone && $0.tags.contains(x) }, sortedBy: [SortDescriptor(\.id)]).map(text) }),
            ("authors of a done book", { () -> [String] in context.fetch(Author.self, where: #Predicate { $0.books.contains { $0.isDone } }, sortedBy: [SortDescriptor(\.id)]).map { (author: Author) -> String in "\(author.id) \(author.name) \(author.city)" } }),
            ("by level", { () -> [String] in context.fetch(Book.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.level), SortDescriptor(\.id)], limit: 7).map(text) }),
            ("in Swift", { () -> [String] in context.fetch(Book.self, sortedBy: [SortDescriptor(\.words)]).map(text) }),
            ("in Swift, 5", { () -> [String] in context.fetch(Book.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.words, order: .reverse), SortDescriptor(\.rank)], limit: 5, including: \.author, \.tags).map(text) }),
            ("in Swift, live, 6", { () -> [String] in context.fetch(live: Book.self, where: nil, sortedBy: [SortDescriptor(\.words), SortDescriptor(\.id)], limit: 6).map(text) }),
            ("in Swift, listed", { () -> [String] in context.fetch(listing: Book.self, where: nil, sortedBy: [SortDescriptor(\.level), SortDescriptor(\.words.count)], limit: nil).map { "\($0.id)" } }),
            // As `@Records` reads them, whose relationships are read as its view reads them.
            ("live, 5", { () -> [String] in context.fetch(live: Book.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.rank)], limit: 5).map(text) }),
            ("live", { () -> [String] in context.fetch(live: Book.self, where: nil, sortedBy: [SortDescriptor(\.title, comparator: .lexical), SortDescriptor(\.id)], limit: nil).map(text) }),
            ("listed, 5", { () -> [String] in context.fetch(listing: Book.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.rank)], limit: 5).map { "\($0.id)" } }),
            ("listed", { () -> [String] in context.fetch(listing: Book.self, where: nil, sortedBy: [SortDescriptor(\.title, comparator: .lexical), SortDescriptor(\.id)], limit: nil).map { "\($0.id)" } }),
            ("count of done", { () -> [String] in ["\(context.fetchCount(Book.self, where: #Predicate { $0.isDone }))"] }),
            ("count by Ann", { () -> [String] in ["\(context.fetchCount(Book.self, where: #Predicate { $0.author?.name == "Ann" }))"] }),
        ]
    }

    /// Random edits, against lists of every kind. After each, a list shows exactly what its query finds, and it was told if that changed.
    @Test func everyListShowsWhatItsQueryFinds() async throws {
        func letter() -> String { String("abcdéfgH".randomElement()!) }
        func book(_ id: Int) -> Book { Book(id: id, title: letter() + letter(), rank: Int.random(in: 0..<30), isDone: .random(), due: .random() ? nil : Date(timeIntervalSinceReferenceDate: Double(Int.random(in: 0..<9))), level: Level.allCases.randomElement()!) }
        func author(_ id: Int) -> Author { Author(id: id, name: ["Ann", "Bob", "Cy"].randomElement()!, city: letter()) }
        let tags: [Tag] = ["x", "y", "z"].map { (id: String) -> Tag in Tag(id: id) }
        context.insert((0..<30).map(book))
        context.insert((0..<4).map(author))
        context.insert(tags)
        try await context.save()
        await MainContextTests().turn()
        let reads: [(name: String, fetch: () -> [String])] = Self.reads(in: context)
        var isKept: Int = 0
        for turn: Int in 0..<400 {
            let before: [(shown: [String], watch: Watch)] = try reads.map { (read: (name: String, fetch: () -> [String])) throws -> (shown: [String], watch: Watch) in
                var shown: [String] = []
                let watch: Watch = try Watch { shown = read.fetch() }
                return (shown: shown, watch: watch)
            }
            var edits: [Int] = []
            for _: Int in 0..<Int.random(in: 1...3) {
                let id: Int = Int.random(in: 0..<34)
                let of: Int = Int.random(in: 0..<5)
                let held: Book? = context.fetch(Book.self, id: id)
                let edit: Int = Int.random(in: 0..<22)
                edits.append(edit)
                switch (edit, held) {
                case (0, _): context.delete(Book.self, id: id)
                case (1, _): if .random() { context.delete(Author.self, id: of) }
                case (2, _): context.insert([book(id), book((id + 7) % 34)])
                case (3, _): context.insert(author(of))
                case (4, let held?): context.insert(author(of), into: held.author)
                case (5, _): if let held: Author = context.fetch(Author.self, id: of) { context.insert(book(id), into: held.books) }
                case (6, let held?): context.insert(tags.randomElement()!, into: held.tags)
                case (7, let held?): context.removeAll(from: held.tags)
                case (8...12, var held?): held.body += "x"; context.insert(held)
                case (13...16, var held?): held.rank += Int.random(in: -1...1); context.insert(held)
                case (17, var held?): held.title = letter() + letter(); context.insert(held)
                case (18, var held?): held.isDone.toggle(); context.insert(held)
                case (19, _): if turn % 20 == 0 { context.rollback() }
                case (20, _): if turn % 20 == 0 { try await context.save() }
                default: context.insert(book(id))
                }
            }
            isKept += kept
            for (index, read): (Int, (name: String, fetch: () -> [String])) in reads.enumerated() {
                let now: (shown: [String], found: [String]) = Self.read(in: context, read.fetch)
                #expect(now.shown == now.found, "\(read.name), turn \(turn), edits \(edits)")
                #expect(before[index].watch.isTold || now.found == before[index].shown, "\(read.name) was not told, turn \(turn), edits \(edits)")
            }
        }
        // Of the lists of books, 10 can be kept, and most are, most of the time.
        #expect(isKept > 400 * 4, "Only \(isKept) lists were kept.")
    }

    /// From its second fetch on, typing in a detail, in what it sorts by, and in what it is filtered by.
    @Test func typingRunsNoQuery() throws {
        context.insert((0..<100).map { (id: Int) -> Book in Book(id: id, title: "Title \(id)", rank: id * 10) })
        try context.save()
        func fetch() -> [Book] { context.fetch(Book.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.rank)]) }
        func page() -> [Book] { context.fetch(Book.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.rank)], limit: 10, including: \.author) }
        _ = (fetch(), page(), fetch(), page())
        #expect(kept == 2)
        func edit(_ id: Int, _ body: (inout Book) -> Void) throws {
            var book: Book = try #require(context.fetch(Book.self, id: id))
            body(&book)
            context.insert(book)
        }
        for (index, letter): (Int, Character) in "Emma".enumerated() {
            try edit(5) { (book: inout Book) -> Void in book.body.append(letter) }
            #expect(kept == 2)
            #expect(fetch()[5].body == "Emma".prefix(index + 1) && page()[5].body == "Emma".prefix(index + 1))
        }
        // Moves up, within the page.
        try edit(5) { (book: inout Book) -> Void in book.rank = 15 }
        #expect(kept == 2)
        #expect(fetch().prefix(4).map(\.id) == [0, 1, 5, 2] && page().prefix(4).map(\.id) == [0, 1, 5, 2])
        // Comes into the page, whose last makes room.
        try edit(50) { (book: inout Book) -> Void in book.rank = 5 }
        #expect(kept == 2)
        #expect(fetch().count == 100 && page().map(\.id) == [0, 50, 1, 5, 2, 3, 4, 6, 7, 8])
        // Leaves both. Only the database knows what comes into the page then.
        try edit(5) { (book: inout Book) -> Void in book.isDone = true }
        #expect(kept == 1)
        #expect(fetch().count == 99 && page().map(\.id) == [0, 50, 1, 2, 3, 4, 6, 7, 8, 9])
        // As a tie does.
        try edit(9) { (book: inout Book) -> Void in book.rank = 80 }
        #expect(kept == 0)
        #expect(page().suffix(2).map(\.id) == [8, 9])
    }

    /// Of an edit of what it shows alone, and once until it is read again.
    @Test func aListIsToldOfWhatItShowsAlone() throws {
        context.insert((0..<20).map { (id: Int) -> Book in Book(id: id, title: "Title \(id)", rank: id) })
        try context.save()
        func page() -> [Book] { context.fetch(Book.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.rank)], limit: 5) }
        _ = (page(), page())
        let edits: [(book: Book, isTold: Bool)] = [
            (book: Book(id: 7, title: "Past the page", rank: 7), isTold: false),
            (book: Book(id: 3, title: "In the page", rank: 3), isTold: true),
            (book: Book(id: 30, title: "New, past the page", rank: 30), isTold: false),
            (book: Book(id: 31, title: "New, and done", rank: -1, isDone: true), isTold: false),
            (book: Book(id: 31, title: "Done no more", rank: -1), isTold: true),
        ]
        for (book, isTold): (Book, Bool) in edits {
            let watch: Watch = try Watch { _ = page() }
            context.insert(book)
            #expect(watch.isTold == isTold, "\(book.title)")
            #expect(page().contains(where: { (shown: Book) -> Bool in shown.title == book.title }) == isTold)
        }
        context.insert(Tag(id: "Another type"))
        #expect(kept == 1)
    }

    /// As `$notes` lists them, for rows that each read their own: told of what the list holds and in what order, and of nothing else.
    @Test func aListOfRowsIsToldOfTheirOrderAlone() throws {
        context.insert((0..<20).map { (id: Int) -> Book in Book(id: id, title: "Title \(id)", rank: id * 10) })
        try context.save()
        func ids() -> [Int] { context.fetch(listing: Book.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.rank)], limit: 5).map(\.id) }
        // The same query, followed in full.
        func ranks() -> [Int] { context.fetch(live: Book.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.rank)], limit: 5).map(\.rank) }
        // From the first fetch on, as a view may read it once before the first keystroke.
        let steps: [(book: Book, isTold: Bool, ids: [Int])] = [
            (book: Book(id: 3, title: "Typed", rank: 30), isTold: false, ids: [0, 1, 2, 3, 4]),
            (book: Book(id: 3, title: "Typed", rank: 31), isTold: false, ids: [0, 1, 2, 3, 4]),
            (book: Book(id: 3, title: "Typed", rank: 15), isTold: true, ids: [0, 1, 3, 2, 4]),
            (book: Book(id: 9, title: "Enters", rank: 5), isTold: true, ids: [0, 9, 1, 3, 2]),
            (book: Book(id: 9, title: "Leaves", rank: 5, isDone: true), isTold: true, ids: [0, 1, 3, 2, 4]),
        ]
        for (index, step): (Int, (book: Book, isTold: Bool, ids: [Int])) in steps.enumerated() {
            let (watch, other): (Watch, Watch) = try (Watch { _ = ids() }, Watch { _ = ranks() })
            context.insert(step.book)
            #expect(watch.isTold == step.isTold && other.isTold, "Step \(index)")
            #expect(ids() == step.ids, "Step \(index)")
        }
    }

    /// However long someone types in one row, as long as the view is there and shows that list.
    @Test func aViewsListIsFollowedForAsLongAsItIsShown() throws {
        context.insert((0..<20).map { (id: Int) -> Book in Book(id: id, title: "Title \(id)", rank: id * 10) })
        func ids(_ limit: Int, reader: Database.Context.Reader?) { _ = context.fetch(listing: Book.self, where: nil, sortedBy: [SortDescriptor(\.rank)], limit: limit, reader: reader) }
        /// The edits until who read `limit` is told, 100 at most.
        func edits(_ limit: Int, reader: Database.Context.Reader?) throws -> Int {
            let watch: Watch = try Watch { ids(limit, reader: reader) }
            return (1...100).first { (count: Int) -> Bool in
                context.insert(Book(id: 1, title: "\(limit) \(count)", rank: 10))
                return watch.isTold
            } ?? 100
        }
        let (reader, other): (Database.Context.Reader, Database.Context.Reader) = (Database.Context.Reader(), Database.Context.Reader())
        #expect(try edits(5, reader: reader) == 100 && kept == 1)
        // Two views show it, and one goes on to another.
        ids(5, reader: other)
        #expect(try edits(6, reader: reader) == 100 && kept == 2)
        let watch: Watch = try Watch { ids(5, reader: nil) }
        ids(6, reader: other)
        for count: Int in 0..<40 { context.insert(Book(id: 1, title: "\(count)", rank: 10)) }
        #expect(watch.isTold && kept == 1)
        // None at all.
        #expect(try edits(7, reader: nil) == 16)
        withExtendedLifetime((reader, other)) {}
    }

    /// As `@Records` reads them, from the query and from what the context keeps of an edited one.
    @Test func aLiveListReadsRelationships() throws {
        context.insert([Book(id: 1, title: "One"), Book(id: 2, title: "Two")])
        let one: Book = try #require(context.fetch(Book.self, id: 1))
        context.insert(Author(id: 1, name: "Ann", city: "Bath"), into: one.author)
        func names() -> [String?] { context.fetch(live: Book.self, where: nil, sortedBy: [SortDescriptor(\.id)], limit: nil).map { (book: Book) -> String? in book.author?.name } }
        for title: String in ["O", "On", "One"] {
            #expect(names() == ["Ann", nil])
            context.insert(Book(id: 1, title: title))
        }
        #expect(names() == ["Ann", nil])
        // A plain fetch of the same query reads as before.
        #expect(context.fetch(Book.self, sortedBy: [SortDescriptor(\.id)]).allSatisfy { (book: Book) -> Bool in book.author == nil })
        let watch: Watch = try Watch { _ = names() }
        context.insert(Author(id: 1, name: "Ann B", city: "Bath"))
        #expect(watch.isTold && names() == ["Ann B", nil])
    }

    @Test func queriesAreEqualThatAskTheSame() {
        func query(_ title: String, limit: Int? = 5) -> AnyHashable { context.query(Book.self, where: #Predicate { $0.title == title }, sortedBy: [SortDescriptor(\.rank)], limit: limit) }
        #expect(query("a") == query("a") && query("a") != query("b") && query("a") != query("a", limit: 6))
        #expect(query("a") != context.query(Book.self, where: nil, sortedBy: [SortDescriptor(\.rank)], limit: 5))
    }

    /// The first edit of a value tells, as nothing knows whether it was counted.
    @Test func aCountIsToldAsAValueStartsOrStopsToMatch() throws {
        context.insert([Book(id: 1, title: "One"), Book(id: 2, title: "Two")])
        func count() -> Int { context.fetchCount(Book.self, where: #Predicate { $0.isDone }) }
        let steps: [(book: Book, isTold: Bool, count: Int)] = [
            (book: Book(id: 1, title: "O"), isTold: true, count: 0),
            (book: Book(id: 1, title: "On"), isTold: false, count: 0),
            (book: Book(id: 1, title: "On", isDone: true), isTold: true, count: 1),
            (book: Book(id: 1, title: "One", isDone: true), isTold: false, count: 1),
        ]
        for (index, step): (Int, (book: Book, isTold: Bool, count: Int)) in steps.enumerated() {
            let watch: Watch = try Watch { _ = count() }
            context.insert(step.book)
            #expect(watch.isTold == step.isTold, "Step \(index)")
            #expect(count() == step.count, "Step \(index)")
        }
    }

    /// Any commit shows at once, before the main context is told of it, in a context of any kind.
    @Test func anotherContextsSaveShowsAtOnce() throws {
        context.insert(Book(id: 1, title: "One"))
        try context.save()
        let background: Database.Context = Database.Context(database)
        for reader: Database.Context in [context, background] {
            _ = (reader.fetch(Book.self), reader.fetch(Book.self))
            let writer: Database.Context = Database.Context(database)
            writer.insert(Book(id: 1, title: "Changed \(ObjectIdentifier(reader))"))
            try writer.save()
            #expect(reader.fetch(Book.self).map(\.title) == ["Changed \(ObjectIdentifier(reader))"])
        }
    }

    /// The original and the copy share what tells whose they are, until the original is fetched again.
    @Test func aListFetchedAfterACopyWasInsertedIsFresh() throws {
        context.insert(Book(id: 1, title: "One"))
        let one: Book = try #require(context.fetch(Book.self, id: 1))
        context.insert(Tag(id: "x"), into: one.tags)
        func fetch() -> [Book] { context.fetch(Book.self, where: #Predicate { $0.title == "One" }) }
        _ = (fetch(), fetch())
        var copy: Book = fetch()[0]
        copy.id = 2
        copy.title = "Two"
        context.insert(copy)
        #expect(context.fetch(fetch()[0].tags).map(\.id) == ["x"])
    }

    /// The app can change an object the list shows without inserting it.
    @Test func objectsAreNotKept() throws {
        final class Object: Codable, Identifiable {
            var id: Int = 1
            var title: String = "One"
        }
        context.insert(Object())
        _ = (context.fetch(Object.self), context.fetch(Object.self))
        context.fetch(Object.self)[0].title = "Never inserted"
        #expect(context.fetch(Object.self)[0].title == "One")
    }

    final class Cover: Codable, Sendable {
        nonisolated(unsafe) var color: String
        init(_ color: String) { self.color = color }
    }
    struct Album: Codable, Identifiable, Sendable {
        struct Side: Codable, Sendable { var covers: [Cover]? = nil }
        var id: Int = 1
        var name: String = ""
        var side: Side = Side()
        @References var songs: [Song]
    }
    struct Song: Codable, Identifiable, Sendable {
        var id: Int = 1
        @Reference(from: \Album.songs) var album: Album?
    }

    /// Nor are values that hold an object somewhere inside, themselves or in a value they come with.
    @Test func valuesWithObjectsAreNotKept() throws {
        let album: Album = Album(side: Album.Side(covers: [Cover("red")]))
        context.insert(album)
        context.insert(Song(), into: album.songs)
        func albums() -> [Album] { context.fetch(Album.self, sortedBy: [SortDescriptor(\.name)]) }
        func songs() -> [Song] { context.fetch(Song.self, including: \.album) }
        _ = (albums(), albums(), songs(), songs())
        albums()[0].side.covers?[0].color = "Never inserted"
        songs()[0].album?.side.covers?[0].color = "Never inserted"
        #expect(albums()[0].side.covers?[0].color == "red")
        #expect(songs()[0].album?.side.covers?[0].color == "red")
        // One that comes without them is.
        #expect(context.drafts.connection.withLock { (drafts: inout Database.Connection) -> [Bool] in [drafts.types[Album.self].hasObjects, drafts.types[Song.self].hasObjects] } == [true, false])
    }

    /// Foundation's own values, though some keep objects inside, and a type that refers to itself, cost a list nothing.
    @Test func valuesOfFoundationAreKept() throws {
        struct Place: Codable, Identifiable {
            var id: UUID
            var link: URL?
            var links: [String: [URL]]
            var amount: Decimal
            var length: Measurement<UnitLength>
            var data: Data
            var date: Date
            @Asset<Data> var picture: URL?
            @References var near: [Place]
        }
        #expect(try !Database.Schema(for: Place.self).hasObjects)
        #expect(try !Database.Schema(for: Book.self).hasObjects)
    }

    /// A list past the most a context follows still updates, and so does one within, with what each read before never read again.
    @Test func anyNumberOfListsAreTold() throws {
        context.insert(Book(id: 1, title: "One"))
        func fetch(_ rank: Int) -> [Book] { context.fetch(Book.self, where: #Predicate { $0.rank < rank }) }
        let watches: [Watch] = try (1...300).map { (rank: Int) throws -> Watch in try Watch { _ = fetch(rank) } }
        context.insert(Book(id: 1, title: "Edited"))
        #expect(watches.allSatisfy { (watch: Watch) -> Bool in watch.isTold })
        #expect(fetch(1).map(\.title) == ["Edited"] && fetch(300).map(\.title) == ["Edited"])
        context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in #expect(drafts.followed.count <= 256) }
    }

    /// What a view asked once and never again, as a search does for each letter typed, is followed for some edits only. A list on the screen is
    /// kept all along, also one first read after more searches than a context follows.
    @Test func oldSearchesAreForgotten() throws {
        context.insert([Book(id: 1, title: "One", rank: 1), Book(id: 2, title: "Two", rank: 2)])
        try context.save()
        func search(_ text: String) -> [Book] { context.fetch(Book.self, where: #Predicate { $0.title == text }) }
        func shown() -> [Book] { context.fetch(Book.self, sortedBy: [SortDescriptor(\.rank)]) }
        for index: Int in 0..<300 { _ = search("None \(index)") }
        _ = (shown(), shown())
        #expect(kept == 1)
        for edit: Int in 0..<100 {
            let watch: Watch = try Watch { _ = shown() }
            context.insert(Book(id: 1, title: "Edit \(edit)", rank: 1))
            #expect(watch.isTold)
            #expect(kept == 1 && shown().first?.title == "Edit \(edit)")
        }
        #expect(context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Int in drafts.followed.count } == 1, "Only the list on the screen costs an edit.")
    }

    /// A list that no edit changes stays kept, and still hears of the one that does, however late.
    @Test func aListThatNoEditChangesStaysKept() throws {
        context.insert([Book(id: 1, title: "One", rank: 1), Book(id: 2, title: "Two", rank: 2)])
        try context.save()
        var isTold: Bool = true
        var watch: Watch = try Watch { }
        var bodies: Int = 0
        func shown() -> [Book] { context.fetch(Book.self, where: #Predicate { $0.rank > 1 }, sortedBy: [SortDescriptor(\.rank)]) }
        for edit: Int in 0..<300 {
            if isTold { watch = try Watch { _ = shown() }; bodies += 1 }
            context.insert(Book(id: 1, title: "Edit \(edit)", rank: 1))
            isTold = watch.isTold
        }
        #expect(bodies < 21, "\(bodies)")
        if isTold { watch = try Watch { _ = shown() } }
        #expect(kept == 1)
        context.insert(Book(id: 1, title: "In", rank: 3))
        #expect(watch.isTold && shown().map(\.id) == [2, 1])
    }

    /// A failed save deletes orphans and stamps failures, and one that succeeds clears the drafts.
    @Test func aListFollowsSavesAndRollbacks() async throws {
        context.insert(Book(id: 1, title: "One"))
        try await context.save()
        func titles() -> [String] { context.fetch(Book.self).map(\.title) }
        _ = (titles(), titles())
        context.insert(Book(id: 1, title: "Edited"))
        #expect(titles() == ["Edited"])
        context.rollback()
        #expect(titles() == ["One"])
        // Nothing reads the list between the edit and the save, nor before the context is told of it more than once.
        context.insert(Book(id: 1, title: "Saved"))
        try await context.save()
        context.update()
        context.update()
        #expect(titles() == ["Saved"])
        context.insert(Book(id: 1, title: "Typed"))
        #expect(kept == 1 && titles() == ["Typed"])
    }
}
