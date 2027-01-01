import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning

/// A record with a counter that merges by adding both sides' changes, so a merge guided by the type is visible.
struct Counter: Codable, Equatable, Identifiable {
    struct Views: RawRepresentable, Codable, Equatable, Mergeable {
        var rawValue: Int

        func merging(with theirs: Views, from base: Views) throws(MergeConflict) -> Views {
            try merging(with: theirs, from: base, using: .rawValue(.sum()))
        }
    }

    var id: Int
    var views: Views
}

/// Named as a type of Versioning is.
struct Checksum: Codable {
    var name: String
}

/// Inferring a type's schema, and what a context keeps of it.
@Suite struct SchemasTests {
    @Test func tableNames() {
        #expect(Database.tableName(for: Person.self) == "Person")
        #expect(Database.tableName(for: Order.Line.self) == "Order.Line")
    }

    @Test func inferred() throws {
        let schema: JSONSchema = try JSONSchema(for: Person.self)
        let entry: Database.Schema = try Database.Schema(for: Person.self)
        #expect(entry.json == schema)
        #expect(entry.id == schema.checksum(using: Digester(encoding: .bytes)).uuid)
        #expect(entry.table == "Person")
    }

    struct Crate: Codable, Identifiable {
        var id: Int
        @References(deleteRule: .deleteOrphans) var labels: [Label]
    }

    struct Label: Codable, Identifiable {
        var id: String
        @Reference var maker: Maker?
    }

    struct Maker: Codable, Identifiable {
        var id: Int
    }

    /// A relationship's rules reach the type it refers to by its table, so that type's schema is inferred with the one that
    /// refers to it, and the types that one refers to in turn.
    @Test func theTypesARelationshipRefersToAreInferredWithIt() throws {
        let context: Database.Context = Database.Context(try Database())
        _ = context.learn(Crate.self)
        let types: [String: Database.Schema] = context.drafts.connection.withLock { (drafts: inout Database.Connection) -> [String: Database.Schema] in drafts.types }
        #expect(types[Database.tableName(for: Crate.self)]?.relationships["labels"]?.target == Database.tableName(for: Label.self))
        #expect(types[Database.tableName(for: Label.self)]?.relationships["maker"]?.target == Database.tableName(for: Maker.self))
        #expect(types[Database.tableName(for: Maker.self)]?.table == Database.tableName(for: Maker.self))
    }

    @Test func twoTypesOfOneShapeShareAnIdButNotATable() throws {
        struct Point: Codable { var x: Double; var y: Double }
        struct Size: Codable { var x: Double; var y: Double }
        let point: Database.Schema = try Database.Schema(for: Point.self)
        let size: Database.Schema = try Database.Schema(for: Size.self)
        #expect(point.id == size.id)
        #expect(point.table != size.table)
    }

    /// The module is no part of a table's name, so a type of the app and one of a package would share a table: the second stops the app.
    @Test func twoTypesOfOneNameCannotBeStored() async throws {
        #expect(Database.tableName(for: Checksum.self) == Database.tableName(for: Versioning.Checksum.self))
        let result: ExitTest.Result? = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let context: Database.Context = Database.Context(try Database())
            _ = context.learn(Checksum.self)
            _ = context.learn(Checksum.self)
            _ = context.learn(Versioning.Checksum.self)
        }
        TrapTests.check(result, says: "Versioning.Checksum cannot be stored: another type named Checksum already is.")
    }

    @Test func aChangedShapeHasANewId() throws {
        struct Version1: Codable { var name: String }
        struct Version2: Codable { var name: String; var age: Int? }
        #expect(try Database.Schema(for: Version1.self).id != (try Database.Schema(for: Version2.self).id))
    }

    // MARK: Learning

    @Test func aContextLearnsATypeOnceItIsUsed() throws {
        let database: Database = try Database()
        func known(to context: Database.Context) -> [String: Database.Schema] {
            context.drafts.connection.withLock { (drafts: inout Database.Connection) -> [String: Database.Schema] in drafts.types }
        }
        let context: Database.Context = Database.Context(database)
        #expect(known(to: context).isEmpty)
        #expect(context.fetch(Counter.self, id: 1) == nil)
        context.insert(DatabaseTests.person)
        #expect(Set(known(to: context).keys) == [Database.tableName(for: Counter.self), "Person"])
        // It outlives the save, which leaves the database none the wiser, as it does any other context.
        try context.save()
        #expect(known(to: context).count == 2)
        #expect(known(to: Database.Context(database)).isEmpty)
        #expect(database.connection.withLock { (connection: inout Database.Connection) -> Bool in connection.types.isEmpty })
    }

    @Test func aDownloadNeedsNoType() throws {
        let database: Database = try Database()
        let table: String = Database.tableName(for: Counter.self)
        let inbox: Inbox = Inbox(database)
        inbox.insert(json: #"{"id":1,"views":3}"#, id: "1", tag: Data([1]), type: table)
        try inbox.save()

        let context: Database.Context = Database.Context(database)
        #expect(context.fetch(Counter.self, id: 1) == Counter(id: 1, views: Counter.Views(rawValue: 3)))
        context.insert(Counter(id: 1, views: Counter.Views(rawValue: 4)))
        try context.save()
        let stored: Database.Row = try #require(try database.fetch(id: "1", in: table))
        #expect(try stored.decode(Counter.self).views.rawValue == 4)
        #expect(stored.needsUpload)
    }

    @Test func learningWritesTheMergesThatWaitAndNothingElse() throws {
        let database: Database = try Database()
        let table: String = Database.tableName(for: Counter.self)
        let schema: UUID = try Database.Schema(for: Counter.self).id
        func encoded(_ id: Int, _ views: Int) throws -> Data { try JSONBEncoder().encode(Counter(id: id, views: Counter.Views(rawValue: views))) }

        // As a download or another version of the app leaves them.
        let unstamped: Database.Row = Database.Row(id: "1", schema: nil, modified: Date(), theirs: try encoded(1, 3), tag: Data([1]))
        let waiting: Database.Row = Database.Row(
            id: "2", schema: nil, modified: Date(),
            ours: try encoded(2, 5), theirs: try encoded(2, 4), base: try encoded(2, 3), tag: Data([2])
        )
        let unreadable: Database.Row = Database.Row(
            id: "3", schema: nil, modified: Date(),
            theirs: try JSONBEncoder().encode(try JSONRepresentation(parsing: #"{"id":3,"views":"many"}"#)), tag: Data([1])
        )
        let settled: Database.Row = Database.Row(id: "4", schema: schema, modified: Date(timeIntervalSince1970: 1), theirs: try encoded(4, 7), tag: Data([1]))
        for row: Database.Row in [unstamped, waiting, unreadable, settled] { try database.insert(row, into: table) }

        try database.learn(Counter.self)

        // Checked, and stamped with what the type makes of it.
        #expect(try database.fetch(id: "1", in: table)?.schema == schema)
        #expect(try database.fetch(id: "3", in: table)?.schema == Database.Schema(for: Counter.self).stamp(isRead: false))
        // Merged by the type's own rules, 3 → 5 here and 3 → 4 there, and ready to upload.
        let merged: Database.Row = try #require(try database.fetch(id: "2", in: table))
        #expect(!merged.needsMerge && merged.needsUpload && merged.failure == nil)
        #expect(try merged.decode(Counter.self).views.rawValue == 6)
        // As the app is told when it asks.
        #expect(try database.fetch(id: "3", in: table)?.failure == nil)
        #expect(database.mainContext.failures(of: Counter.self) == [3: .schemaMismatch])
        // Untouched.
        #expect(try database.fetch(id: "4", in: table) == settled)
    }
}
