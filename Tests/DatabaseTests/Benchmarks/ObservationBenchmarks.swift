@testable import Database
import Dispatch
import Foundation
import Observation
import Synchronization
import Testing

/// What a screen of views costs when what it shows changes, with no user interface: a list of the first 50 of 1,000
/// notes by title, and 50 rows that each fetch their own note by id. A view told of a change reads again, as SwiftUI
/// runs its `body` again. The drawing itself is SwiftUI's, and not measured.
///
///     BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter ObservationBenchmarks
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] != nil))
struct ObservationBenchmarks {
    /// The views on screen: each reads, and waits to be told.
    final class Screen: Sendable {
        let context: Database.Context
        /// The views told of a change since they last read: nil is the list, and an id its row.
        private let told: Mutex<Set<String?>> = Mutex([])

        init(_ context: Database.Context) { self.context = context }

        func draw(_ view: String?) {
            withObservationTracking {
                if let view {
                    _ = try? context.fetch(Note.self, id: view)
                } else {
                    _ = try? context.fetch(Note.self, sortedBy: [SortDescriptor(\.title, comparator: .lexical)], limit: 50)
                }
            } onChange: { self.told.withLock { (told: inout Set<String?>) -> Void in _ = told.insert(view) } }
        }

        /// Draws every view told of a change, and returns how many there were.
        @discardableResult func update() -> Int {
            let views: Set<String?> = told.withLock { (told: inout Set<String?>) -> Set<String?> in
                defer { told = [] }
                return told
            }
            for view: String? in views { draw(view) }
            return views.count
        }
    }

    @Test func screen() throws {
        try Scenarios.onFile { (url: URL) throws -> Void in
            let database: Database = try Database(at: url)
            let context: Database.Context = database.mainContext
            let other: Database.Context = Database.Context(database)
            let notes: [Note] = (0..<1_000).map { (index: Int) -> Note in Note(id: "n\(index)", title: String(format: "Note %04d", index)) }
            for note: Note in notes { context.insert(note) }
            try context.save()
            var step: Int = 0
            func changed(_ note: Note) -> Note {
                step += 1
                var note: Note = note
                note.body = "Body \(step)"
                return note
            }

            func saveAll(_ iterations: Int) throws -> Double {
                try Benchmark.nanoseconds(iterations) {
                    for note: Note in notes { other.insert(changed(note)) }
                    try other.save()
                }
            }
            Benchmark.check("Observation save 1,000 notes, no screen, per note", nanoseconds: try saveAll(10) / 1_000)

            Benchmark.check("Observation fetch by id, not observed", nanoseconds: try Benchmark.nanoseconds(20_000) { _ = try context.fetch(Note.self, id: "n7") })

            // Many ids rather than one: what a context keeps for each id read would show here.
            var index: Int = 0
            Benchmark.check("Observation fetch by id, 100,000 different ids, not observed", nanoseconds: try Benchmark.nanoseconds(100_000) {
                index += 1
                _ = try context.fetch(Note.self, id: "m\(index)")
            })

            let screen: Screen = Screen(context)
            screen.draw(nil)
            // The page's index is built by the save after its second fetch.
            screen.draw(nil)
            for note: Note in notes.prefix(50) { screen.draw(note.id) }

            var reads: Int = 0
            context.insert(changed(notes[7]))
            reads = screen.update()
            print("OBSERVATION one keystroke: \(reads) of 51 views read again")
            Benchmark.check("Observation one keystroke, then the screen", nanoseconds: Benchmark.nanoseconds(200) {
                context.insert(changed(notes[7]))
                screen.update()
            })
            try context.save()
            screen.update()

            other.insert(changed(notes[7]))
            try other.save()
            reads = screen.update()
            print("OBSERVATION one note shown saved elsewhere: \(reads) of 51 views read again")
            Benchmark.check("Observation one note saved elsewhere, then the screen", nanoseconds: try Benchmark.nanoseconds(200) {
                other.insert(changed(notes[7]))
                try other.save()
                screen.update()
            })

            other.insert(changed(notes[900]))
            try other.save()
            reads = screen.update()
            print("OBSERVATION one note not shown saved elsewhere: \(reads) of 51 views read again")

            Benchmark.check("Observation save 1,000 notes, then the screen, per note", nanoseconds: try Benchmark.nanoseconds(10) {
                for note: Note in notes { other.insert(changed(note)) }
                try other.save()
                screen.update()
            } / 1_000)
        }
    }

    /// A list of the first 50 of 1,000 notes that are not hidden, read by a context's fetch or held by a query, when
    /// one of its notes changes, when one it does not show does, and as 1,000 are inserted in a loop.
    @MainActor @Test func query() async throws {
        for (order, sort): (String, [SortDescriptor<Note>]) in [("unsorted", []), ("by title", [SortDescriptor(\.title, comparator: .lexical)])] {
            let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
            defer { for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
            let database: Database = try Database(at: url)
            let context: Database.Context = database.mainContext
            let notes: [Note] = (0..<1_000).map { (index: Int) -> Note in Note(id: "n\(index)", title: String(format: "Note %04d", index), body: index < 500 ? "Shown" : "Hidden") }
            for note: Note in notes { context.insert(note) }
            try context.save()
            let predicate: Predicate<Note> = #Predicate { (note: Note) in note.body != "Hidden" }
            let query: Database.Query<Note> = Database.Query(context, where: predicate, sortedBy: sort, limit: 50)
            let views: [(String, () -> Void)] = [
                ("fetch", { _ = try? context.fetch(Note.self, where: predicate, sortedBy: sort, limit: 50) }),
                ("query", { _ = query.values }),
            ]
            for (name, read): (String, () -> Void) in views {
                let told: Atomic<Int> = Atomic(0)
                func draw() { withObservationTracking(read) { told.add(1, ordering: .sequentiallyConsistent) } }
                func turn() async { await withCheckedContinuation { (turned: CheckedContinuation<Void, Never>) -> Void in DispatchQueue.main.async { turned.resume() } } }
                // Three draws: the index a shape reads through is built by the save after its second.
                for _ in 0..<3 {
                    draw()
                    context.insert(notes[0])
                    try context.save()
                    await turn()
                }
                draw()
                for (change, note): (String, Note) in [("a note shown", notes[7]), ("a note not shown", notes[900])] {
                    var step: Int = 0
                    var redraws: Int = 0
                    var best: Duration = .seconds(1)
                    for _ in 0..<200 {
                        step += 1
                        var note: Note = note
                        note.likes = Note.Likes(rawValue: step)
                        let before: Int = told.load(ordering: .sequentiallyConsistent)
                        let start: ContinuousClock.Instant = ContinuousClock.now
                        context.insert(note)
                        await turn()
                        if told.load(ordering: .sequentiallyConsistent) != before {
                            redraws += 1
                            draw()
                        }
                        best = min(best, ContinuousClock.now - start)
                    }
                    print("OBSERVATION \(order), \(name), \(change) edited: \(redraws) of 200 redraw the list")
                    Benchmark.check("Observation \(order), \(name), \(change) edited, then the list", nanoseconds: Benchmark.nanoseconds(best))
                }
                let clock: ContinuousClock = ContinuousClock()
                var best: Duration = .seconds(1)
                for round: Int in 0..<10 {
                    draw()
                    let start: ContinuousClock.Instant = clock.now
                    for var note: Note in notes {
                        note.likes = Note.Likes(rawValue: round)
                        context.insert(note)
                    }
                    await turn()
                    best = min(best, clock.now - start)
                }
                Benchmark.check("Observation \(order), \(name), 1,000 inserted in a loop, per note", nanoseconds: Benchmark.nanoseconds(best) / 1_000)
                context.rollback()
            }
        }
    }
}
