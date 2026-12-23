#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Versioning

/// A relationship to one other value, read and changed through a context.
///
///     struct Book: Codable, Identifiable {
///         var id: UUID = UUID()
///         var title: String
///         @Reference var author: Author?
///     }
///
///     context.insert(book)
///     try context.insert(ann, into: book.author)
///     let author: Author? = try context.fetch(book.author)
///     try context.remove(ann, from: book.author)
///
/// The property only names the relationship. It always reads nil, in a new value and in a fetched one, and the value's
/// JSON never holds it: the link is saved and synced as an object of its own. So linking a book to an author changes
/// neither, two devices that link and edit the same book never conflict, and two values that differ only in what they
/// link to are equal.
///
/// Inserting or fetching a value tells its relationships which value they belong to, and every copy of it knows from then
/// on, so `book` can be a `let`. A value given its author when it was made is linked by its first insert:
///
///     context.insert(Book(title: "Emma", author: jane))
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
///         @Reference(from: \Person.passport) var owner: Person? = nil
///     }
///
///     try context.insert(passport, into: person.passport)
///     let owner: Person? = try context.fetch(passport.owner)
///
/// Each side holds one value, so giving a passport to another person takes it from the first.
///
/// It belongs on the stored value itself, not on a struct nested in one.
@propertyWrapper
public struct Reference<Target: Codable & Identifiable & SendableMetatype> where Target.ID: Codable {
    /// The value this belongs to, once a context has inserted or fetched it. A fetched value's relationships share one.
    let origin: Origin
    /// The property's name in the value's JSON, or nil in a value made in code, whose `origin` learns it.
    let property: String?

    /// A relationship to `wrappedValue`, made when the value holding it is first inserted.
    public init(wrappedValue: Target?) {
        self.init(wrappedValue: wrappedValue, inverse: nil)
    }

    /// The other side of `inverse`, the property of `Target` that refers to the type this is in.
    ///
    ///     @Reference(from: \Person.passport) var owner: Person? = nil
    ///
    /// Only one of the two sides names the other. The first use of the type traps when `inverse` is not a `@Reference`, refers
    /// to another type, names another side itself, or is named twice.
    public init<Source: Codable & Identifiable & SendableMetatype>(wrappedValue: Target?, from inverse: KeyPath<Target, Source?>) where Source.ID: Codable {
        self.init(wrappedValue: wrappedValue, inverse: { () throws -> Database.Inverse in
            let (value, declared): (Target, [String: Database.Declaration]) = try Database.declarations(of: Target.self)
            let linking: Linking = Linking()
            _ = Linking.$current.withValue(linking) { () -> Source? in value[keyPath: inverse] }
            guard linking.read.count == 1, let property: String = linking.read[0].property, let declaration: Database.Declaration = declared[property] else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(inverse) is not a @Reference property of \(Target.self).")
            }
            return (property: property, target: declaration.target, isAnswer: declaration.inverse != nil)
        })
    }

    private init(wrappedValue: Target?, inverse: (() throws -> Database.Inverse)?) {
        property = nil
        if let linking: Linking = Linking.current, let unused: Origin = linking.unused {
            // Swift gives a property its default before a decoded one replaces it, which is where a type tells its `from:`.
            linking.declared?.append((target: Database.tableName(for: Target.self), inverse: inverse))
            origin = unused
        } else {
            origin = wrappedValue.map { (target: Target) -> Origin in Origin(linking: target) } ?? Origin()
        }
    }

    private init(origin: Origin, property: String?) {
        self.origin = origin
        self.property = property
    }

    /// Always nil: ``Database/Context/fetch(_:)`` reads the value this refers to.
    public var wrappedValue: Target? {
        Linking.current?.read.append((origin: origin, property: property))
        return nil
    }
}

extension Reference: Sendable where Target: Sendable {}

/// Every reference is equal, as a value's links are not part of it.
extension Reference: Hashable {
    public static func == (left: Self, right: Self) -> Bool { true }
    public func hash(into hasher: inout Hasher) {}
}

/// Synthesized `Codable` leaves a reference out of a value's JSON through the keyed containers below. Anywhere else, such
/// as in an array, it is null.
extension Reference: Codable {
    public init(from decoder: any Decoder) throws { self.init(origin: Origin(), property: nil) }

    public func encode(to encoder: any Encoder) throws {
        var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
        try container.encodeNil()
    }

    /// The reference `key` names, of the value a context is reading.
    fileprivate init(decodedAt path: [any CodingKey], forKey key: any CodingKey) {
        guard path.isEmpty, let linking: Linking = Linking.current, let origin: Origin = linking.origin else {
            self.init(origin: Origin(), property: nil)
            return
        }
        self.init(origin: origin, property: key.stringValue)
    }

    /// Learns that it is the property `key` names of the value a context is inserting, and hands over the link to make.
    fileprivate func encoded(at path: [any CodingKey], forKey key: any CodingKey) {
        guard path.isEmpty, let linking: Linking = Linking.current, let value: Origin.Value = linking.value else { return }
        if let link: Origin.Link = origin.adopt(value, property: property == nil ? key.stringValue : nil) {
            let end: Database.Link.End = Database.Link.End(type: value.type, id: value.id, property: key.stringValue)
            linking.links.append { (context: Database.Context) throws -> Void in try link(context, end, value.references) }
        }
    }
}

extension KeyedDecodingContainer {
    /// Reads nothing from the JSON, which never holds a reference. Synthesized `Decodable` calls it.
    public func decode<Target>(_ type: Reference<Target>.Type, forKey key: Key) throws -> Reference<Target> {
        Reference(decodedAt: codingPath, forKey: key)
    }
}

extension KeyedEncodingContainer {
    /// Writes nothing, as the link is an object of its own. Synthesized `Encodable` calls it.
    public mutating func encode<Target>(_ value: Reference<Target>, forKey key: Key) throws {
        value.encoded(at: codingPath, forKey: key)
    }
}
