import Foundation
import Synchronization
import Versioning

extension Database {
    /// What a context knows about a type it uses: its schema's id, its table, the schema, and the merge its own rules
    /// make. None of it is the type: a row is merged, checked and settled by these alone, wherever that runs, and only
    /// the context the app reads through decodes it as the type.
    ///
    /// The id is kept beside the schema because `JSONSchema.id` writes and hashes the whole schema on every access.
    /// The merge records the type's `Mergeable` values and `Identifiable` elements once, so each merge of its rows
    /// follows them at no extra cost. `relationships` are the type's `@Reference` and `@References` properties, so that a type with none
    /// reads and writes as if there were no such thing, and `assets` its `@Asset` ones, nil for a type with none. `identity`
    /// is where it and the `Identifiable` values in it write their ids, so a row's id is checked without the type.
    typealias Schema = (id: JSONSchema.ID, table: String, schema: JSONSchema, merge: DefaultMerge<JSONRepresentation>, relationships: RelationshipProperties, assets: Assets?, identity: Identity)

    /// The schema of `type`, inferred from the type alone: no database is involved, and nothing is kept.
    ///
    ///     let schema: Database.Schema = try Database.schema(for: Person.self)
    /// - Throws: `DecodingError` when the type has no schema, such as an enum with associated values.
    static func schema<T: Codable>(for type: T.Type) throws -> Schema {
        var types: [String: Schema] = [:]
        return try schema(for: type, assetsDirectory: nil, in: &types)
    }

    /// As ``schema(for:)``, kept in `types` with the schema of each type its relationships refer to that is not there yet: a
    /// relationship's rules reach the type it refers to by its name alone.
    ///
    /// `assetsDirectory` is where the files of its `@Asset` properties are kept, by the database that stores the type.
    static func schema<T: Codable>(for type: T.Type, assetsDirectory: URL?, in types: inout [String: Schema]) throws -> Schema {
        let table: String = tableName(for: type)
        // Inferring it decodes the type, so its relationships are heard as they are when it is read.
        let scope: Database.Relationship.Scope = Database.Relationship.Scope(isDecoding: true, isLearning: true)
        let schema: JSONSchema = try Database.Relationship.Scope.$current.withValue(scope) { () throws -> JSONSchema in try JSONSchema(for: type) }
        let related: (relationships: RelationshipProperties, targets: [any Codable.Type]) = scope.declared?.isEmpty ?? true ? (relationships: [:], targets: []) : try relationshipsAndTargets(of: type)
        let entry: Schema = (id: schema.id, table: table, schema: schema, merge: DefaultMerge(favoring: .ours, for: type), relationships: related.relationships, assets: try Assets(schema, directory: assetsDirectory), identity: Identity(for: type))
        // Kept before those it refers to are inferred, so that one that refers back finds it.
        types[table] = entry
        for target: any Codable.Type in related.targets where types[tableName(for: target)] == nil {
            // One that cannot be stored fails where it is used, as before any type referred to it.
            _ = try? Database.schema(for: target, assetsDirectory: assetsDirectory, in: &types)
        }
        return entry
    }
}

extension Database.Relationship {
    /// The schema of relationships, the one type that is the library's own. So a server's are merged and checked as they
    /// arrive, where any other type waits for a context that knows it.
    static let schema: Database.Schema = {
        do { return try Database.schema(for: Database.Relationship.self) } catch { preconditionFailure("A relationship cannot be stored: \(error)") }
    }()
}

extension Database.Connection {
    /// The schema of `type`, learned the first time a context uses it.
    mutating func schema<T: Codable>(for type: T.Type) -> Database.Schema {
        if let kept: Database.Schema = types[Database.tableName(for: type)] { return kept }
        do {
            return try Database.schema(for: type, assetsDirectory: assetsDirectory, in: &types)
        } catch {
            preconditionFailure("""
                \(type) cannot be stored: \(error)
                Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                """)
        }
    }
}
