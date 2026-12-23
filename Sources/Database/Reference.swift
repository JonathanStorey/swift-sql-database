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
/// It belongs on the stored value itself, not on a struct nested in one.
@propertyWrapper
public struct Reference<Target: Codable & Identifiable & SendableMetatype> where Target.ID: Codable {
    /// Which property of which value this is, once a context has inserted or fetched that value.
    let origin: Origin
    /// The value to link when the value holding this is first inserted, at most one: an array, as a type may refer to
    /// itself.
    private let initial: [Target]

    /// A relationship to `wrappedValue`, made when the value holding it is first inserted.
    public init(wrappedValue: Target?) {
        origin = Origin()
        initial = wrappedValue.map { (target: Target) -> [Target] in [target] } ?? []
    }

    private init(origin: Origin) {
        self.origin = origin
        initial = []
    }

    /// Always nil: ``Database/Context/fetch(_:)`` reads the value this refers to.
    public var wrappedValue: Target? {
        Linking.current?.read.append(origin)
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
    public init(from decoder: any Decoder) throws { self.init(origin: Origin()) }

    public func encode(to encoder: any Encoder) throws {
        var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
        try container.encodeNil()
    }

    /// The reference `key` names, of the value a context is reading.
    fileprivate init(decodedAt path: [any CodingKey], forKey key: any CodingKey) {
        let origin: Origin = Origin()
        if let linking: Linking = Linking.current, path.isEmpty {
            linking.hasReferences = true
            if let source: (type: String, id: Database.Row.ID) = linking.source {
                origin.adopt(Database.Link.End(type: source.type, id: source.id, property: key.stringValue))
            }
        }
        self.init(origin: origin)
    }

    /// Learns that it is the property `key` names of the value a context is inserting, and hands over the link to make.
    fileprivate func encoded(at path: [any CodingKey], forKey key: any CodingKey) {
        guard let linking: Linking = Linking.current, path.isEmpty, let source: (type: String, id: Database.Row.ID) = linking.source else { return }
        let end: Database.Link.End = Database.Link.End(type: source.type, id: source.id, property: key.stringValue)
        guard origin.adopt(end), let target: Target = initial.first else { return }
        linking.links.append { (context: Database.Context) throws -> Void in try context.link(end, to: target) }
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
