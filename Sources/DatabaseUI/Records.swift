public import Database
public import Foundation
public import SwiftUI

/// The values of a type in a view, those a predicate selects or all, fetched through the ``Database/Context`` in the environment.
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
///     NoteList().environment(database.mainContext)
///
/// It fetches as `context.fetch(_:where:sortedBy:limit:)` does, drafts included, and the view updates as a value it shows is edited, and as
/// one enters, leaves or moves, which its row does with an animation. The relationships of each value are live, as those of a ``Record``
/// are: `note.author?.name` needs no `including:`.
///
/// Another animation is that of a `withAnimation` around the edit, none with `withAnimation(nil)`. A list that never animates has
/// `.transaction { $0.animation = nil }`.
///
/// `$notes` is a ``Collection`` of records, to edit each note where it is, to insert and delete some, and to change how many there are.
///
/// A filter that depends on what the view is given is set as the view is made:
///
///     @Records private var found: [Note]
///
///     init(search: String) {
///         _found = Records(where: #Predicate { $0.title.contains(search) }, sortedBy: [SortDescriptor(\.title)], limit: 50)
///     }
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

    /// The values `predicate` selects, or all, sorted by `sort`. `limit` is how many it begins with, at most, and ``Collection/limit`` changes it.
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

    /// The values as the context has them now.
    public var wrappedValue: [Value] { context.fetch(live: Value.self, where: predicate, sortedBy: sort, limit: current, reader: reader) }

    /// The same values as records, `$notes`. A view that reads it alone does not update as a value is edited where it is: that value's row does.
    public var projectedValue: Collection { Collection(self) }
}

extension Records {
    /// The records of a list, each read and written by its id, and the list's own ``limit``.
    ///
    /// They are as of when it was read, in order, and each record then follows its own value. It is read-only as a collection, so `filter` and
    /// `prefix` are Swift's own, on the records. What it changes is the database: ``insert(_:)`` and ``delete(_:)`` are drafts, as
    /// those of the context are, until it saves.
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

        /// How many values the list shows, at most, or nil for all. It begins as declared, and the view keeps it from then on:
        ///
        ///     Button("More") { $notes.limit? += 50 }
        ///     Button("All") { $notes.limit = nil }
        ///
        /// It is as declared again once the view declares another filter, sort or limit, as for a new search.
        public var limit: Int? {
            get { source.current }
            nonmutating set { source.current = newValue }
        }

        /// Inserts `value`, as `context.insert(_:)` does. The list shows it where its sort puts it, if its filter and limit do.
        public func insert(_ value: Value) { source.context.insert(value) }

        /// As ``insert(_:)`` of each of `values`.
        public func insert(_ values: [Value]) { source.context.insert(values) }

        /// Deletes `value` from the database, as `context.delete(_:id:)` does.
        public func delete(_ value: Value) { source.context.delete(Value.self, id: value.id) }

        /// As ``delete(_:)`` of each of `values`.
        public func delete(_ values: [Value]) { for value: Value in values { delete(value) } }

        /// As ``delete(_:)`` of each at `offsets`, as `onDelete` gives them.
        public func delete(atOffsets offsets: IndexSet) { for offset: Int in offsets { source.context.delete(Value.self, id: records[offset].id) } }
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
