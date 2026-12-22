import Dispatch
import Foundation
import Observation
import Synchronization
import Versioning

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
    /// ``change(_:ids:)`` is never called with a connection's lock held.
    final class Signals: Sendable {
        /// One thing that is read and changes.
        final class Signal: Observable, Sendable {
            private let registrar: ObservationRegistrar = ObservationRegistrar()
            /// Whether anything read this since it last changed. Observation calls each observer once per read, so
            /// after a change nobody listens until someone reads again, and further changes cost nothing.
            private let isRead: Atomic<Bool> = Atomic(false)
            /// Whether an observer may be listening.
            var isObserved: Bool { isRead.load(ordering: .sequentiallyConsistent) }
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

        /// How many signals the values of one type share when read by id. One signal for each id would grow with every
        /// id ever fetched, since Observation does not say when a view stops watching. Two of 50 rows on screen
        /// share a signal now and then, and the second then reads again for nothing.
        private static let slots: Int = 256
        /// The signals of each table read through the context: first the one for reads of many values, such as a list
        /// fetch, then the ``slots`` for reads by id. Each is nil until first read.
        private let tables: Mutex<[String: [Signal?]]> = Mutex([:])
        /// Called at every change of a table, for as long as each ``Database/Query`` that listens exists. Observation cannot
        /// serve them: tracking begun while a view's `body` runs is also the view's own.
        let queries: Mutex<[String: [ObjectIdentifier: @Sendable () -> Void]]> = Mutex([:])
        /// The signal of ``Database/Context/hasChanges``.
        let hasChanges: Signal = Signal()

        /// Where the signal of the value with `id` is among those of its table.
        static func slot(of id: Database.Row.ID) -> Int { 1 + Int(UInt(bitPattern: id.hashValue) % UInt(slots)) }

        /// Notes a read of the value with `id` in `table`, or of any number of its values when nil.
        func read(_ table: String, id: Database.Row.ID? = nil) {
            let slot: Int = id.map(Self.slot(of:)) ?? 0
            let signal: Signal = tables.withLock { (tables: inout [String: [Signal?]]) -> Signal in
                if let signal: Signal = tables[table]?[slot] { return signal }
                let signal: Signal = Signal()
                tables[table, default: Array(repeating: nil, count: 1 + Self.slots)][slot] = signal
                return signal
            }
            signal.read()
        }

        /// Tells everything that read many values of `table`, or one of those with `ids`: every one when nil.
        func change(_ table: String, ids: [Database.Row.ID]?) {
            defer {
                let changed: [@Sendable () -> Void] = queries.withLock { (queries: inout [String: [ObjectIdentifier: @Sendable () -> Void]]) -> [@Sendable () -> Void] in
                    queries[table].map { (queries: [ObjectIdentifier: @Sendable () -> Void]) -> [@Sendable () -> Void] in Array(queries.values) } ?? []
                }
                for change: @Sendable () -> Void in changed { change() }
            }
            guard let signals: [Signal?] = tables.withLock({ (tables: inout [String: [Signal?]]) -> [Signal?]? in tables[table] }) else { return }
            guard let ids else { return signals.forEach { (signal: Signal?) -> Void in signal?.change() } }
            signals[0]?.change()
            for id: Database.Row.ID in ids { signals[Self.slot(of: id)]?.change() }
        }
    }
}
