import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning

/// Fetches and counts at random, each compared with Swift's own filter and sort over a model of what the context shows. The same for a
/// seed every run.
///
/// The conditions are few enough to come back, so saves build their indexes, and the values many enough for a context to choose among
/// every way of reading them.
@Suite struct RandomFetchTests {
    struct Entry: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        /// `rare` for one in a hundred, `last` for those of the highest rank, and `common` or `other` for the rest.
        var kind: String
        var title: String
        /// In no order the entries are stored in.
        var rank: Int
        /// In the order they are stored in.
        var added: Int
        /// In that order within each of ten runs, as dates from as many devices are.
        var logged: Double
        var note: String?

        init(id: Int) {
            self.id = id
            rank = id * 7_919 % 1_500
            kind = rank >= 1_440 ? "last" : id % 100 == 7 ? "rare" : id % 2 == 0 ? "common" : "other"
            title = "Entry \(id)"
            added = id
            logged = Double(id % 150 * 10 + id / 150)
            note = id % 3 == 0 ? nil : "Note \(id % 7)"
        }
    }

    typealias Test = any StandardPredicateExpression<Bool>
    typealias Value = PredicateExpressions.Variable<Entry>

    /// A test of one value, from constants chosen once: read again and again, it is the same.
    static func leaf(using generator: inout SeededGenerator) -> (Value) -> Test {
        func read<V>(_ value: Value, _ keyPath: any KeyPath<Entry, V> & Sendable) -> PredicateExpressions.KeyPath<Value, V> { PredicateExpressions.build_KeyPath(root: value, keyPath: keyPath) }
        let edge: Int = [-1, 8, 150, 700, 1_300, 1_440, 1_490, 2_000].randomElement(using: &generator)!
        let isAbove: Bool = Bool.random(using: &generator)
        let kind: String = ["rare", "last", "common", "none"].randomElement(using: &generator)!
        let text: String = ["Entry 1", "9", "Page", "ntry"].randomElement(using: &generator)!
        switch Int.random(in: 0..<10, using: &generator) {
        case 0, 1: return { (entry: Value) -> Test in PredicateExpressions.build_Equal(lhs: read(entry, \.kind), rhs: PredicateExpressions.build_Arg(kind)) }
        case 2: return { (entry: Value) -> Test in PredicateExpressions.build_NotEqual(lhs: read(entry, \.kind), rhs: PredicateExpressions.build_Arg(kind)) }
        case 3, 4: return { (entry: Value) -> Test in PredicateExpressions.build_Comparison(lhs: read(entry, \.rank), rhs: PredicateExpressions.build_Arg(edge), op: isAbove ? .greaterThan : .lessThanOrEqual) }
        case 5: return { (entry: Value) -> Test in PredicateExpressions.build_Comparison(lhs: read(entry, \.added), rhs: PredicateExpressions.build_Arg(edge), op: isAbove ? .greaterThanOrEqual : .lessThan) }
        case 6: return { (entry: Value) -> Test in PredicateExpressions.build_Comparison(lhs: read(entry, \.logged), rhs: PredicateExpressions.build_Arg(Double(edge)), op: isAbove ? .greaterThan : .lessThan) }
        case 7, 8: return { (entry: Value) -> Test in PredicateExpressions.build_contains(read(entry, \.title), PredicateExpressions.build_Arg(text)) }
        default: return { (entry: Value) -> Test in PredicateExpressions.build_Equal(lhs: read(entry, \.note), rhs: PredicateExpressions.build_NilLiteral()) }
        }
    }

    /// One test, or a few joined by `&&`, `||` and `!`.
    static func predicate(using generator: inout SeededGenerator) -> Predicate<Entry> {
        func both<L: StandardPredicateExpression<Bool>, R: StandardPredicateExpression<Bool>>(_ lhs: L, _ rhs: R) -> Test { PredicateExpressions.build_Conjunction(lhs: lhs, rhs: rhs) }
        func either<L: StandardPredicateExpression<Bool>, R: StandardPredicateExpression<Bool>>(_ lhs: L, _ rhs: R) -> Test { PredicateExpressions.build_Disjunction(lhs: lhs, rhs: rhs) }
        func not<E: StandardPredicateExpression<Bool>>(_ test: E) -> Test { PredicateExpressions.build_Negation(test) }
        let (first, second, third): ((Value) -> Test, (Value) -> Test, (Value) -> Test) = (leaf(using: &generator), leaf(using: &generator), leaf(using: &generator))
        let form: Int = Int.random(in: 0..<10, using: &generator)
        return Predicate<Entry> { (entry: Value) -> Test in
            switch form {
            case 0...3: first(entry)
            case 4, 5: both(first(entry), second(entry))
            case 6, 7: either(first(entry), second(entry))
            case 8: both(not(first(entry)), either(second(entry), third(entry)))
            default: either(both(first(entry), second(entry)), third(entry))
            }
        }
    }

    @Test(arguments: 1...4 as ClosedRange<UInt64>) func everyFetchIsAsSwiftGivesIt(seed: UInt64) throws {
        var generator: SeededGenerator = SeededGenerator(state: seed)
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        var saved: [Int: Entry] = Dictionary(uniqueKeysWithValues: (0..<1_500).map { (id: Int) -> (Int, Entry) in (id, Entry(id: id)) })
        context.insert(saved.values.sorted { $0.id < $1.id })
        try context.save()
        var shown: [Int: Entry] = saved
        // The first asks for an index that holds all the second tests.
        let title: String = "Entry 12"
        let predicates: [Predicate<Entry>?] = [nil, #Predicate { $0.title == title }, #Predicate { $0.title.contains(title) }] + (0..<10).map { (_: Int) -> Predicate<Entry>? in Self.predicate(using: &generator) }
        for _ in 0..<2 { _ = try context.fetch(Entry.self, where: predicates[1]) }
        // Built before the others are asked for, as a table keeps only a few.
        try database.commit()
        let sorts: [[SortDescriptor<Entry>]] = [
            [], [], [SortDescriptor(\Entry.rank)], [SortDescriptor(\Entry.rank, order: .reverse)], [SortDescriptor(\Entry.added)],
            [SortDescriptor(\Entry.kind, comparator: .lexical), SortDescriptor(\Entry.rank)],
        ]
        /// How often each way of reading the container was taken.
        var ways: [String: Int] = [:]
        for step: Int in 0..<160 {
            switch Int.random(in: 0..<12, using: &generator) {
            case 0, 1:
                for _ in 0..<[1, 5, 60].randomElement(using: &generator)! {
                    let id: Int = Int.random(in: 0..<1_520, using: &generator)
                    if Bool.random(using: &generator) {
                        // A value as another begins, under its own id.
                        var entry: Entry = Entry(id: Int.random(in: 0..<1_500, using: &generator))
                        entry.id = id
                        context.insert(entry)
                        shown[id] = entry
                    } else {
                        context.delete(Entry.self, id: id)
                        shown[id] = nil
                    }
                }
            case 2, 3:
                try context.save()
                saved = shown
            case 4:
                context.rollback()
                shown = saved
            default: break
            }
            let predicate: Predicate<Entry>? = predicates.randomElement(using: &generator)!
            let sort: [SortDescriptor<Entry>] = sorts.randomElement(using: &generator)!
            let limit: Int? = [nil, nil, 1, 20, 200].randomElement(using: &generator)!
            let all: [Entry] = try shown.values.filter { (entry: Entry) throws -> Bool in try predicate?.evaluate(entry) ?? true }.sorted(using: sort + [SortDescriptor(\Entry.id)])
            let fetched: [Entry] = try context.fetch(Entry.self, where: predicate, sortedBy: sort, limit: limit)
            let read: Comment = "step \(step), \(String(describing: predicate)), sorted by \(sort.count), limit \(limit ?? -1)"
            #expect(try context.fetchCount(Entry.self, where: predicate) == all.count, read)
            if sort.isEmpty, let limit {
                // Any few of them.
                #expect(fetched.count == min(limit, all.count) && Set(fetched.map(\.id)).count == fetched.count, read)
                #expect(fetched.allSatisfy { (entry: Entry) -> Bool in all.contains(entry) }, read)
            } else {
                #expect((sort.isEmpty ? fetched.sorted { $0.id < $1.id } : fetched) == Array(all.prefix(limit ?? .max)), read)
            }

            let document: String = Database.Connection.document
            let name: String = try context.drafts.connection.withLock { (drafts: inout Database.Connection) throws -> String in
                let query: PredicateSQL? = try predicate.map { (predicate: Predicate<Entry>) throws -> PredicateSQL in try PredicateSQL(predicate, on: document, isPage: !sort.isEmpty && limit != nil) }
                let way: Database.Connection.Way = try drafts.way(through: Database.tableName(for: Entry.self), where: query, orderedBy: sort.map { (sort: SortDescriptor<Entry>) -> String in sort.sql(on: document)! }, limit: limit)
                return way.steps != nil ? "walk" : way.source.contains("INDEXED BY") ? "covering index" : way.test.hasPrefix("+") ? "table" : "search"
            }
            ways[name, default: 0] += 1
        }
        for name: String in ["walk", "covering index", "table", "search"] { #expect(ways[name, default: 0] > 0, "\(name)") }
    }

    /// 3,000 entries whose titles say `match` for those `isMatch` picks, all but `unreadable` as this app reads them, and an index in the
    /// order they were added in, which a page by it walks until it gives up for the table.
    static func database(isMatch: (Int) -> Bool, unreadable: Set<Int> = []) throws -> Database {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        context.insert((0..<3_000).filter { !unreadable.contains($0) }.map { (id: Int) -> Entry in Self.entry(id, isMatch: isMatch(id)) })
        try context.save()
        for id: Int in unreadable {
            // Another version of the app wrote a rank this one cannot read.
            let json: String = #"{"id":\#(id),"kind":"other","title":"match","rank":"first","added":\#(id),"logged":0}"#
            try database.insert(Database.Row(id: .number("\(id)"), schema: nil, modified: Date(), ours: try JSONBEncoder().encode(parsing: json)), into: Database.tableName(for: Entry.self))
        }
        for _ in 0..<2 { _ = try context.fetch(Entry.self, sortedBy: [SortDescriptor(\Entry.added)], limit: 3) }
        try database.commit()
        return database
    }

    static func entry(_ id: Int, isMatch: Bool) -> Entry {
        var entry: Entry = Entry(id: id)
        entry.title = isMatch ? "match" : "other"
        return entry
    }

    /// The first `limit` matches in the order they were added in.
    static func page(in context: Database.Context, limit: Int) throws -> [Int] {
        try context.fetch(Entry.self, where: #Predicate { $0.title.contains("match") }, sortedBy: [SortDescriptor(\Entry.added)], limit: limit).map(\.id)
    }

    /// Whether `context` read a page's end from the table.
    static func gaveUp(_ context: Database.Context) -> Bool {
        context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Bool in drafts.statements.keys.contains { (sql: String) -> Bool in sql.contains("ORDER BY") && sql.contains("+" + Database.Connection.document) } }
    }

    @Test func aWalkThatGivesUpPassesValuesItCannotRead() throws {
        func isMatch(_ id: Int) -> Bool { id < 30 || id >= 2_960 }
        let unreadable: Set<Int> = [0, 7, 8, 29, 2_960, 2_975, 2_999]
        let context: Database.Context = Database.Context(try Self.database(isMatch: isMatch, unreadable: unreadable))
        let readable: [Int] = (0..<3_000).filter { (id: Int) -> Bool in isMatch(id) && !unreadable.contains(id) }
        for limit: Int in 1...70 { #expect(try Self.page(in: context, limit: limit) == Array(readable.prefix(limit)), "limit \(limit)") }
        #expect(Self.gaveUp(context))
    }

    /// An entry that says when it is read.
    struct Watched: Codable, Identifiable {
        let id: Int
        var title: String
        let added: Int

        /// Run once, when an entry that matches is next read: the library also reads made-up ones, to learn the properties.
        static let onRead: Mutex<(@Sendable () -> Void)?> = Mutex(nil)

        init(id: Int, isMatch: Bool) {
            self.id = id
            title = isMatch ? "match" : "other"
            added = id
        }

        init(from decoder: any Decoder) throws {
            let container: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(Int.self, forKey: .id)
            title = try container.decode(String.self, forKey: .title)
            added = try container.decode(Int.self, forKey: .added)
            guard title == "match" else { return }
            Self.onRead.withLock { (onRead: inout (@Sendable () -> Void)?) -> (@Sendable () -> Void)? in
                defer { onRead = nil }
                return onRead
            }?()
        }
    }

    /// Another context moves the second match while the page reads its first, before it gives up its walk: the page still ends as the
    /// container was when it began. In a file, as one in memory cannot be saved while it is read.
    @Test func aWalkThatGivesUpReadsOneSave() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
        defer { for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let database: Database = try Database(at: url)
        defer { try? database.close() }
        let context: Database.Context = Database.Context(database)
        context.insert((0..<3_000).map { (id: Int) -> Watched in Watched(id: id, isMatch: id == 5 || id == 2_980) })
        try context.save()
        for _ in 0..<2 { _ = try context.fetch(Watched.self, sortedBy: [SortDescriptor(\Watched.added)], limit: 3) }
        try database.commit()
        func page() throws -> [Int] { try context.fetch(Watched.self, where: #Predicate { $0.title.contains("match") }, sortedBy: [SortDescriptor(\Watched.added)], limit: 10).map(\.id) }
        let isSaved: Mutex<Bool> = Mutex(false)
        Watched.onRead.withLock { (onRead: inout (@Sendable () -> Void)?) -> Void in
            onRead = {
                let writing: Database.Context = Database.Context(database)
                writing.insert([Watched(id: 2_980, isMatch: false), Watched(id: 2_990, isMatch: true)])
                isSaved.withLock { (isSaved: inout Bool) -> Void in isSaved = (try? writing.save()) != nil }
            }
        }
        #expect(try page() == [5, 2_980])
        #expect(isSaved.withLock { (isSaved: inout Bool) -> Bool in isSaved })
        #expect(try page() == [5, 2_990])
        #expect(Self.gaveUp(context))
    }
}
