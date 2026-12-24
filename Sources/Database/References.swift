/// A relationship to any number of other values, read and changed through a context.
///
///     struct Book: Codable, Identifiable {
///         var id: UUID = UUID()
///         var title: String
///         @References var tags: [Tag] = []
///     }
///
///     context.insert(book)
///     try context.insert(fiction, into: book.tags)
///     let tags: [Tag] = try context.fetch(book.tags)
///     try context.remove(fiction, from: book.tags)
///
/// As a ``Reference`` does, the property only names the relationship. It always reads an empty array, and the value's JSON
/// never holds it: each one is saved and synced as a relationship, an object of its own. So what two devices add to one book's tags is all
/// there on both, and neither changes the book. The values come in the order they were added, each once.
///
/// It is read-only, as `book.tags.append(fiction)` could not reach the database. A value given others when it was made is
/// linked to them by its first insert:
///
///     context.insert(Book(title: "Emma", tags: [fiction, classic]))
///
/// When the other type refers back, one of the two properties names the other with `from:`, and both are then the same
/// relationship. The other side is a ``Reference`` when each value has one owner, and another `@References` when it may have
/// many:
///
///     struct Author: Codable, Identifiable {
///         var id: UUID = UUID()
///         @References var books: [Book] = []
///     }
///
///     struct Book: Codable, Identifiable {
///         var id: UUID = UUID()
///         @Reference(from: \Author.books) var author: Author? = nil
///         @References var tags: [Tag] = []
///     }
///
///     struct Tag: Codable, Identifiable {
///         var id: String
///         @References(from: \Book.tags) var books: [Book] = []
///     }
///
/// It belongs on the stored value itself, not on a struct nested in one.
@propertyWrapper
public struct References<Target: Codable & Identifiable & SendableMetatype> where Target.ID: Codable {
    /// The value this belongs to, once a context has inserted or fetched it. A fetched value's relationships share one.
    let origin: Origin
    /// The property's name in the value's JSON, or nil in a value made in code, whose `origin` learns it.
    let property: String?

    /// A relationship to `wrappedValue`, made when the value holding it is first inserted.
    public init(wrappedValue: [Target]) {
        self.init(origin: Self.origin(for: wrappedValue), property: nil)
    }

    /// A relationship to `wrappedValue`, which `deleteRule` may delete when the value holding it is deleted.
    ///
    ///     @References(deleteRule: .cascade) var books: [Book] = []
    ///
    /// Of two sides that name each other, the one without `from:` has the rule.
    public init(wrappedValue: [Target], deleteRule: DeleteRule) {
        self.init(origin: Self.origin(for: wrappedValue, deleteRule: deleteRule), property: nil)
    }

    /// The other side of `inverse`, the property of `Target` that refers to one of the type this is in.
    ///
    ///     @References(from: \Book.author) var books: [Book] = []
    ///
    /// Only one of the two sides names the other. The first use of the type traps when `inverse` is not a relationship, refers
    /// to another type, names another side itself, or is named twice.
    public init<Source: Codable & Identifiable & SendableMetatype>(wrappedValue: [Target], from inverse: KeyPath<Target, Source?>) where Source.ID: Codable {
        self.init(origin: Self.origin(for: wrappedValue, inverse: { () throws -> Database.Inverse in try Self.inverse(inverse) }), property: nil)
    }

    /// The other side of `inverse`, the property of `Target` that refers to many of the type this is in.
    ///
    ///     @References(from: \Book.tags) var books: [Book] = []
    ///
    /// Otherwise as ``init(wrappedValue:from:)`` with a property that refers to one.
    public init<Source: Codable & Identifiable & SendableMetatype>(wrappedValue: [Target], from inverse: KeyPath<Target, [Source]>) where Source.ID: Codable {
        self.init(origin: Self.origin(for: wrappedValue, inverse: { () throws -> Database.Inverse in try Self.inverse(inverse) }), property: nil)
    }

    init(origin: Origin, property: String?) {
        self.origin = origin
        self.property = property
    }

    /// Always empty: ``Database/Context/fetch(_:)`` reads the values this refers to.
    public var wrappedValue: [Target] {
        Linking.current?.read.append((origin: origin, property: property))
        return []
    }
}

extension References: RelationshipProperty {
    static var isToOne: Bool { false }
}

extension References: Sendable where Target: Sendable {}

/// Every one is equal, as a value's relationships are not part of it.
extension References: Hashable {
    public static func == (left: Self, right: Self) -> Bool { true }
    public func hash(into hasher: inout Hasher) {}
}

/// Synthesized `Codable` leaves the property out of a value's JSON through the keyed containers below. Anywhere else, such as
/// in an array, it is null.
extension References: Codable {
    public init(from decoder: any Decoder) throws { self.init(origin: Origin(), property: nil) }

    public func encode(to encoder: any Encoder) throws {
        var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
        try container.encodeNil()
    }
}

extension KeyedDecodingContainer {
    /// Reads nothing from the JSON, which never holds them. Synthesized `Decodable` calls it.
    public func decode<Target>(_ type: References<Target>.Type, forKey key: Key) throws -> References<Target> {
        References(decodedAt: codingPath, forKey: key)
    }
}

extension KeyedEncodingContainer {
    /// Writes nothing, as each relationship is an object of its own. Synthesized `Encodable` calls it.
    public mutating func encode<Target>(_ value: References<Target>, forKey key: Key) throws {
        value.encoded(at: codingPath, forKey: key)
    }
}
