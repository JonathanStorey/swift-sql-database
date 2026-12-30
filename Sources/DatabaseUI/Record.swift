import Database
public import SwiftUI

/// A value in a view, read and written through the ``Database/Context`` in the environment.
///
///     struct NoteEditor: View {
///         @Record var note: Note
///
///         var body: some View {
///             TextField("Title", text: $note.title)
///             Text("\(note.title.count) characters")
///         }
///     }
///
///     NoteEditor(note: note).environment(database.mainContext)
///
/// The view is given a plain value, and shows what the context has for its id now, however old the copy it was given is. It updates as
/// that value changes, whether by an edit here, a save in another context, another device or a rollback. A change is a draft, as one
/// made by `context.insert(_:)` is, until the context saves.
///
/// Its relationships are live as well, at any depth, and each is fetched when it is read, so a view loads only what it shows:
///
///     if let author: Author = note.author { AuthorEditor(author: author) }
///     ForEach(note.tags) { (tag: Tag) in Text(tag.name) }
///
/// Each reading of `note.tags` fetches them, so keep them in a constant to use them twice, and count them by
/// `context.fetchCount(note.tags)`, which decodes none. They stay read-only. `$note.tags` is a ``Collection`` of
/// records, to edit each tag, or to add and remove some.
///
/// Insert a value before a view edits it. A change to one the context does not have, never inserted or deleted since, is ignored, so a
/// last keystroke cannot bring a deleted value back. The view then shows the copy it was given.
@propertyWrapper @dynamicMemberLookup
public struct Record<Value: Codable & Identifiable>: DynamicProperty, Identifiable where Value.ID: Codable {
    @Environment(Database.Context.self) private var environment
    /// The context of one that no view holds, as those of a ``Collection``, for which SwiftUI sets no environment.
    private let own: Database.Context?
    var context: Database.Context { own ?? environment }
    /// The copy the view was given: it says which value this is.
    private let given: Value

    /// The value with the id of `wrappedValue`. Swift's own initializer of a view calls it: `NoteEditor(note: note)`.
    public init(wrappedValue: Value) {
        given = wrappedValue
        own = nil
    }

    /// `record` itself. Swift calls it for a closure's `$tag`, as in `ForEach($note.tags) { $tag in … }`.
    public init(projectedValue record: Record<Value>) { self = record }

    init(_ value: Value, in context: Database.Context) {
        given = value
        own = context
    }

    public var id: Value.ID { given.id }

    /// The value as the context has it now.
    public var wrappedValue: Value {
        get { context.fetch(Value.self, live: id) ?? given }
        nonmutating set { if context.fetch(Value.self, id: id) != nil { context.insert(newValue) } }
    }

    /// This, whose members are bindings: `$note.title` is a `Binding<String>`, as it is of a `Bindable`.
    public var projectedValue: Record<Value> { self }

    /// A binding to the property of the value that `keyPath` names.
    public subscript<Member>(dynamicMember keyPath: WritableKeyPath<Value, Member>) -> Binding<Member> {
        Binding(get: { wrappedValue[keyPath: keyPath] }, set: { (member: Member) -> Void in wrappedValue[keyPath: keyPath] = member })
    }
}
