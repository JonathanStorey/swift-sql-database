#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
@testable import Database
import Foundation
import Synchronization
import Testing

/// Text sorts and compares one way everywhere, however its accents are stored: in an index, in a query and in a list that follows an edit.
@MainActor @Suite struct TextOrderTests {
    struct Label: Codable, Identifiable {
        var id: String
        var name: String
        var note: String? = nil
    }

    /// Each word of a few letters, some with accents of their own.
    private static let words: [String] = {
        let letters: [String] = ["e", "\u{E9}", "e\u{301}", "a", "z", "\u{304B}", "\u{304B}\u{3099}", "\u{AC00}", "\u{1100}\u{1161}", "\u{212B}", "\u{1F600}", "\u{915}\u{93C}", "\u{11A8}"]
        return letters + letters.flatMap { (first: String) -> [String] in letters.map { (second: String) -> String in first + second } }
    }()

    @Test func everyScalarSaidToBeComposedIs() {
        // Those that join the one before them are the second of a decomposition.
        var joining: Set<Unicode.Scalar> = []
        for scalar: Unicode.Scalar in (UInt32(0)...0x2FFFF).compactMap(Unicode.Scalar.init) where !(0xAC00...0xD7A3).contains(scalar.value) {
            joining.formUnion(String(Character(scalar)).decomposedStringWithCanonicalMapping.unicodeScalars.dropFirst())
        }
        for scalar: Unicode.Scalar in String.composed.joined().compactMap(Unicode.Scalar.init) {
            let isComposed: Bool = Array(String(Character(scalar)).precomposedStringWithCanonicalMapping.unicodeScalars) == [scalar]
            #expect(isComposed && scalar.properties.canonicalCombiningClass == .notReordered && !joining.contains(scalar), "\(String(scalar.value, radix: 16))")
        }
    }

    @Test func theOrderIsSwiftsForComposedTextAndNeverContradictsItself() {
        let composed: [String] = Self.words.map(\.decomposedStringWithCanonicalMapping.precomposedStringWithCanonicalMapping)
        for (left, first): (String, String) in zip(Self.words, composed) {
            for (right, second): (String, String) in zip(Self.words, composed) {
                let order: ComparisonResult = left.compareComposed(right)
                #expect(order == (first < second ? .orderedAscending : first == second ? .orderedSame : .orderedDescending), "\(left) \(right)")
                #expect(order == first.compareComposed(second))
                #expect((order == .orderedSame) == (left == right))
            }
        }
    }

    @Test func anIndexFindsTextHoweverItsAccentsAreStored() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(Self.words.enumerated().map { (index: Int, word: String) -> Label in Label(id: "\(index)", name: word) })
        try context.save()
        for _: Int in 0..<3 {
            for word: String in Self.words {
                let found: [String] = context.fetch(Label.self, where: #Predicate { $0.name == word }).map(\.name)
                #expect(found.count == Self.words.count { (other: String) -> Bool in other == word } && found.allSatisfy { (name: String) -> Bool in name == word })
            }
            // The save builds the index that the fetches asked for.
            context.insert(Label(id: "new", name: UUID().uuidString))
            try context.save()
        }
        let isBuilt: Bool = try database.connection.withLock { (connection: inout Database.Connection) throws -> Bool in
            let statement: OpaquePointer = try connection.statement("SELECT 1 FROM sqlite_schema WHERE type = 'index' AND name LIKE '%.name%SWIFT%'")
            defer { sqlite3_reset(statement) }
            return try connection.step(statement)
        }
        #expect(isBuilt)
    }

    /// A list kept in order as its values are edited is what its query finds.
    @Test(arguments: [SortOrder.forward, .reverse]) func aListFollowsEdits(order: SortOrder) throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert((0..<40).map { (id: Int) -> Label in Label(id: "\(id)", name: Self.words.randomElement()!, note: Self.words.randomElement()!) })
        try context.save()
        let reads: [() -> [String]] = [
            { () -> [String] in context.fetch(Label.self, sortedBy: [SortDescriptor(\.name, comparator: .lexical, order: order), SortDescriptor(\.id, comparator: .lexical)]).map(\.id) },
            { () -> [String] in context.fetch(Label.self, sortedBy: [SortDescriptor(\.note, comparator: .lexical, order: order), SortDescriptor(\.id, comparator: .lexical)], limit: 9).map(\.id) },
        ]
        for _: Int in 0..<300 {
            for read: () -> [String] in reads { _ = (read(), read()) }
            context.insert(Label(id: "\(Int.random(in: 0..<40))", name: Self.words.randomElement()!, note: .random() ? nil : Self.words.randomElement()!))
            for read: () -> [String] in reads {
                let (shown, found): ([String], [String]) = LiveListTests.read(in: context, read)
                #expect(shown == found)
            }
        }
    }

    /// A filter on which text comes first selects in a list, and in a count, what its query does.
    @Test func aFilterByOrderFollowsEdits() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert((0..<20).map { (id: Int) -> Label in Label(id: "\(id)", name: Self.words.randomElement()!) })
        try context.save()
        for _: Int in 0..<300 {
            let word: String = Self.words.randomElement()!
            let reads: [() -> [String]] = [
                { () -> [String] in context.fetch(Label.self, where: #Predicate { $0.name < word }).map(\.id).sorted() },
                { () -> [String] in context.fetch(Label.self, where: #Predicate { ("b"..<word).contains($0.name) || $0.name >= word }).map(\.id).sorted() },
                { () -> [String] in ["\(context.fetchCount(Label.self, where: #Predicate { $0.name > word }))"] },
            ]
            let watches: [(shown: [String], watch: MainContextTests.Watch)] = try reads.map { (read: () -> [String]) throws -> (shown: [String], watch: MainContextTests.Watch) in
                var shown: [String] = []
                _ = read()
                let watch: MainContextTests.Watch = try MainContextTests.Watch { shown = read() }
                return (shown: shown, watch: watch)
            }
            context.insert(Label(id: "\(Int.random(in: 0..<20))", name: Self.words.randomElement()!))
            for (read, before): (() -> [String], (shown: [String], watch: MainContextTests.Watch)) in zip(reads, watches) {
                let now: (shown: [String], found: [String]) = LiveListTests.read(in: context, read)
                #expect(now.shown == now.found && (before.watch.isTold || before.shown == now.found))
            }
        }
    }

    /// Such a list is kept, so an edit runs no query, for a type of any properties and id.
    @Test func aFilterByOrderIsKept() throws {
        struct Page: Codable, Identifiable {
            struct ID: Codable, Hashable { var book: Int; var number: Int }
            var id: ID
            var title: String
            var added: Date = Date(timeIntervalSinceReferenceDate: 1)
            @Asset var scan: Data? = nil
            @Reference var next: Page?
        }
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        func page(_ number: Int, _ title: String) -> Page { Page(id: Page.ID(book: 1, number: number), title: title, scan: Data([1])) }
        context.insert((1...4).map { (number: Int) -> Page in page(number, "b\(number)") })
        try context.save()
        let next: Page = try #require(context.fetch(Page.self, id: Page.ID(book: 1, number: 1)))
        context.insert(page(2, "b2"), into: next.next)
        try context.save()
        func shown() -> [Page] { context.fetch(Page.self, where: #Predicate { $0.title < "\u{E9}a" && $0.title != "x" }, sortedBy: [SortDescriptor(\.title, comparator: .lexical)]) }
        for (title, numbers): (String, [Int]) in [("a", [1, 2, 3, 4]), ("e\u{301}", [2, 3, 4, 1]), ("z", [2, 3, 4, 1]), ("e\u{301}b", [2, 3, 4]), ("b9", [2, 3, 4, 1])] {
            _ = (shown(), shown())
            var edited: Page = try #require(context.fetch(Page.self, id: Page.ID(book: 1, number: 1)))
            edited.title = title
            context.insert(edited)
            let isKept: Bool = context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Bool in
                guard let version: Int64 = try? drafts.dataVersion(of: "container") else { return false }
                return drafts.followed.values.contains { (followed: any Database.Context.Followed) -> Bool in (followed as? Database.Context.List<Page>)?.values(at: version) != nil }
            }
            #expect(isKept)
            #expect(shown().map(\.id.number) == numbers, "\(title)")
        }
    }

    /// Swift holds these two ids equal, and they are of two rows.
    @Test func idsThatLookTheSameAreTwo() async throws {
        let (one, two): (String, String) = ("\u{E9}", "e\u{301}")
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert([Label(id: one, name: "One"), Label(id: two, name: "Two")])
        try await context.save()
        await MainContextTests().turn()
        func names() -> [String] { context.fetch(Label.self, sortedBy: [SortDescriptor(\.name, comparator: .lexical)]).map(\.name) }
        for id: String in [one, two] {
            _ = (names(), names())
            context.insert(Label(id: id, name: id.unicodeScalars.count == 1 ? "One!" : "Two!"))
            #expect(names() == LiveListTests.read(in: context, names).found)
        }
        #expect(names() == ["One!", "Two!"])
        // A save of both tells of both.
        try await context.save()
        let watches: [MainContextTests.Watch] = try [one, two].map { (id: String) throws -> MainContextTests.Watch in try MainContextTests.Watch { _ = context.fetch(Label.self, id: id) } }
        let background: Database.Context = Database.Context(database)
        background.insert([Label(id: one, name: "One"), Label(id: two, name: "Two")])
        try await background.save()
        await MainContextTests().turn()
        #expect(watches.allSatisfy { (watch: MainContextTests.Watch) -> Bool in watch.isTold })
        #expect(names() == ["One", "Two"])
    }
}
