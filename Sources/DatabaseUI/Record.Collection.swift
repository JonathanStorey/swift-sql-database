import Database
public import Foundation

extension Record where Value: Codable & Identifiable, Value.ID: Codable {
    /// The records of a list, each read and written by its id, such as those of `$note.tags`:
    ///
    ///     @Record var note: Note
    ///
    ///     ForEach($note.tags) { $tag in TextField("Name", text: $tag.name) }
    ///         .onDelete { $note.tags.remove(atOffsets: $0) }
    ///     Button("Add") { $note.tags.insert(Tag(name: "New")) }
    ///
    /// They are as of when it was read, in order, and each record then follows its own value: as one tag is edited, only what reads that tag
    /// runs again. It is read-only as a collection, so `filter` and
    /// `prefix` are Swift's own, on the records: `$note.tags.filter { $0.wrappedValue.isPinned }`. What it can change is what the list holds, by
    /// ``insert(_:)`` and ``remove(_:)``.
    public struct Collection: @MainActor RandomAccessCollection {
        private let records: [Record]
        private let add: ([Value]) -> Void
        private let drop: ([Value]) -> Void

        /// The records of `values`, for a list that `add` puts more in and `drop` takes some out of.
        init(_ values: [Value], in context: Database.Context, add: @escaping ([Value]) -> Void, drop: @escaping ([Value]) -> Void) {
            records = values.map { (value: Value) -> Record in Record(value, in: context) }
            self.add = add
            self.drop = drop
        }

        public var startIndex: Int { records.startIndex }
        public var endIndex: Int { records.endIndex }
        public subscript(position: Int) -> Record { records[position] }

        /// Adds `value` after the others, and inserts it as given, as `context.insert(_:into:)` does. One in the list keeps its place.
        public func insert(_ value: Value) { add([value]) }

        /// As ``insert(_:)`` of each of `values`, in order.
        public func insert(_ values: [Value]) { add(values) }

        /// Takes `value` out of the list, as `context.remove(_:from:)` does. That deletes it only by the relationship's
        /// ``DeleteRule/deleteOrphans``, once nothing else refers to it.
        public func remove(_ value: Value) { drop([value]) }

        /// As ``remove(_:)`` of each of `values`.
        public func remove(_ values: [Value]) { drop(values) }

        /// As ``remove(_:)`` of each at `offsets`, as `onDelete` gives them.
        public func remove(atOffsets offsets: IndexSet) { drop(offsets.map { (offset: Int) -> Value in records[offset].wrappedValue }) }

        /// As ``remove(_:)`` of all.
        public func removeAll() { drop(records.map(\.wrappedValue)) }
    }

    /// The records of the values that the `@References` property `keyPath` names refers to, in the order they were added. An array
    /// the value stores itself is a `Binding`, as any other property of it.
    @_disfavoredOverload
    public subscript<Target: Codable & Identifiable>(dynamicMember keyPath: KeyPath<Value, [Target]>) -> Record<Target>.Collection where Target.ID: Codable {
        let context: Database.Context = context
        // As for an edit, nothing is added to a value the context does not have.
        let value: Value = wrappedValue
        // Each row then runs alone as its own value is edited.
        return Record<Target>.Collection(context.fetch(listing: { () -> [Target] in value[keyPath: keyPath] }) ?? value[keyPath: keyPath], in: context, add: { (targets: [Target]) -> Void in
            guard let value: Value = context.fetch(Value.self, id: id) else { return }
            context.insert(targets, into: value[keyPath: keyPath])
        }, drop: { (targets: [Target]) -> Void in
            guard let value: Value = context.fetch(Value.self, id: id) else { return }
            context.remove(targets, from: value[keyPath: keyPath])
        })
    }
}
