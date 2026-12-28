import Foundation
import Synchronization
import Versioning

extension Database.Context {
    // MARK: Relationships

    /// The value `reference` refers to, as the app sees it through this context, or nil when it refers to none.
    ///
    ///     let author: Author? = context.fetch(book.author)
    ///
    /// The property is named, not read: it runs once, to learn which property of which value it is. A value not yet inserted or
    /// fetched refers to none.
    ///
    /// It traps as ``fetch(_:id:)`` does. It also traps when `reference` is not one `@Reference` property, or when a copy of its
    /// value was inserted under another id: until each is fetched again, nothing tells the two apart.
    public func fetch<Target: Codable & Identifiable>(_ reference: @autoclosure () -> Target?) -> Target? where Target.ID: Codable {
        read { () throws -> Target? in
            guard let place: Database.Relationship.Place = Database.Relationship.Scope.place(of: reference)?.place else { return nil }
            return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> sending Target? in
                // It brings the type of the value holding it, when that refers back.
                _ = drafts.types[Target.self]
                let inverse: Database.Relationship.Side? = drafts.types.inverse(of: place.side)
                guard let id: String = try drafts.targets(of: place, inverse: inverse).first,
                      let value: Target = try value(of: Target.self, key: id, drafts: &drafts), Database.Row.matches(value, id: id) else { return nil }
                return value
            }
        }
    }

    /// The values `references` refers to, as the app sees them through this context, in the order they were added.
    ///
    ///     let tags: [Tag] = context.fetch(book.tags)
    ///
    /// Sort them in Swift for any other order. It traps as ``fetch(_:)`` of one value does.
    public func fetch<Target: Codable & Identifiable>(_ references: @autoclosure () -> [Target]) -> [Target] where Target.ID: Codable {
        // Told of the next save even when it refers to none, as the value may be inserted by then.
        saved
        guard let place: Database.Relationship.Place = Database.Relationship.Scope.place(of: references)?.place else { return [] }
        return fetch(Target.self, of: [place])[0]
    }

    /// The value of `type` with `id`, as ``fetch(_:id:)`` finds it, and with it the values each of `properties` refers to.
    ///
    ///     let book: Book? = context.fetch(Book.self, id: id, including: \.author, \.tags)
    ///     let name: String? = book?.author?.name
    ///
    /// `book.author` and `book.tags` then read what ``fetch(_:)`` of each would return, decoded, all from one snapshot. A property left
    /// out still reads nil or empty, which does not mean that it refers to nothing.
    ///
    /// They are values, as `book` is: relating or editing one later does not change `book`, so fetch it again. They come without the
    /// values they refer to themselves: `book.author?.books` is empty, and `context.fetch(author.books)` reads those. Inserting `book`
    /// never inserts them.
    ///
    /// It traps as ``fetch(_:id:)`` does. It also traps when one of `properties` is not a `@Reference` or `@References` property of
    /// `type`, such as `\.title` or `\.author?.name`.
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, including properties: PartialKeyPath<T>...) -> T? where T.ID: Encodable {
        fetch(type, id: id, including: properties)
    }

    /// As ``fetch(_:id:including:)`` with the properties one by one, for a list of them kept elsewhere.
    ///
    ///     let shown: [PartialKeyPath<Book>] = [\.author, \.tags]
    ///     let book: Book? = context.fetch(Book.self, id: id, including: shown)
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, including properties: [PartialKeyPath<T>]) -> T? where T.ID: Encodable {
        read { () throws -> T? in
            let key: Database.Row.ID = Database.Row.ID(key: id, of: type)
            return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> T? in
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> T? in
                    // As in `fetch(_:id:)`. Nothing else holds it, as in `value(of:key:drafts:)`.
                    nonisolated(unsafe) let value: T? = try value(of: type, key: key, drafts: &drafts)
                    guard let holder: T = value, holder.id == id else { return nil }
                    for property: PartialKeyPath<T> in properties {
                        try include(Database.Relationship.Scope.wrapper { () -> Any in holder[keyPath: property] }, at: property, drafts: &drafts)
                    }
                    return value
                }
            }
        }
    }

    /// Reads the values `relationship`, the one `property` reads, refers to, for it to read from then on.
    private func include<Relationship: Database.Relationship.Wrapper>(_ relationship: Relationship, at property: AnyKeyPath, drafts: inout Database.Connection) throws {
        // One that goes on through the relationship, such as `\.author?.name`, reads it too.
        let value: Any.Type = Relationship.isToOne ? Relationship.Target?.self : [Relationship.Target].self
        precondition(Swift.type(of: property).valueType == value, "\(property) is not a @Reference or @References property. Name one, such as \\.author.")
        // The wrappers do not require it of `Target`, as ``Reference`` tells.
        guard let type: any Codable.Type = Relationship.Target.self as? any Codable.Type else {
            preconditionFailure("\(Relationship.Target.self) is isolated to an actor this is not running on, so it cannot be fetched here.")
        }
        guard let name: String = relationship.property, let place: Database.Relationship.Place = relationship.owner.place(at: name, isToOne: Relationship.isToOne)?.place else { return }
        func values<Target: Codable>(of type: Target.Type) throws -> [Relationship.Target] {
            try drafts.targets(of: place, inverse: drafts.types.inverse(of: place.side)).compactMap { (id: String) throws -> Relationship.Target? in
                guard let value: Relationship.Target = try self.value(of: type, key: id, drafts: &drafts) as? Relationship.Target, try Database.Row.ID(id: value.id) == id else { return nil }
                return value
            }
        }
        relationship.owner.included[name] = try values(of: type)
    }

    /// How many values `references` refers to, without decoding them.
    ///
    ///     let count: Int = context.fetchCount(book.tags)
    ///
    /// It traps as ``fetch(_:)`` does.
    public func fetchCount<Target: Codable & Identifiable>(_ references: @autoclosure () -> [Target]) -> Int where Target.ID: Codable {
        read { () throws -> Int in
            guard let place: Database.Relationship.Place = Database.Relationship.Scope.place(of: references)?.place else { return 0 }
            return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Int in
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> Int in
                    let schema: Database.Schema = try update(Target.self, drafts: &drafts)
                    let inverse: Database.Relationship.Side? = drafts.types.inverse(of: place.side)
                    return try Self.count(of: place, inverse: inverse, in: schema.table, drafts: &drafts)
                }
            }
        }
    }

    /// The value the property `reference` of each of `values` refers to, by the id of the value holding it, read together: for
    /// a list that shows one beside each row, far faster than one ``fetch(_:)`` a row.
    ///
    ///     let authors: [Book.ID: Author] = context.fetch(\.author, of: books)
    ///
    /// A value that refers to none has no entry. It traps as ``fetch(_:)`` does.
    public func fetch<Source: Identifiable, Target: Codable & Identifiable>(_ reference: KeyPath<Source, Target?>, of values: [Source]) -> [Source.ID: Target] where Target.ID: Codable {
        fetch(Target.self, of: values) { (value: Source) -> Target? in value[keyPath: reference] }.compactMapValues(\.first)
    }

    /// The values the property `references` of each of `values` refers to, by the id of the value holding it, each in the order
    /// they were added, read together.
    ///
    ///     let tags: [Book.ID: [Tag]] = context.fetch(\.tags, of: books)
    ///
    /// A value that refers to none has an empty array. It traps as ``fetch(_:)`` does.
    public func fetch<Source: Identifiable, Target: Codable & Identifiable>(_ references: KeyPath<Source, [Target]>, of values: [Source]) -> [Source.ID: [Target]] where Target.ID: Codable {
        fetch(Target.self, of: values) { (value: Source) -> [Target] in value[keyPath: references] }
    }

    /// Makes `reference` refer to `target`, in place of any value it refers to now, as a draft until ``save()``.
    ///
    ///     context.insert(ann, into: book.author)
    ///
    /// When `target` has a property that is the other side, it refers back from then on, and when that is a `@Reference`, no
    /// longer to any other value.
    ///
    /// `target` is inserted too, as ``insert(_:)`` inserts it: the last version given is the one kept, and an older copy undoes
    /// a later edit. One the context already shows as it is given makes no draft. The value `reference` belongs to never changes.
    ///
    /// It traps as ``insert(_:)`` and ``fetch(_:)`` do, and when the value `reference` belongs to was not inserted or fetched first.
    public func insert<Target: Codable & Identifiable>(_ target: Target, into reference: @autoclosure () -> Target?) where Target.ID: Codable {
        relate([target], at: Database.Relationship.Scope.place(of: reference))
    }

    /// Adds `target` to the values `references` refers to, after the others, as a draft until ``save()``. One it refers to
    /// already keeps its place.
    ///
    ///     context.insert(fiction, into: book.tags)
    ///
    /// Otherwise as ``insert(_:into:)`` into a `@Reference`: `target` refers back, and is inserted as given.
    public func insert<Target: Codable & Identifiable>(_ target: Target, into references: @autoclosure () -> [Target]) where Target.ID: Codable {
        relate([target], at: Database.Relationship.Scope.place(of: references))
    }

    /// Adds each of `targets` to the values `references` refers to, in order and after the others, as a draft until ``save()``.
    ///
    ///     context.insert([fiction, classic], into: book.tags)
    ///
    /// Otherwise as ``insert(_:into:)`` of each, but all are written together. Of several with one id, the first
    /// gives the place and the last the value.
    public func insert<Target: Codable & Identifiable>(_ targets: [Target], into references: @autoclosure () -> [Target]) where Target.ID: Codable {
        relate(targets, at: Database.Relationship.Scope.place(of: references))
    }

    /// Makes `reference` refer to nothing, as a draft until ``save()``, if it refers to `target` now. Neither value is
    /// deleted, unless a ``DeleteRule/deleteOrphans`` finds one that nothing refers to any more.
    ///
    ///     context.remove(ann, from: book.author)
    public func remove<Target: Codable & Identifiable>(_ target: Target, from reference: @autoclosure () -> Target?) where Target.ID: Codable {
        unrelate([target], at: Database.Relationship.Scope.place(of: reference))
    }

    /// Takes `target` out of the values `references` refers to, as a draft until ``save()``, if it is one now. Neither value
    /// is deleted, unless a ``DeleteRule/deleteOrphans`` finds one that nothing refers to any more.
    ///
    ///     context.remove(fiction, from: book.tags)
    public func remove<Target: Codable & Identifiable>(_ target: Target, from references: @autoclosure () -> [Target]) where Target.ID: Codable {
        unrelate([target], at: Database.Relationship.Scope.place(of: references))
    }

    /// Takes each of `targets` out of the values `references` refers to, as a draft until ``save()``, if it is one now.
    ///
    ///     context.remove([fiction, classic], from: book.tags)
    ///
    /// Otherwise as ``remove(_:from:)`` of each, but all are written together.
    public func remove<Target: Codable & Identifiable>(_ targets: [Target], from references: @autoclosure () -> [Target]) where Target.ID: Codable {
        unrelate(targets, at: Database.Relationship.Scope.place(of: references))
    }

    /// Makes `references` refer to no values, as a draft until ``save()``, without fetching them. None of them is deleted, unless
    /// a ``DeleteRule/deleteOrphans`` finds one that nothing refers to any more.
    ///
    ///     context.removeAll(from: book.tags)
    public func removeAll<Target: Codable & Identifiable>(from references: @autoclosure () -> [Target]) where Target.ID: Codable {
        unrelate(nil as [Target]?, at: Database.Relationship.Scope.place(of: references))
    }

    /// Inserts each of `targets`, and relates the value and property at `source` to it, as
    /// ``insert(_:into:)`` does. It is nil for a value no context knows.
    private func relate<Target: Codable & Identifiable>(_ targets: [Target], at source: (place: Database.Relationship.Place, relationships: Database.Relationship.Properties)?) where Target.ID: Codable {
        precondition(container.isOpen, "The database is closed.")
        guard let (place, relationships): (Database.Relationship.Place, Database.Relationship.Properties) = source else {
            preconditionFailure("The relationship belongs to a value this app has not inserted or fetched. Insert the value first.")
        }
        guard !targets.isEmpty else { return }
        let schema: Database.Schema = learn(Target.self)
        // Encoded first, as a value's own `encode(to:)` may use the context. One given twice is related once, as last given.
        var others: [Database.Relationship.End] = []
        var values: [Encoded] = []
        var places: [String: Int] = [:]
        others.reserveCapacity(targets.count)
        values.reserveCapacity(targets.count)
        for target: Target in targets {
            let value: Encoded = encode(target, using: schema)
            let other: Database.Relationship.End = Database.Relationship.End(type: schema.table, id: value.id)
            if let index: Int = places[other.id] { values[index] = value; continue }
            places[other.id] = values.count
            others.append(other)
            values.append(value)
        }
        do {
            try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
                // One transaction for all it reads and writes, which costs as much as several reads. Nothing throws once it writes, as
                // `snapshot(_:)` asks.
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> Void in
                    let holder: Database.Relationship.End = Database.Relationship.End(type: place.side.type, id: place.id)
                    let inverse: Database.Relationship.Side? = drafts.types.inverse(of: place.side)
                    var changed: [Encoded] = []
                    var ended: Set<UUID> = []
                    var made: [(id: UUID, ours: Data)] = []
                    // Only `added` keeps the order, so no two may share it.
                    let now: Date = Date()
                    for (index, other): (Int, Database.Relationship.End) in others.enumerated() {
                        let value: Encoded = values[index]
                        let draft: Database.Row? = drafts.changed.contains(schema.table) ? try drafts.fetch(id: value.id, in: schema.table) : nil
                        let shown: Database.Row? = try draft ?? drafts.fetch(id: value.id, in: schema)
                        if shown?.value != value.ours || draft?.failure != nil {
                            // Over a failure a save stamped on the draft, even the same value is the app's answer to it.
                            changed.append(value)
                        }
                        let found: (isRelated: Bool, ids: Set<UUID>) = try Self.relationships(of: place, to: other.id, inverse: inverse, drafts: &drafts)
                        // Asked for again, it stays as it is.
                        guard !found.isRelated else { continue }
                        ended.formUnion(found.ids)
                        // The source is the side without `from:`.
                        let added: Date = now.addingTimeInterval(Double(index) / 1_000_000)
                        let relationship: Database.Relationship = drafts.types[place.side.type]?.relationships[place.side.property]?.inverse.map { (property: String) -> Database.Relationship in Database.Relationship(source: other, property: property, target: holder, added: added) }
                            ?? Database.Relationship(source: holder, property: place.side.property, target: other, added: added)
                        made.append((id: relationship.id, ours: try JSONBEncoder().encode(relationship)))
                    }
                    for (id, ours): Encoded in changed { Self.insert(ours: ours, id: id, as: Target.self, drafts: &drafts) }
                    try Self.endRelationships(ended, declaredBy: relationships, drafts: &drafts)
                    for (id, ours): (UUID, Data) in made { Self.insert(ours: ours, id: id.text, as: Database.Relationship.self, drafts: &drafts) }
                    // The app keeps them all, whatever let go of one before.
                    drafts.released.subtract(others + [holder])
                }
            }
        } catch {
            preconditionFailure("A context could not keep drafts: \(error)")
        }
    }

    /// Ends the relationships of the value and property at `source` to `targets`, or to all it
    /// refers to when nil, as ``remove(_:from:)`` does. It is nil for a value no context knows, which refers to none.
    private func unrelate<Target: Codable & Identifiable>(_ targets: [Target]?, at source: (place: Database.Relationship.Place, relationships: Database.Relationship.Properties)?) where Target.ID: Codable {
        precondition(container.isOpen, "The database is closed.")
        guard let (place, relationships): (Database.Relationship.Place, Database.Relationship.Properties) = source else { return }
        let ids: [String]? = targets?.map { (target: Target) -> String in Database.Row.ID(key: target.id, of: Target.self) }
        do {
            try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
                // One transaction, as in `relate(_:at:)`.
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> Void in
                    _ = drafts.types[Target.self]
                    let inverse: Database.Relationship.Side? = drafts.types.inverse(of: place.side)
                    var ended: Set<UUID> = []
                    for id: String in try ids ?? drafts.targets(of: place, inverse: inverse) {
                        let found: (isRelated: Bool, ids: Set<UUID>) = try Self.relationships(of: place, to: id, inverse: inverse, drafts: &drafts)
                        if found.isRelated { ended.formUnion(found.ids) }
                    }
                    try Self.endRelationships(ended, declaredBy: relationships, drafts: &drafts)
                }
            }
        } catch {
            preconditionFailure("A context could not keep drafts: \(error)")
        }
    }

    /// How many values in `table` a property that refers to many shows, as ``targets(of:inverse:)`` finds them. One whose value has not
    /// arrived does not count.
    ///
    /// SQLite counts them in one query, unless a draft changes the relationships.
    private static func count(of place: Database.Relationship.Place, inverse: Database.Relationship.Side?, in table: String, drafts: inout Database.Connection) throws -> Int {
        guard !drafts.changed.contains(Database.Relationship.table) else { return try count(ids: drafts.targets(of: place, inverse: inverse), in: table, drafts: &drafts) }
        guard try drafts.statement(ifTablesExist: Database.Relationship.queries[0].saved) != nil else { return 0 }
        let isRanked: Bool = inverse?.isToOne == true
        let found: String = Database.Relationship.queries.prefix(inverse == nil ? 1 : 2).map { (queries: Database.Relationship.Queries) -> String in
            "SELECT row_key(other) FROM (\(isRanked ? queries.newest : queries.saved)) WHERE typeof(id) = 'blob' AND length(id) = 16" + (isRanked ? " AND isNewest" : "")
        }.joined(separator: " UNION ALL ")
        var arguments: [String] = [place.id, place.side.type, place.side.property, place.side.type]
        if let inverse { arguments += [inverse.property, inverse.type] }
        if let inverse, isRanked { arguments += ["", inverse.type] }
        return try count(in: table, where: PredicateSQL(condition: "id IN (\(found))", arguments: arguments), drafts: &drafts)
    }

    /// Drafts the deletion of the value at `end`, and all that goes with it: every value a `.cascade` property of it refers to, each by its
    /// own rules, and every relationship of any of them. What a `.deleteOrphans` property lets go of waits for the save.
    static func delete(_ end: Database.Relationship.End, drafts: inout Database.Connection) throws {
        typealias End = Database.Relationship.End
        // In the order found, each followed by those its rules delete.
        var gone: [End] = [end]
        var found: Set<End> = [end]
        var next: Int = 0
        while next < gone.count {
            let end: End = gone[next]
            next += 1
            guard let schema: Database.Schema = drafts.types[end.type] else { continue }
            let ended: [Database.Relationship.Undated] = try drafts.relationships(touching: end)
            for (property, declared): (String, Database.Relationship.Properties.Value) in ended.isEmpty ? [:] : schema.relationships where declared.deleteRule == .cascade {
                guard let target: Database.Schema = drafts.types[declared.target] else { continue }
                let side: Database.Relationship.Side = (type: end.type, property: property, isToOne: declared.isToOne)
                for id: String in try drafts.targets(of: (id: end.id, side: side), inverse: drafts.types.inverse(of: side)) {
                    let other: End = End(type: target.table, id: id)
                    guard !found.contains(other), try isDeletable(other, drafts: &drafts) else { continue }
                    found.insert(other)
                    gone.append(other)
                }
            }
            for relationship: Database.Relationship.Undated in ended {
                let other: End = relationship.source == end ? relationship.target : relationship.source
                if let held: (end: End, rule: DeleteRule) = drafts.types.held(by: end, in: relationship), held.rule == .deleteOrphans { drafts.released.insert(held.end) }
                // All those of a value that goes too end with it.
                for id: UUID in try [relationship.id] + (found.contains(other) ? [] : drafts.older(than: relationship, leaving: end, using: drafts.types)) {
                    insert(ours: Database.Row.tombstone, id: id.text, as: Database.Relationship.self, drafts: &drafts)
                }
            }
            insert(ours: Database.Row.tombstone, id: end.id, using: schema, drafts: &drafts)
        }
    }

    /// Drafts the deletion of each value a `.deleteOrphans` property let go of that nothing refers to, and then of each that only
    /// those kept, as a save starts.
    static func deleteOrphans(drafts: inout Database.Connection) throws {
        guard !drafts.released.isEmpty else { return }
        try drafts.snapshot { (drafts: inout Database.Connection) throws -> Void in
            var orphans: [Database.Relationship.End]
            repeat {
                orphans = try drafts.released.filter { (end: Database.Relationship.End) throws -> Bool in try !drafts.isReferred(to: end) }
                drafts.released.subtract(orphans)
                for orphan: Database.Relationship.End in orphans where try isDeletable(orphan, drafts: &drafts) { try delete(orphan, drafts: &drafts) }
            } while !orphans.isEmpty
        }
    }

    /// Whether a rule may delete the value at `end`: one a context shows. One a server sent under another record's name stays, waiting for
    /// the app, rather than fail the save.
    private static func isDeletable(_ end: Database.Relationship.End, drafts: inout Database.Connection) throws -> Bool {
        if let isHere: Bool = try drafts.hasValue(id: end.id, in: end.type) { return isHere }
        guard let schema: Database.Schema = drafts.types[end.type], let stored: Database.Row = try drafts.fetch(id: end.id, in: end.type, of: "container"), stored.value != nil else { return false }
        return !stored.resolved(using: schema, in: drafts.assetsDirectory).isAnother(using: schema)
    }

    /// Drafts the end of the relationships with `ids`, which the app took out or put others in the place of. Of those a save knows, a
    /// `.deleteOrphans` property lets go of its value, by the rule in `relationships`, what the type of the value they belong to declares, when
    /// this context never used that type.
    private static func endRelationships(_ ids: Set<UUID>, declaredBy relationships: Database.Relationship.Properties, drafts: inout Database.Connection) throws {
        guard !ids.isEmpty else { return }
        let hasOrphans: Bool = (drafts.types.values.map(\.relationships) + [relationships]).contains { (relationships: Database.Relationship.Properties) -> Bool in relationships.values.contains { $0.deleteRule == .deleteOrphans } }
        for id: UUID in ids {
            if hasOrphans, let saved: Data = try drafts.fetch(id: id.text, in: Database.Relationship.table, of: "container")?.value, let relationship: Database.Relationship = try? JSONBDecoder().decode(Database.Relationship.self, from: saved) {
                if drafts.types[relationship.source.type] == nil, relationships[relationship.property]?.deleteRule == .deleteOrphans { drafts.released.insert(relationship.target) }
                for end: Database.Relationship.End in [relationship.source, relationship.target] {
                    if let held: (end: Database.Relationship.End, rule: DeleteRule) = drafts.types.held(by: end, in: (id: id, source: relationship.source, property: relationship.property, target: relationship.target)), held.rule == .deleteOrphans {
                        drafts.released.insert(held.end)
                    }
                }
            }
            insert(ours: Database.Row.tombstone, id: id.text, as: Database.Relationship.self, drafts: &drafts)
        }
    }

    /// Whether the property at `source` refers to the value with id `target`, and every relationship that ends when that
    /// changes: any between the two, and all of each property that refers to one value, older ones two devices can leave
    /// included, as one would show in the newest's place.
    private static func relationships(of source: Database.Relationship.Place, to target: String, inverse: Database.Relationship.Side?, drafts: inout Database.Connection) throws -> (isRelated: Bool, ids: Set<UUID>) {
        // A property that refers to one value holds few, the one between the two among them, so when only the target's does,
        // it alone is read. Only the newest of each counts, as in ``Database/Connection/targets(of:inverse:)``.
        let far: [Database.Relationship.Found]? = try inverse.flatMap { (inverse: Database.Relationship.Side) throws -> [Database.Relationship.Found]? in
            inverse.isToOne ? try drafts.relationships(of: (id: target, side: inverse), inverse: source.side) : nil
        }
        if let far, !source.side.isToOne { return (isRelated: far.first?.other == source.id, ids: Set(far.map(\.id))) }
        // One that refers to many is searched for this one alone.
        let near: [Database.Relationship.Found] = try drafts.relationships(of: source, with: source.side.isToOne ? nil : target, inverse: inverse)
        guard let far else { return (isRelated: near.first?.other == target, ids: Set(near.map(\.id))) }
        return (isRelated: near.first != nil && near.first?.id == far.first?.id, ids: Set(near.map(\.id)).union(far.map(\.id)))
    }

    /// The values of `type` that `property` of each of `values` refers to, by the id of the value.
    private func fetch<Source: Identifiable, Target: Codable & Identifiable, Value>(_ type: Target.Type, of values: [Source], at property: (Source) -> Value) -> [Source.ID: [Target]] where Target.ID: Codable {
        guard !values.isEmpty else { return [:] }
        // As in `fetch(_:)` of one.
        saved
        var found: [Source.ID: [Target]] = [:]
        var ids: [Source.ID] = []
        var places: [Database.Relationship.Place] = []
        for value: Source in values {
            guard let place: Database.Relationship.Place = Database.Relationship.Scope.place(of: { () -> Value in property(value) })?.place else { found[value.id] = []; continue }
            ids.append(value.id)
            places.append(place)
        }
        guard !places.isEmpty else { return found }
        for (id, targets): (Source.ID, [Target]) in zip(ids, fetch(type, of: places)) { found[id] = targets }
        return found
    }

    /// The values of `type` that each of `sources`, one property of values, refers to, read from
    /// one snapshot, each value once however many refer to it.
    private func fetch<Target: Codable & Identifiable>(_ type: Target.Type, of sources: [Database.Relationship.Place]) -> [[Target]] where Target.ID: Codable {
        read { () throws -> [[Target]] in
            try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> [[Target]] in
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> [[Target]] in
                    let schema: Database.Schema = try update(type, drafts: &drafts)
                    let inverse: Database.Relationship.Side? = drafts.types.inverse(of: sources[0].side)
                    let targets: [[String]] = try sources.map { (source: Database.Relationship.Place) throws -> [String] in try drafts.targets(of: source, inverse: inverse) }
                    let scope: Database.Relationship.Scope? = schema.relationships.isEmpty ? nil : Database.Relationship.Scope(value: (type: schema.table, id: "", relationships: schema.relationships), isDecoding: true)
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
                    try Database.Relationship.Scope.$current.withValue(scope) { () throws -> Void in
                        try Self.forEachValue(of: type, ids: ids, in: schema.table, drafts: &drafts) { (_: Int, value: Target?) -> Void in values.append(value) }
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
}
