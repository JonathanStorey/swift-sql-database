/// A relationship to one other value, read and changed through a context.
///
///     struct Book: Codable, Identifiable {
///         var id: UUID = UUID()
///         var title: String
///         @Reference var author: Author?
///     }
///
///     context.insert(book)
///     context.insert(ann, into: book.author)
///     let author: Author? = context.fetch(book.author)
///     context.remove(ann, from: book.author)
///
/// The property only names the relationship. It always reads nil, in a new value and in a fetched one, and the value's
/// JSON never holds it: the relationship is saved and synced as an object of its own. So giving a book an author changes
/// neither, two devices that relate and edit the same book never conflict, and two values that differ only in what they
/// refer to are equal.
///
/// Inserting or fetching a value tells its relationships which value they belong to, and every copy of it knows from then
/// on, so `book` can be a `let`. The property is read-only and takes no default, and a value cannot be made with an author:
/// insert the book, then the author into it.
///
/// When the other type refers back, one of the two properties names the other with `from:`, and both are then the same
/// relationship, read and changed from either side:
///
///     struct Person: Codable, Identifiable {
///         var id: UUID = UUID()
///         @Reference var passport: Passport?
///     }
///
///     struct Passport: Codable, Identifiable {
///         var id: UUID = UUID()
///         @Reference(from: \Person.passport) var owner: Person?
///     }
///
///     context.insert(passport, into: person.passport)
///     let owner: Person? = context.fetch(passport.owner)
///
/// Each side holds one value, so giving a passport to another person takes it from the first. When the other side refers to
/// many, it is a ``References``.
///
/// It belongs on the stored value itself, not on a struct nested in one. `Target` must be `Codable` too, as any stored type. The
/// wrapper cannot ask for it: two types that refer to each other would each wait for Swift to synthesize the other's conformance,
/// a circular reference when they are main-actor isolated. Every function of a context that takes the property does ask.
@propertyWrapper
public struct Reference<Target: Identifiable> where Target.ID: Codable {
    /// The value this belongs to, once a context has inserted or fetched it. A fetched value's relationships share one.
    let owner: Database.Relationship.Owner
    /// The property's name in the value's JSON, or nil in a value made in code, whose `owner` learns it.
    let property: String?

    /// A relationship to no value yet, which Swift gives a property on its own.
    public init() {
        // Swift finds it only here, not in an extension.
        self.init(owner: Self.declare())
    }

    /// A relationship whose value `deleteRule` may delete when the value holding it is deleted.
    ///
    ///     @Reference(deleteRule: .deleteOrphans) var cover: Cover?
    ///
    /// Of two sides that name each other, the one without `from:` has the rule.
    public init(deleteRule: DeleteRule) {
        self.init(owner: Self.declare(deleteRule: deleteRule))
    }

    /// The other side of `inverse`, the property of `Target` that refers to the type this is in.
    ///
    ///     @Reference(from: \Person.passport) var owner: Person?
    ///
    /// Only one of the two sides names the other. The first use of the type traps when `inverse` is not a relationship, refers
    /// to another type, names another side itself, or is named twice.
    ///
    /// Nothing is asked of `Owner` here, the type this is in: asking for its conformances while Swift still infers them is a
    /// circular reference when it is main-actor isolated.
    public init<Owner>(from inverse: KeyPath<Target, Owner?>) {
        self.init(owner: Self.declare(from: inverse))
    }

    /// The other side of `inverse`, the property of `Target` that refers to many of the type this is in.
    ///
    ///     @Reference(from: \Author.books) var author: Author?
    ///
    /// Otherwise as ``init(from:)`` with a property that refers to one.
    public init<Owner>(from inverse: KeyPath<Target, [Owner]>) {
        self.init(owner: Self.declare(from: inverse))
    }

    init(owner: Database.Relationship.Owner, property: String? = nil) {
        self.owner = owner
        self.property = property
    }

    /// Always nil: ``Database/Context/fetch(_:)`` reads the value this refers to.
    public var wrappedValue: Target? {
        Database.Relationship.Scope.current?.read(owner, property)
        return nil
    }
}

extension Reference: Database.Relationship.Wrapper {
    static var isToOne: Bool { true }
}

extension Reference: Sendable where Target: Sendable {}

/// Every reference is equal, as a value's relationships are not part of it.
extension Reference: Hashable {
    public static func == (left: Self, right: Self) -> Bool { true }
    public func hash(into hasher: inout Hasher) {}
}

/// Synthesized `Codable` leaves a reference out of a value's JSON through the keyed containers below. Anywhere else, such
/// as in an array, it is null.
extension Reference: Codable {
    public init(from decoder: any Decoder) throws { self.init(owner: Database.Relationship.Owner()) }

    public func encode(to encoder: any Encoder) throws {
        var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
        try container.encodeNil()
    }
}

extension KeyedDecodingContainer {
    /// Reads nothing from the JSON, which never holds a reference. Synthesized `Decodable` calls it.
    public func decode<Target>(_ type: Reference<Target>.Type, forKey key: Key) throws -> Reference<Target> {
        Reference(decodedAt: codingPath, forKey: key)
    }
}

extension KeyedEncodingContainer {
    /// Writes nothing, as the relationship is an object of its own. Synthesized `Encodable` calls it.
    public mutating func encode<Target>(_ value: Reference<Target>, forKey key: Key) throws {
        value.encoded(at: codingPath, forKey: key)
    }
}
