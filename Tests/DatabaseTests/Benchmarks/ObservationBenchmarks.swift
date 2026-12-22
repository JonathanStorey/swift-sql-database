@testable import Database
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
}
