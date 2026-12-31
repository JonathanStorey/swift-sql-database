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
            JSONRepresentation.Path(keyPath: \Placeholder<Root, Last>.[reading: keyPath])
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
