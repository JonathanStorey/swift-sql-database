#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
@testable import Database
import Foundation
import Synchronization
import Testing
import Versioning

/// A save or a sync checks each stored value once against its type and keeps the answer, so a count decodes nothing.
@Suite struct CheckedRowsTests {
    struct Item: Codable, Identifiable, Equatable {
        var id: Int
        var title: String
    }

    struct Shelf: Codable, Identifiable {
        var id: Int
        @References var items: [Item]
    }

    private let database: Database
    private let context: Database.Context
    private let table: String = Database.tableName(for: Item.self)
    private let schema: Database.Schema

    init() throws {
        database = try Database()
        context = Database.Context(database)
        schema = try Database.Schema(for: Item.self)
    }

    /// Item `id` as a server sends it: one the type reads whole, one with a field it lacks, or one it cannot read.
    private func download(_ ids: Range<Int>, _ json: (Int) -> String) throws {
        let inbox: Inbox = Inbox(database)
        for id: Int in ids { inbox.insert(json: json(id), id: "\(id)", tag: Data([1]), type: table) }
        try inbox.save()
    }

    private func unchecked() throws -> Int {
        var count: Int = 0
        try database.connection.withLock { (connection: inout Database.Connection) throws -> Void in
            try connection.forEachRow(in: table, where: schema.isUnchecked) { (_: Database.Row) -> Void in count += 1 }
        }
        return count
    }

    @Test func eachAnswerIsKeptAndNotAskedAgain() throws {
        try download(0..<1) { (id: Int) -> String in #"{"id":\#(id),"title":"whole"}"# }
        try download(1..<2) { (id: Int) -> String in #"{"id":\#(id),"title":"more","color":"red"}"# }
        try download(2..<3) { (id: Int) -> String in #"{"id":\#(id),"title":7}"# }
        #expect(try unchecked() == 3)
        // Before it is checked, and after.
        #expect(context.fetchCount(Item.self) == 2)
        try context.save()
        #expect(try unchecked() == 0)
        #expect(context.fetchCount(Item.self) == 2)
        let stamps: [UUID?] = try ["0", "1", "2"].map { (id: Database.Row.ID) throws -> UUID? in try database.fetch(id: id, in: table)?.schema }
        #expect(stamps == [schema.id, schema.stamp(isRead: true), schema.stamp(isRead: false)])
        #expect(Set(stamps).count == 3)

        // An edit of one with more fields keeps them, though the row is stamped.
        context.insert(Item(id: 1, title: "edited"))
        try context.save()
        let value: Data = try #require(try database.fetch(id: "1", in: table)?.value)
        #expect(try JSONBDecoder().decode(JSONRepresentation.self, from: value)["color"] == .string("red"))
    }

    /// A save that throws keeps no answers, so the next one asks again.
    @Test func aSaveThatThrowsLeavesTheRowsToCheck() throws {
        try download(0..<2) { (id: Int) -> String in #"{"id":\#(id + id),"title":"a"}"# }
        // The server's names another record, which no save replaces.
        context.insert(Item(id: 1, title: "mine"))
        #expect(throws: Database.Failure.schemaMismatch) { try context.save() }
        #expect(try unchecked() == 2)
        context.rollback()
        try context.save()
        #expect(try unchecked() == 0)
        #expect(context.fetchCount(Item.self) == 1)
    }

    /// An edit made before the type changed, which it reads no more, with a server's version still to merge.
    @Test func anUnreadableEditThatWaitsToMergeDoesNotCount() throws {
        func value(_ title: String) throws -> Data { try JSONBEncoder().encode(parsing: #"{"id":1,"title":\#(title)}"#) }
        try database.insert(Database.Row(id: "1", schema: nil, modified: Date(), ours: value("5"), theirs: value("6"), base: value("7"), tag: Data([1])), into: table)
        for _: Int in 0..<2 {
            #expect(context.fetch(Item.self).isEmpty && context.fetchCount(Item.self) == 0)
            try context.save()
        }
    }

    /// An update of the app changes what it reads: every row is checked again, a part with each save, and the count is right throughout.
    @Test func aChangedTypeChecksItsRowsAPartAtATime() throws {
        try download(0..<2_500) { (id: Int) -> String in id == 2_400 ? #"{"id":\#(id),"title":7}"# : #"{"id":\#(id),"title":"a"}"# }
        // As the version before left them.
        try database.connection.withLock { (connection: inout Database.Connection) throws -> Void in
            try connection.step(connection.statement(#"UPDATE main."\#(table)" SET schema = randomblob(16)"#))
            connection.stamped = [:]
        }
        var left: [Int] = []
        for _: Int in 0..<4 {
            #expect(context.fetchCount(Item.self) == 2_499)
            try context.save()
            left.append(try unchecked())
        }
        #expect(left == [1_500, 500, 0, 0])
        #expect(context.fetchCount(Item.self) == 2_499)
    }

    /// A sync checks all it brought itself, however much, so a count after it decodes nothing.
    @Test func aSyncChecksAllItBrought() async throws {
        let server: TestServer = TestServer()
        for id: String in (0..<1_200).map({ (id: Int) -> String in "n\(id)" }) { server.write(#"{"id":"\#(id)","title":"a","body":"","likes":\#(id == "n1100" ? "true" : "0")}"#, id: id) }
        let phone: TestDevice = try TestDevice(server)
        try phone.learn()
        try await phone.pull()
        let known: Database.Schema = try Database.Schema(for: Note.self)
        #expect(try phone.rows().filter { (row: Database.Row) -> Bool in row.schema == known.id }.count == 1_199)
        #expect(try phone.row("n1100")?.schema == known.stamp(isRead: false))
    }

    /// The count of what a value refers to leaves out one that cannot be read too, and a value here in its place counts, before the save and after.
    @Test func relatedValuesAreCountedAlike() throws {
        // The server's own, so that the version it sends next replaces it.
        try download(0..<3) { (id: Int) -> String in #"{"id":\#(id),"title":"a"}"# }
        let shelf: Shelf = try JSONDecoder().decode(Shelf.self, from: Data(#"{"id":1}"#.utf8))
        context.insert(shelf)
        for id: Int in 0..<3 { context.insert(Item(id: id, title: "a"), into: shelf.items) }
        try context.save()
        try download(2..<3) { (id: Int) -> String in #"{"id":\#(id),"title":7}"# }
        let stored: Shelf = try #require(context.fetch(Shelf.self, id: 1))
        #expect(context.fetchCount(stored.items) == 2 && context.fetch(stored.items).count == 2)
        try context.save()
        #expect(context.fetchCount(stored.items) == 2)
        #expect(context.fetchCount(Item.self) == 2)
        context.insert(Item(id: 2, title: "b"))
        #expect(context.fetchCount(stored.items) == 3)
        #expect(context.fetchCount(Item.self) == 3)
        try context.save()
        #expect(context.fetchCount(stored.items) == 3)
        #expect(context.fetchCount(Item.self, where: #Predicate { $0.title == "b" }) == 1)
    }

    /// A list through a relationship leaves out what cannot be read too, whether or not a count ran since the last save.
    @Test func aRelatedValueThatCannotBeReadMeetsNoTest() throws {
        try download(0..<1) { (id: Int) -> String in #"{"id":\#(id),"title":"a"}"# }
        let shelf: Shelf = try JSONDecoder().decode(Shelf.self, from: Data(#"{"id":1}"#.utf8))
        context.insert(shelf)
        context.insert(Item(id: 0, title: "a"), into: shelf.items)
        try context.save()
        func shelves(in context: Database.Context) -> [Int] {
            let holding: [Int] = context.fetch(Shelf.self, where: #Predicate { $0.items.contains { $0.id == 0 } }).map(\.id)
            #expect(context.fetchCount(Shelf.self, where: #Predicate { $0.items.contains { $0.id == 0 } }) == holding.count)
            #expect(context.fetch(Shelf.self, where: #Predicate { $0.items.count > 0 }).map(\.id) == holding)
            return holding
        }
        #expect(shelves(in: context) == [1])
        try download(0..<1) { (id: Int) -> String in #"{"id":\#(id),"title":7}"# }
        for _: Int in 0..<2 {
            #expect(shelves(in: context).isEmpty && shelves(in: Database.Context(database)).isEmpty)
            #expect(context.fetchCount(Item.self) == 0)
            #expect(shelves(in: context).isEmpty)
            try context.save()
        }
    }

    /// The check goes through its index, or every save would read the whole table.
    @Test func whatIsLeftToCheckIsFoundThroughItsIndex() throws {
        context.insert(Item(id: 1, title: "a"))
        try context.save()
        let plan: String = try database.connection.withLock { (connection: inout Database.Connection) throws -> String in
            let statement: OpaquePointer = try connection.statement(#"EXPLAIN QUERY PLAN SELECT * FROM main."\#(table)" WHERE \#(schema.isUnchecked) LIMIT 1000"#)
            defer { sqlite3_reset(statement) }
            var steps: [String] = []
            while try connection.step(statement) { steps.append(String(cString: sqlite3_column_text(statement, 3))) }
            return steps.joined(separator: "\n")
        }
        #expect(plan.contains(".checked") && !plan.contains("SCAN"))
    }
}
