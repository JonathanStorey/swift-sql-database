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
/// `context.fetchCount(note.tags)`, which decodes none. They stay read-only, and `$` is what edits them. `$note.author` is a record too, or nil
/// when there is no author, and setting it to nil unlinks the one there is. `$note.tags` is a ``Collection`` of records, to edit each tag,
/// or to add and remove some:
///
///     if let $author = $note.author {
///         TextField("Name", text: $author.name)
///         Button("Remove") { $note.author = nil }
///     }
///     ForEach($note.tags) { $tag in TextField("Tag", text: $tag.name) }
///
/// What `$` gives depends on the property:
///
///     $note.title     // Binding<String>, as the note stores it
///     $note.author    // Record<Author>?, a @Reference
///     $note.tags      // Record<Tag>.Collection, a @References
///
/// A view that does not know the note takes an optional, and is given the `@Reference`. It is what that refers to now, and setting it links
/// another or none:
///
///     struct AuthorSection: View {
///         @Record var author: Author?
///
///         var body: some View {
///             if $author != nil {
///                 TextField("Name", text: $author.name)
///                 Button("Remove") { author = nil }
///             } else {
///                 Button("Add") { author = Author() }
///             }
///         }
///     }
///
///     AuthorSection(author: note.author)
///
/// `$author.name` traps when there is no author, so check first, or have the compiler ask for it: `if let $author = Record($author)`.
///
/// Give it the property itself, as `context.fetch(_:)` takes one. With anything else, such as nil, an author fetched before or
/// `note.author?.city`, it traps, as nothing says whose author it is.
///
/// Insert a value before a view edits it. A change to one the context does not have, never inserted or deleted since, is ignored, so a
/// last keystroke cannot bring a deleted value back. The view then shows the copy it was given.
@propertyWrapper @dynamicMemberLookup
public struct Record<Value>: DynamicProperty {
    @Environment(Database.Context.self) private var environment
    /// The context of one that no view holds, as those of a ``Collection``, for which SwiftUI sets no environment.
    private let own: Database.Context?
    var context: Database.Context { own ?? environment }
    /// The copy the view was given: it says which value this is. It is nil for a relationship.
    fileprivate let given: Value
    /// Where the relationship is that the view was given, such as `note.author`, or nil for a value. The closure that names it is not kept,
    /// as SwiftUI takes a view that holds one for changed each time its parent runs.
    fileprivate let place: Database.Relationship.Place?
    /// How it is read and written: a type, and no closure, for the same reason.
    private let source: any Source<Value>.Type

    /// The value with the id of `wrappedValue`. Swift's own initializer of a view calls it: `NoteEditor(note: note)`.
    public init(wrappedValue: Value) where Value: Codable & Identifiable, Value.ID: Codable { self.init(wrappedValue, in: nil) }

    /// What `reference` refers to, a `@Reference` such as `note.author`. Swift's own initializer of a view calls it:
    /// `AuthorSection(author: note.author)`. It traps when given anything else.
    ///
    /// Nothing keeps `reference`. It is `@escaping` only because Swift 6.2 crashes as it compiles a view with one that is not.
    public init<Target: Codable & Identifiable>(wrappedValue reference: @autoclosure @escaping () -> Target?) where Value == Target?, Target.ID: Codable {
        self.init(reference, in: nil)
    }

    /// `record` itself. Swift calls it for a closure's `$tag`, as in `ForEach($note.tags) { $tag in … }`.
    public init(projectedValue record: Record<Value>) { self = record }

    init(_ value: Value, in context: Database.Context?) where Value: Codable & Identifiable, Value.ID: Codable {
        own = context
        given = value
        place = nil
        source = Given<Value>.self
    }

    init<Target: Codable & Identifiable>(_ reference: () -> Target?, in context: Database.Context?) where Value == Target?, Target.ID: Codable {
        own = context
        given = nil
        place = Database.Relationship.place(of: reference)
        source = Referred<Target>.self
    }

    /// The value as the context has it now.
    public var wrappedValue: Value {
        get { source.value(of: self) }
        nonmutating set { source.set(newValue, of: self) }
    }

    /// This, whose members are bindings: `$note.title` is a `Binding<String>`, as it is of a `Bindable`.
    public var projectedValue: Record<Value> { self }
}

/// How a ``Record`` reads and writes a value of its kind, as its `Value` alone does not say that it is `Codable`.
private protocol Source<Value> {
    associatedtype Value
    static func value(of record: Record<Value>) -> Value
    static func set(_ value: Value, of record: Record<Value>)
}

/// Of a value, by its id.
private enum Given<Value: Codable & Identifiable>: Source where Value.ID: Codable {
    static func value(of record: Record<Value>) -> Value { record.context.fetch(Value.self, live: record.given.id) ?? record.given }

    static func set(_ value: Value, of record: Record<Value>) {
        if record.context.fetch(Value.self, id: record.given.id) != nil { record.context.insert(value) }
    }
}

/// Of what a `@Reference` refers to. One of a note never inserted has no place, and refers to nothing.
private enum Referred<Target: Codable & Identifiable>: Source where Target.ID: Codable {
    static func value(of record: Record<Target?>) -> Target? {
        guard let place: Database.Relationship.Place = record.place else { return nil }
        return record.context.fetch(at: place)
    }

    static func set(_ value: Target?, of record: Record<Target?>) {
        if let place: Database.Relationship.Place = record.place { record.context.insert(value, at: place) }
    }
}

extension Record: Identifiable where Value: Codable & Identifiable, Value.ID: Codable {
    /// The record of the value `record` refers to now, or nil when it refers to none, as `Binding` has one of an optional:
    ///
    ///     if let $author = Record($author) { TextField("Name", text: $author.name) }
    public init?(_ record: Record<Value?>) {
        // Told only of another or none: what reads this one's properties is told of its edits.
        guard let place: Database.Relationship.Place = record.place, let value: Value = record.context.fetch(at: place, isFollowed: false) else { return nil }
        self.init(value, in: record.context)
    }

    public var id: Value.ID { given.id }

    /// A binding to the property of the value that `keyPath` names.
    public subscript<Member>(dynamicMember keyPath: WritableKeyPath<Value, Member>) -> Binding<Member> {
        Binding(get: { wrappedValue[keyPath: keyPath] }, set: { (member: Member) -> Void in wrappedValue[keyPath: keyPath] = member })
    }

    /// The record of what the `@Reference` property `keyPath` names refers to now, or nil when it refers to none:
    ///
    ///     if let $author = $note.author { TextField("Name", text: $author.name) }
    ///     Button("Remove") { $note.author = nil }
    ///
    /// Set to nil, it refers to none from then on, as by `context.remove(_:from:)`, and set to a record, to the value of that. An optional the
    /// value stores itself is a `Binding`, as any other property of it.
    @_disfavoredOverload
    public subscript<Target: Codable & Identifiable>(dynamicMember keyPath: KeyPath<Value, Target?>) -> Record<Target>? where Target.ID: Codable {
        get { Record<Target>(reference(keyPath)) }
        nonmutating set {
            // Read here, as a record just made has no context, and one handed out may be of an older version.
            reference(keyPath).wrappedValue = newValue.map { (record: Record<Target>) -> Target in context.fetch(Target.self, live: record.id) ?? record.given }
        }
    }

    private func reference<Target: Codable & Identifiable>(_ keyPath: KeyPath<Value, Target?>) -> Record<Target?> where Target.ID: Codable {
        let value: Value = wrappedValue
        return Record<Target?>({ () -> Target? in value[keyPath: keyPath] }, in: context)
    }
}

// MARK: - Optional

extension Record {
    /// Whether it refers to nothing: `$author == nil`. The record itself is always there, to link one.
    public static func == <Target: Codable & Identifiable>(record: Record, none: _OptionalNilComparisonType) -> Bool where Value == Target?, Target.ID: Codable {
        Record<Target>(record) == nil
    }

    /// Whether it refers to a value: `if $author != nil { TextField("Name", text: $author.name) }`.
    public static func != <Target: Codable & Identifiable>(record: Record, none: _OptionalNilComparisonType) -> Bool where Value == Target?, Target.ID: Codable {
        Record<Target>(record) != nil
    }

    /// A binding to the property that `keyPath` names of the value it refers to now, and to that value alone, whatever it refers to later.
    /// Traps when it refers to none, so check that it is not nil first.
    public subscript<Target: Codable & Identifiable, Member>(dynamicMember keyPath: WritableKeyPath<Target, Member>) -> Binding<Member> where Value == Target?, Target.ID: Codable {
        guard let record: Record<Target> = Record<Target>(self) else { preconditionFailure("There is no \(Target.self). Check that it is not nil first.") }
        return record[dynamicMember: keyPath]
    }
}

extension Binding {
    /// A binding to what `record` refers to, as a `Picker` takes one, which links another or none:
    ///
    ///     Picker("Author", selection: Binding($author)) {
    ///         Text("None").tag(nil as Author?)
    ///         ForEach(authors) { (author: Author) in Text(author.name).tag(author) }
    ///     }
    ///
    /// It reads that once, as the view's `body` makes it, because a `Picker` of 200 reads its selection some 800 times. So it reads what it
    /// is set to only once the `body` runs again.
    public init<Target: Codable & Identifiable>(_ record: Record<Target?>) where Value == Target?, Target.ID: Codable {
        let value: Target? = record.wrappedValue
        self.init(get: { value }, set: { (new: Target?) -> Void in record.wrappedValue = new })
    }
}
