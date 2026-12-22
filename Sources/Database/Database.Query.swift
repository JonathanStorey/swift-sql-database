import Dispatch
public import Foundation
public import Observation
import Synchronization

extension Database {
    /// The values a context's list fetch returns, kept current, whose observers are told only when they differ.
    ///
    ///     let open: Database.Query<Note> = Database.Query(context, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.title)])
    ///     open.values   // in a view's `body`: runs again when an open note changes, not when a finished one does
    ///
    /// A context's own fetch is told of every change to its type. A query fetches again after one, and compares. It
    /// fetches nothing until ``values`` is first read, nor while nothing observes it.
    ///
    /// Each of the first few changes in a turn of the main thread is answered at once, until one matters, so observers are
    /// told inside a `withAnimation` around it. Changes after those, as in a loop, are answered together once the turn
    /// ends. Those of other threads are answered on the main thread.
    public final class Query<Value: Codable & Equatable & Identifiable & Sendable>: Observable, Sendable where Value.ID: Encodable {
        private let context: Database.Context
        private let predicate: Predicate<Value>?
        private let sort: [SortDescriptor<Value>]
        private let limit: Int?
        /// What this query tells its observers.
        private let signal: Signals.Signal = Signals.Signal()
        /// `fetched` is the `change` the values were fetched after, so they are current while the two are equal.
        /// `turn` is how many changes this turn brought while observed: each of the first eight costs a fetch.
        /// `isOwed` is whether they differ from what an observer may have read.
        private let state: Mutex<(values: [Value], error: (any Error)?, change: Int, fetched: Int?, turn: Int, isOwed: Bool)>
            = Mutex((values: [], error: nil, change: 0, fetched: nil, turn: 0, isOwed: false))

        /// The values of `context` that `predicate` selects, or all, as ``Database/Context/fetch(_:where:sortedBy:limit:)`` returns them.
        public init(_ context: Database.Context, where predicate: Predicate<Value>? = nil, sortedBy sort: [SortDescriptor<Value>] = [], limit: Int? = nil) {
            self.context = context
            self.predicate = predicate
            self.sort = sort
            self.limit = limit
            let change: @Sendable () -> Void = { [weak self] in self?.change() }
            context.signals.queries.withLock { (queries) -> Void in queries[Database.tableName(for: Value.self), default: [:]][ObjectIdentifier(self)] = change }
        }

        deinit {
            let id: ObjectIdentifier = ObjectIdentifier(self)
            context.signals.queries.withLock { (queries) -> Void in queries[Database.tableName(for: Value.self)]?[id] = nil }
        }

        /// The values now, fetched if something changed since they last were. When that throws, the last ones, and ``error``.
        public var values: [Value] {
            let isObserved: Bool = signal.isObserved
            signal.read()
            return current(isObserved: isObserved).values
        }

        /// Why the last fetch threw, such as a predicate the database cannot run, or nil.
        public var error: (any Error)? {
            let isObserved: Bool = signal.isObserved
            signal.read()
            return current(isObserved: isObserved).error
        }

        /// - Parameter isObserved: Whether an observer that read before has yet to be told of anything.
        private func current(isObserved: Bool) -> (values: [Value], error: (any Error)?) {
            typealias State = (values: [Value], error: (any Error)?, change: Int, fetched: Int?, turn: Int, isOwed: Bool)
            let (known, change): ((values: [Value], error: (any Error)?)?, Int) = state.withLock { (state: inout State) -> ((values: [Value], error: (any Error)?)?, Int) in
                (state.fetched == state.change ? (values: state.values, error: state.error) : nil, state.change)
            }
            if let known { return known }
            let result: Result<[Value], any Error> = Result { try context.list(Value.self, where: predicate, sortedBy: sort, limit: limit) }
            return state.withLock { (state: inout State) -> (values: [Value], error: (any Error)?) in
                var (values, error): ([Value], (any Error)?) = (state.values, nil)
                switch result {
                case .success(let fetched): values = fetched
                case .failure(let failure): error = failure
                }
                // After a change made meanwhile this may be the older answer, and that change asks again.
                if state.change == change {
                    if isObserved, state.fetched != nil, values != state.values || (error == nil) != (state.error == nil) { state.isOwed = true }
                    (state.values, state.error, state.fetched) = (values, error, change)
                }
                return (values: values, error: error)
            }
        }

        /// Called when a value of the type changed.
        private func change() {
            let turn: Int = state.withLock { (state) -> Int in
                state.change += 1
                // Nothing to tell, so the next read fetches instead.
                guard signal.isObserved else { return 0 }
                state.turn += 1
                return state.turn
            }
            if turn == 1 {
                DispatchQueue.main.async {
                    self.state.withLock { (state) -> Void in state.turn = 0 }
                    self.update()
                }
            }
            if 1...8 ~= turn, Thread.isMainThread { update() }
        }

        /// Fetches again if something changed, and tells the observers if the values differ.
        private func update() {
            guard signal.isObserved else { return }
            _ = current(isObserved: true)
            let isOwed: Bool = state.withLock { (state) -> Bool in
                defer { state.isOwed = false }
                return state.isOwed
            }
            if isOwed { signal.change() }
        }
    }
}
