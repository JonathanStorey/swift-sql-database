#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
@testable import Database
import Foundation
import Synchronization
import Testing

/// Sorts by what SQLite has no order of its own for: an enum, by the place of its cases, and anything else, by Swift.
@Suite struct SwiftSortTests {
    /// Neither its cases nor their raw values are in its order.
    enum Priority: String, Codable, CaseIterable, Comparable, Sendable {
        case high = "it's high", low, medium = "\"medium\"", none

        private var place: Int { switch self { case .none: 0; case .low: 1; case .medium: 2; case .high: 3 } }
        static func < (left: Self, right: Self) -> Bool { left.place < right.place }
    }

    /// Of which two cases sort the same.
    enum Size: Int, Codable, CaseIterable, Comparable, Sendable {
        case small = 7, medium = -1, big = 3, bigger = 2

        static func < (left: Self, right: Self) -> Bool { left == .small && right != .small || left == .medium && right.rawValue > 0 && right != .small }
    }

    struct Version: Codable, Comparable, Sendable {
        var major: Int
        var minor: Int

        static func < (left: Self, right: Self) -> Bool { (left.major, left.minor) < (right.major, right.minor) }
    }

    struct Task: Codable, Identifiable, Sendable {
        var id: Int
        var title: String
        var nickname: String?
        var priority: Priority
        var hope: Priority?
        var size: Size
        var version: Version
        var length: Duration

        init(id: Int) {
            self.id = id
            title = id % 6 == 2 ? "" : String("bdaécA".dropFirst(id * 5 % 6).first!) + String(repeating: "x", count: id * 7 % 4)
            nickname = id % 3 == 0 ? nil : "\(id * 11 % 5)"
            priority = Priority.allCases[id * 7 % 4]
            hope = id % 4 == 1 ? nil : Priority.allCases[id * 3 % 4]
            size = Size.allCases[id * 5 % 4]
            version = Version(major: id * 7 % 3, minor: id * 5 % 11)
            length = .seconds(id * 13 % 17)
        }

        var shout: String { title.uppercased() + "!" }
        /// Each a stored value as it is, but for some.
        var name: String { nickname ?? title }
        var heading: String { title.isEmpty ? "zz" : title }
        var points: Int { max(version.minor, 4) }
        var early: String { id < 9 ? title : "" }
        var late: String { id > 9 ? title : "" }
        /// A stored value as it is.
        var alias: String? { nickname }
        var isUrgent: Int { priority == .high ? 1 : 0 }
    }

    /// Tasks saved, drafted over and deleted.
    private static func tasks() throws -> (context: Database.Context, all: [Task]) {
        let context: Database.Context = Database.Context(try Database())
        context.insert((0..<30).map { (id: Int) -> Task in Task(id: id) })
        try context.save()
        for id: Int in 0..<5 {
            var task: Task = Task(id: id + 40)
            task.id = id * 3
            context.insert(task)
        }
        context.delete(Task.self, id: 7)
        return (context: context, all: context.fetch(Task.self, sortedBy: [SortDescriptor(\.id)]))
    }

    static let inSQL: [SortDescriptor<Task>] = [SortOrder.forward, .reverse].flatMap { (order: SortOrder) -> [SortDescriptor<Task>] in
        [SortDescriptor(\.priority, order: order), SortDescriptor(\.hope, order: order), SortDescriptor(\.size, order: order), SortDescriptor(\.alias, order: order), SortDescriptor(\.version.minor, order: order)]
    }

    static let inSwift: [SortDescriptor<Task>] = [SortOrder.forward, .reverse].flatMap { (order: SortOrder) -> [SortDescriptor<Task>] in
        [SortDescriptor(\.shout, order: order), SortDescriptor(\.name, order: order), SortDescriptor(\.heading, order: order), SortDescriptor(\.early, order: order), SortDescriptor(\.late, order: order), SortDescriptor(\.points, order: order), SortDescriptor(\.isUrgent, order: order), SortDescriptor(\.title.count, order: order),
         SortDescriptor(\.priority.rawValue, order: order), SortDescriptor(\.version, order: order), SortDescriptor(\.length, order: order)]
    }

    /// Each alone, and before and after a stored value, all of them and the first few: as `sorted(using:)` has them, ties by their id.
    @Test func everySortIsAsSwiftHasIt() throws {
        let (context, all): (Database.Context, [Task]) = try Self.tasks()
        #expect(all.count == 29)
        for isSaved: Bool in [false, true] {
            if isSaved { try context.save() }
            for sort: SortDescriptor<Task> in Self.inSQL + Self.inSwift {
                for sorting: [SortDescriptor<Task>] in [[sort], [sort, SortDescriptor(\.title)], [SortDescriptor(\.size, order: .reverse), sort]] {
                    let expected: [Int] = all.sorted(using: sorting).map(\.id)
                    for limit: Int? in [nil, 0, 1, 7, 100] {
                        #expect(context.fetch(Task.self, sortedBy: sorting, limit: limit).map(\.id) == Array(expected.prefix(limit ?? .max)), "\(sorting), \(limit ?? -1)")
                    }
                    #expect(context.fetch(Task.self, where: #Predicate { $0.id > 9 }, sortedBy: sorting, limit: 4).map(\.id) == Array(expected.filter { $0 > 9 }.prefix(4)))
                }
            }
        }
    }

    @Test func onlyAnEnumIsLeftToTheDatabase() {
        let document: String = Database.Connection.document
        #expect(SortDescriptor(\Task.priority).sql(on: document) == "(CASE (\(document) ->> '$.priority') WHEN 'none' THEN 0 WHEN 'low' THEN 1 WHEN '\"medium\"' THEN 2 WHEN 'it''s high' THEN 3 END) ASC")
        #expect(SortDescriptor(\Task.size, order: .reverse).sql(on: document) == "(CASE (\(document) ->> '$.size') WHEN 7 THEN 0 WHEN -1 THEN 1 WHEN 3 THEN 2 WHEN 2 THEN 2 END) DESC")
        for sort: SortDescriptor<Task> in Self.inSQL { #expect(sort.sql(on: document) != nil, "\(sort)") }
        for sort: SortDescriptor<Task> in Self.inSwift { #expect(sort.sql(on: document) == nil, "\(sort)") }
    }

    /// The names of the indexes that fetches of tasks asked for.
    private static func indexes(of database: Database) throws -> [String] {
        try database.connection.withLock { (connection: inout Database.Connection) throws -> [String] in
            let statement: OpaquePointer = try connection.statement("SELECT name FROM main.sqlite_schema WHERE type = 'index' AND sql IS NOT NULL AND tbl_name = ?1")
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            try connection.bind(text: Database.tableName(for: Task.self), to: statement, at: 1)
            var names: [String] = []
            while try connection.step(statement) { names.append(String(cString: sqlite3_column_text(statement, 0))) }
            return names.filter { (name: String) -> Bool in name.contains("(") }
        }
    }

    /// A page by an enum gets an index, and is the same through it. One that Swift sorts gets none for its sort.
    @Test func onlyAnEnumIsIndexed() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        let all: [Task] = (0..<300).map { (id: Int) -> Task in Task(id: id) }
        context.insert(all)
        try context.save()
        for _: Int in 0..<3 { _ = Database.Context(database).fetch(Task.self, sortedBy: [SortDescriptor(\.shout)], limit: 5) }
        try database.commit()
        #expect(try Self.indexes(of: database).isEmpty)
        for turn: Int in 0..<3 {
            #expect(Database.Context(database).fetch(Task.self, sortedBy: [SortDescriptor(\.priority)], limit: 9).map(\.id) == Array(all.sorted(using: SortDescriptor(\.priority)).map(\.id).prefix(9)))
            if turn == 1 { try database.commit() }
        }
        let names: [String] = try Self.indexes(of: database)
        #expect(names.count == 1 && names[0].contains("CASE"), "\(names)")
        let plan: String = try context.drafts.connection.withLock { (drafts: inout Database.Connection) throws -> String in
            let order: String = SortDescriptor(\Task.priority).sql(on: Database.Connection.document)!
            let table: String = Database.tableName(for: Task.self)
            let statement: OpaquePointer = try drafts.statement("EXPLAIN QUERY PLAN SELECT id FROM container.\"\(table)\" AS shown WHERE \(PredicateSQL.isValue(Database.Connection.document)) ORDER BY \(order), id LIMIT 9")
            defer { sqlite3_reset(statement) }
            var lines: [String] = []
            while try drafts.step(statement) { lines.append(String(cString: sqlite3_column_text(statement, 3))) }
            return lines.joined(separator: "\n")
        }
        #expect(plan.contains("CASE") && !plan.contains("TEMP B-TREE"), "\(plan)")
    }

    /// Each computed property is a list of its own, which its SQL alone would not tell.
    @Test func eachIsAListOfItsOwn() {
        let context: Database.Context = Database.Context(try! Database())
        func query(_ sort: SortDescriptor<Task>) -> AnyHashable { context.query(Task.self, where: nil, sortedBy: [sort], limit: 5) }
        #expect(query(SortDescriptor(\.shout)) == query(SortDescriptor(\.shout)))
        let others: [AnyHashable] = [query(SortDescriptor(\.shout, order: .reverse)), query(SortDescriptor(\.name)), query(SortDescriptor(\.version)), query(SortDescriptor(\.id))]
        #expect(!others.contains(query(SortDescriptor(\.shout))))
    }
}
