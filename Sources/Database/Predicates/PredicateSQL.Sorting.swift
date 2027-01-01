#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
import Versioning

// A sort by a value reached through relationships, such as `SortDescriptor(\.author?.name)`. A key path does not say what it goes through, so
// a placeholder of its type is asked: which relationships reading it names, and which value of the last one's JSON it returns.

extension SortDescriptor where Compared: Codable {
    /// As ``sql(on:)``, for a value reached through one or more ``Reference``s, or `nil` for any other. `query`, which sorts by it, then
    /// joins them. `types` are those the context knows, `Compared` among them.
    ///
    ///     // SortDescriptor(\Book.author?.name):
    ///     // (SELECT (coalesce(s0.ours, s0.theirs) ->> '$.name') FROM "Book.author shown" AS p0 CROSS JOIN "Author shown" AS s0 ON s0.id = row_key(p0.far)
    ///     //  WHERE p0.near = row_text(shown.id) LIMIT 1) COLLATE SWIFT ASC
    ///
    /// A value whose reference is empty sorts as `nil`, first. No index can hold this order, so every value is looked up.
    func sql(joining query: inout PredicateSQL, types: [String: Database.Schema]) -> String? {
        guard let keyPath, let (properties, path): PredicateSQL.Reached = PredicateSQL.reached(by: keyPath) else { return nil }
        var table: String = Database.tableName(for: Compared.self)
        var sources: [String] = []
        for (index, property): (Int, String) in properties.enumerated() {
            guard let declared: Database.Relationship.Properties.Value = types[table]?.relationships[property], types[declared.target] != nil else { return nil }
            let side: Database.Relationship.Side = (type: table, property: property, isToOne: declared.isToOne)
            sources.append("\(query.join(side, inverse: types.inverse(of: side))) AS p\(index)" + (index == 0 ? "" : " ON p\(index).near = p\(index - 1).far"))
            sources.append("\(PredicateSQL.shown(declared.target)) AS s\(index) ON s\(index).id = row_key(p\(index).far)")
            query.related.append((table: declared.target, columns: []))
            table = declared.target
        }
        let last: String = "s\(properties.count - 1)"
        return term(at: path, in: "coalesce(\(last).ours, \(last).theirs)").map { (term: (value: String, order: String)) -> String in
            "\(PredicateSQL.relatedTerm)\(term.value) FROM \(sources.joined(separator: " CROSS JOIN ")) WHERE p0.near = row_text(shown.id) LIMIT 1) \(term.order)"
        }
    }
}

extension PredicateSQL {
    /// How an `ORDER BY` term begins that is read through a relationship, which no index can hold.
    static let relatedTerm: String = "(SELECT "

    /// What a key path reads through relationships: the property of each, in order, and the path of its value in the JSON of the last one's.
    typealias Reached = (properties: [String], path: JSONRepresentation.Path)

    /// What each key path looked up so far reads. A placeholder costs more than many queries, and what it finds never changes.
    private static let reached: Mutex<[AnyKeyPath: Reached?]> = Mutex([:])

    /// What `keyPath` reads through relationships that each refer to one value, or `nil` when it goes through none, or through one that refers
    /// to many, or when it computes what it returns.
    fileprivate static func reached<Root: Codable>(by keyPath: PartialKeyPath<Root>) -> Reached? {
        if let known: Reached? = reached.withLock({ (reached: inout [AnyKeyPath: Reached?]) -> Reached?? in reached[keyPath] }) { return known }
        func path<Last: Decodable>(in last: Last.Type) -> JSONRepresentation.Path? {
            let reading: PartialKeyPath<Placeholder<Root, Last>> = \Placeholder<Root, Last>.[reading: keyPath]
            return JSONRepresentation.Path(keyPath: reading).flatMap { (path: JSONRepresentation.Path) -> JSONRepresentation.Path? in
                reads(reading, a: type(of: keyPath).valueType, at: path, of: last) ? path : nil
            }
        }
        var found: Reached? = nil
        if let read: [any Database.Relationship.Wrapper] = Placeholder<Root, Root>.read(through: keyPath)?.read, let last: any Decodable.Type = read.last.flatMap(target),
           let path: JSONRepresentation.Path = path(in: last) {
            found = (properties: read.compactMap(\.property), path: path)
        }
        reached.withLock { (reached: inout [AnyKeyPath: Reached?]) -> Void in reached[keyPath] = .some(found) }
        return found
    }

    /// The type `wrapper` refers to.
    private static func target(of wrapper: any Database.Relationship.Wrapper) -> (any Codable.Type)? {
        func target<Relationship: Database.Relationship.Wrapper>(_ wrapper: Relationship) -> (any Codable.Type)? { Relationship.Target.self as? any Codable.Type }
        return target(wrapper)
    }

    /// A value of `Last`, decoded from its JSON, that a placeholder of `Root` refers to. So a key path from it that goes on from `Root` has its
    /// path in the JSON of `Last`, which ``JSONRepresentation/Path/init(keyPath:)`` finds as it does any other.
    private struct Placeholder<Root: Codable, Last: Decodable>: Decodable {
        let last: Last

        init(from decoder: any Decoder) throws { last = try Last(from: decoder) }

        subscript(reading keyPath: PartialKeyPath<Root>) -> Any? {
            guard let (root, read): (Root, [any Database.Relationship.Wrapper]) = Self.read(through: keyPath), let wrapper: any Database.Relationship.Wrapper = read.last,
                  let property: String = wrapper.property else { return nil }
            wrapper.owner.included[property] = [last]
            return root[keyPath: keyPath]
        }

        /// A placeholder of `Root` that refers, through each relationship `keyPath` reads, to a placeholder of the next, with those relationships in
        /// order. Nil when they are not one after another, each to one value, or when an empty one does not make the whole `nil`, as where the
        /// key path computes something else instead.
        static func read(through keyPath: PartialKeyPath<Root>) -> (root: Root, read: [any Database.Relationship.Wrapper])? {
            guard let root: Root = try? Database.Relationship.declarations(of: Root.self).value else { return nil }
            func placeholders<Target: Codable>(of type: Target.Type) -> [Target]? { (try? Database.Relationship.declarations(of: type).value).map { (value: Target) -> [Target] in [value] } }
            var read: [any Database.Relationship.Wrapper] = []
            while true {
                let scope: Database.Relationship.Scope = Database.Relationship.Scope()
                let value: Any = Database.Relationship.Scope.$current.withValue(scope) { () -> Any in root[keyPath: keyPath] }
                // What the last one refers to led to no other.
                if scope.read.count == read.count { return read.isEmpty ? nil : (root: root, read: read) }
                let mirror: Mirror = Mirror(reflecting: value)
                guard scope.read.count == read.count + 1, let wrapper: any Database.Relationship.Wrapper = scope.read.last, type(of: wrapper).isToOne,
                      mirror.displayStyle == .optional, mirror.children.isEmpty,
                      let property: String = wrapper.property, let target: any Codable.Type = target(of: wrapper), let values: Any = placeholders(of: target) else { return nil }
                wrapper.owner.included[property] = values
                read.append(wrapper)
            }
        }
    }
}

// MARK: - Stored or computed

extension PredicateSQL {
    /// Whether each key path looked up so far reads a stored value as it is.
    private static let stored: Mutex<[AnyKeyPath: Bool]> = Mutex([:])

    /// Whether `keyPath` reads the value at `path` as it is, whatever it is.
    ///
    /// ``JSONRepresentation/Path/init(keyPath:)`` found `path` by one placeholder, in which `nickname ?? title` is the nickname, and
    /// `title.isEmpty ? "Untitled" : title` the title. A property Swift stores is told by its offset, which most are, and any other by more values.
    static func isStored<Root: Decodable>(_ keyPath: PartialKeyPath<Root>, at path: JSONRepresentation.Path) -> Bool {
        guard MemoryLayout<Root>.offset(of: keyPath) == nil else { return true }
        if let known: Bool = stored.withLock({ (stored: inout [AnyKeyPath: Bool]) -> Bool? in stored[keyPath] }) { return known }
        let isStored: Bool = reads(keyPath, a: type(of: keyPath).valueType, at: path, of: Root.self)
        stored.withLock { (stored: inout [AnyKeyPath: Bool]) -> Void in stored[keyPath] = isStored }
        return isStored
    }

    /// Whether `keyPath`, a property a predicate reads, computes what it reads from the one stored value it looks like, such as `title` for
    /// `title.isEmpty ? "Untitled" : title`. False for a stored one, and for one that looks like none, which is refused where it is used.
    static func isComputed(_ keyPath: AnyKeyPath) -> Bool {
        func isComputed<Root: Decodable>(in type: Root.Type) -> Bool {
            guard let keyPath: PartialKeyPath<Root> = keyPath as? PartialKeyPath<Root>, MemoryLayout<Root>.offset(of: keyPath) == nil,
                  let path: JSONRepresentation.Path = JSONRepresentation.Path(keyPath: keyPath) else { return false }
            return !isStored(keyPath, at: path)
        }
        return (type(of: keyPath).rootType as? any Decodable.Type).map { (type: any Decodable.Type) -> Bool in isComputed(in: type) } ?? false
    }

    /// Whether `keyPath` reads what is at `path` of a placeholder of `Stored`, whose JSON `Root` decodes, with each of a few values of `type`
    /// there, and with each other value beside it changed, which also tells a `Bool` computed from two. A change that it does not take tells
    /// nothing. Both sides are compared as they are encoded, so a nil that a type leaves out is one.
    private static func reads<Root: Decodable, Stored: Decodable>(_ keyPath: PartialKeyPath<Root>, a type: Any.Type, at path: JSONRepresentation.Path, of stored: Stored.Type) -> Bool {
        // Decoded as a known type is, so its relationships make nothing, and one that `keyPath` reads is noticed: a ``Placeholder`` is there to
        // be read through one.
        let scope: Database.Relationship.Scope? = Root.self == Stored.self ? Database.Relationship.Scope(isDecoding: true) : nil
        return Database.Relationship.Scope.$current.withValue(scope) { () -> Bool in
            guard let recorded = try? JSONSchema.placeholder(for: stored), let placeholder: any Encodable = recorded.value as? any Encodable, let tree: JSONRepresentation = try? JSONRepresentation(placeholder) else { return true }
            let isOptional: Bool = Swift.type(of: keyPath).valueType is any OptionalType.Type
            /// Nil when `edited` is no `Stored`.
            func isRead(in edited: JSONRepresentation) -> Bool? {
                guard let root: Root = try? edited.decode(), let whole: any Encodable = (root as? Stored ?? (try? edited.decode())) as? any Encodable, let whole: JSONRepresentation = try? JSONRepresentation(whole) else { return nil }
                // It can't be nil where the stored value is, and could stop the app: `nickname ?? title`, or `nickname!`.
                if whole[path] ?? .null == .null, !isOptional { return false }
                let read: JSONRepresentation = (root[keyPath: keyPath] as? any Encodable).flatMap { (value: any Encodable) -> JSONRepresentation? in try? JSONRepresentation(value) } ?? .null
                return read == whole[path] ?? .null && scope?.read.isEmpty != false
            }
            func edited(_ tree: JSONRepresentation, with value: JSONRepresentation, at path: JSONRepresentation.Path) -> JSONRepresentation {
                var tree: JSONRepresentation = tree
                tree[path] = value
                return tree
            }
            let others: [JSONRepresentation] = ([0, 1, -1, 1_000_000] as [Int64]).compactMap { (value: Int64) -> JSONRepresentation? in try? JSONRepresentation(value) } + [.string(""), .string("Other"), .bool(true), .bool(false), .null, .array([])]
            // Every other value, and what holds it, such as an address or a list, but for what holds this one.
            let places: Set<JSONRepresentation.Path> = Set((recorded.scalars.values + recorded.flags.map(\.path)).flatMap { (place: JSONRepresentation.Path) -> [JSONRepresentation.Path] in
                (1..<(place.count + 1)).map { (count: Int) -> JSONRepresentation.Path in JSONRepresentation.Path(place.prefix(count)) }
            }).filter { (place: JSONRepresentation.Path) -> Bool in !path.starts(with: place) }
            var trees: [JSONRepresentation] = [tree]
            for sample: JSONRepresentation in samples(of: unwrapped(type)) {
                let tree: JSONRepresentation = edited(tree, with: sample, at: path)
                guard let isRead: Bool = isRead(in: tree) else { continue }
                guard isRead else { return false }
                // Beside one other value of its own: an `isDone && !title.isEmpty` is false whatever the title, until it is done.
                if trees.count == 1, sample != .null, tree != trees[0] { trees.append(tree) }
            }
            return trees.allSatisfy { (tree: JSONRepresentation) -> Bool in
                places.allSatisfy { (place: JSONRepresentation.Path) -> Bool in
                    others.allSatisfy { (value: JSONRepresentation) -> Bool in isRead(in: edited(tree, with: value, at: place)) ?? true }
                }
            }
        }
    }

    /// Values of `type` that a property computed from one is likely to change, and nil.
    private static func samples(of type: Any.Type) -> [JSONRepresentation] {
        if type == Bool.self { return [.bool(true), .bool(false), .null] }
        // Sorted, cut short or without some, a list is another.
        if type is any RangeReplaceableCollection.Type, type != String.self { return [.array(["b", "a", "b"].map(JSONRepresentation.string)), .array([.number("2"), .number("1"), .number("2")]), .array([]), .null] }
        func cases(_ type: any (CaseIterable & Encodable).Type) -> [any Encodable] {
            func all<Value: CaseIterable & Encodable>(_ type: Value.Type) -> [any Encodable] { Array(type.allCases) }
            return all(type)
        }
        let values: [any Encodable]
        if type == String.self {
            values = ["", " Ab, c\nd 1é ", String(repeating: "Long ", count: 200)]
        } else if type == Date.self {
            values = [Date(timeIntervalSinceReferenceDate: 0), Date.distantPast, Date.distantFuture]
        } else if type == UUID.self {
            values = [UUID()]
        } else if type == Decimal.self || type is any BinaryFloatingPoint.Type {
            values = [0, -1.5, 1_000_000.25] as [Double]
        } else if let type: any (CaseIterable & Encodable).Type = type as? any (CaseIterable & Encodable).Type {
            values = cases(type)
        } else {
            values = [0, 1, -1, 100, 30_000, -2_000_000_000, 4_000_000_000] as [Int64]
        }
        return values.compactMap { (value: any Encodable) -> JSONRepresentation? in try? JSONRepresentation(value) } + [.null]
    }
}

// MARK: - Enums

extension PredicateSQL {
    /// The ``cases(of:)`` of each type asked for so far.
    private static let ranks: Mutex<[ObjectIdentifier: String?]> = Mutex([:])

    /// The place of each case of the enum `type` as its own `<` orders them, or nil for any other type:
    ///
    ///     // enum Priority: String, Comparable { case low, high }, whose `<` puts low first:
    ///     // WHEN 'low' THEN 0 WHEN 'high' THEN 1
    ///
    /// An index on it is of these very words, so one made before an update changed the order is never read again.
    static func cases(of type: Any.Type) -> String? {
        guard let type: any (CaseIterable & Comparable & RawRepresentable & Encodable).Type = type as? any (CaseIterable & Comparable & RawRepresentable & Encodable).Type else { return nil }
        let key: ObjectIdentifier = ObjectIdentifier(type)
        if let known: String? = ranks.withLock({ (ranks: inout [ObjectIdentifier: String?]) -> String?? in ranks[key] }) { return known }
        func cases<Value: CaseIterable & Comparable & Encodable>(_ type: Value.Type) -> String? {
            var terms: [String] = []
            var rank: Int = 0
            var last: Value? = nil
            for value: Value in type.allCases.sorted() {
                // Those of which neither is less share a place.
                if let last, last < value { rank += 1 }
                last = value
                guard let stored: String = literal(value) else { return nil }
                terms.append("WHEN \(stored) THEN \(rank)")
            }
            return terms.isEmpty ? nil : terms.joined(separator: " ")
        }
        let found: String? = cases(type)
        ranks.withLock { (ranks: inout [ObjectIdentifier: String?]) -> Void in ranks[key] = .some(found) }
        return found
    }

    /// `value` in SQL as `->>` reads it from its JSON, or nil when that is neither text nor an integer.
    private static func literal(_ value: some Encodable) -> String? {
        guard let json: Data = try? JSONEncoder().encode([value]) else { return nil }
        if let integer: Int64 = try? JSONDecoder().decode([Int64].self, from: json).first { return "\(integer)" }
        guard let text: String = try? JSONDecoder().decode([String].self, from: json).first, !text.utf8.contains(0) else { return nil }
        return "'\(text.replacingOccurrences(of: "'", with: "''"))'"
    }
}

// MARK: - Sorts Swift does

extension PredicateSQL {
    /// Whether each key path that Swift sorted by so far reads a relationship.
    private static let relating: Mutex<[AnyKeyPath: Bool]> = Mutex([:])

    /// Throws when Swift cannot sort values of `T` by `sort`, as one of them reads a relationship, whose values a fetched one comes without. In
    /// debug builds, says once for each such sort that it is slow.
    static func checkOrdering<T: Codable>(by sort: [SortDescriptor<T>]) throws {
        for keyPath: PartialKeyPath<T> in sort.compactMap(\.keyPath) {
            if let isRelating: Bool = relating.withLock({ (relating: inout [AnyKeyPath: Bool]) -> Bool? in relating[keyPath] }) {
                if isRelating { throw unordered(T.self) }
                continue
            }
            // One that reads a relationship only of some values is found as it sorts them.
            let placeholder: T? = try? Database.Relationship.declarations(of: T.self).value
            let isRelating: Bool = placeholder.map { (placeholder: T) -> Bool in (try? ordering(T.self) { () -> Any in placeholder[keyPath: keyPath] }) == nil } ?? false
            relating.withLock { (relating: inout [AnyKeyPath: Bool]) -> Void in relating[keyPath] = isRelating }
            if isRelating { throw unordered(T.self) }
        }
        #if DEBUG
        guard slow.withLock({ (slow: inout Set<[AnyHashable]>) -> Bool in slow.insert(sort).inserted }) else { return }
        let names: String = sort.map { (descriptor: SortDescriptor<T>) -> String in descriptor.keyPath.map { (keyPath: PartialKeyPath<T>) -> String in "\(keyPath)" } ?? "a value" }.joined(separator: ", ")
        FileHandle.standardError.write(Data("Database: \(T.self) is sorted in Swift, by \(names), so each such fetch reads every value its predicate selects. Sort by stored values to read only those it shows.\n".utf8))
        #endif
    }

    #if DEBUG
    /// The sorts said to be slow so far.
    private static let slow: Mutex<Set<[AnyHashable]>> = Mutex([])
    #endif

    /// Runs `body`, which compares values of `T`, and throws when that read a relationship. The drafts are held meanwhile, so one is only
    /// noticed, as while a value is decoded, and not looked up.
    static func ordering<T, Result>(_ type: T.Type, _ body: () -> Result) throws -> Result {
        let scope: Database.Relationship.Scope = Database.Relationship.Scope(isDecoding: true)
        let result: Result = Database.Relationship.Scope.$current.withValue(scope) { () -> Result in body() }
        guard scope.read.isEmpty else { throw unordered(type) }
        return result
    }

    private static func unordered(_ type: Any.Type) -> DatabaseError {
        DatabaseError(code: SQLITE_MISUSE, message: "A SortDescriptor<\(type)> computes a value from a relationship, or sorts by one along with a value that only Swift can order. Fetch including: the relationship, then sort what that returns.")
    }
}
