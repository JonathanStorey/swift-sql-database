import Foundation
import Synchronization
import Versioning

extension Database.Context {
    // MARK: Relationships

    /// The value `reference` refers to, as the app sees it through this context, or nil when it refers to none, and with it the values
    /// each of `properties` of that value refers to.
    ///
    ///     let author: Author? = context.fetch(book.author)
    ///     let writer: Author? = context.fetch(book.author, including: \.books)
    ///
    /// The property is named, not read, to learn which property of which value it is. A value not yet inserted or
    /// fetched refers to none. What `properties` include reads as ``fetch(_:id:including:)`` tells.
    ///
    /// It can go through others, each a `@Reference`, and none needs to be fetched first. It is nil when one of them refers to none:
    ///
    ///     let city: City? = context.fetch(note.author?.city)
    ///
    /// It takes the property itself, and traps when given anything made of it, or no `@Reference`. It also traps as that does, or when a copy of its
    /// value was inserted under another id: until each is fetched again, nothing tells the two apart.
    public func fetch<Target: Codable & Identifiable>(_ reference: @autoclosure () -> Target?, including properties: PartialKeyPath<Target>...) -> Target? where Target.ID: Codable {
        fetch(reference(), including: properties)
    }

    /// As ``fetch(_:including:)`` with the properties one by one, for a list of them kept elsewhere.
    public func fetch<Target: Codable & Identifiable>(_ reference: @autoclosure () -> Target?, including properties: [PartialKeyPath<Target>]) -> Target? where Target.ID: Codable {
        // Two at once, such as `book.author ?? book.editor`, are both read when only named, whatever the first refers to.
        assert({ () -> Bool in
            let scope: Database.Relationship.Scope = Database.Relationship.Scope()
            _ = scope.name(reference)
            return scope.read.count == 1 || scope.read[0].isRead
        }(), "The \(Target?.self) given reads several relationships. Name one, such as book.author.")
        let scope: Database.Relationship.Scope = Database.Relationship.Scope(reader: self)
        let value: Target? = scope.name(reference)
        if scope.isStopped, value == nil { return nil }
        guard let value, Swift.type(of: scope.read[scope.read.count - 1]).valueType == Target?.self, let last: Target = scope.last as? Target, last.id == value.id else {
            preconditionFailure(Database.Relationship.Scope.misuse(of: Target?.self))
        }
        include(properties, in: [value])
        return value
    }

    /// As ``include(_:in:isRegistered:drafts:)``, for values just fetched.
    private func include<T>(_ properties: [PartialKeyPath<T>], in holders: [T]) {
        guard !properties.isEmpty else { return }
        read { () throws -> Void in
            try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> Void in try include(properties, in: holders, isRegistered: true, drafts: &drafts) }
            }
        }
    }

    /// The values `references` refers to, as the app sees them through this context, in the order they were added, and with each the
    /// values each of `properties` of it refers to.
    ///
    ///     let tags: [Tag] = context.fetch(book.tags)
    ///     let shared: [Tag] = context.fetch(book.tags, including: \.books)
    ///
    /// It can go through a `@Reference`, or several, as that of one value can, and is empty when one of them refers to none:
    ///
    ///     let books: [Book] = context.fetch(note.author?.books)
    ///
    /// It takes the property itself, so filter or sort what it returns, or fetch the type with a predicate:
    ///
    ///     let short: [Tag] = context.fetch(book.tags).filter { $0.name.count < 5 }
    ///
    /// Given `book.tags.filter { … }` it traps, as do all that take a relationship. It also traps as ``fetch(_:including:)`` of one value does.
    public func fetch<Target: Codable & Identifiable>(_ references: @autoclosure () -> [Target]?, including properties: PartialKeyPath<Target>...) -> [Target] where Target.ID: Codable {
        fetch(references(), including: properties)
    }

    /// As ``fetch(_:including:)`` with the properties one by one, for a list of them kept elsewhere.
    public func fetch<Target: Codable & Identifiable>(_ references: @autoclosure () -> [Target]?, including properties: [PartialKeyPath<Target>]) -> [Target] where Target.ID: Codable {
        let values: [Target] = self.values(of: references)
        include(properties, in: values)
        return values
    }

    /// The values `references` refers to, read as `references` runs, which returns them as they are.
    private func values<Target>(of references: () -> [Target]?) -> [Target] {
        let scope: Database.Relationship.Scope = Database.Relationship.Scope(reader: self)
        let values: [Target]? = scope.name(references)
        if scope.isStopped, values?.isEmpty != false { return [] }
        guard let values, scope.isLast(values) else { preconditionFailure(Database.Relationship.Scope.misuse(of: [Target].self)) }
        return values
    }

    /// The value of `type` with `id`, as ``fetch(_:id:)`` finds it, and with it the values each of `properties` refers to.
    ///
    ///     let book: Book? = context.fetch(Book.self, id: id, including: \.author, \.tags)
    ///     let name: String? = book?.author?.name
    ///
    /// `book.author` and `book.tags` then read what ``fetch(_:including:)`` of each would return, decoded, all from one snapshot. A property left
    /// out still reads nil or empty, which does not mean that it refers to nothing.
    ///
    /// They are values, as `book` is: relating or editing one later does not change `book`, so fetch it again. They come without the
    /// values they refer to themselves: `book.author?.books` is empty, and `context.fetch(author.books)` reads those. Inserting `book`
    /// never inserts them.
    ///
    /// A view that calls it in its `body` updates, before any save, as the value or any it comes with is inserted or deleted here, and as
    /// one of `properties` comes to refer to others.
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
            register(Database.Relationship.End(type: Database.tableName(for: type), id: key))
            return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> T? in
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> T? in
                    // As in `fetch(_:id:)`. Nothing else holds it, as in `value(of:key:drafts:)`.
                    nonisolated(unsafe) let value: T? = try value(of: type, key: key, drafts: &drafts)
                    guard let holder: T = value, holder.id == id else { return nil }
                    try include(properties, in: [holder], isRegistered: true, drafts: &drafts)
                    return value
                }
            }
        }
    }

    /// The value of `type` with `id`, as ``fetch(_:id:)`` finds it, but live: each property that names a relationship reads the values it
    /// refers to now, through this context, each time it is read, and those values are live too.
    ///
    ///     let book: Book? = context.fetch(Book.self, live: id)
    ///     let books: [Book]? = book?.author?.books
    ///
    /// Only its relationships are: `book.title` stays as fetched. It is for a view, whose `body` fetches it anew each time, and is told
    /// of a change to each relationship it reads. A relationship reads nil or empty once the context is gone.
    package func fetch<T: Codable & Identifiable>(_ type: T.Type, live id: T.ID) -> T? where T.ID: Encodable {
        Database.Relationship.Scope.$current.withValue(Database.Relationship.Scope(live: self)) { () -> T? in fetch(type, id: id) }
    }

    /// The values `references` refers to now, such as those of `note.tags`, for a list whose rows each fetch their own. Whoever reads them
    /// is told as the list gets or loses one, as by ``fetchCount(_:)``, and not of an edit of one. Of anything made of a relationship by what
    /// its values hold, such as a filter, it is nil.
    package func fetch<Target: Codable & Identifiable>(listing references: () -> [Target]) -> [Target]? where Target.ID: Codable {
        let named: Database.Relationship.Scope = Database.Relationship.Scope()
        let none: [Target] = named.name(references)
        guard named.read.count == 1, named.isLast(none), let relationship: References<Target> = named.read[0] as? References<Target> else { return nil }
        // Run again on them, as the first few of none is none.
        return Database.Relationship.Scope(reading: values(of: relationship, isFollowed: false)).name(references)
    }

    /// The values `relationship` refers to now, live too when they `areLive`. Whoever reads now is told of an edit of any of them when it
    /// `isFollowed`, and otherwise only as there are more or fewer.
    func values<Relationship: Database.Relationship.Wrapper>(of relationship: Relationship, areLive: Bool = true, isFollowed: Bool = true) -> [Relationship.Target] {
        guard let place: Database.Relationship.Place = relationship.owner.place(at: relationship.property, isToOne: Relationship.isToOne)?.place else {
            return read { () throws -> [Relationship.Target] in
                // As in `fetch(_:including:)` of one value.
                count
                return []
            }
        }
        return values(at: place, areLive: areLive, isFollowed: isFollowed)
    }

    /// The values the property at `place` refers to now, as ``values(of:areLive:isFollowed:)`` reads them.
    private func values<Target: Identifiable>(at place: Database.Relationship.Place, areLive: Bool = true, isFollowed: Bool = true) -> [Target] where Target.ID: Codable {
        // The wrappers do not require it of `Target`, as ``Reference`` tells.
        guard let type: any Codable.Type = Target.self as? any Codable.Type else {
            preconditionFailure("\(Target.self) is isolated to an actor this is not running on, so it cannot be read here.")
        }
        return read { () throws -> [Target] in
            register(Database.Relationship.End(type: place.side.type, id: place.id))
            if !isFollowed { count }
            return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> [Target] in
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> [Target] in
                    // Nothing else holds them, as in `value(of:key:drafts:)`.
                    nonisolated(unsafe) var found: [Target] = []
                    try Database.Relationship.Scope.$current.withValue(areLive ? Database.Relationship.Scope(live: self) : nil) { () throws -> Void in
                        found = try values(of: type, as: Target.self, at: [place], isRegistered: isFollowed, drafts: &drafts)[0]
                    }
                    return found
                }
            }
        }
    }

    /// The value the `@Reference` at `place` refers to now, live as ``fetch(_:live:)`` returns one. Whoever reads now is told of an edit of it
    /// when it `isFollowed`, and otherwise only as there is another or none.
    package func fetch<Target: Codable & Identifiable>(at place: Database.Relationship.Place, isFollowed: Bool = true) -> Target? where Target.ID: Codable {
        let values: [Target] = values(at: place, isFollowed: isFollowed)
        return values.first
    }

    /// Reads the values each of `properties` of each of `holders` refers to, for the property to read from then on. Those of one property are
    /// read together, each once however many refer to it. With `isRegistered`, whoever reads now is told of an edit of any of them.
    func include<T>(_ properties: [PartialKeyPath<T>], in holders: [T], isRegistered: Bool = false, drafts: inout Database.Connection) throws {
        guard !holders.isEmpty else { return }
        for property: PartialKeyPath<T> in properties {
            // Named as in `Scope.place(of:)`, all in one scope.
            let scope: Database.Relationship.Scope = Database.Relationship.Scope()
            Database.Relationship.Scope.$current.withValue(scope) { () -> Void in for holder: T in holders { _ = holder[keyPath: property] } }
            func include<Relationship: Database.Relationship.Wrapper>(_ relationship: Relationship) throws {
                // One that goes on through the relationship, such as `\.author?.name`, reads it too.
                precondition(scope.read.count == holders.count && Swift.type(of: property).valueType == Relationship.valueType, "\(property) is not a @Reference or @References property. Name one, such as \\.author.")
                // The wrappers do not require it of `Target`, as ``Reference`` tells.
                guard let type: any Codable.Type = Relationship.Target.self as? any Codable.Type else {
                    preconditionFailure("\(Relationship.Target.self) is isolated to an actor this is not running on, so it cannot be fetched here.")
                }
                guard let name: String = relationship.property else { return }
                let places: [Database.Relationship.Place] = scope.read.compactMap { (relationship: any Database.Relationship.Wrapper) -> Database.Relationship.Place? in relationship.owner.place(at: name, isToOne: Relationship.isToOne)?.place }
                let found: [[Relationship.Target]] = try values(of: type, as: Relationship.Target.self, at: places, isRegistered: isRegistered, drafts: &drafts)
                for index: Int in found.indices { scope.read[index].owner.included[name] = found[index] }
            }
            guard let relationship: any Database.Relationship.Wrapper = scope.read.first else {
                preconditionFailure("\(property) is not a @Reference or @References property. Name one, such as \\.author.")
            }
            try include(relationship)
        }
    }

    /// How many values `references` refers to, without decoding them.
    ///
    ///     let count: Int = context.fetchCount(book.tags)
    ///
    /// It traps as ``fetch(_:including:)`` does.
    public func fetchCount<Target: Codable & Identifiable>(_ references: @autoclosure () -> [Target]) -> Int where Target.ID: Codable {
        read { () throws -> Int in
            count
            guard let place: Database.Relationship.Place = Database.Relationship.Scope.place(of: references, sample: nil)?.place else { return 0 }
            assert(first(at: place).map { (sample: Target) -> Bool in Database.Relationship.Scope.isItself(references, of: sample) } ?? true, Database.Relationship.Scope.misuse(of: [Target].self))
            return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Int in
                try drafts.snapshot { (drafts: inout Database.Connection) throws -> Int in
                    let schema: Database.Schema = try update(Target.self, hidesUnreadable: true, drafts: &drafts)
                    let inverse: Database.Relationship.Side? = drafts.types.inverse(of: place.side)
                    return try Self.count(of: place, inverse: inverse, in: schema.table, drafts: &drafts)
                }
            }
        }
    }

    /// The first value a property that refers to many refers to, without telling whoever reads now of its edits.
    private func first<Target: Codable & Identifiable>(at place: Database.Relationship.Place) -> Target? {
        read { () throws -> Target? in
            try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> sending Target? in
                _ = drafts.types[Target.self]
                guard let id: String = try drafts.targets(of: place, inverse: drafts.types.inverse(of: place.side)).first else { return nil }
                // Nothing else holds it, as in `value(of:key:drafts:)`.
                nonisolated(unsafe) let value: Target? = try value(of: Target.self, key: id, drafts: &drafts)
                return value
            }
        }
    }

    /// Makes `reference` refer to `target`, in place of any value it refers to now, as a draft until ``save(isolation:)``.
    ///
    ///     context.insert(ann, into: book.author)
    ///
    /// When `target` has a property that is the other side, it refers back from then on, and when that is a `@Reference`, no
    /// longer to any other value.
    ///
    /// `target` is inserted too, as ``insert(_:)`` inserts it: the last version given is the one kept, and an older copy undoes
    /// a later edit. One the context already shows as it is given makes no draft. The value `reference` belongs to never changes.
    ///
    /// It traps as ``insert(_:)`` and ``fetch(_:including:)`` do, and when the value `reference` belongs to was not inserted or fetched first.
    public func insert<Target: Codable & Identifiable>(_ target: Target, into reference: @autoclosure () -> Target?) where Target.ID: Codable {
        relate([target], at: Database.Relationship.Scope.place(of: reference, sample: target))
    }

    /// Adds `target` to the values `references` refers to, after the others, as a draft until ``save(isolation:)``. One it refers to
    /// already keeps its place.
    ///
    ///     context.insert(fiction, into: book.tags)
    ///
    /// Otherwise as ``insert(_:into:)`` into a `@Reference`: `target` refers back, and is inserted as given.
    public func insert<Target: Codable & Identifiable>(_ target: Target, into references: @autoclosure () -> [Target]) where Target.ID: Codable {
        relate([target], at: Database.Relationship.Scope.place(of: references, sample: target))
    }

    /// Adds each of `targets` to the values `references` refers to, in order and after the others, as a draft until ``save(isolation:)``.
    ///
    ///     context.insert([fiction, classic], into: book.tags)
    ///
    /// Otherwise as ``insert(_:into:)`` of each, but all are written together. Of several with one id, the first
    /// gives the place and the last the value.
    public func insert<Target: Codable & Identifiable>(_ targets: [Target], into references: @autoclosure () -> [Target]) where Target.ID: Codable {
        relate(targets, at: Database.Relationship.Scope.place(of: references, sample: targets.first))
    }

    /// Makes `reference` refer to nothing, as a draft until ``save(isolation:)``, if it refers to `target` now. Neither value is
    /// deleted, unless a ``DeleteRule/deleteOrphans`` finds one that nothing refers to any more.
    ///
    ///     context.remove(ann, from: book.author)
    public func remove<Target: Codable & Identifiable>(_ target: Target, from reference: @autoclosure () -> Target?) where Target.ID: Codable {
        unrelate([target], at: Database.Relationship.Scope.place(of: reference, sample: target))
    }

    /// Takes `target` out of the values `references` refers to, as a draft until ``save(isolation:)``, if it is one now. Neither value
    /// is deleted, unless a ``DeleteRule/deleteOrphans`` finds one that nothing refers to any more.
    ///
    ///     context.remove(fiction, from: book.tags)
    public func remove<Target: Codable & Identifiable>(_ target: Target, from references: @autoclosure () -> [Target]) where Target.ID: Codable {
        unrelate([target], at: Database.Relationship.Scope.place(of: references, sample: target))
    }

    /// Takes each of `targets` out of the values `references` refers to, as a draft until ``save(isolation:)``, if it is one now.
    ///
    ///     context.remove([fiction, classic], from: book.tags)
    ///
    /// Otherwise as ``remove(_:from:)`` of each, but all are written together.
    public func remove<Target: Codable & Identifiable>(_ targets: [Target], from references: @autoclosure () -> [Target]) where Target.ID: Codable {
        unrelate(targets, at: Database.Relationship.Scope.place(of: references, sample: targets.first))
    }

    /// Makes `references` refer to no values, as a draft until ``save(isolation:)``. None of them is deleted, unless
    /// a ``DeleteRule/deleteOrphans`` finds one that nothing refers to any more.
    ///
    ///     context.removeAll(from: book.tags)
    public func removeAll<Target: Codable & Identifiable>(from references: @autoclosure () -> [Target]) where Target.ID: Codable {
        // Only named, `Array(book.tags.prefix(1))` is the same as all of them, and would remove them all.
        let sample: Target? = values(of: references).first
        unrelate(nil as [Target]?, at: Database.Relationship.Scope.place(of: references, sample: sample))
    }

    /// Makes the `@Reference` at `place` refer to `target`, inserted as given, or to nothing when it is nil. It does nothing for a value the
    /// context does not have, never inserted or deleted since.
    package func insert<Target: Codable & Identifiable>(_ target: Target?, at place: Database.Relationship.Place) where Target.ID: Codable {
        let holder: (isHere: Bool, relationships: Database.Relationship.Properties) = read { () throws -> (isHere: Bool, relationships: Database.Relationship.Properties) in
            try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> (isHere: Bool, relationships: Database.Relationship.Properties) in
                (isHere: try drafts.hasValue(id: place.id, in: place.side.type) ?? drafts.hasValue(id: place.id, in: place.side.type, of: "container") ?? false,
                 relationships: drafts.types[place.side.type]?.relationships ?? [:])
            }
        }
        guard holder.isHere else { return }
        if let target { relate([target], at: (place: place, relationships: holder.relationships)) } else { unrelate(nil as [Target]?, at: (place: place, relationships: holder.relationships)) }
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
        let holder: Database.Relationship.End = Database.Relationship.End(type: place.side.type, id: place.id)
        edit { (drafts: inout Database.Connection) throws -> (values: [Database.Relationship.End], isCounted: Bool) in
            var isCounted: Bool = false
            // One transaction for all it reads and writes, which costs as much as several reads. Nothing throws once it writes, as
            // `snapshot(_:)` asks.
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> Void in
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
                isCounted = !ended.isEmpty || !made.isEmpty
                for (id, ours): Encoded in changed where Self.insert(ours: ours, id: id, using: schema, drafts: &drafts) { isCounted = true }
                try Self.endRelationships(ended, declaredBy: relationships, drafts: &drafts)
                for (id, ours): (UUID, Data) in made { Self.insert(ours: ours, id: id.text, as: Database.Relationship.self, drafts: &drafts) }
                // The app keeps them all, whatever let go of one before.
                drafts.released.subtract(others + [holder])
            }
            // Every relationship that began or ended has `holder` or one of `others` at one end, and whoever reads the other end with it
            // registered both.
            return (values: others + [holder], isCounted: isCounted)
        }
    }

    /// Ends the relationships of the value and property at `source` to `targets`, or to all it
    /// refers to when nil, as ``remove(_:from:)`` does. It is nil for a value no context knows, which refers to none.
    private func unrelate<Target: Codable & Identifiable>(_ targets: [Target]?, at source: (place: Database.Relationship.Place, relationships: Database.Relationship.Properties)?) where Target.ID: Codable {
        precondition(container.isOpen, "The database is closed.")
        guard let (place, relationships): (Database.Relationship.Place, Database.Relationship.Properties) = source else { return }
        let ids: [String]? = targets?.map { (target: Target) -> String in Database.Row.ID(key: target.id, of: Target.self) }
        edit { (drafts: inout Database.Connection) throws -> (values: [Database.Relationship.End], isCounted: Bool) in
            var ended: Set<UUID> = []
            // One transaction, as in `relate(_:at:)`.
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> Void in
                _ = drafts.types[Target.self]
                let inverse: Database.Relationship.Side? = drafts.types.inverse(of: place.side)
                for id: String in try ids ?? drafts.targets(of: place, inverse: inverse) {
                    let found: (isRelated: Bool, ids: Set<UUID>) = try Self.relationships(of: place, to: id, inverse: inverse, drafts: &drafts)
                    if found.isRelated { ended.formUnion(found.ids) }
                }
                try Self.endRelationships(ended, declaredBy: relationships, drafts: &drafts)
            }
            // Enough, as in `relate(_:at:)`.
            return ended.isEmpty ? (values: [], isCounted: false) : (values: [Database.Relationship.End(type: place.side.type, id: place.id)], isCounted: true)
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
    /// own rules, and every relationship of any of them. What a `.deleteOrphans` property lets go of waits for the save. Returns the values
    /// deleted, `end` first.
    @discardableResult
    static func delete(_ end: Database.Relationship.End, drafts: inout Database.Connection) throws -> [Database.Relationship.End] {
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
        return gone
    }

    /// Drafts the deletion of each value a `.deleteOrphans` property let go of that nothing refers to, and then of each that only
    /// those kept, as a save starts. Returns the values deleted.
    static func deleteOrphans(drafts: inout Database.Connection) throws -> [Database.Relationship.End] {
        guard !drafts.released.isEmpty else { return [] }
        return try drafts.snapshot { (drafts: inout Database.Connection) throws -> [Database.Relationship.End] in
            var deleted: [Database.Relationship.End] = []
            var orphans: [Database.Relationship.End]
            repeat {
                orphans = try drafts.released.filter { (end: Database.Relationship.End) throws -> Bool in try !drafts.isReferred(to: end) }
                drafts.released.subtract(orphans)
                for orphan: Database.Relationship.End in orphans where try isDeletable(orphan, drafts: &drafts) { deleted += try delete(orphan, drafts: &drafts) }
            } while !orphans.isEmpty
            return deleted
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

    /// The values that each of `sources`, one property of values, refers to, each read once however many refer to it. They are decoded as
    /// `type`, which is `Target` where the compiler does not know that to be `Codable`. `isRegistered` is as in
    /// `include(_:in:isRegistered:drafts:)`.
    private func values<Stored: Codable, Target: Identifiable>(
        of type: Stored.Type, as target: Target.Type, at sources: [Database.Relationship.Place], isRegistered: Bool = false, drafts: inout Database.Connection
    ) throws -> [[Target]] where Target.ID: Encodable {
        // It brings the type of the value holding it, when that refers back.
        let schema: Database.Schema = drafts.types[type]
        let inverse: Database.Relationship.Side? = drafts.types.inverse(of: sources[0].side)
        let register: (String) -> Void = { (id: String) -> Void in if isRegistered { self.register(Database.Relationship.End(type: schema.table, id: id)) } }
        let targets: [[String]] = try sources.map { (source: Database.Relationship.Place) throws -> [String] in try drafts.targets(of: source, inverse: inverse, forEachLost: register) }
        var ids: [String] = targets[0]
        if targets.count > 1 {
            var seen: Set<String> = []
            ids = targets.joined().filter { (id: String) -> Bool in seen.insert(id).inserted }
        }
        // One that shows no value may get one.
        ids.forEach(register)
        var values: [Target] = []
        values.reserveCapacity(ids.count)
        // Where the value of each id is in `values`, asked only for several sources.
        var places: [String: Int] = [:]
        /// Keeps the value read for `id`, unless it is another record's, whose id is not the row's.
        func keep(_ value: Stored?, id: String) {
            guard let value, let target: Target = value as? Target, (try? Database.Row.ID(id: target.id)) == id else { return }
            if targets.count > 1 { places[id] = values.count }
            values.append(target)
        }
        if ids.count <= 4 {
            // So few are read sooner one by one, which settles only them.
            for id: String in ids { try keep(value(of: type, key: id, drafts: &drafts), id: id) }
        } else {
            _ = try update(type, drafts: &drafts)
            let scope: Database.Relationship.Scope? = schema.relationships.isEmpty ? nil : Database.Relationship.Scope(value: (type: schema.table, id: "", relationships: schema.relationships), isDecoding: true)
            try Database.Relationship.Scope.$current.withValue(scope) { () throws -> Void in
                try Self.forEachValue(of: type, ids: ids, in: schema.table, drafts: &drafts) { (index: Int, value: Stored?) -> Void in keep(value, id: ids[index]) }
            }
        }
        guard targets.count > 1 else { return [values] }
        return targets.map { (ids: [String]) -> [Target] in
            // Loops, as the app runs this unspecialized, where `compactMap` and `zip` cost more than reading a value.
            var found: [Target] = []
            for id: String in ids { if let place: Int = places[id] { found.append(values[place]) } }
            return found
        }
    }
}
