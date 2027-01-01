/// A relationship to any number of other values.
///
///     struct Book: Codable, Identifiable {
///         var id: UUID = UUID()
///         var title: String
///         @References var tags: [Tag]
///     }
///
/// Use a context to add, read and remove the related values. Insert or fetch the book first:
///
///     context.insert(book)
///     context.insert(fiction, into: book.tags)
///     let tags: [Tag] = context.fetch(book.tags)
///     context.remove(fiction, from: book.tags)
///     context.removeAll(from: book.tags)
///
/// Values keep the order in which you add them, and each appears once.
///
/// The property is read-only and isn't part of the memberwise initializer. It's empty unless you include it when you fetch the
/// value, as in ``Database/Context/fetch(_:id:including:)``, or read it from a `@Record` in a view.
///
/// Each relationship is saved and synced separately from the values it connects. When two devices add different tags to a book,
/// the book has them all.
///
/// ## Refer to a value from both sides
///
/// To reach the same relationship from the other type, declare a property there that names this one with `from:`. Use
/// ``Reference`` if each value has one owner, and `@References` if it can have many:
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
/// `Target` must also conform to `Codable`. Declare the property on the stored type itself, not on a type nested inside it.
// `Target` is not required to be `Codable` here. Two types that refer to each other would each wait for Swift to synthesize the
// other's conformance, which is a circular reference when they are main-actor isolated. Each function of a context requires it.
@propertyWrapper
public struct References<Target: Identifiable> where Target.ID: Codable {
    /// The value this belongs to, once a context has inserted or fetched it. A fetched value's relationships share one.
    let owner: Database.Relationship.Owner
    /// The property's name in the value's JSON, or nil in a value made in code, whose `owner` learns it.
    var property: String?

    /// Creates a relationship that keeps the related values when this one is deleted.
    public init() {
        // Swift finds it only here, not in an extension.
        owner = Self.declare()
    }

    /// Creates a relationship with a delete rule.
    ///
    ///     @References(deleteRule: .cascade) var books: [Book]
    ///
    /// - Parameter deleteRule: What happens to the related values when this one is deleted. When two properties describe one
    ///   relationship, set the rule on the one without `from:`.
    public init(deleteRule: DeleteRule) {
        owner = Self.declare(deleteRule: deleteRule)
    }

    /// Creates the other side of a relationship that refers to one value.
    ///
    ///     @References(from: \Book.author) var books: [Book]
    ///
    /// - Parameter inverse: The property of the related type that refers to this type. Only one of the two properties can name the
    ///   other. If they don't match, the app stops the first time the type is used.
    public init<Owner>(from inverse: KeyPath<Target, Owner?>) {
        // `Owner` has no constraint, as Swift may still be inferring its conformances, which would be a circular reference.
        owner = Self.declare(from: inverse)
    }

    /// Creates the other side of a relationship that refers to many values.
    ///
    ///     @References(from: \Book.tags) var books: [Book]
    ///
    /// - Parameter inverse: The property of the related type that refers to this type. Only one of the two properties can name the
    ///   other. If they don't match, the app stops the first time the type is used.
    public init<Owner>(from inverse: KeyPath<Target, [Owner]>) {
        owner = Self.declare(from: inverse)
    }

    /// The related values, in the order they were added, if they were included when this value was fetched.
    ///
    /// In a view's `@Record`, these are always the current related values, and each read fetches them again. Elsewhere, use
    /// ``Database/Context/fetch(_:including:)`` to read them.
    public var wrappedValue: [Target] {
        Database.Relationship.Scope.current?.read(self) ?? included ?? live ?? []
    }
}

extension References: Sendable where Target: Sendable {}

/// Two are equal if both were included in a fetch and have the same values, or if neither was included.
extension References: Hashable {
    public static func == (left: Self, right: Self) -> Bool { left.reads(sameAs: right) }
    public func hash(into hasher: inout Hasher) {}
}
