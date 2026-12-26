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

    /// The values `references` refers to, as the app sees them through this context, in the order they were added.
    ///
    ///     let tags: [Tag] = try context.fetch(book.tags)
    ///
    /// Sort them in Swift for any other order.
    /// - Throws: As ``fetch(_:)`` of one value does.
    public func fetch<Target: Codable & Identifiable & SendableMetatype>(_ references: @autoclosure () throws -> [Target]) throws -> [Target] where Target.ID: Codable {
        let (place, relationships): (Database.Place, Database.RelationshipProperties) = try Linking.place(of: references)
        return try fetch(Target.self, of: [place], in: relationships)[0]
    }

    /// How many values `references` refers to, without decoding them.
    ///
    ///     let count: Int = try context.fetchCount(book.tags)
    /// - Throws: As ``fetch(_:)`` does.
    public func fetchCount<Target: Codable & Identifiable & SendableMetatype>(_ references: @autoclosure () throws -> [Target]) throws -> Int where Target.ID: Codable {
        saved
        try requireOpen()
        let (place, relationships): (Database.Place, Database.RelationshipProperties) = try Linking.place(of: references)
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Int in
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> Int in
                let schema: Database.Schema = try update(Target.self, drafts: &drafts)
                let inverse: Database.Side? = Database.inverse(of: place.side, in: relationships, answeredBy: schema.relationships)
                return try drafts.count(of: place, inverse: inverse, in: schema.table, isText: Target.ID.self is any StringProtocol.Type || Target.ID.self == UUID.self)
            }
        }
    }

    /// The value the property `reference` of each of `values` refers to, by the id of the value holding it, read together: for
    /// a list that shows one beside each row, far faster than one ``fetch(_:)`` a row.
    ///
    ///     let authors: [Book.ID: Author] = try context.fetch(\.author, of: books)
    ///
    /// A value that refers to none has no entry.
    /// - Throws: As ``fetch(_:)`` does.
    public func fetch<Source: Identifiable, Target: Codable & Identifiable & SendableMetatype>(_ reference: KeyPath<Source, Target?>, of values: [Source]) throws -> [Source.ID: Target] where Target.ID: Codable {
        try fetch(Target.self, of: values) { (value: Source) -> Target? in value[keyPath: reference] }.compactMapValues(\.first)
    }

    /// The values the property `references` of each of `values` refers to, by the id of the value holding it, each in the order
    /// they were added, read together.
    ///
    ///     let tags: [Book.ID: [Tag]] = try context.fetch(\.tags, of: books)
    ///
    /// A value that refers to none has an empty array.
    /// - Throws: As ``fetch(_:)`` does.
    public func fetch<Source: Identifiable, Target: Codable & Identifiable & SendableMetatype>(_ references: KeyPath<Source, [Target]>, of values: [Source]) throws -> [Source.ID: [Target]] where Target.ID: Codable {
        try fetch(Target.self, of: values) { (value: Source) -> [Target] in value[keyPath: references] }
    }

    /// Makes `reference` refer to `target`, in place of any value it refers to now, as a draft until ``save()``.
    ///
    ///     try context.insert(ann, into: book.author)
    ///
    /// When `target` has a property that is the other side, it refers back from then on, and when that is a `@Reference`, no
    /// longer to any other value.
    ///
    /// `target` is inserted too, as ``insert(_:)`` inserts it: the last version given is the one kept, and an older copy undoes
    /// a later edit. One the context already shows as it is given makes no draft. The value `reference` belongs to never changes.
    /// - Throws: As ``fetch(_:)`` does.
    public func insert<Target: Codable & Identifiable & SendableMetatype>(_ target: Target, into reference: @autoclosure () throws -> Target?) throws where Target.ID: Codable {
        let (place, relationships): (Database.Place, Database.RelationshipProperties) = try Linking.place(of: reference)
        try relate(place, of: relationships, to: [target])
    }

    /// Adds `target` to the values `references` refers to, after the others, as a draft until ``save()``. One it refers to
    /// already keeps its place.
    ///
    ///     try context.insert(fiction, into: book.tags)
    ///
    /// Otherwise as ``insert(_:into:)`` into a `@Reference`: `target` refers back, and is inserted as given.
    /// - Throws: As ``fetch(_:)`` does.
    public func insert<Target: Codable & Identifiable & SendableMetatype>(_ target: Target, into references: @autoclosure () throws -> [Target]) throws where Target.ID: Codable {
        let (place, relationships): (Database.Place, Database.RelationshipProperties) = try Linking.place(of: references)
        try relate(place, of: relationships, to: [target])
    }

    /// Adds each of `targets` to the values `references` refers to, in order and after the others, as a draft until ``save()``.
    ///
    ///     try context.insert([fiction, classic], into: book.tags)
    ///
    /// Otherwise as ``insert(_:into:)`` of each, but all are related or, when it throws, none. Of several with one id, the first
    /// gives the place and the last the value.
    /// - Throws: As ``fetch(_:)`` does.
    public func insert<Target: Codable & Identifiable & SendableMetatype>(_ targets: [Target], into references: @autoclosure () throws -> [Target]) throws where Target.ID: Codable {
        let (place, relationships): (Database.Place, Database.RelationshipProperties) = try Linking.place(of: references)
        try relate(place, of: relationships, to: targets)
    }

    /// Makes `reference` refer to nothing, as a draft until ``save()``, if it refers to `target` now. Neither value is
    /// deleted, unless a ``DeleteRule/deleteOrphans`` finds one that nothing refers to any more.
    ///
    ///     try context.remove(ann, from: book.author)
    /// - Throws: As ``fetch(_:)`` does.
    public func remove<Target: Codable & Identifiable & SendableMetatype>(_ target: Target, from reference: @autoclosure () throws -> Target?) throws where Target.ID: Codable {
        let (place, relationships): (Database.Place, Database.RelationshipProperties) = try Linking.place(of: reference)
        try unrelate(place, of: relationships, from: [target])
    }

    /// Takes `target` out of the values `references` refers to, as a draft until ``save()``, if it is one now. Neither value
    /// is deleted, unless a ``DeleteRule/deleteOrphans`` finds one that nothing refers to any more.
    ///
    ///     try context.remove(fiction, from: book.tags)
    /// - Throws: As ``fetch(_:)`` does.
    public func remove<Target: Codable & Identifiable & SendableMetatype>(_ target: Target, from references: @autoclosure () throws -> [Target]) throws where Target.ID: Codable {
        let (place, relationships): (Database.Place, Database.RelationshipProperties) = try Linking.place(of: references)
        try unrelate(place, of: relationships, from: [target])
    }

    /// Takes each of `targets` out of the values `references` refers to, as a draft until ``save()``, if it is one now.
    ///
    ///     try context.remove([fiction, classic], from: book.tags)
    ///
    /// Otherwise as ``remove(_:from:)`` of each, but all are taken out or, when it throws, none.
    /// - Throws: As ``fetch(_:)`` does.
    public func remove<Target: Codable & Identifiable & SendableMetatype>(_ targets: [Target], from references: @autoclosure () throws -> [Target]) throws where Target.ID: Codable {
        let (place, relationships): (Database.Place, Database.RelationshipProperties) = try Linking.place(of: references)
        try unrelate(place, of: relationships, from: targets)
    }

    /// Makes `references` refer to no values, as a draft until ``save()``, without fetching them. None of them is deleted, unless
    /// a ``DeleteRule/deleteOrphans`` finds one that nothing refers to any more.
    ///
    ///     try context.removeAll(from: book.tags)
    /// - Throws: As ``fetch(_:)`` does.
    public func removeAll<Target: Codable & Identifiable & SendableMetatype>(from references: @autoclosure () throws -> [Target]) throws where Target.ID: Codable {
        let (place, relationships): (Database.Place, Database.RelationshipProperties) = try Linking.place(of: references)
        try unrelate(place, of: relationships, from: nil as [Target]?)
    }

    /// Inserts each of `targets`, and relates the value and property at `place`, of a type with `relationships`, to it, as
    /// ``insert(_:into:)`` does.
    private func relate<Target: Codable & Identifiable & SendableMetatype>(_ place: Database.Place, of relationships: Database.RelationshipProperties, to targets: [Target]) throws where Target.ID: Codable {
        try requireOpen()
        guard !targets.isEmpty else { return }
        let schema: Database.Schema = drafts.connection.withLock { (drafts: inout Database.Connection) -> Database.Schema in drafts.draftSchema(for: Target.self) }
        // Encoded first, as a value's own `encode(to:)` may use the context. One given twice is related once, as last given.
        var others: [Database.Relationship.End] = []
        var values: [Encoded] = []
        var places: [String: Int] = [:]
        others.reserveCapacity(targets.count)
        values.reserveCapacity(targets.count)
        for target: Target in targets {
            let value: Encoded = encode(target, using: schema)
            let other: Database.Relationship.End = Database.Relationship.End(type: schema.table, id: value.id.text)
            if let index: Int = places[other.id] { values[index] = value; continue }
            places[other.id] = values.count
            others.append(other)
            values.append(value)
        }
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
            // One transaction for all it reads and writes, which costs as much as several reads. Nothing throws once it writes, as
            // `snapshot(_:)` asks.
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> Void in
                let holder: Database.Relationship.End = Database.Relationship.End(type: place.side.type, id: place.id)
                let inverse: Database.Side? = Database.inverse(of: place.side, in: relationships, answeredBy: schema.relationships)
                var changed: [Encoded] = []
                var deleted: [Encoded] = []
                var ended: [UUID] = []
                var kept: [UUID] = []
                var made: [(id: UUID, ours: Data)] = []
                // Only `added` keeps the order, so no two may share it.
                let now: Date = Date()
                for (index, other): (Int, Database.Relationship.End) in others.enumerated() {
                    let value: Encoded = values[index]
                    let draft: Database.Row? = drafts.changed.contains(schema.table) ? try drafts.fetch(id: value.id, in: schema.table) : nil
                    let shown: Database.Row? = try draft ?? drafts.fetch(id: value.id, in: schema.table, of: "container")?.resolved(using: schema)
                    if drafts.history.isDeleted(other) {
                        deleted.append(value)
                    } else if shown?.value != value.ours || draft?.failure != nil {
                        // Over a failure a save stamped on the draft, even the same value is the app's answer to it.
                        changed.append(value)
                    }
                    let found: (isRelated: Bool, ids: Set<UUID>) = try Self.relationships(of: place, to: other.id, inverse: inverse, drafts: &drafts)
                    // Asked for again, it stays as it is.
                    guard !found.isRelated else { kept += found.ids; continue }
                    ended += found.ids
                    // The source is the side without `from:`.
                    let added: Date = now.addingTimeInterval(Double(index) / 1_000_000)
                    let relationship: Database.Relationship = relationships[place.side.property]?.inverse.map { (property: String) -> Database.Relationship in Database.Relationship(source: other, property: property, target: holder, added: added) }
                        ?? Database.Relationship(source: holder, property: place.side.property, target: other, added: added)
                    made.append((id: relationship.id, ours: try JSONBEncoder().encode(relationship)))
                }
                for (id, ours): Encoded in changed { Self.insert(ours: ours, id: id, as: Target.self, drafts: &drafts) }
                // The app keeps them all, so none goes with a value deleted before.
                drafts.history.keep(holder)
                for other: Database.Relationship.End in others { drafts.history.keep(other) }
                drafts.related[place.side.type] = relationships
                for id: UUID in kept { drafts.history.keep(Database.Relationship.End(type: Database.Relationship.table, id: id.text)) }
                for id: UUID in ended { Self.insert(ours: Database.Row.tombstone, id: .string(id.text), as: Database.Relationship.self, drafts: &drafts) }
                for (id, ours): (UUID, Data) in made { Self.insert(ours: ours, id: .string(id.text), as: Database.Relationship.self, drafts: &drafts) }
                // Those deleted here are related first: the insert then ends only the relationships made before.
                for (id, ours): Encoded in deleted { Self.insert(ours: ours, id: id, as: Target.self, drafts: &drafts) }
            }
        }
    }

    /// Ends the relationships of the value and property at `place`, of a type with `relationships`, to `targets`, or to all it refers
    /// to when nil, as ``remove(_:from:)`` does.
    private func unrelate<Target: Codable & Identifiable & SendableMetatype>(_ place: Database.Place, of relationships: Database.RelationshipProperties, from targets: [Target]?) throws where Target.ID: Codable {
        try requireOpen()
        let ids: [String]? = targets?.map { (target: Target) -> String in Database.Row.ID(key: target.id, of: Target.self).text }
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
            // One transaction, as in `relate(_:of:to:)`.
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> Void in
                let inverse: Database.Side? = Database.inverse(of: place.side, in: relationships, answeredBy: drafts.draftSchema(for: Target.self).relationships)
                var ended: Set<UUID> = []
                for id: String in try ids ?? drafts.targets(of: place, inverse: inverse) {
                    let found: (isRelated: Bool, ids: Set<UUID>) = try Self.relationships(of: place, to: id, inverse: inverse, drafts: &drafts)
                    if found.isRelated { ended.formUnion(found.ids) }
                }
                drafts.related[place.side.type] = relationships
                for id: UUID in ended { Self.insert(ours: Database.Row.tombstone, id: .string(id.text), as: Database.Relationship.self, drafts: &drafts) }
            }
        }
    }

    /// Ends every relationship of the value at `end`, of a type with `relationships`, that a new value now replaces, and deletes the
    /// others its `.cascade` properties refer to, but none the app made since the deletion, `order` in the drafts' history. The save
    /// finds the orphans, as it does when the app removes one.
    static func endRelationships(of end: Database.Relationship.End, as relationships: Database.RelationshipProperties, deletedAt order: Int, drafts: inout Database.Connection) throws {
        let ended: [Database.Relationship.Undated] = try drafts.relationships(touching: end).filter { (relationship: Database.Relationship.Undated) -> Bool in !drafts.history.isInserted(relationship.id, after: order) }
        let others: Set<Database.Relationship.End> = Set(ended.map { (relationship: Database.Relationship.Undated) -> Database.Relationship.End in relationship.source == end ? relationship.target : relationship.source })
        for (property, declared): (String, Database.RelationshipProperties.Value) in relationships where declared.deleteRule == .cascade {
            let schema: Database.Schema = drafts.draftSchema(for: declared.type)
            let side: Database.Side = (type: end.type, property: property, isToOne: declared.isToOne)
            let inverse: Database.Side? = Database.inverse(of: side, in: relationships, answeredBy: schema.relationships)
            for target: String in try drafts.targets(of: (id: end.id, side: side), inverse: inverse) {
                let other: Database.Relationship.End = Database.Relationship.End(type: schema.table, id: target)
                guard other != end, others.contains(other), !drafts.history.isInserted(other, after: order) else { continue }
                for id: Database.Row.ID in Database.Row.ID.reading(target) where try drafts.hasValue(id: id, in: schema.table) ?? drafts.hasValue(id: id, in: schema.table, of: "container") ?? false {
                    insert(ours: Database.Row.tombstone, id: id, as: declared.type, at: order, drafts: &drafts)
                }
            }
        }
        for relationship: Database.Relationship.Undated in ended {
            insert(ours: Database.Row.tombstone, id: .string(relationship.id.text), as: Database.Relationship.self, at: order, drafts: &drafts)
        }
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

    /// The values of `type` that `property` of each of `values` refers to, by the id of the value.
    private func fetch<Source: Identifiable, Target: Codable & Identifiable & SendableMetatype, Value>(_ type: Target.Type, of values: [Source], at property: (Source) -> Value) throws -> [Source.ID: [Target]] where Target.ID: Codable {
        guard !values.isEmpty else { return [:] }
        let sources: [(place: Database.Place, relationships: Database.RelationshipProperties)] = try values.map { (value: Source) throws -> (place: Database.Place, relationships: Database.RelationshipProperties) in
            try Linking.place { () -> Value in property(value) }
        }
        let targets: [[Target]] = try fetch(type, of: sources.map(\.place), in: sources[0].relationships)
        return Dictionary(zip(values.map(\.id), targets)) { (first: [Target], _: [Target]) -> [Target] in first }
    }

    /// The values of `type` that each of `sources`, one property of values whose type has `relationships`, refers to, read from
    /// one snapshot, each value once however many refer to it.
    private func fetch<Target: Codable & Identifiable & SendableMetatype>(_ type: Target.Type, of sources: [Database.Place], in relationships: Database.RelationshipProperties) throws -> [[Target]] where Target.ID: Codable {
        saved
        try requireOpen()
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> [[Target]] in
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> [[Target]] in
                let schema: Database.Schema = try update(type, drafts: &drafts)
                let inverse: Database.Side? = Database.inverse(of: sources[0].side, in: relationships, answeredBy: schema.relationships)
                let targets: [[String]] = try sources.map { (source: Database.Place) throws -> [String] in try drafts.targets(of: source, inverse: inverse) }
                let linking: Linking? = schema.relationships.isEmpty ? nil : Linking(value: (type: schema.table, id: "", relationships: schema.relationships), isDecoding: true)
                // A value several refer to is read once.
                var places: [String: Int] = [:]
                var ids: [String] = targets[0]
                if targets.count > 1 {
                    ids = []
                    for id: String in targets.joined() where places[id] == nil {
                        places[id] = ids.count
                        ids.append(id)
                    }
                }
                var values: [Target?] = []
                values.reserveCapacity(ids.count)
                try Linking.$current.withValue(linking) { () throws -> Void in
                    try drafts.forEachValue(of: type, ids: ids, in: schema.table) { (_: Int, value: Target?) -> Void in values.append(value) }
                }
                // Nothing else holds the values, as in `value(of:key:drafts:)`.
                nonisolated(unsafe) let found: [[Target]] = targets.count == 1 ? [values.compactMap { $0 }] : targets.map { (ids: [String]) -> [Target] in
                    ids.compactMap { (id: String) -> Target? in places[id].flatMap { (place: Int) -> Target? in values[place] } }
                }
                return found
            }
        }
    }
}
