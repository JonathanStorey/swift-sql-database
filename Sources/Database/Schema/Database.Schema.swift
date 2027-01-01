#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
import Versioning

extension Database {
    /// What a context knows about a type it uses, by the type's name in ``Connection/types``. A row is merged, checked and settled by
    /// this alone, wherever that runs, and only the context the app reads through decodes it as the type.
    ///
    ///     let schema: Database.Schema = try Database.Schema(for: Person.self)
    struct Schema: Sendable {
        /// The type this was learned from, which tells it from another of the same name in another module. It is never saved, as it
        /// lasts only as long as the app runs.
        let type: ObjectIdentifier
        /// The table that keeps its values: see ``Database/tableName(for:)``.
        let table: String
        /// Its properties.
        let json: JSONSchema
        /// The checksum of `json`, kept beside it because each checksum writes and hashes the whole schema.
        let id: UUID
        /// The merge its own rules make. It records the type's `Mergeable` values and `Identifiable` elements once, so each merge of
        /// its rows follows them at no extra cost.
        let merge: DefaultMerge<JSONRepresentation>
        /// Its `@Reference` and `@References` properties. A type with none reads and writes as if there were no such thing.
        let relationships: Relationship.Properties
        /// Its `@Asset` properties, and whether the content of each merges. The database that stores the type knows the folder their files
        /// are in: see ``Assets``.
        let assets: [String: Bool]
        /// Where it and the `Identifiable` values in it write their ids, so a row's id is checked without the type.
        let identity: Identity
        /// Whether its values hold an object, in any property. An app can change one without inserting the value, so no context keeps such
        /// values to show again.
        let hasObjects: Bool

        /// The schema of `type`, inferred from the type alone: no database is involved, and nothing is kept.
        /// - Throws: `DecodingError` when the type has no schema, such as an enum with associated values, and ``DatabaseError`` when
        ///   its relationships are not declared as they must be.
        init<T: Codable>(for type: T.Type) throws {
            // Inferring it decodes the type, which shows whether it has any relationship to learn.
            let scope: Relationship.Scope = Relationship.Scope(isDecoding: true, isLearning: true)
            json = try Relationship.Scope.$current.withValue(scope) { () throws -> JSONSchema in try JSONSchema(for: type) }
            relationships = scope.declared?.isEmpty ?? true ? [:] : try Relationship.properties(of: type)
            self.type = ObjectIdentifier(type)
            table = tableName(for: type)
            id = json.checksum(using: Digester(encoding: .bytes)).uuid
            merge = DefaultMerge(favoring: .ours, for: type)
            assets = try Assets.properties(of: json)
            identity = Identity(for: type)
            // Its placeholder has a value in every optional and every array.
            let placeholder: T? = try? Relationship.Scope.$current.withValue(Relationship.Scope(isDecoding: true)) { () throws -> T in try JSONSchema.placeholder(for: type).value }
            hasObjects = placeholder.map(Self.hasObjects(in:)) ?? true
        }

        /// What a row is stamped with once its value was checked and the type does not write it back whole: `isRead` when it reads it but not
        /// every field, such as one a newer version of the app added. Both are made from ``id``, so neither holds once the type changes.
        func stamp(isRead: Bool) -> UUID {
            var bytes: uuid_t = id.uuid
            bytes.15 ^= isRead ? 1 : 2
            return UUID(uuid: bytes)
        }

        /// The SQL condition that selects a row no context checked against this type: one from a server, or stamped before the type changed.
        /// The three stamps differ in their last two bits, so the `checked` index finds the rest on both sides of them.
        var isUnchecked: String {
            func literal(_ last: (UInt8) -> UInt8) -> String {
                var bytes: uuid_t = id.uuid
                bytes.15 = last(bytes.15)
                return "x'" + UUID(uuid: bytes).uuidString.replacing("-", with: "") + "'"
            }
            return "(schema IS NULL OR schema < \(literal { (byte: UInt8) -> UInt8 in byte & ~3 }) OR schema > \(literal { (byte: UInt8) -> UInt8 in byte | 3 }))"
        }

        /// Whether `value` is an object, or holds one, at any depth.
        private static func hasObjects(in value: Any) -> Bool {
            let mirror: Mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .class { return true }
            // A relationship holds only what its context gave it, and Foundation's own, such as `URL`, never let theirs change.
            if value is any Relationship.Wrapper || String(reflecting: mirror.subjectType).hasPrefix("Foundation") { return false }
            return mirror.children.contains { (child: Mirror.Child) -> Bool in hasObjects(in: child.value) }
        }
    }
}

extension Database.Relationship {
    /// The schema of relationships, the one type that is the library's own. So a server's are merged and checked as they
    /// arrive, where any other type waits for a context that knows it.
    static let schema: Database.Schema = {
        do { return try Database.Schema(for: Database.Relationship.self) } catch { preconditionFailure("A relationship cannot be stored: \(error)") }
    }()
}

/// The types a context has used, and each type those refer to, by name.
extension [String: Database.Schema] {
    /// The schema of `type`, learned the first time it is asked for, with that of each type its relationships refer to: a
    /// relationship's rules reach the type it refers to by its name alone.
    ///
    ///     let schema: Database.Schema = types[Book.self]
    ///
    /// It traps for a type that cannot be stored, and for one with the name of another in use here, such as `Note` in the app and in
    /// a package, as both would share a table.
    subscript<T: Codable>(type: T.Type) -> Database.Schema {
        mutating get {
            if let kept: Database.Schema = self[Database.tableName(for: type)] {
                precondition(kept.type == ObjectIdentifier(type), "\(String(reflecting: type)) cannot be stored: another type named \(kept.table) already is. Rename one, or nest it in another type.")
                return kept
            }
            func learn<Stored: Codable>(_ type: Stored.Type) throws -> Database.Schema {
                let schema: Database.Schema = try Database.Schema(for: type)
                // Kept before those it refers to are learned, so that one that refers back finds it.
                self[schema.table] = schema
                guard !schema.relationships.isEmpty else { return schema }
                for declaration: Database.Relationship.Declaration in try Database.Relationship.declarations(of: type).properties.values where self[declaration.target] == nil {
                    // One that cannot be stored fails where it is used, as before any type referred to it.
                    _ = try? learn(declaration.type)
                }
                return schema
            }
            do {
                return try learn(type)
            } catch {
                preconditionFailure("""
                    \(type) cannot be stored: \(error)
                    Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                    """)
            }
        }
    }

    /// The other side of `side`: the property its `from:` names, or the one of the type it refers to whose `from:` names it. Nil when it
    /// has none, or its type is not known here, as learning one of two sides learns both.
    func inverse(of side: Database.Relationship.Side) -> Database.Relationship.Side? {
        guard let declared: Database.Relationship.Properties.Value = self[side.type]?.relationships[side.property] else { return nil }
        let answers: Database.Relationship.Properties = self[declared.target]?.relationships ?? [:]
        guard let property: String = declared.inverse ?? answers.first(where: { (_: String, answer: Database.Relationship.Properties.Value) -> Bool in
            answer.inverse == side.property && answer.target == side.type
        })?.key else { return nil }
        return (type: declared.target, property: property, isToOne: answers[property]?.isToOne ?? false)
    }

    /// The value that the property of `holder` in `relationship` refers to, and the property's rule.
    func held(by holder: Database.Relationship.End, in relationship: Database.Relationship.Undated) -> (end: Database.Relationship.End, rule: DeleteRule)? {
        guard let declared: Database.Relationship.Properties.Value = self[relationship.source.type]?.relationships[relationship.property] else { return nil }
        if holder == relationship.source { return (end: relationship.target, rule: declared.deleteRule) }
        // One made before the app had both sides starts at the side that has a `from:` now.
        guard let inverse: String = declared.inverse, let answer: Database.Relationship.Properties.Value = self[declared.target]?.relationships[inverse] else { return nil }
        return (end: relationship.source, rule: answer.deleteRule)
    }
}

// MARK: - Table names

extension Database {
    /// The table that holds values of `type`: its name as Swift writes it, without the module, so nested types
    /// keep their parent (`Order.Line`) and cannot collide.
    ///
    /// This is the one place table names come from.
    static func tableName<T>(for type: T.Type) -> String {
        let key: ObjectIdentifier = ObjectIdentifier(type)
        if let name: String = tableNames.withLock({ (names: inout [ObjectIdentifier: String]) -> String? in names[key] }) { return name }
        let reflected: String = String(reflecting: type)
        let name: String = reflected.firstIndex(of: ".").map { (dot: String.Index) -> String in String(reflected[reflected.index(after: dot)...]) } ?? reflected
        tableNames.withLock { (names: inout [ObjectIdentifier: String]) -> Void in names[key] = name }
        return name
    }

    /// Each name made so far, as Swift takes about a microsecond to write one, and a fetch asks for a few.
    private static let tableNames: Mutex<[ObjectIdentifier: String]> = Mutex([:])

    /// Throws unless `table` is safe to write between double quotes in SQL and is not one SQLite or this database
    /// reserves (`sqlite_…` and `_…`), for a name that comes from outside the app, such as from a server.
    static func validate(_ table: String) throws {
        // Byte by byte, as this runs for every record a server sends.
        let bytes: String.UTF8View = table.utf8
        // "sqlite_" in any case: each letter matches itself or, with the 0x20 bit cleared, its capital.
        let reserved: Bool = bytes.count >= 7 && zip(bytes, "sqlite_".utf8).allSatisfy { (pair: (byte: UInt8, lower: UInt8)) -> Bool in
            pair.byte == pair.lower || (pair.lower >= 0x61 && pair.byte == pair.lower & ~0x20)
        }
        guard let first: UInt8 = bytes.first, first != 0x5F, !reserved, !bytes.contains(0x22), !bytes.contains(0) else {
            throw DatabaseError(code: SQLITE_MISUSE, message: "\"\(table)\" is not a valid table name.")
        }
    }
}
