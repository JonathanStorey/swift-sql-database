import Foundation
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
        /// The id of `json`, kept beside it because `JSONSchema.id` writes and hashes the whole schema on every access.
        let id: JSONSchema.ID
        /// The merge its own rules make. It records the type's `Mergeable` values and `Identifiable` elements once, so each merge of
        /// its rows follows them at no extra cost.
        let merge: DefaultMerge<JSONRepresentation>
        /// Its `@Reference` and `@References` properties. A type with none reads and writes as if there were no such thing.
        let relationships: RelationshipProperties
        /// Its `@Asset` properties, nil for a type with none. Their folder is that of the database a context is of, so one that learns
        /// the type from another context sets its own.
        var assets: Assets?
        /// Where it and the `Identifiable` values in it write their ids, so a row's id is checked without the type.
        let identity: Identity

        /// The schema of `type`, inferred from the type alone: no database is involved, and nothing is kept.
        ///
        /// `assetsDirectory` is where the files of its `@Asset` properties are kept, by the database that stores the type.
        /// - Throws: `DecodingError` when the type has no schema, such as an enum with associated values, and ``DatabaseError`` when
        ///   its relationships are not declared as they must be.
        init<T: Codable>(for type: T.Type, assetsDirectory: URL? = nil) throws {
            // Inferring it decodes the type, so its relationships are heard as they are when it is read.
            let scope: Relationship.Scope = Relationship.Scope(isDecoding: true, isLearning: true)
            json = try Relationship.Scope.$current.withValue(scope) { () throws -> JSONSchema in try JSONSchema(for: type) }
            relationships = scope.declared?.isEmpty ?? true ? [:] : try Database.relationships(of: type)
            self.type = ObjectIdentifier(type)
            table = tableName(for: type)
            id = json.id
            merge = DefaultMerge(favoring: .ours, for: type)
            assets = try Assets(json, directory: assetsDirectory)
            identity = Identity(for: type)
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

extension Database.Connection {
    /// The schema of `type`, learned the first time a context uses it.
    ///
    /// It traps for a type that cannot be stored, and for one with the name of another in use here, such as `Note` in the app and in
    /// a package, as both would share a table.
    mutating func schema<T: Codable>(for type: T.Type) -> Database.Schema {
        if let kept: Database.Schema = types[Database.tableName(for: type)] {
            precondition(kept.type == ObjectIdentifier(type), "\(String(reflecting: type)) cannot be stored: another type named \(kept.table) already is. Rename one, or nest it in another type.")
            return kept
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

    /// Keeps the schema of `type` in ``types``, with that of each type its relationships refer to that is not there yet: a
    /// relationship's rules reach the type it refers to by its name alone.
    @discardableResult
    private mutating func learn<T: Codable>(_ type: T.Type) throws -> Database.Schema {
        let schema: Database.Schema = try Database.Schema(for: type, assetsDirectory: assetsDirectory)
        // Kept before those it refers to are learned, so that one that refers back finds it.
        types[schema.table] = schema
        guard !schema.relationships.isEmpty else { return schema }
        for declaration: Database.Declaration in try Database.declarations(of: type).properties.values where types[declaration.target] == nil {
            // One that cannot be stored fails where it is used, as before any type referred to it.
            _ = try? learn(declaration.type)
        }
        return schema
    }
}
