/// A relationship to any number of other values, read and changed through a context.
///
///     struct Book: Codable, Identifiable {
///         var id: UUID = UUID()
///         var title: String
///         @References var tags: [Tag]
///     }
///
///     context.insert(book)
///     context.insert(fiction, into: book.tags)
///     let tags: [Tag] = context.fetch(book.tags)
///     context.remove(fiction, from: book.tags)
///     context.removeAll(from: book.tags)
///
/// As a ``Reference`` does, the property only names the relationship. It reads an empty array, unless the value was fetched with
/// what it refers to: see ``Database/Context/fetch(_:id:including:)``. The value's JSON never holds it:
/// each one is saved and synced as a relationship, an object of its own. So what two devices add to one book's tags is all there on
/// both, and neither changes the book. The values come in the order they were added, each once.
///
/// It is read-only, as `book.tags.append(fiction)` could not reach the database. It takes no default, and a value cannot be
/// made with others: insert the value, then the others into its property.
///
/// When the other type refers back, one of the two properties names the other with `from:`, and both are then the same
/// relationship. The other side is a ``Reference`` when each value has one owner, and another `@References` when it may have
/// many:
///
///     struct Author: Codable, Identifiable {
///         var id: UUID = UUID()
///         @References var books: [Book]
///     }
///
///     struct Book: Codable, Identifiable {
///         var id: UUID = UUID()
///         @Reference(from: \Author.books) var author: Author?
///         @References var tags: [Tag]
///     }
///
///     struct Tag: Codable, Identifiable {
///         var id: String
///         @References(from: \Book.tags) var books: [Book]
///     }
///
/// It belongs on the stored value itself, not on a struct nested in one. `Target` must be `Codable` too, as any stored type. The
/// wrapper cannot ask for it: two types that refer to each other would each wait for Swift to synthesize the other's conformance,
/// a circular reference when they are main-actor isolated. Every function of a context that takes the property does ask.
@propertyWrapper
public struct References<Target: Identifiable> where Target.ID: Codable {
    /// The value this belongs to, once a context has inserted or fetched it. A fetched value's relationships share one.
    let owner: Database.Relationship.Owner
    /// The property's name in the value's JSON, or nil in a value made in code, whose `owner` learns it.
    var property: String?

    /// A relationship to no value yet, which Swift gives a property on its own.
    public init() {
        // Swift finds it only here, not in an extension.
        owner = Self.declare()
    }

    /// A relationship whose values `deleteRule` may delete when the value holding it is deleted.
    ///
    ///     @References(deleteRule: .cascade) var books: [Book]
    ///
    /// Of two sides that name each other, the one without `from:` has the rule.
    public init(deleteRule: DeleteRule) {
        owner = Self.declare(deleteRule: deleteRule)
    }

    /// The other side of `inverse`, the property of `Target` that refers to one of the type this is in.
    ///
    ///     @References(from: \Book.author) var books: [Book]
    ///
    /// Only one of the two sides names the other. The first use of the type traps when `inverse` is not a relationship, refers
    /// to another type, names another side itself, or is named twice.
    ///
    /// Nothing is asked of `Owner` here, the type this is in: asking for its conformances while Swift still infers them is a
    /// circular reference when it is main-actor isolated.
    public init<Owner>(from inverse: KeyPath<Target, Owner?>) {
        owner = Self.declare(from: inverse)
    }

    /// The other side of `inverse`, the property of `Target` that refers to many of the type this is in.
    ///
    ///     @References(from: \Book.tags) var books: [Book]
    ///
    /// Otherwise as ``init(from:)`` with a property that refers to one.
    public init<Owner>(from inverse: KeyPath<Target, [Owner]>) {
        owner = Self.declare(from: inverse)
    }

    /// The values this refers to, in the order they were added, when its value was fetched `including:` this property, and otherwise
    /// empty: ``Database/Context/fetch(_:including:)`` reads them. In a view's `@Record`, the values this refers to now, each fetched as
    /// this is read.
    public var wrappedValue: [Target] {
        guard let scope: Database.Relationship.Scope = Database.Relationship.Scope.current else { return included ?? live ?? [] }
        // Only named, as by `context.fetchCount(book.tags)`, which decodes none.
        scope.read.append(self)
        return included ?? []
    }
}

extension References: Sendable where Target: Sendable {}

/// Two are equal when both were fetched with the same values, or both with none, or neither was fetched `including:` them.
extension References: Hashable {
    public static func == (left: Self, right: Self) -> Bool { left.reads(sameAs: right) }
    public func hash(into hasher: inout Hasher) {}
}
