import Database
public import Foundation

extension Record where Value: Codable & Identifiable, Value.ID: Codable {
    /// The records of a `@References` property, which you use to edit, add and remove related values.
    ///
    ///     @Record var note: Note
    ///
    ///     ForEach($note.tags) { $tag in TextField("Name", text: $tag.name) }
    ///         .onDelete { $note.tags.remove(atOffsets: $0) }
    ///     Button("Add") { $note.tags.insert(Tag(name: "New")) }
    ///
    /// To filter the collection, read the value of each record, as in `$note.tags.filter { $0.wrappedValue.isPinned }`.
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

        /// Adds a value to the end of the relationship, and inserts it into the context.
        ///
        /// A value that's already in the collection keeps its place.
        public func insert(_ value: Value) { add([value]) }

        /// Adds several values to the end of the relationship, in order.
        public func insert(_ values: [Value]) { add(values) }

        /// Removes a value from the relationship.
        ///
        /// The value itself is kept, unless the relationship's delete rule is `.deleteOrphans` and nothing else refers to it.
        public func remove(_ value: Value) { drop([value]) }

        /// Removes several values from the relationship.
        public func remove(_ values: [Value]) { drop(values) }

        /// Removes the values at a set of offsets, such as those that `onDelete(perform:)` provides.
        public func remove(atOffsets offsets: IndexSet) { drop(offsets.map { (offset: Int) -> Value in records[offset].wrappedValue }) }

        /// Removes every value from the relationship.
        public func removeAll() { drop(records.map(\.wrappedValue)) }
    }

    /// The records of the values that a `@References` property refers to, in the order they were added.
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
