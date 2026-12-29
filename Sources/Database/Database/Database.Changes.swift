import Foundation
import Versioning

extension Database {
    /// What a save, a sync or a rollback changed, which tells whose readers to tell. A file that several processes save to keeps the last ones.
    struct Changes: Codable, Sendable {
        /// The values changed, and both ends of each relationship changed. Nil when they are too many to name, so anything may have.
        private(set) var values: Set<Relationship.End>? = []
        /// Whether there are more or fewer values or relationships, or more or fewer that can be read.
        private(set) var isCounted: Bool = false

        /// The most values it names. Past them, one query for each list costs less than finding which each changes.
        private static var limit: Int { 1_000 }

        var isEmpty: Bool { values?.isEmpty ?? false }

        /// Adds the row with `id` in `table`, which came to hold `new`, in the place of `old`, either nil for no value. It counts when one is
        /// nil, or `isCounted` says that it does otherwise.
        mutating func insert(_ id: Row.ID, in table: String, from old: Data?, to new: Data?, isCounted: Bool = false) {
            guard values != nil else { return }
            if isCounted || (old == nil) != (new == nil) { self.isCounted = true }
            guard table == Relationship.table else { return insert([Relationship.End(type: table, id: id)]) }
            // Its id tells its ends, so either version has them. One a server wrote that does not read as a relationship is none.
            guard let relationship: Relationship = [new, old].lazy.compactMap({ (value: Data?) -> Relationship? in value.flatMap { (value: Data) -> Relationship? in try? JSONBDecoder().decode(Relationship.self, from: value) } }).first else { return }
            self.isCounted = true
            insert([relationship.source, relationship.target])
        }

        /// Adds `ends`, with `isCounted` when there are more or fewer values.
        mutating func insert(_ ends: [Relationship.End], isCounted: Bool = false) {
            values?.formUnion(ends)
            if isCounted, !ends.isEmpty { self.isCounted = true }
            if let values, values.count > Self.limit { insertAll() }
        }

        /// Adds all of `other`.
        mutating func insert(_ other: Changes) {
            guard let others: Set<Relationship.End> = other.values else { return insertAll() }
            if values?.isEmpty == true { values = others } else { values?.formUnion(others) }
            isCounted = isCounted || other.isCounted
            if let values, values.count > Self.limit { insertAll() }
        }

        /// Has it stand for anything.
        mutating func insertAll() {
            values = nil
            isCounted = true
        }
    }
}
