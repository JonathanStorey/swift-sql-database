import Foundation
@testable import Database
import Testing
import Versioning

/// What only a type can tell of its values: a server's version is stored unchecked, and what the type
/// refuses is reported once it reads it.
@Suite struct TypeCheckTests {
    /// Its id changes the field it is made from.
    struct Slug: Codable, Identifiable {
        var name: String
        var id: String { "tag-" + name.replacingOccurrences(of: " ", with: "-") }
    }

    /// Its id is text of digits alone.
    struct Issue: Codable, Identifiable {
        var year: Int
        var month: Int
        var id: String { "\(year)\(month)" }
    }

    /// Refuses values its schema allows.
    struct Span: Codable, Identifiable {
        var id: Int
        var low: Int
        var high: Int

        init(from decoder: any Decoder) throws {
            let container: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(Int.self, forKey: .id)
            low = try container.decode(Int.self, forKey: .low)
            high = try container.decode(Int.self, forKey: .high)
            guard low - high < 100 else { throw DecodingError.dataCorruptedError(forKey: .low, in: container, debugDescription: "Above high.") }
        }
    }

    /// Sends one record.
    struct Server: SyncableServer {
        let type: String
        let id: String
        let json: String

        func fetchChanges(_ session: Database.Session) async throws {
            try await session.transaction { (batch: inout Database.Batch) -> Void in batch.insert(json: json, type: type, id: id, tag: Data([1])) }
        }

        func sendChanges(_ session: Database.Session) async throws {}
    }

    private func context<T: Codable & Identifiable>(syncing type: T.Type, id: String, json: String) async throws -> Database.Context {
        let database: Database = try Database(server: Server(type: Database.tableName(for: type), id: id, json: json))
        try database.learn(type)
        try await database.mainContext.sync()
        return Database.Context(database)
    }

    @Test func aDownloadWhoseIDChangesAFieldIsRead() async throws {
        let context: Database.Context = try await context(syncing: Slug.self, id: "tag-dark-red", json: #"{"name":"dark red"}"#)
        #expect(context.fetch(Slug.self, id: "tag-dark-red")?.name == "dark red")
        #expect(context.failures(of: Slug.self).isEmpty)
    }

    @Test func aDownloadWhoseIDIsTextOfDigitsIsRead() async throws {
        let context: Database.Context = try await context(syncing: Issue.self, id: "202612", json: #"{"year":2026,"month":12}"#)
        #expect(context.fetch(Issue.self, id: "202612")?.month == 12)
        #expect(context.fetch(Issue.self).count == 1)
        #expect(context.failures(of: Issue.self).isEmpty)
    }

    @Test func aDownloadTheTypeRefusesIsReported() async throws {
        let context: Database.Context = try await context(syncing: Span.self, id: "1", json: #"{"id":1,"low":500,"high":1}"#)
        #expect(context.fetch(Span.self, id: 1) == nil)
        #expect(context.failure(of: Span.self, id: 1) == .schemaMismatch)
        #expect(context.failures(of: Span.self) == [1: .schemaMismatch])
    }

    /// A server spells every id as text, which is all its row's key depends on, so a computed or renamed one is found before the type
    /// is known, whatever it looks like.
    @Test func anIDIsFoundWithoutItsType() throws {
        let database: Database = try Database()
        var batch: Database.Batch = Database.Batch()
        batch.insert(json: #"{"year":2026,"month":12}"#, type: Database.tableName(for: Issue.self), id: "202612", tag: Data([1]))
        try database.save(batch)
        let context: Database.Context = Database.Context(database)
        #expect(context.fetch(Issue.self, id: "202612")?.month == 12)
        #expect(context.failures(of: Issue.self).isEmpty)
    }

    /// Only digits that read back the same are kept as a number: these are all different ids.
    @Test func idsOfDigitsStayApart() throws {
        let database: Database = try Database()
        let ids: [String] = ["7", "007", "+7", "-7", "-0", "0", "7.0", "9223372036854775807", "9223372036854775808", "-9223372036854775808"]
        for id: String in ids { database.mainContext.insert(Note(id: id, title: "Note \(id)")) }
        try database.mainContext.save()
        #expect(database.mainContext.fetchCount(Note.self) == ids.count)
        for id: String in ids {
            #expect(database.mainContext.fetch(Note.self, id: id)?.title == "Note \(id)")
            #expect(database.mainContext.fetch(Note.self, where: #Predicate { $0.id == id }).map(\.id) == [id])
        }
        #expect(Set(database.mainContext.fetch(Note.self, where: #Predicate { ids.contains($0.id) }).map(\.id)) == Set(ids))
    }

    /// Each side's edit is one the type reads, and both together are not.
    @Test func aMergeTheTypeRefusesIsReported() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let table: String = Database.tableName(for: Span.self)
        try database.learn(Span.self)
        let inbox: Inbox = Inbox(database)
        inbox.insert(json: #"{"id":1,"low":0,"high":500}"#, id: "1", tag: Data([1]), type: table)
        try inbox.save()
        var span: Span = try #require(context.fetch(Span.self, id: 1))
        span.low = 450
        context.insert(span)
        try context.save()
        inbox.insert(json: #"{"id":1,"low":0,"high":10}"#, id: "1", tag: Data([2]), type: table)
        try inbox.save()
        #expect(context.failure(of: Span.self, id: 1) == .schemaMismatch)
        #expect(context.failures(of: Span.self) == [1: .schemaMismatch])

        // The app's answer clears it.
        span.high = 500
        context.insert(span)
        try context.save()
        #expect(context.fetch(Span.self, id: 1)?.low == 450)
        #expect(context.failures(of: Span.self).isEmpty)
    }
}
