// Exported, so that an app needs only `import SwiftRecords`.
@_exported public import Database
public import Foundation
public import SwiftUI

/// A property wrapper that shows a list of values in a view.
///
///     struct NoteList: View {
///         @Records(where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.title)], limit: 50) private var notes: [Note]
///
///         var body: some View {
///             List {
///                 ForEach($notes) { $note in TextField("Title", text: $note.title) }
///                     .onDelete { $notes.delete(atOffsets: $0) }
///             }
///             Button("New") { $notes.insert(Note(title: "New")) }
///             Button("More") { $notes.limit? += 50 }
///         }
///     }
///
///     NoteList().environment(container.mainContext)
///
/// The wrapper fetches from the ``RecordContext`` in the environment, including unsaved changes, and the view updates when the results
/// change. Use `notes` as an array of values, and `$notes` to edit, insert and delete them. Related values, such as `note.author?.name`,
/// are loaded when the view reads them.
///
/// ## Change the query
///
/// To filter by something the view receives, set the query in the view's initializer:
///
///     @Records private var notes: [Note]
///
///     init(search: String) {
///         _notes = Records(where: #Predicate { $0.title.contains(search) }, sortedBy: [SortDescriptor(\.title)], limit: 50)
///     }
///
/// ## Animate changes
///
/// Rows animate as they're inserted, deleted and moved. To use another animation, or none, wrap the edit in `withAnimation`. To turn
/// animation off for a list, apply `.transaction { $0.animation = nil }`.
@propertyWrapper
public struct Records<Value: Codable & Identifiable>: DynamicProperty where Value.ID: Codable {
    @Environment(Database.Context.self) private var context
    private let predicate: Predicate<Fields<Value>>?
    private let sort: [SortDescriptor<Value>]
    /// The limit declared.
    private let limit: Int?
    /// The limit ``Collection/limit`` was set to, and the query declared then: another one, as for a new search, begins with its own limit.
    @State private var changed: (query: AnyHashable, limit: Int?)? = nil

    /// Has the context follow what the view shows for as long as the view is there.
    @State private var reader: Database.Context.Reader = Database.Context.Reader()

    /// Creates a list of the values of a type, optionally filtered, sorted and limited.
    ///
    /// - Parameters:
    ///   - predicate: The condition that values must meet, or nil for all values.
    ///   - sort: The order of the values. If it's empty, the order is unspecified.
    ///   - limit: The number of values to show at first, or nil for all. Change it later with ``Collection/limit``.
    public init(where predicate: Predicate<Fields<Value>>? = nil, sortedBy sort: [SortDescriptor<Value>] = [], limit: Int? = nil) {
        animates
        self.predicate = predicate
        self.sort = sort
        self.limit = limit
    }

    /// What tells the query declared from another.
    private var query: AnyHashable { context.query(Value.self, where: predicate, sortedBy: sort, limit: limit) }

    /// How many values it shows now, at most.
    private var current: Int? {
        get {
            guard let changed, changed.query == query else { return limit }
            return changed.limit
        }
        nonmutating set { $changed.animation(.default).wrappedValue = (query: query, limit: newValue) }
    }

    /// The current values.
    public var wrappedValue: [Value] { context.fetch(live: Value.self, where: predicate, sortedBy: sort, limit: current, reader: reader) }

    /// The current values as records, which you use to edit, insert and delete them.
    public var projectedValue: Collection { Collection(self) }
}

extension Records {
    /// The records of a `@Records` list, which you use to edit, insert and delete values.
    ///
    /// Changes are drafts until the context saves. To filter the collection, read the value of each record, as in
    /// `$notes.filter { $0.wrappedValue.isPinned }`.
    public struct Collection: @MainActor RandomAccessCollection {
        private let source: Records
        private let records: [Record<Value>]

        fileprivate init(_ source: Records) {
            self.source = source
            let context: Database.Context = source.context
            records = context.fetch(listing: Value.self, where: source.predicate, sortedBy: source.sort, limit: source.current, reader: source.reader)
                .map { (value: Value) -> Record<Value> in Record(value, in: context) }
        }

        public var startIndex: Int { records.startIndex }
        public var endIndex: Int { records.endIndex }
        public subscript(position: Int) -> Record<Value> { records[position] }

        /// The maximum number of values that the list shows, or nil for all of them.
        ///
        ///     Button("More") { $notes.limit? += 50 }
        ///     Button("All") { $notes.limit = nil }
        ///
        /// It returns to the declared limit when the query changes, such as for a new search.
        public var limit: Int? {
            get { source.current }
            nonmutating set { source.current = newValue }
        }

        /// Inserts a value into the context. It appears in the list if it matches the query.
        public func insert(_ value: Value) { source.context.insert(value) }

        /// Inserts several values into the context.
        public func insert(_ values: [Value]) { source.context.insert(values) }

        /// Deletes a value from the context.
        public func delete(_ value: Value) { source.context.delete(value) }

        /// Deletes several values from the context.
        public func delete(_ values: [Value]) { source.context.delete(values) }

        /// Deletes the values at a set of offsets, such as those that `onDelete(perform:)` provides.
        public func delete(atOffsets offsets: IndexSet) { source.context.delete(offsets.map { (offset: Int) -> Value in records[offset].wrappedValue }) }
    }
}

// MARK: - Animation

/// Has the rows of every ``Records`` come, go and move with an animation, whatever changes them. It is set once, by the first.
private let animates: Void = {
    let teller: Teller = Teller()
    Database.Context.animate { (tell: () -> Void) -> Void in
        withoutActuallyEscaping(tell) { (tell: @escaping () -> Void) -> Void in Bindable(teller).tell.animation(.default).wrappedValue = tell }
    }
}()

/// Runs what `tell` is set to. Set through a binding with an animation, it runs with that one, or with that of a `withAnimation` around the
/// edit. A `withAnimation` in here would replace the app's own, and nothing public tells whether there is one.
nonisolated private final class Teller: Observable, Sendable {
    var tell: () -> Void {
        get { {} }
        set { newValue() }
    }
}
