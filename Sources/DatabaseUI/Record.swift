import Database
public import SwiftUI

/// A property wrapper that shows and edits a value in a view.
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
/// Pass a plain value to the view. The wrapper reads the current version from the ``Database/Context`` in the environment, and the view
/// updates when it changes. Each edit is a draft until the context saves.
///
/// Insert a new value into the context before you edit it. Changes to a value that isn't in the context are ignored.
///
/// ## Get bindings and records
///
/// The projected value gives you what each kind of property needs:
///
///     $note.title     // Binding<String>, for a stored property
///     $note.author    // Record<Author>?, for a @Reference
///     $note.tags      // Record<Tag>.Collection, for a @References
///
/// ## Show and edit related values
///
/// Related values are loaded when `body` reads them, at any depth, so you don't need to include them in a fetch. Each read fetches them
/// again, so store them in a constant to use them more than once.
///
///     if let $author = $note.author {
///         TextField("Name", text: $author.name)
///         Button("Remove") { $note.author = nil }
///     }
///     ForEach($note.tags) { $tag in TextField("Tag", text: $tag.name) }
///
/// ## Accept a relationship
///
/// For a view that edits a related value without knowing its owner, declare an optional and pass it the `@Reference` property:
///
///     struct AuthorSection: View {
///         @Record var author: Author?
///
///         var body: some View {
///             if let $author = Record($author) {
///                 TextField("Name", text: $author.name)
///             } else {
///                 Button("Add") { author = Author() }
///             }
///         }
///     }
///
///     AuthorSection(author: note.author)
///
/// Setting the property relates another value, or none. Pass the property itself. Any other value, such as nil or an author that you
/// fetched separately, stops the app with an explanation.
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

    /// Creates a record of a value that's in the context.
    ///
    /// The view's memberwise initializer calls this for you, as in `NoteEditor(note: note)`.
    public init(wrappedValue: Value) where Value: Codable & Identifiable, Value.ID: Codable { self.init(wrappedValue, in: nil) }

    /// Creates a record of whatever a `@Reference` property refers to.
    ///
    /// The view's memberwise initializer calls this for you, as in `AuthorSection(author: note.author)`.
    public init<Target: Codable & Identifiable>(wrappedValue reference: @autoclosure @escaping () -> Target?) where Value == Target?, Target.ID: Codable {
        // Nothing keeps `reference`. Swift 6.2 crashes as it compiles a view unless it is `@escaping`.
        self.init(reference, in: nil)
    }

    /// Creates a record from another record.
    ///
    /// Swift calls this for a closure such as `ForEach($note.tags) { $tag in … }`.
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

    /// The current value. Setting it inserts the new value into the context.
    public var wrappedValue: Value {
        get { source.value(of: self) }
        nonmutating set { source.set(newValue, of: self) }
    }

    /// The record itself, whose members are bindings and records.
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
    /// Creates a record by unwrapping a record of an optional value, or returns nil if there's no value.
    ///
    ///     if let $author = Record($author) { TextField("Name", text: $author.name) }
    public init?(_ record: Record<Value?>) {
        // Told only of another or none: what reads this one's properties is told of its edits.
        guard let place: Database.Relationship.Place = record.place, let value: Value = record.context.fetch(at: place, isFollowed: false) else { return nil }
        self.init(value, in: record.context)
    }

    /// The id of the value.
    public var id: Value.ID { given.id }

    /// A binding to a property of the value.
    public subscript<Member>(dynamicMember keyPath: WritableKeyPath<Value, Member>) -> Binding<Member> {
        Binding(get: { wrappedValue[keyPath: keyPath] }, set: { (member: Member) -> Void in wrappedValue[keyPath: keyPath] = member })
    }

    /// The record of the value that a `@Reference` property refers to, or nil if there isn't one.
    ///
    ///     if let $author = $note.author { TextField("Name", text: $author.name) }
    ///     Button("Remove") { $note.author = nil }
    ///
    /// Set it to nil to remove the related value from the property, or to another record to replace it.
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
    /// Returns whether there's no value, as in `$author == nil`.
    public static func == <Target: Codable & Identifiable>(record: Record, none: _OptionalNilComparisonType) -> Bool where Value == Target?, Target.ID: Codable {
        Record<Target>(record) == nil
    }

    /// Returns whether there's a value, as in `$author != nil`.
    public static func != <Target: Codable & Identifiable>(record: Record, none: _OptionalNilComparisonType) -> Bool where Value == Target?, Target.ID: Codable {
        Record<Target>(record) != nil
    }

    /// A binding to a property of the value.
    ///
    /// Check that the record isn't nil first. Without a value, this stops the app. To have the compiler require the check, unwrap the
    /// record with `if let $author = Record($author)`.
    public subscript<Target: Codable & Identifiable, Member>(dynamicMember keyPath: WritableKeyPath<Target, Member>) -> Binding<Member> where Value == Target?, Target.ID: Codable {
        guard let record: Record<Target> = Record<Target>(self) else { preconditionFailure("There is no \(Target.self). Check that it is not nil first.") }
        return record[dynamicMember: keyPath]
    }
}

extension Binding {
    /// Creates a binding to the value that a record refers to, for controls such as `Picker`.
    ///
    ///     Picker("Author", selection: Binding($author)) {
    ///         Text("None").tag(nil as Author?)
    ///         ForEach(authors) { (author: Author) in Text(author.name).tag(author) }
    ///     }
    ///
    /// Create it in the view's `body`, so that it has the current value each time the view updates.
    public init<Target: Codable & Identifiable>(_ record: Record<Target?>) where Value == Target?, Target.ID: Codable {
        // Read once, because a `Picker` reads its selection several times for each of its rows.
        let value: Target? = record.wrappedValue
        self.init(get: { value }, set: { (new: Target?) -> Void in record.wrappedValue = new })
    }
}
