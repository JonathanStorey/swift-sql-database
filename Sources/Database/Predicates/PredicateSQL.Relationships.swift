import Foundation
import Synchronization
import Versioning

extension PredicateSQL {
    /// The name a query gives the rows a context shows of `table`: its drafts, then what was settled, then the container's. No table
    /// has a space in its name.
    ///
    ///     // "Tag shown"
    static func shown(_ table: String) -> String { "\"\(table) shown\"" }

    /// What a relationship is read for: whether a value it refers to meets a test, a value read from the one it refers to, how many
    /// it refers to, or whether so many as the SQL says, such as `> ?1`, which none must not be.
    enum Purpose { case test, value, count, counts(String) }

    /// What ``holding(_:as:for:unwrapping:where:)`` writes for each related value, given the SQL of its id: the tests it must meet
    /// or, for ``Purpose/value``, the one value read.
    typealias RelatedTest = (inout PredicateSQL, String) throws -> [String]

    /// What a key path from a whole value reads: a relationship, by its type's table and its property, the value's id, or anything else.
    private enum Kind { case relationship(table: String, property: String), id, other }

    /// What each key path looked up so far reads. Each lookup of a relationship makes a placeholder, which costs more than many
    /// queries, and what it finds never changes.
    private static let kinds: Mutex<[AnyKeyPath: Kind]> = Mutex([:])

    /// What `read` reads of a whole value, whose row's id the SQL `id` is, or nil when it reads from anything else.
    private func kind(of read: Read) throws -> (kind: Kind, id: String, level: Int)? {
        guard let scope: Scope = scopes[read.variable], let id: String = scope.id else { return nil }
        if let known: Kind = Self.kinds.withLock({ (kinds: inout [AnyKeyPath: Kind]) -> Kind? in kinds[read.keyPath] }) { return (known, id, scope.level) }
        func find<T: Codable>(in type: T.Type) throws -> Kind {
            guard let keyPath: PartialKeyPath<T> = read.keyPath as? PartialKeyPath<T> else { return .other }
            let value: Any.Type = Swift.type(of: keyPath).valueType
            if let type = type as? any Identifiable.Type, let path: JSONRepresentation.Path = JSONRepresentation.Path(keyPath: keyPath), !path.isEmpty, path == Self.idPath(of: type) { return .id }
            guard Self.unwrapped(value) is any Identifiable.Type || value is any IdentifiableArray.Type else { return .other }
            // Reading the property of a placeholder names it, as an autoclosure given to a context does.
            let placeholder: T = try Database.Relationship.declarations(of: type).value
            let reading: Database.Relationship.Scope = Database.Relationship.Scope()
            _ = Database.Relationship.Scope.$current.withValue(reading) { () -> Any in placeholder[keyPath: keyPath] }
            // The `first` of many reads the property too.
            guard reading.read.count == 1, let property: String = reading.read[0].property, Swift.type(of: reading.read[0]).isToOne == value is any OptionalType.Type else { return .other }
            return .relationship(table: Database.tableName(for: type), property: property)
        }
        let kind: Kind = try (type(of: read.keyPath).rootType as? any Codable.Type).map { (root: any Codable.Type) throws -> Kind in try find(in: root) } ?? .other
        Self.kinds.withLock { (kinds: inout [AnyKeyPath: Kind]) -> Void in kinds[read.keyPath] = kind }
        return (kind, id, scope.level)
    }

    /// The relationship `read` reads, as the context's `types` tell of it, or nil when it reads something else.
    func relation(_ read: Read) throws -> Relation? {
        guard let (kind, id, level): (Kind, String, Int) = try kind(of: read), case .relationship(let table, let property) = kind,
              let declared: Database.Relationship.Properties.Value = types[table]?.relationships[property] else { return nil }
        guard types[declared.target] != nil else { throw unsupported(because: "reads \(table).\(property), and \(declared.target) cannot be stored") }
        let side: Database.Relationship.Side = (type: table, property: property, isToOne: declared.isToOne)
        return (side: side, inverse: types.inverse(of: side), target: declared.target, id: id, level: level)
    }

    /// Whether a value `expression` refers to meets `test`, which reads it as `variable`, for a relationship's property or one
    /// reached through others, such as `$0.author?.publisher`. For another `purpose`, the value `test` writes, or how many
    /// there are that meet it. Nil when `expression` reads no relationship.
    ///
    ///     // $0.author?.name == "Ann":
    ///     // found0: SELECT row_text(r0.id) AS id FROM "Author shown" AS r0 WHERE (coalesce(r0.ours, r0.theirs) ->> '$.name') IS ?1 COLLATE SWIFT
    ///     // shown.id IN (SELECT row_key(l0."source.id") FROM "Database.Relationship shown" AS l0 WHERE … AND l0."target.id" IN (SELECT id FROM found0))
    ///
    /// The values that meet a test are found once, then those that refer to them, both through an index. Only a test that also
    /// reads the value the relationship is of runs for each value, over its own relationships.
    ///
    /// It selects as ``Database/Connection/targets(of:inverse:)`` does: relationships made from either side count, only the newest
    /// where a side refers to one value, and one whose value has not arrived does not.
    ///
    /// `unwrapping` gives `variable` an optional that is no relationship, when one is reached through a relationship.
    mutating func holding(
        _ expression: Any, as variable: PredicateExpressions.VariableID?, for purpose: Purpose = .test,
        unwrapping: (inout PredicateSQL, Any) -> Bool = { (_: inout PredicateSQL, _: Any) -> Bool in false }, where test: RelatedTest
    ) throws -> String? {
        let expression: any SQLExpression = try part(expression)
        if expression.isChain {
            return try expression.holding(in: &self, for: purpose) { (query: inout PredicateSQL, inner: any SQLExpression, id: String) throws -> [String] in
                if let held: String = try query.holding(inner, as: variable, for: purpose, unwrapping: unwrapping, where: test) { return [held] }
                guard unwrapping(&query, inner) else { throw query.unsupported(inner) }
                return try test(&query, id)
            }
        }
        guard let read = expression.read(in: &self), let relation: Relation = try relation(read) else { return nil }
        let link: String = "l\(depth)"
        let related: String = "r\(depth)"
        depth += 1
        defer { depth -= 1 }
        let level: Int = depth

        // The test is written as a query of its own, whose columns are the related value's.
        let outside = (variable: self.variable, equalities: equalities, orderings: orderings, values: values, isRelated: isRelated, reach: reach)
        self.variable = variable
        equalities = []
        orderings = []
        values = [:]
        isRelated = true
        reach = .max
        /// The path of what `keyPath` reads in the JSON of a value of its root type.
        func path(_ keyPath: AnyKeyPath) -> JSONRepresentation.Path? {
            func path<Root: Decodable>(in type: Root.Type) -> JSONRepresentation.Path? { (keyPath as? PartialKeyPath<Root>).flatMap { (keyPath: PartialKeyPath<Root>) -> JSONRepresentation.Path? in JSONRepresentation.Path(keyPath: keyPath) } }
            return (type(of: keyPath).rootType as? any Decodable.Type).flatMap { (root: any Decodable.Type) -> JSONRepresentation.Path? in path(in: root) }
        }
        if let variable {
            scopes[variable] = Scope(path: path, prefix: [], document: "coalesce(\(related).ours, \(related).theirs)", id: "\(related).id", level: level)
        }
        let written: [String] = try withoutUnwrapping { (query: inout PredicateSQL) throws -> [String] in try test(&query, "\(related).id") }
        self.related.append((table: relation.target, columns: equalities + orderings.prefix(1)))
        let isOwn: Bool = reach >= level
        (self.variable, equalities, orderings, values, isRelated) = (outside.variable, outside.equalities, outside.orderings, outside.values, outside.isRelated)
        reach = min(outside.reach, isOwn ? .max : reach, relation.level)

        let shown: String = Self.shown(relation.target)
        let links: String = Self.shown(Database.Relationship.table)
        let met: String = written.isEmpty ? "" : " AND " + written.joined(separator: " AND ")
        /// The ends of a relationship as this property reads it, from the value it is of, near, to the one it refers to, far, and the
        /// side that is its source: the property itself, then the other side.
        typealias Ends = (near: String, far: String, source: Database.Relationship.Side)
        let ends: [Ends] = [("source", "target", relation.side)] + (relation.inverse.map { (inverse: Database.Relationship.Side) -> [Ends] in [("target", "source", inverse)] } ?? [])
        /// What makes the row `name`, searched for by its `end`, a relationship of this property that counts: of those of a side that
        /// refers to one value, only the newest does.
        func tests(_ name: String, _ ends: Ends, by end: String, isNewest: Bool = true) -> String {
            /// The type of the target tells nothing the property does not, and only the index that finds relationships by their target
            /// holds it.
            func isOfProperty(_ name: String, by end: String) -> String {
                #"\#(name).property = '\#(ends.source.property)' AND \#(name)."source.type" = '\#(ends.source.type)'"#
                    + (end == "target" ? #" AND \#(name)."target.type" = '\#(ends.near == "target" ? relation.side.type : relation.target)'"# : "")
            }
            var tests: String = isOfProperty(name, by: end)
            for end: String in isNewest ? [relation.side.isToOne ? ends.near : nil, relation.inverse?.isToOne == true ? ends.far : nil].compactMap({ $0 }) : [] {
                tests += #" AND NOT EXISTS (SELECT 1 FROM \#(links) AS rival WHERE rival."\#(end).id" = \#(name)."\#(end).id" AND \#(isOfProperty("rival", by: end)) AND (rival.added, rival.id) > (\#(name).added, \#(name).id))"#
            }
            return tests
        }
        /// What reads `selected` of each value this one refers to.
        func each(_ selected: String) -> [String] {
            ends.map { (ends: Ends) -> String in
                #"SELECT \#(selected) FROM \#(links) AS \#(link) CROSS JOIN \#(shown) AS \#(related) ON \#(related).id = row_key(\#(link)."\#(ends.far).id") WHERE "#
                    + tests(link, ends, by: ends.near) + #" AND \#(link)."\#(ends.near).id" = row_text(\#(relation.id))"#
            }
        }
        // A pair related from both sides is one.
        func count() -> String { "(SELECT count(*) FROM (\(each("\(related).id").joined(separator: " UNION "))))" }
        let tested: String
        switch purpose {
        case .value: return "(\(each(written[0]).joined(separator: " UNION ALL ")) LIMIT 1)"
        case .count: return count()
        case .counts(let test): tested = "(\(count()) \(test))"
        case .test: tested = "EXISTS (\(each("1").map { (query: String) -> String in query + met }.joined(separator: " UNION ALL ")))"
        }
        guard isOwn else { return tested }

        // Every value that meets the test, from the values found.
        let found: String = "(SELECT id FROM found\(self.found.count))"
        self.found.append("SELECT row_text(\(related).id) AS id FROM \(shown) AS \(related)" + (written.isEmpty ? "" : " WHERE " + written.joined(separator: " AND ")))
        let list: String
        var isWhole: Bool = true
        if case .counts(let test) = purpose {
            let pairs: [String] = ends.map { (ends: Ends) -> String in
                #"SELECT \#(link)."\#(ends.near).id" AS near, \#(link)."\#(ends.far).id" AS far FROM \#(links) AS \#(link) WHERE \#(tests(link, ends, by: ends.near)) AND \#(link)."\#(ends.far).id" IN \#(found)"#
            }
            list = "SELECT row_key(near) FROM (\(pairs.joined(separator: " UNION ALL "))) GROUP BY near HAVING count(DISTINCT far) \(test)"
        } else if written.isEmpty, relation.side.isToOne, relation.inverse?.isToOne != true {
            // Every relationship of the property is read, so those of a value are read together, and only where there are more than
            // one is the newest looked for.
            list = ends.map { (ends: Ends) -> String in
                let one: String = #"max(\#(link)."\#(ends.far).id") IN \#(found)"#
                let newest: String = #"EXISTS (SELECT 1 FROM \#(links) AS many WHERE many."\#(ends.near).id" = \#(link)."\#(ends.near).id" AND \#(tests("many", ends, by: ends.near)) AND many."\#(ends.far).id" IN \#(found))"#
                return #"SELECT row_key(\#(link)."\#(ends.near).id") FROM \#(links) AS \#(link) WHERE \#(tests(link, ends, by: ends.near, isNewest: false)) GROUP BY \#(link)."\#(ends.near).id" HAVING CASE count(*) WHEN 1 THEN \#(one) ELSE \#(newest) END"#
            }.joined(separator: " UNION ALL ")
        } else {
            isWhole = written.isEmpty
            list = ends.map { (ends: Ends) -> String in
                #"SELECT row_key(\#(link)."\#(ends.near).id") FROM \#(links) AS \#(link) WHERE \#(tests(link, ends, by: ends.far)) AND \#(link)."\#(ends.far).id" IN \#(found)"#
            }.joined(separator: " UNION ALL ")
        }
        let listed: String = "(\(relation.id) IN (\(list)))"
        if relation.level == 0 { choices.append((listed: listed, list: list, tested: tested, isWhole: isWhole)) }
        return listed
    }

    /// Whether `side` equals `other`, a constant, when `side` reads through a relationship, or is a related value or its id. Nil
    /// for any other two.
    ///
    /// Two whole values are equal here when their ids are, as a relationship refers to a value and not to a version of it.
    mutating func relatedEquality(_ side: any SQLExpression, _ constant: any SQLExpression, of type: Any.Type) throws -> String? {
        if let read = side.read(in: &self) {
            guard let (kind, id, level): (Kind, String, Int) = try kind(of: read) else { return nil }
            switch kind {
            case .other:
                // The predicate's own value is compared whole.
                guard level > 0, let key: Database.Row.ID = constant.id, scopes[read.variable]?.path(read.keyPath)?.isEmpty == true else { return nil }
                return try matches(id, key, read: read)
            case .id:
                // A row is found by the bytes of its id, where `String`'s `==` can match others.
                guard let json: JSONRepresentation = constant.constant?.json, Self.isKey(json) else { return nil }
                return try matches(id, Database.Row.ID(id: json), read: read)
            case .relationship:
                if constant.constant?.json == .null { return try holding(side, as: nil) { (_: inout PredicateSQL, _: String) -> [String] in [] }.map { (held: String) -> String in "(NOT \(held))" } }
                guard let key: Database.Row.ID = constant.id else { throw unsupported(because: "compares a relationship with a \(type) that has no id") }
                return try holding(side, as: nil) { (query: inout PredicateSQL, id: String) throws -> [String] in try [query.matches(id, key)] }
            }
        }
        if let (base, fallback): (any SQLExpression, any SQLExpression) = side.coalesced, base.isChain, let fallback: JSONRepresentation = fallback.constant?.json, let json: JSONRepresentation = constant.constant?.json {
            // As in an ordering: see ``PredicateExpressions/Comparison``.
            let isMet: Bool = fallback == json
            return try base.holding(in: &self, for: .test) { (query: inout PredicateSQL, inner: any SQLExpression, _: String) throws -> [String] in
                isMet ? [try query.equality(inner, constant, of: type, isEqual: false), "\(try inner.sql(in: &query)) IS NOT NULL"] : try query.relatedTest(inner, equals: constant, of: type)
            }.map { (held: String) -> String in isMet ? "(NOT \(held))" : held }
        }
        guard side.isChain else { return nil }
        // Nil when any link of the chain is, so nil is what no value reached says otherwise.
        let isNil: Bool = constant.constant?.json == .null
        let held: String? = try side.holding(in: &self, for: .test) { (query: inout PredicateSQL, inner: any SQLExpression, _: String) throws -> [String] in
            isNil ? [try query.equality(inner, constant, of: type, isEqual: false)] : try query.relatedTest(inner, equals: constant, of: type)
        }
        return held.map { (held: String) -> String in isNil ? "(NOT \(held))" : held }
    }

    /// Whether `side`, how many values a relationship refers to, compares by `symbol` with `constant`. Nil for any other two.
    ///
    ///     // $0.labels.count > 2: shown.id IN (SELECT row_key(near) FROM (…) GROUP BY near HAVING count(DISTINCT far) > ?1)
    ///
    /// The relationships are counted together, and a value with none is in no group, so a test that none meets finds those that fail.
    mutating func relatedCount(_ side: any SQLExpression, _ symbol: String, _ constant: any SQLExpression) throws -> String? {
        guard let counted: Any = side.counted, case .number(let text)? = constant.constant?.json, let number: Int64 = Int64(text) else { return nil }
        let symbols: [String: (isMet: Bool, opposite: String)] = ["=": (0 == number, "!="), "!=": (0 != number, "="), "<": (0 < number, ">="), "<=": (0 <= number, ">"), ">": (0 > number, "<="), ">=": (0 >= number, "<")]
        guard let (isMet, opposite): (Bool, String) = symbols[symbol], let read = read(counted), try relation(read) != nil else { return nil }
        arguments.append(number)
        let test: String = "\(isMet ? opposite : symbol) ?\(arguments.count)"
        return try holding(counted, as: nil, for: .counts(test)) { (_: inout PredicateSQL, _: String) -> [String] in [] }.map { (held: String) -> String in isMet ? "(NOT \(held))" : held }
    }

    /// Whether `id`, a value's id as JSON, equals another only when both are kept as the same row's key.
    static func isKey(_ id: JSONRepresentation) -> Bool {
        switch id {
        case .string(let text): text.utf8.allSatisfy { (byte: UInt8) -> Bool in byte < 0x80 }
        case .number(let text): Int64(text) != nil || UInt64(text) != nil
        default: false
        }
    }

    /// Whether `element` is a value's own id, and one of `ids`: `(shown.id IN (SELECT row_key(value) FROM json_each(?1)))`. Nil when it is
    /// not, or when an id among them could equal another row's.
    mutating func isOne(_ element: Any, of ids: [JSONRepresentation], _ list: Data) throws -> String? {
        guard let read = read(element), let (kind, id, _): (Kind, String, Int) = try kind(of: read), case .id = kind, ids.allSatisfy(Self.isKey) else { return nil }
        _ = try stored(read)
        // SQLite would read a number past `Int64.max` rounded, as a `Double`, so then each id is handed over as text.
        let isExact: Bool = ids.allSatisfy { (id: JSONRepresentation) -> Bool in if case .number(let text) = id { Int64(text) != nil } else { true } }
        arguments.append(isExact ? list : JSONRepresentation.array(ids.map { (id: JSONRepresentation) -> JSONRepresentation in .string(Database.Row.ID(id: id)) }).description)
        let test: String = "(\(id) IN (SELECT row_key(value) FROM json_each(?\(arguments.count))))"
        idTest = test
        return test
    }

    /// That `inner`, read from a related value, equals `constant`, with the column of an index that serves it.
    private mutating func relatedTest(_ inner: any SQLExpression, equals constant: any SQLExpression, of type: Any.Type) throws -> [String] {
        let test: String = try equality(inner, constant, of: type, isEqual: true)
        guard test != idTest else { return [test] }
        let read: Read? = inner.read(in: &self)
        if let column: String = column(of: read, against: constant, of: type) { equalities.append(column) }
        return [test]
    }

    /// Whether `id`, the SQL of a related row's id, is `key`.
    mutating func matches(_ id: String, _ key: Database.Row.ID, read: Read? = nil) throws -> String {
        if let read { _ = try stored(read) }
        arguments.append(key)
        let test: String = "(\(id) = row_key(?\(arguments.count)))"
        idTest = test
        return test
    }

    /// Where a value of `type` stores its id, or nil when it computes it.
    private static func idPath<T: Identifiable>(of type: T.Type) -> JSONRepresentation.Path? {
        func path<Root: Decodable>(in type: Root.Type) -> JSONRepresentation.Path? { (\T.id as? PartialKeyPath<Root>).flatMap { (keyPath: PartialKeyPath<Root>) -> JSONRepresentation.Path? in JSONRepresentation.Path(keyPath: keyPath) } }
        return (type as? any Decodable.Type).flatMap { (type: any Decodable.Type) -> JSONRepresentation.Path? in path(in: type) }
    }
}

/// An array of whole values, as a ``References`` reads.
private protocol IdentifiableArray {}
extension Array: IdentifiableArray where Element: Identifiable {}
