import Foundation
import Versioning

/// A part of a Foundation predicate that SQLite can run.
///
/// What only some parts are is asked of each rather than found by casting to a protocol of its own: a cast that fails costs more than
/// writing the SQL of most.
protocol SQLExpression {
    /// The stored value this reads, or `nil` when it reads none.
    func read(in query: inout PredicateSQL) -> PredicateSQL.Read?
    /// This expression's value as SQL, binding its constants onto `query`'s arguments.
    func sql(in query: inout PredicateSQL) throws -> String
    /// This expression, a `Bool` at the top of a `WHERE`, which takes `NULL` as it takes `0`.
    func term(in query: inout PredicateSQL) throws -> String
    /// The stored value this tests against a constant, as the column of an index that can serve it at the top of a `WHERE`, and whether
    /// it tests equality rather than order, or `nil` when it tests no stored value of the predicate's own value so.
    func column(in query: inout PredicateSQL) -> (column: String, isEquality: Bool)?
    /// The sides of an `&&`, which the top of a `WHERE` takes as conditions of their own.
    var conjunction: (lhs: Any, rhs: Any)? { get }
    /// The sides of an `||`, each of which an index can serve there.
    var disjunction: (lhs: Any, rhs: Any)? { get }
    /// The sides of a `??`, which a comparison with a constant takes apart when the left is reached through a relationship.
    var coalesced: (base: any SQLExpression, fallback: any SQLExpression)? { get }
    /// What this counts, when it is a `count`.
    var counted: Any? { get }
    /// Whether this reads a stored value other than by a key path, such as an array's element at an index, which is `NULL` when it is
    /// not there, so a `Bool` one is a condition only when it holds `true`.
    var isStored: Bool { get }
    /// Whether this is a constant, whose JSON a list's `contains`, a comparison with `nil`, and a subscript's index or key read.
    var isConstant: Bool { get }
    /// The constant this is as JSON and JSONB, or `nil` when it is none or does not encode.
    var constant: PredicateSQL.Constant? { get }
    /// The id of the constant this is, when it is a whole value, as rows keep it.
    var id: Database.Row.ID? { get }
    /// Whether this is an optional chain, such as `$0.author?.name`, which can pass through a relationship.
    var isChain: Bool { get }
    /// As ``PredicateSQL/holding(_:as:for:unwrapping:where:)``, for what this chains from, with what it reads there given to `test`.
    /// Nil when it chains from no relationship.
    func holding(in query: inout PredicateSQL, for purpose: PredicateSQL.Purpose, where test: (inout PredicateSQL, any SQLExpression, String) throws -> [String]) throws -> String?
}

extension SQLExpression {
    func read(in query: inout PredicateSQL) -> PredicateSQL.Read? { nil }

    /// The stored value this reads.
    func sql(in query: inout PredicateSQL) throws -> String {
        guard let read = read(in: &query) else { throw query.unsupported(self) }
        return try query.sql(of: read)
    }

    func term(in query: inout PredicateSQL) throws -> String { try query.condition(of: self) }

    /// A stored `Bool` tested alone.
    func column(in query: inout PredicateSQL) -> (column: String, isEquality: Bool)? {
        let read: PredicateSQL.Read? = read(in: &query)
        return query.column(of: read, against: nil, of: Bool.self).map { (column: String) -> (column: String, isEquality: Bool) in (column, true) }
    }

    var conjunction: (lhs: Any, rhs: Any)? { nil }
    var disjunction: (lhs: Any, rhs: Any)? { nil }
    var coalesced: (base: any SQLExpression, fallback: any SQLExpression)? { nil }
    var counted: Any? { nil }
    var isStored: Bool { false }
    var isConstant: Bool { false }
    var constant: PredicateSQL.Constant? { nil }
    var id: Database.Row.ID? { nil }
    var isChain: Bool { false }

    func holding(in query: inout PredicateSQL, for purpose: PredicateSQL.Purpose, where test: (inout PredicateSQL, any SQLExpression, String) throws -> [String]) throws -> String? { nil }
}

extension PredicateExpression {
    /// What this comes to when it reads none of the predicate's own values, only a constant's, such as the `isEmpty` of a search field's text.
    fileprivate func value(from constant: Any) -> PredicateExpressions.Value<Output>? {
        guard (constant as? any SQLExpression)?.isConstant == true else { return nil }
        return (try? evaluate(PredicateBindings())).map(PredicateExpressions.Value.init)
    }
}

/// An ordering, `<` and its kin or a range's `contains`, which is `NULL` when a value it orders is missing.
private protocol SQLOrdering: SQLExpression {
    /// This ordering as SQL, `NULL` when a value it orders is missing, which only the top of a `WHERE` takes as it
    /// takes `0`, and which an index on what it reads can serve there.
    func bareSQL(in query: inout PredicateSQL) throws -> String
}

extension SQLOrdering {
    /// This ordering as `1` or `0`: a missing value orders as false, never `NULL`.
    func sql(in query: inout PredicateSQL) throws -> String {
        "COALESCE(\(try bareSQL(in: &query)), 0)"
    }

    func term(in query: inout PredicateSQL) throws -> String { try bareSQL(in: &query) }
}

/// A type whose `count` and `isEmpty` SQLite reads: text by its characters, a stored array or set by its JSON array,
/// and a `[String: Value]` by its JSON object's keys.
private protocol Counted {
    static var countKeyPath: AnyKeyPath { get }
    static var isEmptyKeyPath: AnyKeyPath { get }
    /// The one other property a predicate may read: an array's `first`, stored at index 0. `nil` for text, a set and a
    /// dictionary, whose other properties are not stored where a placeholder finds them: a placeholder's array or set
    /// holds one element, so `last` would read as `first`, and a set's `first` is in no stored order.
    static var firstKeyPath: AnyKeyPath? { get }
}

extension String: Counted {
    fileprivate static var countKeyPath: AnyKeyPath { \String.count }
    fileprivate static var isEmptyKeyPath: AnyKeyPath { \String.isEmpty }
    fileprivate static var firstKeyPath: AnyKeyPath? { nil }
}

extension Array: Counted {
    fileprivate static var countKeyPath: AnyKeyPath { \Self.count }
    fileprivate static var isEmptyKeyPath: AnyKeyPath { \Self.isEmpty }
    fileprivate static var firstKeyPath: AnyKeyPath? { \Self.first }
}

extension Set: Counted {
    fileprivate static var countKeyPath: AnyKeyPath { \Self.count }
    fileprivate static var isEmptyKeyPath: AnyKeyPath { \Self.isEmpty }
    fileprivate static var firstKeyPath: AnyKeyPath? { nil }
}

extension Dictionary: Counted where Key == String {
    fileprivate static var countKeyPath: AnyKeyPath { \Self.count }
    fileprivate static var isEmptyKeyPath: AnyKeyPath { \Self.isEmpty }
    fileprivate static var firstKeyPath: AnyKeyPath? { nil }
}

/// A collection stored as a JSON object, whose keys `json_array_length` does not count.
protocol SQLObject {}

extension Dictionary: SQLObject {}

/// An `Optional`, so the type it wraps can be read from its metatype.
protocol OptionalType {
    static var wrappedType: Any.Type { get }
}

extension Optional: OptionalType {
    static var wrappedType: Any.Type { Wrapped.self }
}

/// A range expression, whose bounds a range's `contains` compares with.
private protocol SQLRange {
    var lowerBound: Any { get }
    var upperBound: Any { get }
    /// Whether the range holds its upper bound, as `a...b` does and `a..<b` does not.
    var isClosed: Bool { get }
}

private extension Optional {
    /// The value `keyPath` reads on the wrapped value, or `nil` when there is none, so a key path chains through an
    /// optional as `?.` does.
    subscript(chaining keyPath: PartialKeyPath<Wrapped>) -> Any? {
        map { (wrapped: Wrapped) -> Any in wrapped[keyPath: keyPath] }
    }
}

extension PredicateExpressions.Variable: SQLExpression {
    func read(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        query.scopes[key] == nil ? nil : (key, (Output.self as? any FieldsType.Type)?.root ?? \Output.self)
    }
}

extension PredicateExpressions.KeyPath: SQLExpression {
    /// The key path from the value itself, where this one is from its ``Fields``, or nil when that reads none of its properties.
    private var property: AnyKeyPath? {
        guard let fields = Root.Output.self as? any FieldsType.Type else { return keyPath }
        return fields.property(keyPath)
    }

    /// What SQLite counts when this is the `count` or `isEmpty` of a ``Counted`` value, rather than reads.
    private var collection: (any Counted.Type)? { ((Root.Output.self as? any FieldsType.Type)?.type ?? Root.Output.self) as? any Counted.Type }

    /// Whether this is the `count` or `isEmpty` of a ``Counted`` value.
    private var isCounting: Bool {
        guard let collection else { return false }
        return property == collection.countKeyPath || property == collection.isEmptyKeyPath
    }

    var isConstant: Bool { (root as? any SQLExpression)?.isConstant == true }
    var constant: PredicateSQL.Constant? { value(from: root)?.constant }
    var id: Database.Row.ID? { value(from: root)?.id }
    var counted: Any? { (collection?.countKeyPath).flatMap { (count: AnyKeyPath) -> Any? in property == count ? root : nil } }

    func read(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        /// Whether the key path reads each case's raw value, opened on the enum's type. Tried on every case rather
        /// than compared with `\Raw.rawValue`, which names the protocol's requirement where the predicate's key path
        /// names the enum's own property, so the two are never equal.
        func readsRawValue<Raw: RawRepresentable & CaseIterable>(of type: Raw.Type) -> Bool {
            guard let keyPath = property as? KeyPath<Raw, Raw.RawValue> else { return false }
            return Raw.allCases.allSatisfy { (value: Raw) -> Bool in "\(value[keyPath: keyPath])" == "\(value.rawValue)" }
        }
        guard let property else { return nil }
        let collection: (any Counted.Type)? = collection
        let type: Any.Type = Swift.type(of: property).rootType
        // Of text or a collection, only an array's `first` is stored where its key path finds it.
        if let collection, property != collection.firstKeyPath { return nil }
        // Run on the stored value it is for most values, it would be wrong for the others.
        if collection == nil, PredicateSQL.isComputed(property) { return nil }
        // The variable's own property, as most are, is the key path as it is.
        if let variable = root as? PredicateExpressions.Variable<Root.Output>, collection == nil, !(type is any RawRepresentable.Type) {
            return query.scopes[variable.key] == nil ? nil : (variable.key, property)
        }
        // A raw-value enum is stored as its raw value, so its `rawValue` reads the enum's own JSON. Only a
        // `CaseIterable` one: a stored type must list its cases, and the key path's own placeholder finds no path for
        // it, since its schema lists the cases where the raw type's does not.
        if let raw = type as? any (RawRepresentable & CaseIterable).Type, readsRawValue(of: raw) {
            return query.read(root)
        }
        guard let root = query.read(root) else { return nil }
        // The stored array's own `first`, where this one is of an array of ``Fields``.
        let stored: AnyKeyPath = collection.flatMap { (_: any Counted.Type) -> AnyKeyPath? in (Swift.type(of: root.keyPath).valueType as? any Counted.Type)?.firstKeyPath } ?? property
        return root.keyPath.appending(path: stored).map { (keyPath: AnyKeyPath) -> PredicateSQL.Read in (root.variable, keyPath) }
    }

    /// The stored value this reads, or the `count` or `isEmpty` of one.
    func sql(in query: inout PredicateSQL) throws -> String {
        if let value: PredicateExpressions.Value<Output> = value(from: root) { return try value.sql(in: &query) }
        guard isCounting, let collection else {
            guard let read = read(in: &query) else {
                throw query.unsupported(because: "reads \(Output.self) from a \(property.map { (property: AnyKeyPath) -> Any.Type in type(of: property).rootType } ?? Root.Output.self) that is not stored")
            }
            return try query.sql(of: read)
        }
        let isEmpty: Bool = property == collection.isEmptyKeyPath
        if let held: String = try query.holding(root, as: nil, for: isEmpty ? .test : .count, where: { (_: inout PredicateSQL, _: String) -> [String] in [] }) {
            return isEmpty ? "(NOT \(held))" : held
        }
        guard let root = query.read(root) else { throw query.unsupported(because: "counts a \(Root.Output.self) that is not stored") }
        if collection == String.self {
            let value: String = try query.sql(of: root)
            // Characters, as `String.count` counts them, where SQLite's `length()` counts scalars.
            return isEmpty ? "(\(value) IS '')" : "character_count(\(value))"
        }
        let list: String = try query.list(root)
        let count: String = collection is any SQLObject.Type
            ? "(SELECT count(*) FROM \(PredicateSQL.each)(\(list)))"
            : "json_array_length(\(list))"
        return isEmpty ? "(\(count) = 0)" : count
    }
}

extension PredicateExpressions.OptionalFlatMap: SQLExpression {
    /// Gives the transform's variable the value `wrapped` wraps, read through the same JSON, and returns what `wrapped` reads.
    private func unwrap(_ wrapped: Any, in query: inout PredicateSQL) -> PredicateSQL.Read? {
        // A relationship's value is in no JSON of this one.
        guard let wrapped = query.read(wrapped), let scope = query.scopes[wrapped.variable], (try? query.relation(wrapped)) == nil else { return nil }
        /// `keyPath`, from a value of `type`, from the optional that holds one.
        func chained<Value>(_ keyPath: AnyKeyPath, on type: Value.Type) -> AnyKeyPath? {
            (keyPath as? PartialKeyPath<Value>).map { (keyPath: PartialKeyPath<Value>) -> AnyKeyPath in \Optional<Value>.[chaining: keyPath] }
        }
        // The type stored, which `Wrapped` can be the ``Fields`` of.
        guard let type: Any.Type = (type(of: wrapped.keyPath).valueType as? any OptionalType.Type)?.wrappedType else { return nil }
        let parent: (AnyKeyPath) -> JSONRepresentation.Path? = scope.path
        query.scopes[variable.key] = PredicateSQL.Scope(
            path: { (keyPath: AnyKeyPath) -> JSONRepresentation.Path? in
                chained(keyPath, on: type).flatMap { (chained: AnyKeyPath) -> AnyKeyPath? in wrapped.keyPath.appending(path: chained) }.flatMap(parent)
            },
            prefix: scope.prefix,
            document: scope.document,
            level: scope.level
        )
        return wrapped
    }

    /// Optional chaining to a stored value, such as `$0.address?.city`, which reads `NULL` when `address` is `nil`.
    func read(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        guard unwrap(wrapped, in: &query) != nil else { return nil }
        // `nil` reads `NULL` too, so the transform must not unwrap.
        return query.withoutUnwrapping { (query: inout PredicateSQL) -> PredicateSQL.Read? in query.read(transform) }
    }

    /// Optional chaining to anything else, such as `$0.subtitle?.isEmpty`, `NULL` when the wrapped value is `nil`.
    func sql(in query: inout PredicateSQL) throws -> String {
        if let value = value(from: wrapped) { return try value.sql(in: &query) }
        if let read = read(in: &query) { return try query.sql(of: read) }
        if let value: String = try holding(in: &query, for: .value, where: { (query: inout PredicateSQL, inner: any SQLExpression, _: String) throws -> [String] in try [query.sql(inner)] }) { return value }
        guard let wrapped = unwrap(wrapped, in: &query) else {
            throw query.unsupported(because: "chains through a \(Wrapped.self)? that is not stored")
        }
        let value: String = try query.withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.sql(transform) }
        return "CASE WHEN \(try query.sql(of: wrapped)) IS NULL THEN NULL ELSE \(value) END"
    }
}

extension PredicateExpressions.OptionalFlatMap {
    var isChain: Bool { true }
    var isConstant: Bool { value(from: wrapped) != nil }
    var constant: PredicateSQL.Constant? { value(from: wrapped)?.constant }
    var id: Database.Row.ID? { value(from: wrapped)?.id }

    func holding(in query: inout PredicateSQL, for purpose: PredicateSQL.Purpose, where test: (inout PredicateSQL, any SQLExpression, String) throws -> [String]) throws -> String? {
        try query.holding(wrapped, as: variable.key, for: purpose, unwrapping: { (query: inout PredicateSQL, inner: Any) -> Bool in unwrap(inner, in: &query) != nil }) { (query: inout PredicateSQL, id: String) throws -> [String] in
            try test(&query, query.part(transform), id)
        }
    }
}

extension PredicateExpressions.ForcedUnwrap: SQLExpression {
    /// What `inner` reads, through `!`, so a key path chains on, as `$0.address!.city`. A placeholder holds every
    /// optional, so the unwrap reads a value whenever the path is found.
    func read(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        // A placeholder holds no related value.
        guard query.unwraps, let inner = query.read(inner), (try? query.relation(inner)) == nil else { return nil }
        /// `!` on an optional `type`, the one stored, which `Wrapped` can be the ``Fields`` of.
        func unwrapping<Value>(_ type: Value.Type) -> AnyKeyPath { \Optional<Value>.unsafelyUnwrapped }
        guard let type: Any.Type = (type(of: inner.keyPath).valueType as? any OptionalType.Type)?.wrappedType else { return nil }
        return inner.keyPath.appending(path: unwrapping(type)).map { (keyPath: AnyKeyPath) -> PredicateSQL.Read in
            (inner.variable, keyPath)
        }
    }

    /// The value itself: `NULL` for `nil`, which selects nothing, as Swift's unwrap throws.
    func sql(in query: inout PredicateSQL) throws -> String {
        guard query.unwraps else { throw query.unsupported(because: "unwraps with ! where a missing value could be selected and Swift would stop with an error, such as under !") }
        return try query.sql(inner)
    }
}

extension PredicateExpressions.CollectionIndexSubscript: SQLExpression {
    var isStored: Bool { true }

    /// A stored array's element at a constant index, as `$0.tags[0]`, or `NULL` past its end, which selects nothing,
    /// as Swift's subscript throws there.
    func sql(in query: inout PredicateSQL) throws -> String {
        guard query.unwraps else { throw query.unsupported(because: "subscripts an array where a missing value could be selected and Swift would stop with an error, such as under !") }
        guard (Wrapped.Output.self as? any Counted.Type)?.firstKeyPath != nil, let read = query.read(wrapped),
              case .number(let text)? = (index as? any SQLExpression)?.constant?.json, let position = Int(text), position >= 0 else {
            throw query.unsupported(because: "subscripts a \(Wrapped.Output.self) other than a stored array at a constant index")
        }
        let location: (scope: PredicateSQL.Scope, path: JSONRepresentation.Path) = try query.stored(read)
        var path: JSONRepresentation.Path = location.path
        path.append(.index(position))
        return try query.value(at: path, in: location.scope.document)
    }
}

extension PredicateExpressions.DictionaryKeySubscript: SQLExpression {
    var isStored: Bool { true }

    func sql(in query: inout PredicateSQL) throws -> String {
        try query.value(in: wrapped, for: key, of: Key.Output.self)
    }
}

extension PredicateExpressions.DictionaryKeyDefaultValueSubscript: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        let value: String = try query.value(in: wrapped, for: key, of: Key.Output.self)
        let fallback: String = Output.self == Bool.self ? try query.condition(of: `default`) : try query.sql(`default`)
        return "COALESCE(\(value), \(fallback))"
    }
}

extension PredicateExpressions.Value: SQLExpression {
    var isConstant: Bool { true }

    var constant: PredicateSQL.Constant? {
        // Text, a `Bool`, a number, a `Date` and a `UUID`, the constants most predicates hold, are their JSON as they are: encoding one
        // and reading it back costs microseconds per fetch for the same JSON. A scalar binds by its JSON, so it needs
        // no JSONB.
        switch value {
        case let text as String: return (.string(text), Data())
        case let flag as Bool: return (.bool(flag), Data())
        case let id as UUID: return (.string(id.text), Data())
        case let number as Double where number.isFinite: return (.number("\(number)"), Data())
        case let date as Date where date.timeIntervalSinceReferenceDate.isFinite: return (.number("\(date.timeIntervalSinceReferenceDate)"), Data())
        case let integer as any BinaryInteger: return (.number("\(integer)"), Data())
        default: break
        }
        guard let type = Output.self as? any Encodable.Type else { return nil }
        return encoded(as: type)
    }

    var id: Database.Row.ID? {
        ((value as? any Identifiable)?.id as? any Encodable).flatMap { (id: any Encodable) -> Database.Row.ID? in try? Database.Row.ID(id: id) }
    }

    /// The value as `JSONBEncoder` writes it, so a list or object binds as the bytes a stored one of its type holds, and
    /// as JSON read back from them.
    private func encoded<T: Encodable>(as type: T.Type) -> PredicateSQL.Constant? {
        guard let jsonb: Data = try? JSONBEncoder().encode(value as! T),
              let json: JSONRepresentation = try? JSONBDecoder().decode(JSONRepresentation.self, from: jsonb) else { return nil }
        return (json, jsonb)
    }

    func sql(in query: inout PredicateSQL) throws -> String {
        guard let constant else { throw query.unsupported(because: "uses a \(Output.self) constant that does not encode as JSON") }
        return try query.bind(constant)
    }
}

extension PredicateExpressions.NilLiteral: SQLExpression {
    var isConstant: Bool { true }
    var constant: PredicateSQL.Constant? { (.null, Data([0x00])) }

    func sql(in query: inout PredicateSQL) throws -> String { "NULL" }
}

extension PredicateExpressions.Equal: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        try query.equality(query.part(lhs), query.part(rhs), of: LHS.Output.self, isEqual: true)
    }
}

extension PredicateExpressions.Equal {
    func column(in query: inout PredicateSQL) -> (column: String, isEquality: Bool)? {
        // Either side may be the stored value, as `$0.rank > 2` or `2 < $0.rank`.
        guard let lhs = lhs as? any SQLExpression, let rhs = rhs as? any SQLExpression else { return nil }
        let left: PredicateSQL.Read? = lhs.read(in: &query)
        let right: PredicateSQL.Read? = left == nil ? rhs.read(in: &query) : nil
        let column: String? = left == nil ? query.column(of: right, against: lhs, of: RHS.Output.self) : query.column(of: left, against: rhs, of: LHS.Output.self)
        return column.map { (column: String) -> (column: String, isEquality: Bool) in (column, true) }
    }
}

extension PredicateExpressions.NotEqual: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        try query.equality(query.part(lhs), query.part(rhs), of: LHS.Output.self, isEqual: false)
    }
}

extension PredicateExpressions.Comparison: SQLOrdering {
    /// Matched by equality rather than a `switch`, so an operator Foundation adds is refused.
    func bareSQL(in query: inout PredicateSQL) throws -> String {
        let symbols: [(PredicateExpressions.ComparisonOperator, String)] = [(.lessThan, "<"), (.lessThanOrEqual, "<="), (.greaterThan, ">"), (.greaterThanOrEqual, ">=")]
        guard let symbol: String = symbols.first(where: { $0.0 == op })?.1 else { throw query.unsupported(self) }
        if PredicateSQL.unwrapped(LHS.Output.self) == Decimal.self {
            return "(\(try query.decimalComparison(lhs, rhs)) \(symbol) 0)"
        }
        guard PredicateSQL.orders(LHS.Output.self) else {
            throw query.unsupported(because: "orders \(LHS.Output.self) values, which the database cannot order as their < does")
        }
        if PredicateSQL.unwrapped(LHS.Output.self) == String.self { query.ordersText = true }
        let left: any SQLExpression = try query.part(lhs)
        let right: any SQLExpression = try query.part(rhs)
        if right.isConstant, let count: String = try query.relatedCount(left, symbol, right) { return count }
        if left.isConstant, let mirrored: String = ["<": ">", "<=": ">=", ">": "<", ">=": "<="][symbol], let count: String = try query.relatedCount(right, mirrored, left) { return count }
        // `($0.author?.age ?? 0) > 40`: the authors that pass are found once, or where the fallback passes too, those that do not.
        if right.isConstant, let (base, fallback): (any SQLExpression, any SQLExpression) = left.coalesced, base.isChain, let fallback = fallback as? PredicateExpressions.Value<LHS.Output> {
            let isMet: Bool = try PredicateExpressions.Comparison(lhs: fallback, rhs: rhs, op: op).evaluate(PredicateBindings())
            let held: String? = try base.holding(in: &query, for: .test) { (query: inout PredicateSQL, inner: any SQLExpression, _: String) throws -> [String] in
                let test: String = "(\(try inner.sql(in: &query)) \(symbol) \(try right.sql(in: &query))\(PredicateSQL.collation(LHS.Output.self)))"
                if isMet { return ["(NOT \(test))"] }
                let read: PredicateSQL.Read? = inner.read(in: &query)
                if let column: String = query.column(of: read, against: right, of: LHS.Output.self) { query.orderings.append(column) }
                return [test]
            }
            if let held { return isMet ? "(NOT \(held))" : held }
        }
        return "(\(try left.sql(in: &query)) \(symbol) \(try right.sql(in: &query))\(PredicateSQL.collation(LHS.Output.self)))"
    }
}

extension PredicateExpressions.Comparison {
    func column(in query: inout PredicateSQL) -> (column: String, isEquality: Bool)? {
        // Either side may be the stored value, as `$0.rank > 2` or `2 < $0.rank`.
        guard let lhs = lhs as? any SQLExpression, let rhs = rhs as? any SQLExpression else { return nil }
        let left: PredicateSQL.Read? = lhs.read(in: &query)
        let right: PredicateSQL.Read? = left == nil ? rhs.read(in: &query) : nil
        let column: String? = left == nil ? query.column(of: right, against: lhs, of: RHS.Output.self) : query.column(of: left, against: rhs, of: LHS.Output.self)
        return column.map { (column: String) -> (column: String, isEquality: Bool) in (column, false) }
    }
}

extension PredicateExpressions.Conjunction: SQLExpression {
    var conjunction: (lhs: Any, rhs: Any)? { (lhs, rhs) }

    func sql(in query: inout PredicateSQL) throws -> String {
        "(\(try query.condition(of: lhs)) AND \(try query.condition(of: rhs)))"
    }
}

extension PredicateExpressions.Disjunction: SQLExpression {
    var disjunction: (lhs: Any, rhs: Any)? { (lhs, rhs) }

    /// Swift tests the right only when the left is false, so only the left's false can select where Swift throws.
    func sql(in query: inout PredicateSQL) throws -> String {
        let left: String = try query.withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.condition(of: lhs) }
        return "(\(left) OR \(try query.condition(of: rhs)))"
    }
}

extension PredicateExpressions.Negation: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        "(NOT \(try query.withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.condition(of: wrapped) }))"
    }
}

extension PredicateExpressions.NilCoalesce: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        // `if let` in a predicate is `?? false`: `== true` then, which finds what a relationship holds once and not for each value.
        if let lhs = lhs as? any SQLExpression, lhs.isChain, case .bool(let fallback)? = (rhs as? any SQLExpression)?.constant?.json,
           let equal: String = try query.relatedEquality(lhs, PredicateExpressions.Value(!fallback), of: Bool?.self) {
            return fallback ? "(NOT \(equal))" : equal
        }
        let value: String = try query.withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.sql(lhs) }
        let fallback: String = Output.self == Bool.self ? try query.condition(of: rhs) : try query.sql(rhs)
        return "COALESCE(\(value), \(fallback))"
    }
}

extension PredicateExpressions.NilCoalesce {
    var coalesced: (base: any SQLExpression, fallback: any SQLExpression)? {
        guard let lhs = lhs as? any SQLExpression, let rhs = rhs as? any SQLExpression else { return nil }
        return (lhs, rhs)
    }
}

extension PredicateExpressions.Conditional: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        let condition: String = try query.withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.condition(of: test) }
        guard Output.self == Bool.self else {
            return "CASE WHEN \(condition) THEN \(try query.sql(trueBranch)) ELSE \(try query.sql(falseBranch)) END"
        }
        return "CASE WHEN \(condition) THEN \(try query.condition(of: trueBranch)) ELSE \(try query.condition(of: falseBranch)) END"
    }
}

extension PredicateExpressions.Arithmetic: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        let symbols: [(PredicateExpressions.ArithmeticOperator, String)] = [(.add, "+"), (.subtract, "-"), (.multiply, "*")]
        guard let symbol: String = symbols.first(where: { $0.0 == op })?.1 else { throw query.unsupported(self) }
        return try query.arithmetic(lhs, symbol, rhs, of: Output.self)
    }
}

extension PredicateExpressions.IntDivision: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        try query.arithmetic(lhs, "/", rhs, of: Output.self)
    }
}

extension PredicateExpressions.IntRemainder: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        try query.arithmetic(lhs, "%", rhs, of: Output.self)
    }
}

extension PredicateExpressions.UnaryMinus: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        guard Output.self is any BinaryInteger.Type || Output.self == Double.self else { throw query.unsupported(self) }
        return "(- \(try query.sql(wrapped)))"
    }
}

extension PredicateExpressions.ClosedRange: SQLRange {
    var lowerBound: Any { lower }
    var upperBound: Any { upper }
    var isClosed: Bool { true }
}

extension PredicateExpressions.Range: SQLRange {
    var lowerBound: Any { lower }
    var upperBound: Any { upper }
    var isClosed: Bool { false }
}

extension PredicateExpressions.RangeExpressionContains: SQLOrdering {
    /// A range written in the predicate, such as `(1...5).contains($0.rank)`.
    func bareSQL(in query: inout PredicateSQL) throws -> String {
        guard let range = range as? any SQLRange else { throw query.unsupported(because: "tests a range it does not write out, such as a captured one") }
        guard PredicateSQL.orders(Element.Output.self) else {
            throw query.unsupported(because: "orders \(Element.Output.self) values, which the database cannot order as their < does")
        }
        let collation: String = PredicateSQL.collation(Element.Output.self)
        if !collation.isEmpty { query.ordersText = true }
        let lower: String = "\(try query.sql(element)) >= \(try query.sql(range.lowerBound))\(collation)"
        let upper: String = "\(try query.sql(element)) \(range.isClosed ? "<=" : "<") \(try query.sql(range.upperBound))\(collation)"
        return "(\(lower) AND \(upper))"
    }
}

extension PredicateExpressions.SequenceContains: SQLExpression {
    /// A constant list holding a value, such as `ids.contains($0.id)`, as one `IN` whatever its length, or a stored array
    /// or set holding one, such as `$0.labels.contains("A")`.
    func sql(in query: inout PredicateSQL) throws -> String {
        let collation: String = PredicateSQL.collation(RHS.Output.self)
        if let list = (sequence as? any SQLExpression)?.constant, case .array(let constants) = list.json {
            if let one: String = try query.isOne(element, of: constants, list.jsonb) { return one }
            // `IN` never matches `NULL`, so a list holding `nil` tests for it on its own. The element is written, and
            // binds, once for each.
            let isNil: String = constants.contains(.null) ? "\(try query.sql(element)) IS NULL OR " : ""
            let value: String = try query.sql(element)
            query.arguments.append(list.jsonb)
            return "(\(isNil)COALESCE(\(value)\(collation) IN (SELECT value FROM json_each(?\(query.arguments.count))), 0))"
        }
        if let key: Database.Row.ID = (element as? any SQLExpression)?.id, let held: String = try query.holding(sequence, as: nil, where: { (query: inout PredicateSQL, id: String) throws -> [String] in try [query.matches(id, key)] }) { return held }
        guard let read = query.read(sequence), !(LHS.Output.self is any SQLObject.Type) else {
            throw query.unsupported(because: "looks in a \(LHS.Output.self) that is neither a stored array or set nor constant")
        }
        let source: String = try query.list(read)
        let alias: String = "e\(query.depth)"
        // A list or object element compares by its JSON text, as `json()` writes it from JSONB and from text alike.
        let test: String
        switch (element as? any SQLExpression)?.constant?.json {
        case .array?, .object?: test = "json(\(alias).value) IS \(try query.sql(element))"
        default: test = "\(alias).value IS \(try query.sql(element))\(collation)"
        }
        return "EXISTS (SELECT 1 FROM \(PredicateSQL.each)(\(source)) AS \(alias) WHERE \(test))"
    }
}

extension PredicateExpressions.SequenceContainsWhere: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        try query.elements(of: sequence, LHS.Output.self, as: variable.key, meet: test, all: false)
    }
}

extension PredicateExpressions.SequenceAllSatisfy: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        try query.elements(of: sequence, LHS.Output.self, as: variable.key, meet: test, all: true)
    }
}

extension PredicateExpressions.SequenceMinimum: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        try query.extreme("min", of: elements, Elements.Output.self, Elements.Output.Element.self)
    }
}

extension PredicateExpressions.SequenceMaximum: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        try query.extreme("max", of: elements, Elements.Output.self, Elements.Output.Element.self)
    }
}

extension PredicateExpressions.CollectionContainsCollection: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        guard Base.Output.self == String.self, Other.Output.self == String.self else { throw query.unsupported(self) }
        return "\(PredicateSQL.StringMethod.contains.rawValue)(\(try query.sql(base)), \(try query.sql(other)))"
    }
}

extension PredicateExpressions.SequenceStartsWith: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        guard Base.Output.self == String.self, Prefix.Output.self == String.self else { throw query.unsupported(self) }
        return "\(PredicateSQL.StringMethod.startsWith.rawValue)(\(try query.sql(base)), \(try query.sql(prefix)))"
    }
}

#if canImport(Darwin)
// Only Apple's Foundation has the expression, so only there can a predicate call the method.
extension PredicateExpressions.StringLocalizedStandardContains: SQLExpression {
    func sql(in query: inout PredicateSQL) throws -> String {
        guard Root.Output.self == String.self, Other.Output.self == String.self else { throw query.unsupported(self) }
        return "\(PredicateSQL.StringMethod.localizedStandardContains.rawValue)(\(try query.sql(root)), \(try query.sql(other)))"
    }
}
#endif
