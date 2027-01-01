/// A relationship to one other value.
///
///     struct Book: Codable, Identifiable {
///         var id: UUID = UUID()
///         var title: String
///         @Reference var author: Author?
///     }
///
/// Use a context to set, read and remove the related value. Insert or fetch the book first:
///
///     context.insert(book)
///     context.insert(ann, into: book.author)
///     let author: Author? = context.fetch(book.author)
///     context.remove(ann, from: book.author)
///
/// The property is read-only and isn't part of the memberwise initializer. It's nil unless you include it when you fetch the
/// value, as in ``Database/Context/fetch(_:id:including:)``, or read it from a `@Record` in a view.
///
/// A relationship is saved and synced separately from the values it connects, so changing it never conflicts with an edit of
/// either one.
///
/// ## Refer to a value from both sides
///
/// To reach the same relationship from the other type, declare a property there that names this one with `from:`:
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
/// A change to either property appears in both. Giving the passport to another person takes it from the first. If the other side
/// refers to many values, use ``References`` there.
///
/// `Target` must also conform to `Codable`. Declare the property on the stored type itself, not on a type nested inside it.
// `Target` is not required to be `Codable` here. Two types that refer to each other would each wait for Swift to synthesize the
// other's conformance, which is a circular reference when they are main-actor isolated. Each function of a context requires it.
@propertyWrapper
public struct Reference<Target: Identifiable> where Target.ID: Codable {
    /// The value this belongs to, once a context has inserted or fetched it. A fetched value's relationships share one.
    let owner: Database.Relationship.Owner
    /// The property's name in the value's JSON, or nil in a value made in code, whose `owner` learns it.
    var property: String?

    /// Creates a relationship that keeps the related value when this one is deleted.
    public init() {
        // Swift finds it only here, not in an extension.
        owner = Self.declare()
    }

    /// Creates a relationship with a delete rule.
    ///
    ///     @Reference(deleteRule: .deleteOrphans) var cover: Cover?
    ///
    /// - Parameter deleteRule: What happens to the related value when this one is deleted. When two properties describe one
    ///   relationship, set the rule on the one without `from:`.
    public init(deleteRule: DeleteRule) {
        owner = Self.declare(deleteRule: deleteRule)
    }

    /// Creates the other side of a relationship that refers to one value.
    ///
    ///     @Reference(from: \Person.passport) var owner: Person?
    ///
    /// - Parameter inverse: The property of the related type that refers to this type. Only one of the two properties can name the
    ///   other. If they don't match, the app stops the first time the type is used.
    public init<Owner>(from inverse: KeyPath<Target, Owner?>) {
        // `Owner` has no constraint, as Swift may still be inferring its conformances, which would be a circular reference.
        owner = Self.declare(from: inverse)
    }

    /// Creates the other side of a relationship that refers to many values.
    ///
    ///     @Reference(from: \Author.books) var author: Author?
    ///
    /// - Parameter inverse: The property of the related type that refers to this type. Only one of the two properties can name the
    ///   other. If they don't match, the app stops the first time the type is used.
    public init<Owner>(from inverse: KeyPath<Target, [Owner]>) {
        owner = Self.declare(from: inverse)
    }

    /// The related value, if it was included when this value was fetched.
    ///
    /// In a view's `@Record`, this is always the current related value. Elsewhere, use ``Database/Context/fetch(_:including:)`` to
    /// read it.
    public var wrappedValue: Target? {
        guard let scope: Database.Relationship.Scope = Database.Relationship.Scope.current else { return (included ?? live)?.first }
        return scope.read(self)
    }
}

extension Reference: Sendable where Target: Sendable {}

/// Two references are equal if both were included in a fetch and have the same value, or if neither was included.
extension Reference: Hashable {
    public static func == (left: Self, right: Self) -> Bool { left.reads(sameAs: right) }
    public func hash(into hasher: inout Hasher) {}
}
