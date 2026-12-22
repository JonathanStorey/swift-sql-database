import Dispatch
import Foundation
import Observation
import Synchronization

extension Database {
    /// What tells a context's observers, such as SwiftUI views, that something they read through it changed.
    ///
    ///     signals.read("Note")     // as a view's `body` fetches notes
    ///     signals.change("Note")   // as a note is inserted: the view reads again
    ///
    /// A context's values live in tables rather than in properties, so no `@Observable` macro can track them: a context
    /// calls these where the macro's accessors would. A signal carries nothing, only that reading again may give
    /// another answer.
    ///
    /// Observers are called on the thread that changed something, and may read the context at once, so
    /// ``change(_:)`` is never called with a connection's lock held.
    final class Signals: Sendable {
        /// One thing that is read and changes.
        final class Signal: Observable, Sendable {
            private let registrar: ObservationRegistrar = ObservationRegistrar()
            /// Whether anything read this since it last changed. Observation calls each observer once per read, so
            /// after a change nobody listens until someone reads again, and further changes cost nothing.
            private let isRead: Atomic<Bool> = Atomic(false)
            /// What the registrar tracks: only its key path is used.
            private var state: Void { () }

            /// Notes a read by whatever is observing on this thread. Called before the value itself is read, so a
            /// change made in between is not missed.
            func read() {
                isRead.store(true, ordering: .sequentiallyConsistent)
                registrar.access(self, keyPath: \.state)
            }

            /// Tells everything that read this. Called once the change can be read.
            func change() {
                guard isRead.exchange(false, ordering: .sequentiallyConsistent) else { return }
                registrar.withMutation(of: self, keyPath: \.state) {}
                // Observation starts listening only when a view's `body` returns, so a change made on another thread
                // after `body` read the old value, but before it returned, reaches no one. The main thread is then
                // done with that `body`, so it hears this second call.
                if !Thread.isMainThread {
                    DispatchQueue.main.async { self.registrar.withMutation(of: self, keyPath: \.state) {} }
                }
            }
        }

        /// The signals of each table read through the context: `list` for reads of many values, such as a list fetch,
        /// and one in `rows` for each value read by id since it last changed.
        private let tables: Mutex<[String: (list: Signal, rows: [Database.Row.ID: Signal])]> = Mutex([:])
        /// The signal of ``Database/Context/hasChanges``.
        let hasChanges: Signal = Signal()

        /// Notes a read of the value with `id` in `table`, or of any number of its values when nil.
        func read(_ table: String, id: Database.Row.ID? = nil) {
            let signal: Signal = tables.withLock { (tables: inout [String: (list: Signal, rows: [Database.Row.ID: Signal])]) -> Signal in
                let read: (list: Signal, rows: [Database.Row.ID: Signal]) = tables[table] ?? (list: Signal(), rows: [:])
                if tables[table] == nil { tables[table] = read }
                guard let id else { return read.list }
                if let signal: Signal = read.rows[id] { return signal }
                let signal: Signal = Signal()
                tables[table]?.rows[id] = signal
                return signal
            }
            signal.read()
        }

        /// Tells everything that read many values of `table`, or one of those with `ids`: every one when nil.
        func change(_ table: String, ids: [Database.Row.ID]?) {
            let signals: [Signal] = tables.withLock { (tables: inout [String: (list: Signal, rows: [Database.Row.ID: Signal])]) -> [Signal] in
                guard let read: (list: Signal, rows: [Database.Row.ID: Signal]) = tables[table] else { return [] }
                guard !read.rows.isEmpty else { return [read.list] }
                // A signal is made again when its value is read again, so none is kept for a value nobody shows.
                guard let ids else {
                    tables[table]?.rows = [:]
                    return [read.list] + read.rows.values
                }
                return [read.list] + ids.compactMap { (id: Database.Row.ID) -> Signal? in tables[table]?.rows.removeValue(forKey: id) }
            }
            for signal: Signal in signals { signal.change() }
        }
    }
}
