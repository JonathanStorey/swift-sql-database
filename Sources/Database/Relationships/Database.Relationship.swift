#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
public import Foundation
public import Versioning

extension Database {
    /// One relationship between two values, made through a `@Reference` or `@References` property: a row of its own, saved
    /// and synced as any value is.
    ///
    ///     {"id": "6C0C…", "source": {"type": "Book", "id": "E621…"}, "property": "author",
    ///      "target": {"type": "Author", "id": "7"}, "timestamp": "019B…"}
    ///
    /// The source is the value whose property has no `from:`, and the target the value it refers to. The id is the checksum of
    /// the source, its property and the target, so the same relationship is the same row on every device, and two devices that
    /// both make it collide on purpose, instead of leaving two. Its `timestamp` is all that can differ, and the later
    /// one wins: see ``merging(with:from:)``. Whether a property refers to one value or to many is not stored: the types say it.
    ///
    /// When two devices point one `@Reference` at different values, those are two relationships. Both arrive everywhere, and
    /// every device keeps the one made last.
    ///
    /// An app never uses one: `context.fetch(book.author)` reads what it refers to. It is public for a server, which reads it
    /// from an ``Upload/relationship`` and makes it again for one it downloads.
    public struct Relationship: Codable, Identifiable, Sendable {
        /// A value at one end.
        public struct End: Codable, Hashable, Sendable {
            /// The name of the value's type: see ``Upload/type``.
            public let type: String
            /// The value's id as text: see ``Upload/id``.
            public let id: String

            /// The value of `type` with `id`, both as its ``Upload`` has them.
            public init(type: String, id: String) {
                self.type = type
                self.id = id
            }

            /// Whether both are of one row. Two ids that Swift holds equal, as an accent can be stored in two ways, may be of two.
            public static func == (left: End, right: End) -> Bool { left.type == right.type && left.id == right.id && left.id.utf8.elementsEqual(right.id.utf8) }
        }

        /// The checksum of everything but `timestamp`.
        public let id: UUID
        /// The value whose property refers to `target`.
        public let source: End
        /// The name of the source's property, in its JSON.
        public let property: String
        /// The value the property refers to.
        public let target: End
        /// When it was made, which orders a `@References` and decides between values two devices gave one `@Reference`. A `UUID` that
        /// begins with the time, so a server that rounds its dates keeps the order.
        public let timestamp: Timestamp

        /// The relationship that the property `property` of `source` has with `target`. Its id follows from them, so a server
        /// that keeps only these makes the same relationship again.
        public init(source: End, property: String, target: End, timestamp: Timestamp = Timestamp()) {
            // Each length is digested with its text, so no two relationships spell the same.
            var digester: Digester = Digester()
            for text: String in [source.type, source.id, property, target.type, target.id] { digester.combine(text) }
            id = digester.finalize().uuid
            self.source = source
            self.property = property
            self.target = target
            self.timestamp = timestamp
        }

        /// The table relationships are kept in, and the name they sync under.
        static let table: String = Database.tableName(for: Relationship.self)
    }
}

extension Database.Relationship {
    /// What a type says of its relationships: by property, the table of the type each refers to, whether it refers to one
    /// value or to many, the property there it names with `from:`, if any, and what deleting a value does to those it refers to.
    /// The type each refers to is known by its table alone, whose schema a context learns with that of
    /// the type that refers to it.
    typealias Properties = [String: (target: String, isToOne: Bool, inverse: String?, deleteRule: DeleteRule)]

    /// A relationship as its declaration states it: the type it refers to and its table, whether it refers to one value or to
    /// many, what finds its `from:`, if any, and its `deleteRule:`. Used only while a type is learned, where its type may be used.
    typealias Declaration = (target: String, type: any Codable.Type, isToOne: Bool, deleteRule: DeleteRule, inverse: (() throws -> Inverse)?)

    /// The property a `from:` names: its name, the table it refers to, and whether it has a `from:` of its own.
    typealias Inverse = (property: String, target: String, isAnswer: Bool)

    /// A placeholder of `type`, and what each relationship property of it declares.
    static func declarations<T: Decodable>(of type: T.Type) throws -> (value: T, properties: [String: Declaration]) {
        let scope: Scope = Scope(value: (type: Database.tableName(for: type), id: "", relationships: [:]), isDecoding: true, isLearning: true)
        let value: T = try Scope.$current.withValue(scope) { () throws -> T in try JSONSchema.placeholder(for: type).value }
        // Swift ran the default of each, which told its arguments, in the order declared, and those of structs nested in the value after them.
        let declared: [Scope.Declared] = scope.declared ?? []
        let hasArguments: Bool = declared.contains { (declared: Scope.Declared) -> Bool in declared.from != nil || declared.deleteRule != .nullify }
        let held: [any Wrapper] = Mirror(reflecting: value).children.compactMap { (child: Mirror.Child) -> (any Wrapper)? in child.value as? any Wrapper }
        var properties: [String: Declaration] = [:]
        for (index, relationship): (Int, any Wrapper) in held.enumerated() {
            guard let property: String = relationship.property else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(type) must decode each of its relationships: its CodingKeys or init(from:) leaves one out.")
            }
            let wrapper: any Wrapper.Type = Swift.type(of: relationship)
            // Without an argument, each is what its wrapper says, wherever a nested one was heard.
            guard hasArguments else { properties[property] = wrapper.declaration(); continue }
            guard index < declared.count, declared[index].wrapper == wrapper else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(type) must declare its relationships before any property whose default value has one.")
            }
            properties[property] = wrapper.declaration(from: declared[index].from, deleteRule: declared[index].deleteRule)
        }
        return (value: value, properties: properties)
    }

    /// The property of `type` that `keyPath` reads, for a `from:`.
    static func inverse<T: Decodable>(_ keyPath: AnyKeyPath, of type: T.Type) throws -> Inverse {
        let (value, declared): (T, [String: Declaration]) = try declarations(of: type)
        let scope: Scope = Scope()
        _ = Scope.$current.withValue(scope) { () -> Any? in value[keyPath: keyPath] }
        guard scope.read.count == 1, let property: String = scope.read[0].property, let declaration: Declaration = declared[property] else {
            throw DatabaseError(code: SQLITE_MISUSE, message: "\(keyPath) is not a @Reference or @References property of \(type).")
        }
        return (property: property, target: declaration.target, isAnswer: declaration.inverse != nil)
    }

    /// The relationships of `type`, each `from:` found and checked.
    /// - Throws: A ``DatabaseError`` when a `from:` does not name the one plain property that refers back to it, or when a
    ///   `.cascade` could delete a value that belongs to others too.
    static func properties<T: Decodable>(of type: T.Type) throws -> Properties {
        let table: String = Database.tableName(for: type)
        var relationships: Properties = [:]
        for (property, declaration): (String, Declaration) in try declarations(of: type).properties {
            guard let inverse: Inverse = try declaration.inverse?() else {
                if declaration.deleteRule == .cascade {
                    let isOwner: Bool = try declarations(of: declaration.type).properties.values.contains { (answer: Declaration) throws -> Bool in
                        guard answer.isToOne, answer.target == table, let inverse: Inverse = try answer.inverse?() else { return false }
                        return inverse.property == property
                    }
                    guard isOwner else {
                        throw DatabaseError(code: SQLITE_MISUSE, message: "\(table).\(property) cascades, so each \(declaration.target) must belong to one \(table): give it a @Reference(from: \\\(table).\(property)). Use .deleteOrphans for values others may refer to.")
                    }
                }
                relationships[property] = (target: declaration.target, isToOne: declaration.isToOne, inverse: nil, deleteRule: declaration.deleteRule)
                continue
            }
            let name: String = "\(table).\(property) is from: \(declaration.target).\(inverse.property)"
            guard inverse.target == table else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(name), which refers to \(inverse.target) and not to \(table).")
            }
            guard !inverse.isAnswer else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(name), which has a from: itself. Only one side names the other.")
            }
            guard !relationships.values.contains(where: { $0.target == declaration.target && $0.inverse == inverse.property }) else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(name), as another property of \(table) is. Only one can be its other side.")
            }
            relationships[property] = (target: declaration.target, isToOne: declaration.isToOne, inverse: inverse.property, deleteRule: .nullify)
        }
        return relationships
    }

    /// The other side of a relationship: the property, the table of the type it is in, and whether it refers to one value.
    package typealias Side = (type: String, property: String, isToOne: Bool)

    /// Where a lookup starts: a value's id as text, and the property of it that names the relationship.
    package typealias Place = (id: String, side: Side)
}

/// Two versions of one relationship differ only in when it was made, so the later one wins, as the last device to add it
/// meant it to be last. A version only one side changed is that side's.
extension Database.Relationship: Mergeable {
    public func merging(with theirs: Self, from base: Self) -> Self {
        if theirs.timestamp == base.timestamp { return self }
        if timestamp == base.timestamp { return theirs }
        return merging(with: theirs)
    }

    public func merging(with theirs: Self) -> Self {
        theirs.timestamp > timestamp ? theirs : self
    }
}
