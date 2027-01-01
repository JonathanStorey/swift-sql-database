import Foundation
// Nothing else: an app reaches `Timestamp` through the database.
import Database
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
}
