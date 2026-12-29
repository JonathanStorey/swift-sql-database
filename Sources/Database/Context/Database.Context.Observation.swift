import Foundation
import Observation
import Synchronization

extension Database.Context {
    /// Tells all who read through this context that anything may have changed.
    func notify() {
        drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in drafts.forgetFollowed() }
        notify(\.saved)
        if isReadMeanwhile { DispatchQueue.main.async { [weak self] in self?.notify(\.saved) } }
    }

    /// Tells those who read what `keyPath` is for. Never call it while holding the drafts, as one may read them at once.
    func notify<Value>(_ keyPath: KeyPath<Database.Context, Value>) { registrar.withMutation(of: self, keyPath: keyPath) {} }

    /// Has whoever reads now told of the next edit of the value at `end`, even when there is no such value yet.
    func register(_ end: Database.Relationship.End) { registrar.access(self, keyPath: \.[end]) }

    /// Has whoever reads now told as an edit changes what `query` shows.
    func register(_ query: Query) { registrar.access(self, keyPath: \.[query]) }

    /// What the observers of one value track, for its key path alone. It takes the type and the id as one argument, because a key path with
    /// two gets slower to track with every value tracked.
    private subscript(end: Database.Relationship.End) -> Void { () }
    /// As that, what the observers of one list or count track.
    private subscript(query: Query) -> Void { () }

    /// Whether a view may be reading while this runs: true for the main context, off the main thread. A view is told only of what changes
    /// after its `body` ends, so what changes before is told again on the main thread's next turn.
    private var isReadMeanwhile: Bool {
        !Thread.isMainThread && container.main.withLock { (main: inout Database.Context?) -> Bool in main === self }
    }

    /// Tells those who read what one edit changed. `isFirst` when nothing waited to be saved before it.
    private func notify(isFirst: Bool, isCounted: Bool, values: [Database.Relationship.End], queries: [Query]) {
        if isFirst { notify(\.hasChanges) }
        if isCounted { notify(\.count) }
        for value: Database.Relationship.End in values { notify(\.[value]) }
        for query: Query in queries { notify(\.[query]) }
        notify(\.edited)
    }

    /// Changes the drafts with `body`, and then tells those who read what changed: the values it returns, and with `isCounted` how many
    /// values or relationships there are.
    func edit(_ body: (inout Database.Connection) throws -> (values: [Database.Relationship.End], isCounted: Bool)) {
        do {
            let (isFirst, values, isCounted, queries): (Bool, [Database.Relationship.End], Bool, [Query]) = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> (Bool, [Database.Relationship.End], Bool, [Query]) in
                let hadChanges: Bool = !drafts.changed.isEmpty
                let (values, isCounted): ([Database.Relationship.End], Bool) = try body(&drafts)
                return (!hadChanges && !drafts.changed.isEmpty, values, isCounted, try follow(values, isCounted: isCounted, drafts: &drafts))
            }
            notify(isFirst: isFirst, isCounted: isCounted, values: values, queries: queries)
            if isReadMeanwhile { DispatchQueue.main.async { [weak self] in self?.notify(isFirst: isFirst, isCounted: isCounted, values: values, queries: queries) } }
        } catch {
            // The drafts live in memory, and the container is read without a lock to wait on: only a closed or
            // failing database, or running out of memory, fails them.
            preconditionFailure("A context could not keep drafts: \(error)")
        }
    }
}
