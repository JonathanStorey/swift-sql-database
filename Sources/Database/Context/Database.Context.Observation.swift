import Foundation
import Observation
import Synchronization

extension Database.Context {
    /// Tells those who read what `changed`, and those who read whether anything waits to be saved, when that is no
    /// longer `hadChanges`, which is nil where no draft changed.
    func notify(_ changed: Database.Changes, hadChanges: Bool? = nil) {
        let (hasTurned, queries): (Bool, [Query]?) = drafts.connection.withLock { (drafts: inout Database.Connection) -> (Bool, [Query]?) in
            // A list that cannot be read says so where it is fetched.
            let queries: [Query]? = changed.values.flatMap { (values: Set<Database.Relationship.End>) -> [Query]? in try? follow(Array(values), isCounted: changed.isCounted, drafts: &drafts) }
            if queries == nil { drafts.forgetFollowed() }
            return (hadChanges.map { (hadChanges: Bool) -> Bool in hadChanges != !drafts.changed.isEmpty } ?? false, queries)
        }
        /// A thread of the app's own may do this while a view reads, so it is told again as in `edit(_:)`.
        @Sendable func notify(_ context: Database.Context) {
            if queries == nil { context.notify(\.saved) }
            context.notify(hasTurned: hasTurned, isCounted: changed.isCounted, values: Array(changed.values ?? []), queries: queries ?? [])
        }
        guard hasTurned || !changed.isEmpty else { return }
        notify(self)
        if isReadMeanwhile { DispatchQueue.main.async { [weak self] in self.map(notify) } }
    }

    /// Tells those who read what `keyPath` is for. Never call it while holding the drafts, as one may read them at once.
    func notify<Value>(_ keyPath: KeyPath<Database.Context, Value>) { registrar.withMutation(of: self, keyPath: keyPath) {} }

    /// Has whoever reads now told of the next edit of the value at `end`, even when there is no such value yet.
    func register(_ end: Database.Relationship.End) { registrar.access(self, keyPath: \.[.value(end)]) }

    /// Has whoever reads now told as an edit changes what `query` shows.
    func register(_ query: Query) { registrar.access(self, keyPath: \.[.list(query)]) }

    /// What the observers of one value, or of one list or count, track, for its key path alone. It takes one argument, because a key path
    /// with two gets slower to track with every value tracked.
    ///
    /// It must stay the only such subscript. In an app built for release, Apple's linker merges two with the same body into one function, and
    /// Swift tells their key paths apart by its address alone. It then reads the argument of one as that of the other, which crashes.
    private subscript(observed: Observed) -> Void { () }

    private enum Observed: Hashable {
        case value(Database.Relationship.End)
        case list(Query)
    }

    /// Whether a view may be reading while this runs: off the main thread, for a context that it reads. A view is told only of what changes
    /// after its `body` ends, so what changes before is told again on the main thread's next turn. One that only other threads use, as for
    /// an import, spends nothing on that.
    private var isReadMeanwhile: Bool { !Thread.isMainThread && isShown.load(ordering: .sequentiallyConsistent) }

    /// Tells those who read these. `hasTurned` when something waits to be saved and nothing did, or the other way around.
    private func notify(hasTurned: Bool, isCounted: Bool, values: [Database.Relationship.End], queries: [Query]) {
        if hasTurned { notify(\.hasChanges) }
        if isCounted { notify(\.count) }
        for value: Database.Relationship.End in values { notify(\.[.value(value)]) }
        for query: Query in queries { notify(\.[.list(query)]) }
    }

    /// Changes the drafts with `body`, and then tells those who read what changed: the values it returns, and with `isCounted` how many
    /// values or relationships there are.
    func edit(_ body: (inout Database.Connection) throws -> (values: [Database.Relationship.End], isCounted: Bool)) {
        do {
            let (hasTurned, values, isCounted, queries): (Bool, [Database.Relationship.End], Bool, [Query]) = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> (Bool, [Database.Relationship.End], Bool, [Query]) in
                let hadChanges: Bool = !drafts.changed.isEmpty
                let (values, isCounted): ([Database.Relationship.End], Bool) = try body(&drafts)
                return (hadChanges != !drafts.changed.isEmpty, values, isCounted, try follow(values, isCounted: isCounted, drafts: &drafts))
            }
            notify(hasTurned: hasTurned, isCounted: isCounted, values: values, queries: queries)
            if isReadMeanwhile { DispatchQueue.main.async { [weak self] in self?.notify(hasTurned: hasTurned, isCounted: isCounted, values: values, queries: queries) } }
        } catch {
            // The drafts live in memory, and the container is read without a lock to wait on: only a closed or
            // failing database, or running out of memory, fails them.
            preconditionFailure("A context could not keep drafts: \(error)")
        }
    }
}
