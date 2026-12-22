import Database
import Foundation
import Observation
import Testing

/// What a ``Database/Query`` holds, and when it tells its observers. Each test waits a
/// turn: on Linux the main queue has no main thread, so nothing is told at once there. `ViewTests` covers that.
@MainActor @Suite struct QueryTests {
    struct Memo: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var likes: Int = 0
    }

    typealias Watch = ObservationTests.Watch

    /// Lets the main thread's queued work run, such as a query's second look at a turn's changes.
    func turn() async { await withCheckedContinuation { (turned: CheckedContinuation<Void, Never>) -> Void in DispatchQueue.main.async { turned.resume() } } }

    func liked(_ context: Database.Context, limit: Int? = nil) -> Database.Query<Memo> {
        Database.Query(context, where: #Predicate { (memo: Memo) in memo.likes > 0 }, sortedBy: [SortDescriptor(\.title, comparator: .lexical)], limit: limit)
    }

    @Test func onlyAChangeToItsValuesIsTold() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let query: Database.Query<Memo> = liked(context)
        #expect(query.values.isEmpty)

        let first: Watch = try Watch { _ = query.values }
        context.insert(Memo(id: "n1", title: "Not liked"))
        await turn()
        #expect(!first.isTold)
        // Into the query, within it and out of it.
        context.insert(Memo(id: "n1", title: "Liked", likes: 1))
        await turn()
        #expect(first.isTold)
        #expect(query.values.map(\.title) == ["Liked"])
        await turn()
        let second: Watch = try Watch { _ = query.values }
        context.insert(Memo(id: "n1", title: "Renamed", likes: 1))
        await turn()
        #expect(second.isTold)
        await turn()
        let third: Watch = try Watch { _ = query.values }
        // Saving moves the draft to the database, and the values stay as they are.
        try context.save()
        await turn()
        #expect(!third.isTold)
        context.delete(Memo.self, id: "n1")
        await turn()
        #expect(third.isTold)
        #expect(query.values.isEmpty)
    }

    /// Deleting a value of a full page pulls in one that did not change.
    @Test func aLimitIsFilledAgain() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        for id: String in ["a", "b", "c", "d"] { context.insert(Memo(id: id, title: id, likes: 1)) }
        try context.save()
        let query: Database.Query<Memo> = liked(context, limit: 2)
        let page: Watch = try Watch { _ = query.values }
        context.insert(Memo(id: "d", title: "e", likes: 1))
        await turn()
        #expect(!page.isTold)
        context.delete(Memo.self, id: "a")
        await turn()
        #expect(page.isTold)
        #expect(query.values.map(\.id) == ["b", "c"])
    }

    /// Read within the turn that changed it, a query never gives an old answer.
    @Test func aReadIsCurrentAtOnce() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let query: Database.Query<Memo> = liked(context)
        for index: Int in 1...5 {
            context.insert(Memo(id: "n\(index)", title: "Title", likes: 1))
            #expect(query.values.count == index)
        }
        // One who read before the last change, and another after it: the first is still told.
        let before: Watch = try Watch { _ = query.values }
        context.insert(Memo(id: "n6", title: "Title", likes: 1))
        #expect(query.values.count == 6)
        await turn()
        #expect(before.isTold)
    }

    @Test func aSaveOnAnotherThreadIsTold() async throws {
        let database: Database = try Database()
        let query: Database.Query<Memo> = liked(database.mainContext)
        let watch: Watch = try Watch { _ = query.values }
        try await Task.detached {
            let background: Database.Context = Database.Context(database)
            for index: Int in 0..<10 { background.insert(Memo(id: "n\(index)", title: "Title", likes: index % 2)) }
            try background.save()
        }.value
        await turn()
        await turn()
        #expect(watch.isTold)
        #expect(query.values.count == 5)
    }

    @Test func whatTheDatabaseCannotRunIsAnError() throws {
        let database: Database = try Database()
        let query: Database.Query<Memo> = Database.Query(database.mainContext, limit: -1)
        #expect(query.values.isEmpty)
        #expect(query.error is DatabaseError)
        let works: Database.Query<Memo> = Database.Query(database.mainContext)
        #expect(works.error == nil)
    }

    @Test func aQueryThatIsGoneIsForgotten() async throws {
        let database: Database = try Database()
        weak var gone: Database.Query<Memo>?
        do {
            let query: Database.Query<Memo> = liked(database.mainContext)
            _ = try Watch { _ = query.values }
            gone = query
        }
        #expect(gone == nil)
        database.mainContext.insert(Memo(id: "n1", title: "Title", likes: 1))
    }

    @Test func anObservationsSequenceFollowsAQuery() async throws {
        let database: Database = try Database()
        let query: Database.Query<Memo> = liked(database.mainContext)
        var seen: [Int] = []
        for await count: Int in Observations({ query.values.count }) {
            seen.append(count)
            if count == 3 { break }
            // The one that is not liked gives no count of its own.
            database.mainContext.insert(Memo(id: "m\(count)", title: "Title"))
            database.mainContext.insert(Memo(id: "n\(count)", title: "Title", likes: 1))
        }
        #expect(seen == [0, 1, 2, 3])
    }
}
