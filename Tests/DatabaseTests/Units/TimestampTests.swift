import Foundation
// Nothing else: an app reaches `Timestamp` through the database.
@testable import Database
import Testing

/// `Timestamp` as the id of a value, and what orders relationships.
@Suite struct TimestampTests {
    struct Entry: Codable, Identifiable {
        var id: Timestamp = Timestamp()
        var title: String
        var edited: Timestamp?
        @References var labels: [Label]
    }

    struct Label: Codable, Identifiable {
        var id: Int
    }

    @MainActor @Test(arguments: [false, true]) func sortsInTheOrderValuesWereMade(isSaved: Bool) async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let entries: [Entry] = (0..<20).map { (index: Int) -> Entry in Entry(title: "\(index)", edited: index.isMultiple(of: 3) ? nil : Timestamp()) }
        for entry: Entry in entries.shuffled() { context.insert(entry) }
        if isSaved { try await context.save() }

        let titles: [String] = entries.map(\.title)
        #expect(context.fetch(Entry.self, sortedBy: [SortDescriptor(\.id)]).map(\.title) == titles)
        #expect(context.fetch(Entry.self, sortedBy: [SortDescriptor(\.id, order: .reverse)], limit: 3).map(\.title) == ["19", "18", "17"])
        // Nil first, as for any optional.
        let edited: [Entry] = context.fetch(Entry.self, sortedBy: [SortDescriptor(\.edited), SortDescriptor(\.id)])
        #expect(edited.map(\.title) == entries.filter { $0.edited == nil }.map(\.title) + entries.filter { $0.edited != nil }.map(\.title))
        #expect(context.fetch(Entry.self, id: entries[7].id)?.id.date == entries[7].id.date)
    }

    @MainActor @Test(arguments: [false, true]) func comparesInAPredicate(isSaved: Bool) async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let entries: [Entry] = (0..<5).map { (index: Int) -> Entry in Entry(title: "\(index)") }
        for entry: Entry in entries { context.insert(entry) }
        if isSaved { try await context.save() }
        let middle: Timestamp = entries[2].id
        #expect(context.fetch(Entry.self, where: #Predicate { $0.id == middle }).map(\.title) == ["2"])
        #expect(Set(context.fetch(Entry.self, where: #Predicate { $0.id > middle }).map(\.title)) == ["3", "4"])
        #expect(Set(context.fetch(Entry.self, where: #Predicate { $0.id <= middle }).map(\.title)) == ["0", "1", "2"])
    }

    /// Groups and single values added one right after another come in exactly that order.
    @MainActor @Test func relationshipsKeepTheOrderTheyWereAddedIn() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let entry: Entry = Entry(title: "Entry")
        context.insert(entry)
        var expected: [Int] = []
        for size: Int in [300, 1, 1, 50, 1, 2, 1, 1] {
            // Out of order by id, so that the id alone does not give the order.
            let ids: [Int] = (expected.count..<expected.count + size).reversed().map { (id: Int) -> Int in (id * 7919) % 100_003 }
            if ids.count == 1 { context.insert(Label(id: ids[0]), into: entry.labels) } else { context.insert(ids.map(Label.init(id:)), into: entry.labels) }
            expected += ids
        }
        #expect(context.fetch(entry.labels).map(\.id) == expected)
        try await context.save()
        #expect(context.fetch(entry.labels).map(\.id) == expected)
    }

    /// A place later in a list has the same date, sorts after the one before, and is the same wherever it is worked out.
    @Test func advancesInPlace() throws {
        let first: Timestamp = Timestamp()
        let places: [Timestamp] = (0..<2000).map { (index: Int) -> Timestamp in first.advanced(by: index) }
        #expect(places[0] == first)
        #expect(zip(places, places.dropFirst()).allSatisfy { (left: Timestamp, right: Timestamp) -> Bool in left < right && left.date == right.date })
        #expect(places == (0..<2000).map { (index: Int) -> Timestamp in first.advanced(by: index) })
        #expect(places.allSatisfy { (place: Timestamp) -> Bool in place < Timestamp() })
        // Where every random bit is set, which no clock gives, the next still sorts after.
        let last: Timestamp = try #require(UUID(uuidString: "019B7000-0000-7000-8FFF-FFFFFFFFFFFF").flatMap(Timestamp.init(rawValue:)))
        #expect(last < last.advanced(by: 1))
    }

    /// A relationship's JSON has its timestamp as text, and one the server wrote in lowercase orders as any other.
    @MainActor @Test func aServerMayWriteTheTextInEitherCase() async throws {
        let entry: Database.Relationship.End = .init(type: Database.tableName(for: Entry.self), id: UUID().uuidString)
        let relationships: [Database.Relationship] = (0..<40).map { (id: Int) -> Database.Relationship in
            Database.Relationship(source: entry, property: "labels", target: .init(type: Database.tableName(for: Label.self), id: "\(id)"))
        }
        let database: Database = try Database()
        var batch: Database.Batch = Database.Batch()
        for (index, relationship): (Int, Database.Relationship) in relationships.enumerated().shuffled() {
            let text: String = relationship.timestamp.rawValue.uuidString
            let json: String = String(decoding: try JSONEncoder().encode(relationship), as: UTF8.self)
            #expect(json.contains(#""timestamp":"\#(text)""#))
            batch.insert(json: index.isMultiple(of: 2) ? json : json.replacingOccurrences(of: text, with: text.lowercased()), type: Database.Relationship.table, id: relationship.id.uuidString, tag: Data("1".utf8))
        }
        _ = try database.save(batch)
        let place: Database.Relationship.Place = (id: entry.id, side: (type: entry.type, property: "labels", isToOne: false))
        let order: [String] = try database.transaction { (connection: inout Database.Connection) throws -> [String] in try connection.targets(of: place, inverse: nil) }
        #expect(order == relationships.map(\.target.id))
    }

    /// A server that keeps a column has one timestamp for its whole list, and every device gives each value in it the same one.
    @MainActor @Test func everyDeviceGivesAColumnTheSameTimestamps() async throws {
        let entry: Database.Relationship.End = .init(type: Database.tableName(for: Entry.self), id: UUID().uuidString)
        let targets: [Database.Relationship.End] = (0..<40).map { (id: Int) -> Database.Relationship.End in .init(type: Database.tableName(for: Label.self), id: "\((id * 7919) % 100_003)") }
        let timestamp: Timestamp = Timestamp()
        let devices: [[Database.Relationship.Found]] = try (0..<2).map { (_: Int) throws -> [Database.Relationship.Found] in
            let database: Database = try Database()
            var batch: Database.Batch = Database.Batch()
            batch.insert(targets, replacing: "labels", of: entry, timestamp: timestamp, tag: Data("1".utf8))
            _ = try database.save(batch)
            return try database.transaction { (connection: inout Database.Connection) throws -> [Database.Relationship.Found] in
                try connection.relationships(of: (id: entry.id, side: (type: entry.type, property: "labels", isToOne: false)), inverse: nil).reversed()
            }
        }
        #expect(devices[0].map(\.other) == targets.map(\.id))
        #expect(devices[0].first?.timestamp == timestamp.rawValue)
        #expect(devices[0].map(\.timestamp) == devices[1].map(\.timestamp))
    }
}
