#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
@testable import Database
import Testing
import Versioning

/// A context's list fetch: its drafts and its container's rows filtered, sorted and limited together in one query.
/// Each result is checked against Swift, from a second context holding the same drafts: its fetches by id, filtered
/// by `Predicate.evaluate` and sorted by `sorted(using:)`.
@Suite struct ListFetchTests {
    /// Checks that `context` lists, by `predicate`, `sort` and `limit`, exactly the items Swift gives from `twin`'s
    /// fetches by id of `ids`: in the same order when sorted, otherwise as the same set, or any of them up to `limit`.
    static func check(
        _ context: Database.Context, against twin: Database.Context, ids: ClosedRange<Int>, where predicate: Predicate<Item>? = nil,
        sortedBy sort: [SortDescriptor<Item>] = [], limit: Int? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let listed: [Int] = context.fetch(Item.self, where: predicate, sortedBy: sort, limit: limit).map(\.id)
        var shown: [Item] = try ids.compactMap { (id: Int) throws -> Item? in twin.fetch(Item.self, id: id) }
        if let predicate { shown = shown.filter { (item: Item) -> Bool in (try? predicate.evaluate(item)) ?? false } }
        let all: [Int] = (sort.isEmpty ? shown : shown.sorted(using: sort + [SortDescriptor(\Item.id)])).map(\.id)
        let expected: [Int] = limit.map { (limit: Int) -> [Int] in Array(all.prefix(limit)) } ?? all
        // A count is of every value the predicate selects, whatever the sort and limit.
        #expect(context.fetchCount(Item.self, where: predicate) == shown.count, sourceLocation: sourceLocation)
        if !sort.isEmpty {
            #expect(listed == expected, sourceLocation: sourceLocation)
        } else if limit == nil {
            #expect(Set(listed) == Set(expected) && listed.count == expected.count, sourceLocation: sourceLocation)
        } else {
            #expect(listed.count == expected.count && Set(listed).isSubset(of: Set(all)), sourceLocation: sourceLocation)
        }
    }

    /// Runs `change` on both contexts, so they hold the same drafts.
    static func both(_ context: Database.Context, _ twin: Database.Context, _ change: (Database.Context) -> Void) {
        change(context)
        change(twin)
    }

    /// Lists ``PredicateTests/items`` in `database` under drafts that edit, delete, insert, and insert then delete,
    /// then again once the drafts are saved.
    static func listsDraftsAndSavedRowsTogether(_ database: Database) throws {
        let seeding: Database.Context = Database.Context(database)
        for item: Item in PredicateTests.items { seeding.insert(item) }
        try seeding.save()
        let context: Database.Context = Database.Context(database)
        let twin: Database.Context = Database.Context(database)
        var edited: Item = PredicateTests.items[1]
        edited.title = "Zed"
        edited.rank = 9
        var added: Item = PredicateTests.items[0]
        added.id = 6
        added.title = "Alpha"
        added.rank = 4
        var gone: Item = added
        gone.id = 7
        both(context, twin) { (context: Database.Context) -> Void in
            context.insert(edited)
            context.delete(Item.self, id: 3)
            context.insert(added)
            context.insert(gone)
            context.delete(Item.self, id: 7)
        }

        // The draft hides the row it edits, and the deletion the row it deletes.
        #expect(context.fetch(Item.self, where: #Predicate<Item> { $0.title == "cafe\u{301}" }).isEmpty)
        #expect(context.fetch(Item.self, where: #Predicate<Item> { $0.rank == 0 }).isEmpty)
        #expect(context.fetch(Item.self, where: #Predicate<Item> { $0.rank == 9 }).map(\.title) == ["Zed"])
        #expect(context.fetch(Item.self, limit: 0).isEmpty)

        for _ in 0..<2 {
            try check(context, against: twin, ids: 1...7)
            try check(context, against: twin, ids: 1...7, where: #Predicate<Item> { $0.rank > 2 })
            try check(context, against: twin, ids: 1...7, sortedBy: [SortDescriptor(\Item.title)])
            try check(context, against: twin, ids: 1...7, sortedBy: [SortDescriptor(\Item.rank, order: .reverse)], limit: 2)
            try check(context, against: twin, ids: 1...7, where: #Predicate<Item> { !$0.isDone }, sortedBy: [SortDescriptor(\Item.score)], limit: 3)
            try check(context, against: twin, ids: 1...7, where: #Predicate<Item> { $0.tags.contains("a") }, sortedBy: [SortDescriptor(\Item.title, order: .reverse)])
            try check(context, against: twin, ids: 1...7, limit: 3)
            try check(context, against: twin, ids: 1...7, sortedBy: [SortDescriptor(\Item.rank), SortDescriptor(\Item.price, order: .reverse)], limit: 10)
            // Saved, the drafts are the container's rows, and the twin's drafts change nothing.
            try context.save()
        }
    }

    @Test func listsTheSameThroughIndexes() throws {
        // Indexes on the very terms a fetch spells, so SQLite answers through them, which must change no result.
        let database: Database = try Database()
        let terms: [String] = [
            SortDescriptor(\Item.title).sql(on: Database.Connection.document)!,
            SortDescriptor(\Item.rank).sql(on: Database.Connection.document)!,
        ]
        // The table, made by the items' first write, which writing them again leaves as it is.
        let seeding: Database.Context = Database.Context(database)
        for item: Item in PredicateTests.items { seeding.insert(item) }
        try seeding.save()
        database.connection.withLock { (connection: inout Database.Connection) -> Void in
            for (index, term): (Int, String) in terms.enumerated() {
                #expect(sqlite3_exec(connection.handle, #"CREATE INDEX "Item.\#(index)" ON "Item" (\#(term))"#, nil, nil, nil) == SQLITE_OK)
            }
        }
        try ListFetchTests.listsDraftsAndSavedRowsTogether(database)
    }

    @Test func aShapeFetchedTwiceGetsTheIndexItReadsThrough() throws {
        let database: Database = try PredicateTests.database()
        let context: Database.Context = Database.Context(database)
        let document: String = Database.Connection.document
        /// The names of the indexes fetches built on the items' table.
        func built() -> [String] {
            database.connection.withLock { (connection: inout Database.Connection) -> [String] in
                var statement: OpaquePointer? = nil
                sqlite3_prepare_v2(connection.handle, #"SELECT name FROM sqlite_schema WHERE tbl_name = 'Item' AND name LIKE 'Item(%'"#, -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                var names: [String] = []
                while sqlite3_step(statement) == SQLITE_ROW { names.append(String(cString: sqlite3_column_text(statement, 0))) }
                return names
            }
        }
        /// How SQLite reads the container's rows for a fetch of this shape, as the fetch spells its query: each step
        /// of its plan, such as `SEARCH shown USING INDEX …`.
        func plan(_ predicate: Predicate<Item>?, _ sort: [SortDescriptor<Item>]) throws -> [String] {
            let condition: String = try predicate.map { (predicate: Predicate<Item>) throws -> String in
                " AND " + (try PredicateSQL(predicate, on: document).condition)
            } ?? ""
            let order: String = sort.isEmpty ? "" : " ORDER BY " + sort.map { (descriptor: SortDescriptor<Item>) -> String in descriptor.sql(on: document)! }.joined(separator: ", ") + ", id LIMIT 2"
            let sql: String = #"EXPLAIN QUERY PLAN SELECT \#(document) FROM "Item" AS shown WHERE \#(document) IS NOT NULL AND \#(document) != x'00'"# + condition + order
            return database.connection.withLock { (connection: inout Database.Connection) -> [String] in
                var statement: OpaquePointer? = nil
                sqlite3_prepare_v2(connection.handle, sql, -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                var steps: [String] = []
                while sqlite3_step(statement) == SQLITE_ROW { steps.append(String(cString: sqlite3_column_text(statement, 3))) }
                return steps
            }
        }
        /// Fetches the shape twice, checking that neither fetch builds anything and the next commit builds one index, in
        /// place of another when `replacing`, that both list the same, and that the shape reads through an index,
        /// without a sort of its own.
        func twice(_ predicate: Predicate<Item>?, _ sort: [SortDescriptor<Item>], replacing: Bool = false, sourceLocation: SourceLocation = #_sourceLocation) throws {
            let before: Int = built().count - (replacing ? 1 : 0)
            let first: [Int] = context.fetch(Item.self, where: predicate, sortedBy: sort, limit: sort.isEmpty ? nil : 2).map(\.id)
            #expect(built().count == before + (replacing ? 1 : 0), sourceLocation: sourceLocation)
            let second: [Int] = context.fetch(Item.self, where: predicate, sortedBy: sort, limit: sort.isEmpty ? nil : 2).map(\.id)
            #expect(built().count == before + (replacing ? 1 : 0), sourceLocation: sourceLocation)
            try database.commit()
            #expect(built().count == before + 1, sourceLocation: sourceLocation)
            #expect(sort.isEmpty ? Set(second) == Set(first) : second == first, sourceLocation: sourceLocation)
            let steps: [String] = try plan(predicate, sort)
            #expect(steps.contains { (step: String) -> Bool in step.contains("USING INDEX Item(") }, "\(steps)", sourceLocation: sourceLocation)
            #expect(!steps.contains { (step: String) -> Bool in step.contains("TEMP B-TREE") }, "\(steps)", sourceLocation: sourceLocation)
        }

        let title: String = "Plan"
        // A page of the open items by title: their test, then the sort and the id that breaks its ties.
        try twice(#Predicate<Item> { $0.isDone == false }, [SortDescriptor(\Item.title)])
        // A shape whose columns begin the page's index, which serves it: no index of its own.
        for _ in 0..<2 { _ = context.fetch(Item.self, where: #Predicate<Item> { $0.isDone == false }) }
        try database.commit()
        #expect(built().count == 1)
        #expect(try plan(#Predicate<Item> { $0.isDone == false }, []).contains { (step: String) -> Bool in step.contains("USING INDEX Item(") })
        // A lookup of text, compared as Swift compares it, through the index's collation.
        try twice(#Predicate<Item> { $0.title == title }, [])
        // Structural comparison alone scans. A selective scalar term can still use its index.
        let tags = ["café"]
        let scan = try plan(#Predicate<Item> { $0.tags == tags }, [])
        #expect(scan.contains { $0.contains("SCAN shown") })
        let search = try plan(#Predicate<Item> { $0.title == title && $0.tags == tags }, [])
        #expect(search.contains { $0.contains("SEARCH shown USING INDEX") })
        // A range, a stored Bool tested alone, and the constant on the left.
        try twice(#Predicate<Item> { 1 < $0.rank && $0.isDone }, [])
        // A sort alone, in reverse.
        try twice(nil, [SortDescriptor(\Item.rank, order: .reverse)])
        // Sorts alone up to the cap: a date, optional text, a Decimal's exact text, and text in reverse.
        let more: [[SortDescriptor<Item>]] = [
            [SortDescriptor(\Item.due)], [SortDescriptor(\Item.subtitle)], [SortDescriptor(\Item.price)], [SortDescriptor(\Item.title, order: .reverse)],
        ]
        for sort: [SortDescriptor<Item>] in more.prefix(Database.indexesPerTable - 4) { try twice(nil, sort) }
        #expect(built().count == Database.indexesPerTable)

        // Past the cap, while every index serves a shape asked for in this launch, a shape reads without one.
        let byScore: [SortDescriptor<Item>] = [SortDescriptor(\Item.score)]
        for _ in 0..<2 { _ = context.fetch(Item.self, sortedBy: byScore, limit: 2) }
        try database.commit()
        #expect(built().count == Database.indexesPerTable)
        #expect(!built().contains { (name: String) -> Bool in name.contains("score") })

        // A later launch, which has asked for nothing yet, asks for the page's shape once, then the new shape twice:
        // an index no fetch asked for in this launch gives way, never the page's.
        database.indexes.withLock { (requests: inout Database.IndexRequests) -> Void in requests = (asked: [:], wanted: [:]) }
        let page: [String] = built().filter { (name: String) -> Bool in name.contains("title") && name.contains("isDone") }
        _ = context.fetch(Item.self, where: #Predicate<Item> { $0.isDone == false }, sortedBy: [SortDescriptor(\Item.title)], limit: 2)
        try twice(nil, byScore, replacing: true)
        #expect(built().count == Database.indexesPerTable)
        #expect(built().contains { (name: String) -> Bool in name.contains("score") })
        #expect(page.count == 1 && built().contains(page[0]))
        // A fetch with nothing to search reads every row, and asks for nothing.
        for _ in 0..<2 { _ = context.fetch(Item.self, where: #Predicate<Item> { $0.tags.contains("a") }) }
        try database.commit()
        #expect(built().count == Database.indexesPerTable)
    }

    /// The names of the indexes fetches built on the items' table.
    static func built(on database: Database) -> Set<String> {
        database.connection.withLock { (connection: inout Database.Connection) -> Set<String> in
            var statement: OpaquePointer? = nil
            sqlite3_prepare_v2(connection.handle, #"SELECT name FROM sqlite_schema WHERE tbl_name = 'Item' AND name LIKE 'Item(%'"#, -1, &statement, nil)
            defer { sqlite3_finalize(statement) }
            var names: Set<String> = []
            while sqlite3_step(statement) == SQLITE_ROW { names.insert(String(cString: sqlite3_column_text(statement, 0))) }
            return names
        }
    }

    /// `column` of each row SQLite answers `EXPLAIN` and `selection` with, for the container's items `predicate` selects.
    static func explain(_ selection: String, _ predicate: Predicate<Item>, in database: Database, column: Int32) throws -> [String] {
        let document: String = Database.Connection.document
        let query: PredicateSQL = try PredicateSQL(predicate, on: document)
        let condition: String = (query.testsValue ? "" : PredicateSQL.isValue(document) + " AND ") + query.condition
        return database.connection.withLock { (connection: inout Database.Connection) -> [String] in
            var statement: OpaquePointer? = nil
            sqlite3_prepare_v2(connection.handle, #"EXPLAIN \#(selection) FROM "Item" AS shown WHERE "# + condition, -1, &statement, nil)
            defer { sqlite3_finalize(statement) }
            var found: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW { found.append(String(cString: sqlite3_column_text(statement, column))) }
            return found
        }
    }

    @Test func aCountReadsItsIndexAlone() throws {
        let database: Database = try PredicateTests.database()
        let context: Database.Context = Database.Context(database)
        let predicate: Predicate<Item> = #Predicate<Item> { $0.rank > 0 }
        #expect(try ListFetchTests.explain("SELECT count(*)", predicate, in: database, column: 1).contains("Column"))
        for _ in 0..<2 { #expect(context.fetchCount(Item.self, where: predicate) == PredicateTests.items.count { (item: Item) -> Bool in item.rank > 0 }) }
        try database.commit()
        // Nothing reads a column of a row, which a deletion would need.
        #expect(try !ListFetchTests.explain("SELECT count(*)", predicate, in: database, column: 1).contains("Column"))
        // A row deleted leaves the index, though the row stays until the server has the deletion, and one made again returns.
        context.delete(Item.self, id: 1)
        try context.save()
        #expect(context.fetchCount(Item.self, where: predicate) == PredicateTests.items.dropFirst().count { (item: Item) -> Bool in item.rank > 0 })
        context.insert(PredicateTests.items[0])
        try context.save()
        #expect(context.fetchCount(Item.self, where: predicate) == PredicateTests.items.count { (item: Item) -> Bool in item.rank > 0 })
    }

    /// A fetch reads the container through an index only when that searches, sorts or answers its test: through any other, SQLite would
    /// open every row out of order.
    @Test func aWholeTableIsReadInItsOwnOrder() throws {
        let database: Database = try PredicateTests.database()
        let context: Database.Context = Database.Context(database)
        /// The indexes on the items' `columns`, by how each begins, that `read` goes through, as SQLite plans each statement it leaves.
        func indexes(on columns: [String] = ["rank", "title"], _ read: () throws -> Void) throws -> Set<String> {
            context.forgetLists()
            context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in
                for statement: OpaquePointer in drafts.statements.values { sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_RUN, 1) }
            }
            try read()
            return context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Set<String> in
                var names: Set<String> = []
                for (sql, kept): (String, OpaquePointer) in drafts.statements where sqlite3_stmt_status(kept, SQLITE_STMTSTATUS_RUN, 0) > 0 && !sql.contains("sqlite_schema") {
                    var statement: OpaquePointer? = nil
                    sqlite3_prepare_v2(drafts.handle, "EXPLAIN QUERY PLAN " + sql, -1, &statement, nil)
                    defer { sqlite3_finalize(statement) }
                    while sqlite3_step(statement) == SQLITE_ROW {
                        let step: String = String(cString: sqlite3_column_text(statement, 3))
                        for column: String in columns where step.contains("INDEX Item(") && step.contains("'$.\(column)") { names.insert(column) }
                    }
                }
                return names
            }
        }
        /// Whether a count reads a value from the JSON of a row rather than from an index, as SQLite compiles it.
        func readsJSON(_ predicate: Predicate<Item>) throws -> Bool {
            _ = try indexes { _ = context.fetchCount(Item.self, where: predicate) }
            return context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Bool in
                drafts.statements.filter { (sql: String, kept: OpaquePointer) -> Bool in sql.contains("AS shown") && sqlite3_stmt_status(kept, SQLITE_STMTSTATUS_RUN, 0) > 0 }.contains { (sql: String, _: OpaquePointer) -> Bool in
                    var statement: OpaquePointer? = nil
                    sqlite3_prepare_v2(drafts.handle, "EXPLAIN " + sql, -1, &statement, nil)
                    defer { sqlite3_finalize(statement) }
                    while sqlite3_step(statement) == SQLITE_ROW { if let operand: UnsafePointer<UInt8> = sqlite3_column_text(statement, 5), String(cString: operand).hasPrefix("->>") { return true } }
                    return false
                }
            }
        }
        let byScore: [SortDescriptor<Item>] = [SortDescriptor(\Item.score)]
        let whole: [Predicate<Item>?] = [
            nil,
            #Predicate<Item> { $0.tags.contains("a") },
            #Predicate<Item> { $0.subtitle == nil },
            #Predicate<Item> { $0.rank != 0 && $0.tags.contains("a") },
            #Predicate<Item> { $0.rank > 0 || $0.tags.contains("a") },
        ]
        func check() throws {
            for predicate: Predicate<Item>? in whole {
                #expect(try indexes { _ = context.fetch(Item.self, where: predicate) }.isEmpty)
                #expect(try indexes { _ = context.fetch(Item.self, where: predicate, sortedBy: byScore, limit: 2) }.isEmpty)
                if predicate != nil { #expect(try indexes { _ = context.fetchCount(Item.self, where: predicate) }.isEmpty) }
            }
        }
        try check()
        // An index on the rank, and one on the title.
        let title: String = "Plan"
        for _ in 0..<2 {
            _ = context.fetch(Item.self, where: #Predicate { $0.rank > 2 })
            _ = context.fetch(Item.self, where: #Predicate { $0.title == title })
        }
        try database.commit()
        // Whichever of the shapes above asked for one of their own, too.
        #expect(ListFetchTests.built(on: database).count >= 2)
        for isDrafted: Bool in [false, true] {
            if isDrafted {
                var item: Item = PredicateTests.items[1]
                item.score += 1
                context.insert(item)
            }
            try check()
            // Any will do, and the shapes above may have others built.
            #expect(try !indexes(on: [""]) { _ = context.fetchCount(Item.self) }.isEmpty)
            #expect(try indexes { _ = context.fetch(Item.self, where: #Predicate { $0.rank > 2 }) } == ["rank"])
            #expect(try indexes { _ = context.fetch(Item.self, where: #Predicate { $0.title == title }) } == ["title"])
            #expect(try indexes { _ = context.fetch(Item.self, where: #Predicate { $0.title == title || $0.rank > 2 }) } == ["rank", "title"])
            #expect(try indexes { _ = context.fetch(Item.self, sortedBy: [SortDescriptor(\Item.rank)], limit: 2) } == ["rank"])
            // Each is tested in the index, and only those found are opened.
            #expect(try indexes { _ = context.fetch(Item.self, where: #Predicate { $0.title.contains("la") }) } == ["title"])
            #expect(try indexes { _ = context.fetchCount(Item.self, where: #Predicate { $0.title.contains("la") }) } == ["title"])
            // Only the draft's own value is read from its row.
            #expect(try readsJSON(#Predicate { $0.title.contains("la") }) == isDrafted)
        }
    }

    @Test func eachSideOfAnOrGetsAnIndex() throws {
        let database: Database = try PredicateTests.database()
        let context: Database.Context = Database.Context(database)
        let twin: Database.Context = Database.Context(database)
        let title: String = "Plan"
        let day: Date = PredicateTests.day
        /// Fetches by `predicate` twice and commits, checks that it lists what Swift does before, after, and under drafts, and gives
        /// the indexes that built.
        func twice(_ predicate: Predicate<Item>, sourceLocation: SourceLocation = #_sourceLocation) throws -> Set<String> {
            let before: Set<String> = ListFetchTests.built(on: database)
            for _ in 0..<2 { try ListFetchTests.check(context, against: twin, ids: 1...7, where: predicate, sourceLocation: sourceLocation) }
            try database.commit()
            try ListFetchTests.check(context, against: twin, ids: 1...7, where: predicate, sourceLocation: sourceLocation)
            var edited: Item = PredicateTests.items[1]
            edited.title = title
            var added: Item = edited
            added.id = 7
            ListFetchTests.both(context, twin) { (context: Database.Context) -> Void in
                context.insert([edited, added])
                context.delete(Item.self, id: 1)
            }
            try ListFetchTests.check(context, against: twin, ids: 1...7, where: predicate, sourceLocation: sourceLocation)
            context.rollback()
            twin.rollback()
            return ListFetchTests.built(on: database).subtracting(before)
        }
        func isSearched(_ predicate: Predicate<Item>) throws -> Bool {
            try ListFetchTests.explain("QUERY PLAN SELECT id", predicate, in: database, column: 3).contains("MULTI-INDEX OR")
        }

        // One side that no index serves needs every row read, so the other gets none.
        #expect(try twice(#Predicate<Item> { $0.title == title || $0.tags.contains("b") }).isEmpty)
        // A sorted page walks its sort's index, and asks for that alone.
        for _ in 0..<2 { try ListFetchTests.check(context, against: twin, ids: 1...5, where: #Predicate<Item> { $0.title == title || $0.rank > 2 }, sortedBy: [SortDescriptor(\Item.score)], limit: 2) }
        // Counting it as well, as `check` does, asks for a side's each.
        try database.commit()
        #expect(ListFetchTests.built(on: database).count == 3)
        #expect(try isSearched(#Predicate<Item> { $0.title == title || $0.rank > 2 }))
        // Three sides, one with more to test and one already served.
        #expect(try twice(#Predicate<Item> { $0.title == title || $0.isDone && $0.kind == $0.kind || $0.rank < 0 }).count == 1)
        #expect(try isSearched(#Predicate<Item> { $0.title == title || $0.isDone || $0.rank < 0 }))
        // Its own id needs none.
        #expect(try twice(#Predicate<Item> { $0.id == 3 || $0.title == title }).isEmpty)
        #expect(try isSearched(#Predicate<Item> { $0.id == 3 || $0.title == title }))
        // Counted from the indexes alone.
        #expect(try !ListFetchTests.explain("SELECT count(*)", #Predicate<Item> { $0.title == title || $0.rank > 2 }, in: database, column: 1).contains("Column"))
        // Beside an equality, that is what is searched.
        #expect(try twice(#Predicate<Item> { $0.isDone == false && ($0.score > 1 || $0.subtitle == title) }).isEmpty)
        // A missing value is less than none, and one that Swift cannot unwrap selects nothing.
        #expect(try twice(#Predicate<Item> { $0.rank < 0 || $0.due! > day }).count == 1)
    }

    /// Random nestings of `&&`, `||` and `!` over tests an index serves, and tests that hold for a deletion too, such as `!=`: each
    /// counts and lists as Swift does, over deletions that are drafts, then saved.
    @Test func noNestingFindsADeletion() throws {
        typealias Test = any StandardPredicateExpression<Bool>
        typealias Value = PredicateExpressions.Variable<Item>
        func both<L: StandardPredicateExpression<Bool>, R: StandardPredicateExpression<Bool>>(_ lhs: L, _ rhs: R) -> Test { PredicateExpressions.build_Conjunction(lhs: lhs, rhs: rhs) }
        func either<L: StandardPredicateExpression<Bool>, R: StandardPredicateExpression<Bool>>(_ lhs: L, _ rhs: R) -> Test { PredicateExpressions.build_Disjunction(lhs: lhs, rhs: rhs) }
        func not<E: StandardPredicateExpression<Bool>>(_ test: E) -> Test { PredicateExpressions.build_Negation(test) }
        func read<V>(_ value: Value, _ keyPath: any KeyPath<Item, V> & Sendable) -> PredicateExpressions.KeyPath<Value, V> { PredicateExpressions.build_KeyPath(root: value, keyPath: keyPath) }
        let leaves: [(Value) -> Test] = [
            { (item: Value) -> Test in PredicateExpressions.build_Equal(lhs: read(item, \.rank), rhs: PredicateExpressions.build_Arg(2)) },
            { (item: Value) -> Test in PredicateExpressions.build_Equal(lhs: read(item, \.title), rhs: PredicateExpressions.build_Arg("Plan")) },
            { (item: Value) -> Test in PredicateExpressions.build_NotEqual(lhs: read(item, \.title), rhs: PredicateExpressions.build_Arg("Plan")) },
            { (item: Value) -> Test in PredicateExpressions.build_Comparison(lhs: read(item, \.score), rhs: PredicateExpressions.build_Arg(1.0), op: .greaterThan) },
            { (item: Value) -> Test in PredicateExpressions.build_Equal(lhs: read(item, \.id), rhs: PredicateExpressions.build_Arg(1)) },
            { (item: Value) -> Test in PredicateExpressions.build_Equal(lhs: read(item, \.subtitle), rhs: PredicateExpressions.build_NilLiteral()) },
        ]
        // The same nestings each run.
        var generator: SeededGenerator = SeededGenerator(state: 1)
        func nesting(_ item: Value, depth: Int) -> Test {
            switch depth == 0 ? 0 : Int.random(in: 0..<8, using: &generator) {
            case 0: leaves[Int.random(in: leaves.indices, using: &generator)](item)
            case 1: not(nesting(item, depth: depth - 1))
            case 2...4: both(nesting(item, depth: depth - 1), nesting(item, depth: depth - 1))
            default: either(nesting(item, depth: depth - 1), nesting(item, depth: depth - 1))
            }
        }
        for _ in 0..<150 {
            let predicate: Predicate<Item> = Predicate<Item> { (item: Value) -> Test in nesting(item, depth: 3) }
            let database: Database = try PredicateTests.database()
            let context: Database.Context = Database.Context(database)
            let twin: Database.Context = Database.Context(database)
            // Asked for twice, so the next commit builds its indexes.
            for _ in 0..<2 { try ListFetchTests.check(context, against: twin, ids: 1...7, where: predicate) }
            try database.commit()
            ListFetchTests.both(context, twin) { (context: Database.Context) -> Void in
                for id: Int in [1, 4, 7] { context.delete(Item.self, id: id) }
            }
            try ListFetchTests.check(context, against: twin, ids: 1...7, where: predicate)
            try context.save()
            try ListFetchTests.check(context, against: twin, ids: 1...7, where: predicate)
        }
    }

    /// A page sorted, limited and beside an `||` is the same before and after its indexes, over few drafts and many.
    @Test func aPageOfAnOrIsTheSameThroughIndexes() throws {
        let database: Database = try Database()
        let items: [Item] = (1...200).map { (id: Int) -> Item in
            var item: Item = PredicateTests.items[id % PredicateTests.items.count]
            (item.id, item.rank) = (id, id * 37 % 50)
            return item
        }
        database.mainContext.insert(items)
        try database.mainContext.save()
        let context: Database.Context = Database.Context(database)
        let twin: Database.Context = Database.Context(database)
        let title: String = "Plan"
        let predicate: Predicate<Item> = #Predicate<Item> { $0.title == title || $0.rank > 40 }
        let sort: [SortDescriptor<Item>] = [SortDescriptor(\Item.rank), SortDescriptor(\Item.score, order: .reverse)]
        for drafted: Int in [0, 1, 60] {
            ListFetchTests.both(context, twin) { (context: Database.Context) -> Void in
                context.insert(items.prefix(drafted).map { (item: Item) -> Item in
                    var edited: Item = item
                    edited.rank = 90 - item.rank
                    return edited
                })
                if drafted > 0 { context.delete(Item.self, id: 100 + drafted) }
            }
            for _ in 0..<3 {
                for limit: Int? in [nil, 1, 7, 500] { try ListFetchTests.check(context, against: twin, ids: 1...200, where: predicate, sortedBy: sort, limit: limit) }
                try database.commit()
            }
        }
        // The title's and the sort's, which begins with the rank and serves that side too, unless the rank's own was built first.
        #expect((2...3).contains(ListFetchTests.built(on: database).count))
    }

    /// A page of an `||` asks for indexes on its sides once it has gone far along its sort's, and reads through them only when they
    /// find few. Drafted or not, it is the same page.
    @Test func aPageOfAnOrTakesTheQuickerWay() throws {
        let database: Database = try Database()
        let items: [Item] = (1...600).map { (id: Int) -> Item in
            var item: Item = PredicateTests.items[0]
            (item.id, item.title, item.rank, item.score) = (id, "\(id)", id * 37 % 600, Double(id))
            return item
        }
        database.mainContext.insert(items)
        try database.mainContext.save()
        let context: Database.Context = Database.Context(database)
        let twin: Database.Context = Database.Context(database)
        let byScore: [SortDescriptor<Item>] = [SortDescriptor(\Item.score)]
        let title: String = "500"
        /// `isRare`, four values, the last ones, or most of them.
        func predicate(isRare: Bool) -> Predicate<Item> {
            let rank: Int = isRare ? 597 : 5
            return #Predicate<Item> { $0.title == title || $0.rank >= rank }
        }
        func page(isRare: Bool, limit: Int = 3) throws -> [Int] {
            let selected: Predicate<Item> = predicate(isRare: isRare)
            let shown: [Item] = try twin.fetch(Item.self).filter { (item: Item) throws -> Bool in try selected.evaluate(item) }.sorted(using: byScore)
            let page: [Int] = context.fetch(Item.self, where: selected, sortedBy: byScore, limit: limit).map(\.id)
            #expect(page == shown.prefix(limit).map(\.id))
            return page
        }
        /// Whether a page has been read through the indexes of the sides since asked last, each of which tests that a row holds a value.
        func isSearching() -> Bool {
            context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Bool in
                // How often each such statement ran since asked last.
                drafts.statements.filter { $0.key.contains("ORDER BY") && $0.key.contains("OR (\(PredicateSQL.isValue(Database.Connection.document))") }
                    .reduce(0) { $0 + sqlite3_stmt_status($1.value, SQLITE_STMTSTATUS_RUN, 1) } > 0
            }
        }
        // The sort's index first. The page that then fills at once asks for no more.
        for _ in 0..<2 { _ = try page(isRare: false) }
        try database.commit()
        _ = isSearching()
        for _ in 0..<3 { _ = try page(isRare: false) }
        try database.commit()
        #expect(ListFetchTests.built(on: database).count == 1)
        #expect(!isSearching())
        // Many drafts, which are read whole, do not make it go far.
        ListFetchTests.both(context, twin) { (context: Database.Context) -> Void in context.insert(items.suffix(200)) }
        for _ in 0..<3 { _ = try page(isRare: false) }
        context.rollback()
        twin.rollback()
        try database.commit()
        #expect(ListFetchTests.built(on: database).count == 1)
        // One that goes far asks for the sides' too, and then goes through them.
        for _ in 0..<2 { _ = try page(isRare: true) }
        #expect(!isSearching())
        try database.commit()
        #expect(ListFetchTests.built(on: database).count == 3)
        _ = try page(isRare: true)
        #expect(isSearching())
        // Where they find many, it still walks.
        _ = try page(isRare: false)
        #expect(!isSearching())

        // Before another sort has its index, it searches only when that finds few.
        let byTitle: [SortDescriptor<Item>] = [SortDescriptor(\Item.title, order: .reverse)]
        for isRare: Bool in [true, false] {
            try ListFetchTests.check(context, against: twin, ids: 1...600, where: predicate(isRare: isRare), sortedBy: byTitle, limit: 3)
            #expect(isSearching() == isRare)
        }

        ListFetchTests.both(context, twin) { (context: Database.Context) -> Void in
            context.delete(Item.self, id: 500)
            context.insert(items[..<2].map { (item: Item) -> Item in
                var edited: Item = item
                edited.title = title
                return edited
            })
        }
        for limit: Int in [0, 1, 4, 5, 600, 1_000] { for isRare: Bool in [true, false] { _ = try page(isRare: isRare, limit: limit) } }
        // An `||` inside a side that no index serves is not weighed: the page tests each value.
        let nested: Predicate<Item> = #Predicate<Item> { $0.isDone == false && ($0.title == title || $0.rank >= 5) || $0.tags.contains("z") }
        #expect(try PredicateSQL(nested, on: Database.Connection.document, isPage: true).walking == nil)
        // Beside an equality, or by ids, there is nothing to weigh.
        for selected: Predicate<Item> in [
            #Predicate<Item> { $0.isDone == false && ($0.title == title || $0.rank >= 597) },
            #Predicate<Item> { ($0.title == title || $0.rank >= 597) && ($0.score > 5 || $0.rank < 9) },
            #Predicate<Item> { $0.id == 3 || $0.id == 500 },
            #Predicate<Item> { !($0.title == title || $0.rank >= 5) || $0.title != title },
            #Predicate<Item> { $0.isDone == false && ($0.title == title || $0.rank >= 597) || $0.score == 7 },
        ] {
            for _ in 0..<3 {
                try ListFetchTests.check(context, against: twin, ids: 1...600, where: selected, sortedBy: byScore, limit: 4)
                try database.commit()
            }
        }
    }

    /// However large the page, a walk that finds its values is never given up for sorting the table, which runs a second query.
    @Test(arguments: [false, true]) func aLargePageWalksItsIndex(isDrafted: Bool) throws {
        struct Note: Codable, Identifiable {
            var id: Int
            var title: String
            var rank: Int
        }
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        context.insert((0..<3_000).map { (id: Int) -> Note in Note(id: id, title: "\((id * 7_919) % 3_000)", rank: id % 10) })
        try context.save()
        func fetch(_ predicate: Predicate<Note>?, limit: Int) -> [Note] { context.fetch(Note.self, where: predicate, sortedBy: [SortDescriptor(\.title)], limit: limit) }
        _ = (fetch(nil, limit: 1), fetch(nil, limit: 2))
        context.insert(Note(id: 0, title: "0", rank: 0))
        context.insert(Note(id: 3_000, title: "New", rank: 0))
        try context.save()
        if isDrafted { context.insert((0..<50).map { (id: Int) -> Note in Note(id: id, title: "Draft \(id)", rank: 0) }) }
        let all: [Note] = (0...3_000).compactMap { (id: Int) -> Note? in context.fetch(Note.self, id: id) }.sorted(using: SortDescriptor(\.title))
        nonisolated(unsafe) let handle: OpaquePointer = context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Int in Int(bitPattern: drafts.handle) }.pointer
        for (predicate, limits): (Predicate<Note>?, [Int]) in [(nil, [1_000, 2_900, 9_000]), (#Predicate { $0.rank >= 0 }, [1_000, 2_900, 9_000]), (#Predicate { $0.rank < 5 }, [1_000, 1_400])] {
            for limit: Int in limits {
                var found: [Int] = []
                let queries: [String] = try ReadingGrid.statements(on: handle) { found = fetch(predicate, limit: limit).map(\.id) }.filter { (sql: String) -> Bool in sql.contains("ORDER BY") }
                let expected: [Note] = try all.filter { (note: Note) throws -> Bool in try predicate?.evaluate(note) ?? true }
                #expect(found == expected.prefix(limit).map(\.id) && queries.count == 1, "\(limit), \(queries.count) queries")
            }
        }
    }

    /// A range reads its index only when that finds few, and a page that walks its sort's index too far ends from the table, with the same values.
    /// The score follows the order the items were added in, all of them or each of twenty runs, as dates from as many devices do.
    @Test(arguments: [1, 20]) func manyValuesAreReadFromTheTable(runs: Int) throws {
        let database: Database = try Database()
        let items: [Item] = (1...3_000).map { (id: Int) -> Item in
            var item: Item = PredicateTests.items[0]
            (item.id, item.rank, item.score, item.tags) = (id, id * 2_203 % 3_000, Double((id - 1) % (3_000 / runs) * runs + (id - 1) / (3_000 / runs) + 1), [])
            if item.score > 2_990 || item.score <= 2 { item.tags = ["z"] }
            return item
        }
        database.mainContext.insert(items)
        try database.mainContext.save()
        let context: Database.Context = Database.Context(database)
        let byScore: [SortDescriptor<Item>] = [SortDescriptor(\Item.score)]
        for _ in 0..<2 {
            _ = context.fetch(Item.self, where: #Predicate { $0.rank > 5 })
            _ = context.fetch(Item.self, sortedBy: byScore, limit: 3)
        }
        try database.commit()
        #expect(ListFetchTests.built(on: database).count == 2)
        /// Whether what `predicate` selects is read from the table.
        func isWhole(_ predicate: Predicate<Item>, isCount: Bool = false) throws -> Bool {
            let query: PredicateSQL = try PredicateSQL(predicate, on: Database.Connection.document)
            return try context.drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Bool in try Database.Context.way(through: "Item", where: query, isCount: isCount, drafts: &drafts).test.hasPrefix("+") }
        }
        for isDrafted: Bool in [false, true] {
            if isDrafted { for item: Item in items[100..<200] { context.insert(item) } }
            for (rank, isMany): (Int, Bool) in [(2_900, false), (2_500, false), (2_300, true), (5, true)] {
                #expect(context.fetch(Item.self, where: #Predicate { $0.rank > rank }).count == 2_999 - rank)
                #expect(try isWhole(#Predicate { $0.rank > rank }) == isMany)
                #expect(try isWhole(#Predicate { $0.rank > rank }, isCount: true) == false)
            }
            #expect(try isWhole(#Predicate { $0.score > 300 }) == false)
            #expect(context.fetch(Item.self, where: #Predicate { $0.score > 300 }).count == 2_700)
            // Two at the start of the walk, and the others past where it stops.
            for limit: Int in [1, 2, 3, 12, 50] {
                #expect(context.fetch(Item.self, where: #Predicate { $0.tags.contains("z") }, sortedBy: byScore, limit: limit).map(\.score) == Array(([1, 2] + (2_991...3_000)).prefix(limit)).map(Double.init))
            }
        }
    }

    /// The count of everything, and of what a predicate selects, as drafts add, edit, delete and take back, a step at a time.
    @Test(arguments: [false, true]) func aCountFollowsEachDraft(isIndexed: Bool) throws {
        let database: Database = try PredicateTests.database()
        let context: Database.Context = Database.Context(database)
        var twin: Database.Context = Database.Context(database)
        let title: String = "Plan"
        let predicates: [Predicate<Item>?] = [nil, #Predicate<Item> { $0.rank > 0 }, #Predicate<Item> { $0.title == title || $0.rank < 0 }, #Predicate<Item> { $0.tags.contains("b") }]
        func check() throws { for predicate: Predicate<Item>? in predicates { try ListFetchTests.check(context, against: twin, ids: 1...7, where: predicate) } }
        if isIndexed {
            for _ in 0..<2 { try check() }
            try database.commit()
            #expect(!ListFetchTests.built(on: database).isEmpty)
        }
        var (edited, added): (Item, Item) = (PredicateTests.items[1], PredicateTests.items[0])
        (edited.title, edited.rank) = (title, 9)
        added.id = 7
        let steps: [(Database.Context) -> Void] = [
            { (context: Database.Context) -> Void in context.insert(added) },
            { (context: Database.Context) -> Void in context.insert(edited) },
            { (context: Database.Context) -> Void in context.delete(Item.self, id: 1) },
            { (context: Database.Context) -> Void in context.delete(Item.self, id: 7) },
            { (context: Database.Context) -> Void in context.delete(Item.self, id: 6) },
            { (context: Database.Context) -> Void in context.insert(PredicateTests.items) },
        ]
        for step: (Database.Context) -> Void in steps {
            ListFetchTests.both(context, twin, step)
            try check()
        }
        // What another context saves is counted beside the drafts, and hidden by those of the same id.
        var (hidden, other): (Item, Item) = (edited, added)
        (hidden.id, other.id) = (5, 6)
        database.mainContext.insert([hidden, other])
        context.insert(PredicateTests.items[4])
        twin.insert(PredicateTests.items[4])
        try database.mainContext.save()
        try check()
        // Saved, they are the container's, as a context with no drafts reads it.
        context.rollback()
        context.insert(edited)
        try context.save()
        twin = Database.Context(database)
        try check()
    }

    @Test func aFileOpenedUnderAnotherCollationVersionRebuildsItsTextIndexes() throws {
        let path: String = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite").path(percentEncoded: false)
        defer {
            for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        /// The file's `user_version`, which holds the collation version its text indexes were built under.
        func version(of database: Database) -> Int32 {
            database.connection.withLock { (connection: inout Database.Connection) -> Int32 in
                var statement: OpaquePointer? = nil
                sqlite3_prepare_v2(connection.handle, "PRAGMA user_version", -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                return sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int(statement, 0) : -1
            }
        }
        /// How many indexes fetches built on the items' table.
        func indexes(of database: Database) -> Int {
            database.connection.withLock { (connection: inout Database.Connection) -> Int in
                var statement: OpaquePointer? = nil
                sqlite3_prepare_v2(connection.handle, #"SELECT count(*) FROM sqlite_schema WHERE tbl_name = 'Item' AND name LIKE 'Item(%'"#, -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : -1
            }
        }
        let byTitle: [SortDescriptor<Item>] = [SortDescriptor(\Item.title)]
        var listed: [Int] = []
        do {
            // A new file is stamped as it opens, and gets an index on text from a fetch repeated.
            let database: Database = try Database(at: URL(filePath: path))
            #expect(version(of: database) == Database.collationVersion)
            let seeding: Database.Context = Database.Context(database)
            for item: Item in PredicateTests.items { seeding.insert(item) }
            try seeding.save()
            let context: Database.Context = Database.Context(database)
            for _ in 0..<2 { listed = context.fetch(Item.self, sortedBy: byTitle).map(\.id) }
            try database.commit()
            // On Apple platforms the title's default sort is localized, so this is a LOCALIZED_STANDARD index there.
            #expect(indexes(of: database) == 1)
            // As an OS update or another locale leaves it: built under another version.
            database.connection.withLock { (connection: inout Database.Connection) -> Void in
                #expect(sqlite3_exec(connection.handle, "PRAGMA user_version = 7", nil, nil, nil) == SQLITE_OK)
            }
        }
        // Opened again, its text indexes are rebuilt and the file stamped with this version; it lists as before.
        let reopened: Database = try Database(at: URL(filePath: path))
        #expect(version(of: reopened) == Database.collationVersion)
        #expect(indexes(of: reopened) == 1)
        #expect(Database.Context(reopened).fetch(Item.self, sortedBy: byTitle).map(\.id) == listed)
        // The rebuilt index is well formed for the collation as it orders now.
        reopened.connection.withLock { (connection: inout Database.Connection) -> Void in
            var statement: OpaquePointer? = nil
            sqlite3_prepare_v2(connection.handle, "PRAGMA integrity_check", -1, &statement, nil)
            defer { sqlite3_finalize(statement) }
            #expect(sqlite3_step(statement) == SQLITE_ROW && String(cString: sqlite3_column_text(statement, 0)) == "ok")
        }
    }

    @Test func listsDraftsAndSavedRowsInMemory() throws {
        try ListFetchTests.listsDraftsAndSavedRowsTogether(try Database())
    }

    @Test func listsDraftsAndSavedRowsInAFile() throws {
        try ReadingTests.onDisk { (database: Database) throws -> Void in try ListFetchTests.listsDraftsAndSavedRowsTogether(database) }
    }

    @Test func draftsKeepTheirOwnFilterAndSortValues() throws {
        let database: Database = try PredicateTests.database()
        let context: Database.Context = Database.Context(database)
        let twin: Database.Context = Database.Context(database)
        var mine: Item = PredicateTests.items[0]
        mine.title = "Mine"
        ListFetchTests.both(context, twin) { (context: Database.Context) -> Void in
            context.insert(mine)
            context.delete(Item.self, id: 5)
        }
        // Read once, so the context has brought its drafts up to date for this commit.
        #expect(context.fetch(Item.self, where: #Predicate<Item> { $0.rank > 10 }).isEmpty)

        // The container moves under both drafts: item 1's rank, which the draft did not change, and item 5's title,
        // which the deletion here conflicts with.
        var theirs: Item = PredicateTests.items[0]
        theirs.rank = 50
        var renamed: Item = PredicateTests.items[4]
        renamed.title = "Renamed"
        let other: Database.Context = Database.Context(database)
        other.insert(theirs)
        other.insert(renamed)
        try other.save()
        // The draft keeps its own rank until save.
        let listed: [Item] = context.fetch(Item.self, where: #Predicate<Item> { $0.rank > 10 })
        #expect(listed.isEmpty)
        try ListFetchTests.check(context, against: twin, ids: 1...5)
        try ListFetchTests.check(context, against: twin, ids: 1...5, sortedBy: [SortDescriptor(\Item.rank)])
        try ListFetchTests.check(context, against: twin, ids: 1...5, where: #Predicate<Item> { $0.title == "Renamed" })

        // Repeated queries see the same draft.
        try ListFetchTests.check(context, against: twin, ids: 1...5, sortedBy: [SortDescriptor(\Item.rank)])
        // And after another commit.
        other.delete(Item.self, id: 1)
        try other.save()
        try ListFetchTests.check(context, against: twin, ids: 1...5, sortedBy: [SortDescriptor(\Item.title)])
    }

    @Test func aMergeWaitingInTheContainerIsSettledInMemory() throws {
        // A download that reached a launch which had not used its type, over an edit made here: the row waits
        // to merge, 3 → 5 here and 3 → 4 there, which the type sums to 6.
        let sync: SyncTests = SyncTests()
        let database: Database = try sync.synced()
        var local: SyncTests.Tally = sync.original
        local.title = "Ours"
        local.views.rawValue = 5
        try sync.edit(local, in: database)
        sync.forget(in: database)
        var server: SyncTests.Tally = sync.original
        server.views.rawValue = 4
        try sync.download(server, tag: 2, in: database)
        #expect(try sync.stored(in: database)?.needsMerge == true)

        let context: Database.Context = Database.Context(database)
        let merged: SyncTests.Tally = SyncTests.Tally(id: 1, title: "Ours", views: SyncTests.Tally.Views(rawValue: 6))
        #expect(context.fetch(SyncTests.Tally.self) == [merged])
        #expect(context.fetch(SyncTests.Tally.self, where: #Predicate<SyncTests.Tally> { $0.views.rawValue == 6 }) == [merged])
        #expect(context.fetch(SyncTests.Tally.self, where: #Predicate<SyncTests.Tally> { $0.views.rawValue == 5 }).isEmpty)
        // Settled in memory only: the container still waits, as a fetch by id leaves it.
        #expect(try sync.stored(in: database)?.needsMerge == true)
        #expect(context.fetch(SyncTests.Tally.self, id: 1) == merged)
        #expect(context.fetchCount(SyncTests.Tally.self) == 1)
        #expect(try context.drafts.fetch(id: sync.key, in: sync.table) == nil)
        #expect(try sync.stored(in: database)?.needsMerge == true)

        // First write checks out the resolved 6. The draft masks the cached merge until rollback.
        var edited = merged
        edited.views.rawValue += 1
        context.insert(edited)
        let draft = try #require(try context.drafts.fetch(id: sync.key, in: sync.table))
        #expect(try JSONBDecoder().decode(SyncTests.Tally.self, from: #require(draft.base)) == merged)
        #expect(context.fetch(SyncTests.Tally.self) == [edited])
        #expect(context.fetchCount(SyncTests.Tally.self, where: #Predicate { $0.views.rawValue == 6 }) == 0)
        context.rollback()
        #expect(context.fetch(SyncTests.Tally.self) == [merged])

        // The writer settles the pending merge exactly once when the type becomes known.
        try database.learn(SyncTests.Tally.self)
        #expect(try sync.stored(in: database)?.needsMerge == false)
        #expect(context.fetch(SyncTests.Tally.self) == [merged])
    }

    @Test func whatSQLiteCannotRunIsRefused() throws {
        PredicateTests.refuses(#Predicate<Item> { $0.titleLength > 2 })
        #expect(SortDescriptor(\Item.kind).sql(on: Database.Connection.document) == nil)
        #expect(SortDescriptor(\Item.titleLength).sql(on: Database.Connection.document) == nil)
    }

    // MARK: Edge cases

    @Test func aLimitOfNoneReadsNone() throws {
        let context: Database.Context = Database.Context(try PredicateTests.database())
        #expect(context.fetch(Item.self, limit: 0).isEmpty)
        #expect(context.fetch(Item.self, limit: 1).count == 1)
    }

    @Test func aConstantListBindsOnceForEveryArm() throws {
        // Every source at once: tally 1 waits in the container to merge (3 to 5 here, 3 to 4 there, so 6), tallies 2
        // and 3 are the container's, a draft replaces 3, and a new draft adds 4.
        let sync: SyncTests = SyncTests()
        let database: Database = try sync.synced()
        var local: SyncTests.Tally = sync.original
        local.views.rawValue = 5
        try sync.edit(local, in: database)
        sync.forget(in: database)
        var server: SyncTests.Tally = sync.original
        server.views.rawValue = 4
        try sync.download(server, tag: 2, in: database)
        try sync.download(SyncTests.Tally(id: 2, title: "Two", views: SyncTests.Tally.Views(rawValue: 9)), tag: 1, in: database)
        try sync.download(SyncTests.Tally(id: 3, title: "Three", views: SyncTests.Tally.Views(rawValue: 3)), tag: 1, in: database)
        let context: Database.Context = Database.Context(database)
        context.insert(SyncTests.Tally(id: 3, title: "Three", views: SyncTests.Tally.Views(rawValue: 7)))
        context.insert(SyncTests.Tally(id: 4, title: "Four", views: SyncTests.Tally.Views(rawValue: 3)))

        let wanted: [Int] = [3, 6, 9]
        let byViews: Predicate<SyncTests.Tally> = #Predicate<SyncTests.Tally> { wanted.contains($0.views.rawValue) }
        let byTitle: [SortDescriptor<SyncTests.Tally>] = [SortDescriptor(\SyncTests.Tally.title)]
        // "Four" is the new draft, "Title" the merge settled in memory, "Two" the container's; the draft of 3 hides
        // the container's 3, whose 3 views would match.
        #expect(context.fetch(SyncTests.Tally.self, where: byViews, sortedBy: byTitle).map(\.id) == [4, 1, 2])
        #expect(context.fetch(SyncTests.Tally.self, where: byViews, sortedBy: byTitle, limit: 2).map(\.id) == [4, 1])
        #expect(context.fetchCount(SyncTests.Tally.self, where: byViews) == 3)
        let titles: [String] = ["Two", "Three"]
        #expect(context.fetch(SyncTests.Tally.self, where: #Predicate<SyncTests.Tally> { titles.contains($0.title) }, sortedBy: byTitle).map(\.id) == [3, 2])

        // A draft over the merge settled in memory, whose row in the container holds 5 views until it merges: each value counts once.
        context.insert(SyncTests.Tally(id: 1, title: "Title", views: SyncTests.Tally.Views(rawValue: 5)))
        for views: Int in 3...9 {
            let predicate: Predicate<SyncTests.Tally> = #Predicate<SyncTests.Tally> { $0.views.rawValue == views }
            #expect(context.fetchCount(SyncTests.Tally.self, where: predicate) == [3: 1, 5: 1, 7: 1, 9: 1][views, default: 0])
            #expect(context.fetch(SyncTests.Tally.self, where: predicate).count == [3: 1, 5: 1, 7: 1, 9: 1][views, default: 0])
        }
        #expect(context.fetchCount(SyncTests.Tally.self) == 4)
    }

    @Test func aValueThatDoesNotDecodeIsNeitherListedNorCounted() throws {
        let database: Database = try PredicateTests.database()
        // Another version of the app wrote item 6 with a title this one cannot read.
        let unreadable: Database.Row = Database.Row(
            id: "6", schema: nil, modified: Date(), ours: try JSONBEncoder().encode(parsing: #"{"id":6,"title":7}"#)
        )
        try database.insert(unreadable, into: "Item")
        let context: Database.Context = Database.Context(database)
        // Before a save checks it, and after.
        for _: Int in 0..<2 {
            #expect(context.fetch(Item.self).count == PredicateTests.items.count)
            #expect(context.fetchCount(Item.self) == PredicateTests.items.count)
            #expect(context.fetchCount(Item.self, where: #Predicate { $0.id == 6 }) == 0)
            try context.save()
        }
        #expect(try database.fetch(id: "6", in: "Item")?.schema == Database.Schema(for: Item.self).stamp(isRead: false))
        #expect(context.fetch(Item.self, id: 6) == nil)
    }

    @Test func aRepeatedShapeIsIndexedByTheNextCommitNeverByItsFetch() throws {
        let database: Database = try PredicateTests.database()
        let context: Database.Context = Database.Context(database)
        let byTitle: [SortDescriptor<Item>] = [SortDescriptor(\Item.title)]
        /// How many indexes fetches built on the items' table.
        func built() -> Int {
            database.connection.withLock { (connection: inout Database.Connection) -> Int in
                var statement: OpaquePointer? = nil
                sqlite3_prepare_v2(connection.handle, #"SELECT count(*) FROM sqlite_schema WHERE tbl_name = 'Item' AND name LIKE 'Item(%'"#, -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : -1
            }
        }
        let first: [Int] = context.fetch(Item.self, sortedBy: byTitle).map(\.id)
        // The shape's second fetch, while another thread holds the writer as a save does: it reads without waiting,
        // and builds nothing.
        let holding: DispatchSemaphore = DispatchSemaphore(value: 0)
        let release: DispatchSemaphore = DispatchSemaphore(value: 0)
        let finished: DispatchSemaphore = DispatchSemaphore(value: 0)
        // A thread of its own, as other tests can hold every thread of a shared queue.
        Thread.detachNewThread {
            database.connection.withLock { (_: inout Database.Connection) -> Void in
                holding.signal()
                _ = release.wait(timeout: .now() + 5)
            }
            finished.signal()
        }
        #expect(holding.wait(timeout: .now() + 5) == .success)
        let second: [Int] = context.fetch(Item.self, sortedBy: byTitle).map(\.id)
        release.signal()
        #expect(finished.wait(timeout: .now() + 5) == .success)
        #expect(second == first)
        // More fetches with the writer free still build nothing: a fetch never pays for an index.
        #expect(context.fetch(Item.self, sortedBy: byTitle).map(\.id) == first)
        #expect(built() == 0)
        // The next commit builds it, and the fetch after reads through it.
        try database.commit()
        #expect(built() == 1)
        #expect(context.fetch(Item.self, sortedBy: byTitle).map(\.id) == first)
    }

    @Test func aTypeWithOnlyDraftsListsWithoutItsTable() throws {
        // Nothing of Item was ever saved, so the container has no table for it: the drafts list alone.
        let context: Database.Context = Database.Context(try Database())
        #expect(context.fetch(Item.self).isEmpty)
        #expect(context.fetchCount(Item.self) == 0)
        for item: Item in PredicateTests.items { context.insert(item) }
        context.delete(Item.self, id: 2)
        let byRank: [SortDescriptor<Item>] = [SortDescriptor(\Item.rank)]
        #expect(context.fetch(Item.self, sortedBy: byRank).map(\.id) == [3, 4, 1, 5])
        #expect(context.fetch(Item.self, where: #Predicate<Item> { $0.rank > 0 }, sortedBy: byRank, limit: 2).map(\.id) == [4, 1])
        #expect(context.fetchCount(Item.self, where: #Predicate<Item> { $0.rank > 0 }) == 3)
        // Rolled back, nothing is left to list.
        context.rollback()
        #expect(context.fetch(Item.self).isEmpty)
    }

    /// A value whose sort key every row shares, so the order is the ids'.
    struct Tied<ID: Codable & Hashable & Sendable>: Codable, Identifiable, Equatable, Sendable {
        var id: ID
        var group: Int
    }

    @Test func tiesBreakByTheIdsStoredOrder() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        // Integers come first, by value, then text, ordered by its UTF-8 bytes: capitals first, a decomposed é ("e" then a combining accent) before
        // anything beyond ASCII, unlike `String`'s order, which counts "e\u{301}" and "é" as equal.
        let words: [String] = ["b", "a", "é", "e\u{301}", "Z", "ä", "10", "9"]
        for word: String in words { context.insert(Tied(id: word, group: 0)) }
        let byGroup: [SortDescriptor<Tied<String>>] = [SortDescriptor(\Tied<String>.group)]
        let bytes: [String] = ["9", "10"] + words.dropLast(2).sorted { (lhs: String, rhs: String) -> Bool in Array(lhs.utf8).lexicographicallyPrecedes(Array(rhs.utf8)) }
        #expect(context.fetch(Tied<String>.self, sortedBy: byGroup).map(\.id) == bytes)
        // A UUID is ordered by its 16 bytes, saved or drafted alike.
        let uuids: [UUID] = (0..<8).map { (_: Int) -> UUID in UUID() }
        for uuid: UUID in uuids.prefix(4) { context.insert(Tied(id: uuid, group: 0)) }
        try context.save()
        for uuid: UUID in uuids.suffix(4) { context.insert(Tied(id: uuid, group: 0)) }
        let inOrder: [UUID] = uuids.sorted { (lhs: UUID, rhs: UUID) -> Bool in
            withUnsafeBytes(of: lhs.uuid) { (left: UnsafeRawBufferPointer) -> Bool in
                withUnsafeBytes(of: rhs.uuid) { (right: UnsafeRawBufferPointer) -> Bool in left.lexicographicallyPrecedes(right) }
            }
        }
        #expect(context.fetch(Tied<UUID>.self, sortedBy: [SortDescriptor(\Tied<UUID>.group)]).map(\.id) == inOrder)
        #expect(context.fetch(Tied<String>.self, sortedBy: byGroup).map(\.id) == bytes)
    }

    /// A value whose id is two fields, kept as its JSON.
    struct Pair: Codable, Identifiable, Equatable, Sendable {
        struct Key: Codable, Hashable, Sendable {
            var shelf: Int
            var slot: String
        }

        var id: Key
        var name: String
    }

    @Test func compositeIdsListWithTheirDrafts() throws {
        let database: Database = try Database()
        let saving: Database.Context = Database.Context(database)
        let pairs: [Pair] = [
            Pair(id: Pair.Key(shelf: 1, slot: "a"), name: "One A"),
            Pair(id: Pair.Key(shelf: 1, slot: "b"), name: "One B"),
            Pair(id: Pair.Key(shelf: 2, slot: "a"), name: "Two A"),
        ]
        for pair: Pair in pairs { saving.insert(pair) }
        try saving.save()
        let context: Database.Context = Database.Context(database)
        var renamed: Pair = pairs[1]
        renamed.name = "Zed"
        context.insert(renamed)
        context.delete(Pair.self, id: pairs[2].id)
        let byName: [SortDescriptor<Pair>] = [SortDescriptor(\Pair.name)]
        #expect(context.fetch(Pair.self, sortedBy: byName).map(\.name) == ["One A", "Zed"])
        #expect(context.fetchCount(Pair.self) == 2)
        #expect(context.fetch(Pair.self, where: #Predicate<Pair> { $0.id.shelf == 1 }, sortedBy: byName).map(\.name) == ["One A", "Zed"])
        #expect(context.fetch(Pair.self, id: pairs[1].id) == renamed)
        try context.save()
        #expect(Database.Context(database).fetch(Pair.self, sortedBy: byName) == [pairs[0], renamed])
    }
}

extension ListFetchTests {
    @Test func syncIndexesOnlyOnContainer() throws {
        let db = try Database()
        let context = db.mainContext
        context.insert(Note(id: "n1", title: "First"))
        try context.save()
        func strings(_ sql: String, column: Int32 = 0) throws -> [String] {
            try context.drafts.connection.withLock { connection in
                let statement = try connection.statement(sql)
                defer { sqlite3_reset(statement) }
                var result: [String] = []
                while sqlite3_step(statement) == SQLITE_ROW {
                    result.append(String(cString: sqlite3_column_text(statement, column)))
                }
                return result
            }
        }
        let filter = " WHERE type='index' AND tbl_name='Note' AND sql IS NOT NULL ORDER BY name"
        #expect(try strings("SELECT name FROM main.sqlite_schema" + filter).isEmpty)
        #expect(try strings("SELECT name FROM container.sqlite_schema" + filter) == ["Note.checked", "Note.ready", "Note.sending", "Note.waiting"])
        let plan = "EXPLAIN QUERY PLAN SELECT * FROM container.Note WHERE ours IS NOT NULL AND failure IS NULL AND "
        let ready = try strings(plan + "base IS NULL ORDER BY modified LIMIT 400", column: 3).joined()
        let waiting = try strings(plan + "base IS NOT NULL", column: 3).joined()
        #expect(ready.contains("Note.ready"))
        #expect(!ready.contains("TEMP B-TREE"))
        #expect(waiting.contains("Note.waiting"))
    }
}
