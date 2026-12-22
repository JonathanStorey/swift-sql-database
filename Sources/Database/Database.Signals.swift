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

        /// The signal of each table read through the context.
        private let tables: Mutex<[String: Signal]> = Mutex([:])
        /// The signal of ``Database/Context/hasChanges``.
        let hasChanges: Signal = Signal()

        /// Notes a read of `table`.
        func read(_ table: String) {
            let signal: Signal = tables.withLock { (tables: inout [String: Signal]) -> Signal in
                if let signal: Signal = tables[table] { return signal }
                let signal: Signal = Signal()
                tables[table] = signal
                return signal
            }
            signal.read()
        }

        /// Tells everything that read `table`.
        func change(_ table: String) {
            tables.withLock { (tables: inout [String: Signal]) -> Signal? in tables[table] }?.change()
        }
    }
}
