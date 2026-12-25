import Foundation

extension Database {
    /// In what order the app changed values in a context, from its first deletion on, so that nothing it inserts after deleting a
    /// value goes with that value. Empty until then, as most saves delete nothing.
    struct History {
        /// The last change of one value: its place in the order, and whether it deleted the value.
        typealias Change = (order: Int, isDeletion: Bool)

        /// By table, then by the value's id as text: see ``Database/Row/ID/text``.
        private(set) var changes: [String: [String: Change]] = [:]
        private var count: Int = 0

        /// Keeps a change of the value with `id` in `table`, made now or at `order`, and returns the one before it, if any. A value
        /// deleted twice was deleted at the first.
        mutating func record(isDeletion: Bool, of id: Database.Row.ID, in table: String, at order: Int? = nil) -> Change? {
            guard isDeletion || count > 0 else { return nil }
            count += 1
            let text: String = id.text
            let last: Change? = changes[table, default: [:]].updateValue((order: order ?? count, isDeletion: isDeletion), forKey: text)
            if isDeletion, let last, last.isDeletion { changes[table]?[text] = last }
            return last
        }

        /// Counts the value at `end` as inserted now, as the app related it, unless it is deleted.
        mutating func keep(_ end: Relationship.End) {
            guard count > 0, !isDeleted(end) else { return }
            count += 1
            changes[end.type, default: [:]][end.id] = (order: count, isDeletion: false)
        }

        /// Whether the last the app did to the value at `end` was to delete it.
        func isDeleted(_ end: Relationship.End) -> Bool {
            changes[end.type]?[end.id]?.isDeletion ?? false
        }

        /// Whether the app inserted the value at `end` after `order`, and has not deleted it since.
        func isInserted(_ end: Relationship.End, after order: Int) -> Bool {
            guard let change: Change = changes[end.type]?[end.id] else { return false }
            return !change.isDeletion && change.order > order
        }

        /// Whether the app made the relationship with `id` after `order`, and has not removed it since.
        func isInserted(_ id: UUID, after order: Int) -> Bool {
            !changes.isEmpty && isInserted(Relationship.End(type: Relationship.table, id: id.text), after: order)
        }
    }
}
