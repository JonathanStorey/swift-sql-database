import Foundation
import Synchronization
import Versioning

extension Database {
    /// What a connection knows about a type it stores: its schema's id, its table, the schema, the type itself, so a
    /// merged value can be decoded as the type that will read it, and the merge its own rules make.
    ///
    /// The id is kept beside the schema because `JSONSchema.id` writes and hashes the whole schema on every access.
    /// The merge records the type's `Mergeable` values and `Identifiable` elements once, so each merge of its rows
    /// follows them at no extra cost. `relationships` are the type's `@Reference` and `@References` properties, so that a type with none
    /// reads and writes as if there were no such thing, and `assets` its `@Asset` ones, nil for a type with none. `identity`
    /// is where it and the `Identifiable` values in it write their ids, so a row's id is checked without the type.
    typealias Schema = (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>, relationships: RelationshipProperties, assets: Assets?, identity: Identity)

    /// The schema of `type`, inferred from the type alone: no database is involved, and nothing is kept.
    ///
    ///     let schema: Database.Schema = try Database.schema(for: Person.self)
    ///
    /// `assetsDirectory` is where the files of its `@Asset` properties are kept, by a database that stores the type.
    /// - Throws: `DecodingError` when the type has no schema, such as an enum with associated values.
    ///
    /// The schema of each type its relationships refer to is inferred with it, if it was not before, and every one is kept in
    /// ``inferred``: a relationship's rules reach the type it refers to by its table alone.
    static func schema<T: Codable & SendableMetatype>(for type: T.Type, assetsDirectory: @autoclosure () -> URL? = nil) throws -> Schema {
        let table: String = tableName(for: type)
        // Inferring it decodes the type, so its relationships are heard as they are when it is read.
        let linking: Linking = Linking(isDecoding: true, isLearning: true)
        let schema: JSONSchema = try Linking.$current.withValue(linking) { () throws -> JSONSchema in try JSONSchema(for: type) }
        let related: (relationships: RelationshipProperties, targets: [any (Codable & SendableMetatype).Type]) = linking.declared?.isEmpty ?? true ? (relationships: [:], targets: []) : try relationshipsAndTargets(of: type)
        let entry: Schema = (id: schema.id, table: table, schema: schema, type: type, merge: DefaultMerge(favoring: .ours, for: type), relationships: related.relationships, assets: try Assets(schema, directory: assetsDirectory()), identity: Identity(for: type))
        // Kept before those it refers to are inferred, so that one that refers back finds it.
        inferred.withLock { (inferred: inout [String: Schema]) -> Void in inferred[table] = entry }
        for target: any (Codable & SendableMetatype).Type in related.targets where !inferred.withLock({ (inferred: inout [String: Schema]) -> Bool in inferred[tableName(for: target)] != nil }) {
            // One that cannot be stored fails where it is used, as before any type referred to it.
            _ = try? Database.schema(for: target)
        }
        return entry
    }

    /// The schema of every type inferred so far in this process, and of each type its relationships refer to, by table: what a
    /// relationship's rules read of a type no context has used, without the type. Each connection makes its own assets.
    static let inferred: Mutex<[String: Schema]> = Mutex([:])

    /// Makes `types` known to the database ahead of their first use, as an app may at launch: optional, and
    /// registering again checks for changes made through other connections.
    ///
    ///     let database: Database = try Database(at: url)
    ///     try database.register(Note.self, Person.self)
    ///
    /// Nothing needs it. Saving a context registers each type it saves, a context reads any row settled in memory, and
    /// server data never needs a type. What it buys is settling ahead of time, in one transaction: every row of each
    /// type's table that is not yet settled, one written by another version of the app, downloaded before the type
    /// was known, or waiting to merge, is merged, validated, and stamped by the connection. From
    /// then on, each download of those types settles as it arrives, so reads and uploads find their rows ready. When
    /// nothing has changed since the last launch, that is one pass over each table that decodes and writes nothing.
    ///
    /// A type whose schema cannot be inferred is a programmer error and traps. Stored enums must be raw-value enums
    /// that conform to `CaseIterable`, and dictionaries must be keyed by `String`.
    /// - Throws: A database error. Registrations from before the call remain in effect.
    public func register<each T: Codable & SendableMetatype>(_ types: repeat (each T).Type) throws {
        // As existential metatypes, so the transaction's closure captures an array rather than a pack.
        var all: [any (Codable & SendableMetatype).Type] = []
        // Unannotated: the loop variable is each pack element in turn, which a written type would make an existential.
        for type in repeat each types { all.append(type) }
        try transaction { (connection: inout Connection) throws -> Void in
            for type: any (Codable & SendableMetatype).Type in all {
                try connection.register(connection.schema(for: type))
            }
        }
    }
}

extension Database.Connection {
    /// Look up or infer a schema without reading rows. Only the writer registers it.
    func schema<T: Codable & SendableMetatype>(for type: T.Type) -> Database.Schema {
        if let kept: Database.Schema = schemas[Database.tableName(for: type)] { return kept }
        do {
            return try Database.schema(for: type, assetsDirectory: assetsDirectory)
        } catch {
            preconditionFailure("""
                \(type) cannot be stored: \(error)
                Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                """)
        }
    }

    /// A context caches type information without reconciling its drafts as durable rows.
    mutating func draftSchema<T: Codable & SendableMetatype>(for type: T.Type) -> Database.Schema {
        let key: String = Database.tableName(for: type)
        if let kept: Database.Schema = schemas[key] { return kept }
        let entry: Database.Schema = schema(for: type)
        schemas[key] = entry
        return entry
    }

    /// The schema of the type stored in `table`, as this connection knows it or as it was inferred in this process, with this
    /// connection's assets; nil for a table of no type inferred yet.
    func schema(table: String) -> Database.Schema? {
        if let kept: Database.Schema = schemas[table] { return kept }
        guard var entry: Database.Schema = Database.inferred.withLock({ (inferred: inout [String: Database.Schema]) -> Database.Schema? in inferred[table] }) else { return nil }
        // Checked when it was inferred, so it reads the same here.
        entry.assets = try? Database.Assets(entry.schema, directory: assetsDirectory)
        return entry
    }

    /// As ``draftSchema(for:)``, for the type stored in `table`, as ``schema(table:)`` finds it.
    mutating func draftSchema(table: String) -> Database.Schema? {
        if let kept: Database.Schema = schemas[table] { return kept }
        guard let entry: Database.Schema = schema(table: table) else { return nil }
        schemas[table] = entry
        return entry
    }

    /// In the writer transaction, refresh a type when another connection committed since
    /// the last pass. SQLite leaves main.data_version unchanged for our own commits.
    mutating func register(_ entry: Database.Schema) throws {
        let key: String = entry.table
        let version: Int64 = try dataVersion(of: "main")
        if schemas[key] != nil, reconciledVersions[key] == version { return }
        try reconcile(entry)
        schemas[key] = entry
        reconciledVersions[key] = version
    }
}
