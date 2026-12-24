import Foundation
import Synchronization
import Versioning

extension Database.Context {
    // MARK: Relationships

    /// The value `reference` refers to, as the app sees it through this context, or nil when it refers to none.
    ///
    ///     let author: Author? = try context.fetch(book.author)
    ///
    /// The property is named, not read: it runs once, to learn which property of which value it is.
    /// - Throws: A ``DatabaseError`` when `reference` is not one `@Reference` property, or its value was never inserted or
    ///   fetched; or a database error reading.
    public func fetch<Target: Codable & Identifiable & SendableMetatype>(_ reference: @autoclosure () throws -> Target?) throws -> Target? where Target.ID: Codable {
        saved
        try requireOpen()
        let (place, relationships): (Database.Place, Database.RelationshipProperties) = try Linking.place(of: reference)
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> sending Target? in
            let inverse: Database.Side? = Database.inverse(of: place.side, in: relationships, answeredBy: drafts.draftSchema(for: Target.self).relationships)
            guard let id: String = try drafts.targets(of: place, inverse: inverse).first else { return nil }
            for key: Database.Row.ID in Database.Row.ID.reading(id) {
                if let value: Target = try value(of: Target.self, key: key, drafts: &drafts), Database.Row.matches(value, id: key) { return value }
            }
            return nil
        }
    }

    /// Makes `reference` refer to `target`, in place of any value it refers to now, as a draft until ``save()``.
    ///
    ///     try context.insert(ann, into: book.author)
    ///
    /// When `target` has a property that is the other side, it refers back from then on, and when that is a `@Reference`, no
    /// longer to any other value.
    ///
    /// `target` is inserted too when the context shows no value with its id. One it does show is left as it is, so an older
    /// copy never undoes a later edit: insert an edited value yourself. The value `reference` belongs to never changes.
    /// - Throws: As ``fetch(_:)`` does.
    public func insert<Target: Codable & Identifiable & SendableMetatype>(_ target: Target, into reference: @autoclosure () throws -> Target?) throws where Target.ID: Codable {
        let (place, relationships): (Database.Place, Database.RelationshipProperties) = try Linking.place(of: reference)
        try relate(place, of: relationships, to: target)
    }

    /// Makes `reference` refer to nothing, as a draft until ``save()``, if it refers to `target` now. Neither value is
    /// deleted.
    ///
    ///     try context.remove(ann, from: book.author)
    /// - Throws: As ``fetch(_:)`` does.
    public func remove<Target: Codable & Identifiable & SendableMetatype>(_ target: Target, from reference: @autoclosure () throws -> Target?) throws where Target.ID: Codable {
        let (place, relationships): (Database.Place, Database.RelationshipProperties) = try Linking.place(of: reference)
        try unrelate(place, of: relationships, from: target)
    }

    /// Relates the value and property at `place`, of a type with `relationships`, to `target`, as ``insert(_:into:)`` does.
    func relate<Target: Codable & Identifiable & SendableMetatype>(_ place: Database.Place, of relationships: Database.RelationshipProperties, to target: Target) throws where Target.ID: Codable {
        try requireOpen()
        let key: Database.Row.ID = Database.Row.ID(key: target.id, of: Target.self)
        // The relationships to end, or nil when the two are related already.
        let (ended, isShown): (Set<UUID>?, Bool) = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> (Set<UUID>?, Bool) in
            let schema: Database.Schema = drafts.draftSchema(for: Target.self)
            let inverse: Database.Side? = Database.inverse(of: place.side, in: relationships, answeredBy: schema.relationships)
            let draft: Database.Row? = drafts.changed.contains(schema.table) ? try drafts.fetch(id: key, in: schema.table) : nil
            let shown: Database.Row? = try draft ?? drafts.fetch(id: key, in: schema.table, of: "container")
            let found: (isRelated: Bool, ids: Set<UUID>) = try Self.relationships(of: place, to: key.text, inverse: inverse, drafts: &drafts)
            return (found.isRelated ? nil : found.ids, shown?.value != nil)
        }
        if !isShown { insert(target) }
        guard let ended else { return }
        for id: UUID in ended { delete(Database.Relationship.self, id: id) }
        let holder: Database.Relationship.End = Database.Relationship.End(type: place.side.type, id: place.id)
        let other: Database.Relationship.End = Database.Relationship.End(type: Database.tableName(for: Target.self), id: key.text)
        // The source is the side without `from:`.
        insert(relationships[place.side.property]?.inverse.map { (property: String) -> Database.Relationship in Database.Relationship(source: other, property: property, target: holder) }
            ?? Database.Relationship(source: holder, property: place.side.property, target: other))
    }

    /// Ends the relationship of the value and property at `place`, of a type with `relationships`, to `target`, as
    /// ``remove(_:from:)`` does.
    private func unrelate<Target: Codable & Identifiable & SendableMetatype>(_ place: Database.Place, of relationships: Database.RelationshipProperties, from target: Target) throws where Target.ID: Codable {
        try requireOpen()
        let id: String = Database.Row.ID(key: target.id, of: Target.self).text
        let ended: Set<UUID> = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Set<UUID> in
            let inverse: Database.Side? = Database.inverse(of: place.side, in: relationships, answeredBy: drafts.draftSchema(for: Target.self).relationships)
            let found: (isRelated: Bool, ids: Set<UUID>) = try Self.relationships(of: place, to: id, inverse: inverse, drafts: &drafts)
            return found.isRelated ? found.ids : []
        }
        for id: UUID in ended { delete(Database.Relationship.self, id: id) }
    }

    /// Whether the property at `source` refers to the value with id `target`, and every relationship that ends when that
    /// changes: any between the two, and all of each property that refers to one value, older ones two devices can leave
    /// included, as one would show in the newest's place.
    private static func relationships(of source: Database.Place, to target: String, inverse: Database.Side?, drafts: inout Database.Connection) throws -> (isRelated: Bool, ids: Set<UUID>) {
        // A property that refers to one value holds few, the one between the two among them, so when only the target's does,
        // it alone is read. Only the newest of each counts, as in ``Database/Connection/targets(of:inverse:)``.
        let far: [Database.Relationship.Found]? = try inverse.flatMap { (inverse: Database.Side) throws -> [Database.Relationship.Found]? in
            inverse.isToOne ? try drafts.relationships(of: (id: target, side: inverse), inverse: source.side) : nil
        }
        if let far, !source.side.isToOne { return (isRelated: far.first?.other == source.id, ids: Set(far.map(\.id))) }
        // One that refers to many is searched for this one alone.
        let near: [Database.Relationship.Found] = try drafts.relationships(of: source, with: source.side.isToOne ? nil : target, inverse: inverse)
        guard let far else { return (isRelated: near.first?.other == target, ids: Set(near.map(\.id))) }
        return (isRelated: near.first != nil && near.first?.id == far.first?.id, ids: Set(near.map(\.id)).union(far.map(\.id)))
    }
}
