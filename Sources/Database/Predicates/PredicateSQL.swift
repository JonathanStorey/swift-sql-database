#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Versioning

/// A Foundation `Predicate` as an SQLite condition on stored JSONB, read expression by expression with each one's Swift
/// type, so SQLite selects exactly the values `Predicate.evaluate` accepts, or the translation throws.
///
///     let query: PredicateSQL = try PredicateSQL(#Predicate<Note> { $0.title.contains("plan") && $0.rank > 2 }, on: "document")
///     // query.condition: contains((document ->> '$.title'), ?1) AND ((document ->> '$.rank') > ?2)
///
/// SQLite runs:
/// - stored properties of the value or of a list's element, through optional chaining and `!`, a raw-value enum's
///   `rawValue`, an array's `first`,
///   its element at a constant index, as `$0.tags[0]`, a `[String: Value]`'s value for a constant key, as
///   `$0.scores["math"]` or `$0.scores["math", default: 0]`, and constants that encode as JSON, or what a key path reads of any constant, such
///   as a search text's `isEmpty`.
/// - `==` and `!=` on any values, text and nested arrays of text by Swift equality, other lists and objects by JSON, except sets and
///   dictionaries, whose JSON has no order.
/// - `<`, `<=`, `>`, `>=` and a range's `contains` on numbers, `Date`s, `UUID`s, `Decimal`s and text, which SQLite
///   orders as Swift does.
/// - `&&`, `||`, `!`, `??` and the ternary.
/// - `+`, `-`, `*` and `-x` on integers and `Double`s, and `/` and `%` on integers, as Swift computes them wherever Swift
///   would not trap.
/// - `count` and `isEmpty` of text, a stored array or set, and a `[String: Value]`.
/// - a stored array's or set's `contains(_:)`, `contains(where:)`, `allSatisfy(_:)`, `min()` and `max()` (of numbers,
///   `Date`s and `UUID`s), and a constant list's `contains(_:)`.
/// - `String`'s `contains(_:)`, `starts(with:)` and, on Apple platforms, `localizedStandardContains(_:)`, through the
///   SQL functions of the same names that ``register(on:)`` adds.
/// - relationships, any number deep: ``Reference``'s value through `?.`, as `$0.author?.name == "Ann"`, and against `nil`, and
///   ``References``' `contains(where:)`, `allSatisfy(_:)`, `count` and `isEmpty`, each as the context's own fetch of them reads.
///   A whole value on the other side of one, as in `$0.author == ann` or `$0.tags.contains(tag)`, is compared by its id alone.
///
/// A value whose evaluation throws, as a forced unwrap of `nil` or an index past the end does, is not selected: they
/// read `NULL`, which fails a test as the throw does, and are refused where a failed test could select, as under `!`.
/// Anything else throws a ``DatabaseError`` naming it, such as a computed property or a method.
///
/// Every read is written on the stored JSONB in place: `->>` for a value, and a list's document and path handed to
/// `json_each` or `json_array_length` as they are, never its JSON text read out and parsed again.
struct PredicateSQL {
    /// The condition, for a `WHERE`: `1`, or `0` or `NULL`, which a `WHERE` takes alike. Every part below its top is
    /// `1` or `0`, never `NULL`, so `NOT` is always its opposite.
    private(set) var condition: String = ""
    /// The constants `condition` binds, each to the numbered parameter of its place, `?1` first: an `Int64`, a
    /// `Double`, a `String`, or the JSONB `Data` of a list or an object. Numbered, so a query that spells `condition`
    /// more than once, as each arm of a list fetch does, binds each constant once.
    var arguments: [any Sendable] = []
    /// The predicate's input type, such as `Note`, which each error names.
    private let input: Any.Type
    /// The types the context knows, the input's and all it refers to among them, whose relationships the predicate can read.
    let types: [String: Database.Schema]
    /// Where each variable's value is.
    var scopes: [PredicateExpressions.VariableID: Scope] = [:]
    /// How many lists' elements are open, naming the next one's `e<depth>`.
    var depth: Int = 0
    /// Whether a forced unwrap or an index subscript may be written here: where Swift's `evaluate` would throw, they
    /// read `NULL`, which makes a test false and so selects nothing, as the throw does, but not under `!`, `!=`, the
    /// left of `||` or `??`, a ternary's test, an optional's `==` with anything but a value, or a list's test, where
    /// false can select.
    var unwraps: Bool = true
    /// The stored values the predicate tests for equality with a constant at its top, where an index on them serves
    /// it, as an index's columns: `(document ->> '$.kind')`, with its collation for text, ` COLLATE SWIFT`. A stored
    /// `Bool` tested alone counts, as it is tested `IS 1`.
    var equalities: [String] = []
    /// The stored values the predicate orders against a constant at its top, with `<` and its kin, as ``equalities``.
    var orderings: [String] = []
    /// What the predicate tests of each of its ``orderings``, by its column, for a count of how many values an index finds for it.
    private(set) var ranges: [String: String] = [:]
    /// For an `||` at the predicate's top, the columns of the index that serves each side, as ``equalities`` and an ordering spell
    /// them, when every side has one, or finds its rows by id. Empty when a side has none, as SQLite then reads every row anyway.
    private(set) var alternatives: [[String]] = []
    /// Whether `condition` itself tests that a row holds a value, as each side of an `||` an index serves does. A query that tests it
    /// again opens every row to do so.
    private(set) var testsValue: Bool = false
    /// For an `||` with ``alternatives``, how `condition` spells it, to search their indexes, and how it is spelled to test each value
    /// read some other way instead: see ``Database/Context/way(through:where:orderedBy:limit:isCount:drafts:)``.
    private var page: (searched: String, walked: String)? = nil
    /// The table of each type the predicate reads through a relationship, once for each test it makes of it, with the columns of the index that
    /// serves the test.
    var related: [(table: String, columns: [String])] = []
    /// Whether it tests which of two texts comes first. Beside an accent stored as a scalar of its own, Swift's `<` contradicts itself, so only
    /// SQL tells what it selects: see ``Swift/String/compareComposed(_:_:)``.
    var ordersText: Bool = false
    /// The queries for the related values that meet a test, each of their ids as a relationship holds them, which `condition` reads as
    /// `found0` and on. A query names each once, however many times it spells the condition.
    var found: [String] = []
    /// The relationships it reads, each with its other side, by the name ``shown(_:)`` a query gives the pairs of each.
    private(set) var links: [String: (side: Database.Relationship.Side, inverse: Database.Relationship.Side?)] = [:]
    /// Each test of the predicate's own relationships, as `condition` spells it, which lists every value that meets it first, with that
    /// list's query, and as it can be spelled instead, to test each value a query comes to: see
    /// ``Database/Context/way(through:where:orderedBy:limit:isCount:drafts:)``. One `isWhole` lists from every relationship of the property, as
    /// nothing says which could meet it.
    var choices: [(listed: String, list: String, tested: String, isWhole: Bool)] = []
    /// The variable whose stored values an index can keep: the predicate's own, or inside a relationship's test the related
    /// value's. Nil without a predicate.
    var variable: PredicateExpressions.VariableID?
    /// Whether what is being written is a relationship's test, a subquery of its own.
    var isRelated: Bool = false
    /// Whether the query is sorted and limited: see ``init(_:on:isPage:)``.
    private var isPage: Bool = false
    /// The outermost ``Scope/level`` read so far, by which a relationship's test learns whether it reads more than the related value.
    var reach: Int = .max
    /// The last test written of a value's own id.
    var idTest: String? = nil
    /// Whether the predicate asks for values by their ids, so a query comes to those few and no others.
    private(set) var isByID: Bool = false
    /// The SQL of each stored value of the predicate's own value read so far, by key path: finding a key path's place
    /// in the JSON costs microseconds, and an index column reads the same value its test does.
    var values: [AnyKeyPath: String] = [:]

    /// `predicate` as a condition on the JSONB that the SQL `document` holds, such as a column of each row. Its name
    /// must not be one of `json_each`'s columns, such as `value`, which a list's subquery would read instead.
    ///
    /// `isPage` says that the query is sorted and limited. An `||` can then be tested along the sort's index too, which stops at the
    /// limit: see ``walking``. `types` are those the context knows, `Input` among them.
    ///
    /// - Throws: A ``DatabaseError`` naming the first part SQLite cannot run as Swift does.
    init<Input: Decodable>(_ predicate: Predicate<Input>, on document: String, isPage: Bool = false, types: [String: Database.Schema]) throws {
        try self.init(predicate.expression, of: predicate.variable.key, as: Input.self, on: document, isPage: isPage, types: types)
    }

    /// As ``init(_:on:isPage:)``, for a predicate that reads its value through ``Fields``.
    init<Input: Decodable>(_ predicate: Predicate<Fields<Input>>, on document: String, isPage: Bool = false, types: [String: Database.Schema]) throws {
        try self.init(predicate.expression, of: predicate.variable.key, as: Input.self, on: document, isPage: isPage, types: types)
    }

    /// `expression`, a predicate's own, which reads its value, of `type`, as `variable`.
    private init<Input: Decodable>(_ expression: Any, of variable: PredicateExpressions.VariableID, as type: Input.Type, on document: String, isPage: Bool, types: [String: Database.Schema]) throws {
        input = type
        self.types = types
        self.isPage = isPage
        self.variable = variable
        scopes[variable] = Scope(
            path: { (keyPath: AnyKeyPath) -> JSONRepresentation.Path? in
                (keyPath as? PartialKeyPath<Input>).flatMap { (keyPath: PartialKeyPath<Input>) -> JSONRepresentation.Path? in
                    JSONRepresentation.Path(keyPath: keyPath)
                }
            },
            prefix: [],
            document: document,
            id: "shown.id",
            level: 0
        )
        condition = try terms(of: expression).joined(separator: " AND ")
        // Where few values are left to test, testing each costs less than listing all that meet a test of a relationship. An equality
        // may leave many, so there it is only so against a list read from every relationship.
        let isEach: [Bool] = choices.map { (choice: (listed: String, list: String, tested: String, isWhole: Bool)) -> Bool in isByID || choice.isWhole && !equalities.isEmpty }
        for (choice, isEach): ((listed: String, list: String, tested: String, isWhole: Bool), Bool) in zip(choices, isEach) where isEach {
            condition = condition.replacingOccurrences(of: choice.listed, with: choice.tested)
        }
        choices = zip(choices, isEach).filter { (_, isEach: Bool) -> Bool in !isEach }.map(\.0)
        // What must hold beside an `||` is searched for instead, where it can be.
        if isByID || !equalities.isEmpty || !orderings.isEmpty {
            if let walking { (condition, page, testsValue) = (walking.condition, nil, false) }
            alternatives = []
        }
    }
}

extension PredicateSQL {
    /// Whether a row whose JSONB is `document` holds a value, not a deletion. Every list and count tests it in these words, which lets
    /// an index leave deletions out and a count read that index alone: see ``Database/index(_:on:)``.
    ///
    /// In other words, such as `+coalesce(ours, theirs)`, it keeps SQLite off those indexes. It would else read a whole table through
    /// one that serves nothing the query asks, for the deletions it leaves out, and open each row out of order.
    static func isValue(_ document: String) -> String { "\(document) IS NOT NULL AND \(document) != x'00'" }

    /// The one row whose id is bound to `?1`, by whoever steps the query.
    static var id: PredicateSQL { PredicateSQL(condition: "id = ?1") }

    /// The same rows, by testing each value a query comes to for its relationships, rather than listing those that meet the test first.
    var testingEach: PredicateSQL {
        var query: PredicateSQL = self
        for (listed, _, tested, _): (String, String, String, Bool) in choices { query.condition = query.condition.replacingOccurrences(of: listed, with: tested) }
        return query
    }

    /// The same rows, by testing each value read, along a sort or in the table's order, rather than searching for each side of its
    /// `||`. Nil when it has none to search for.
    var walking: PredicateSQL? {
        guard let page else { return nil }
        var query: PredicateSQL = self
        query.condition = condition.replacingOccurrences(of: page.searched, with: page.walked)
        (query.page, query.testsValue) = (nil, false)
        return query
    }

    /// The name of the pairs of `side`, whose other side is `inverse`, which a query then has: see ``Database/Relationship/pairs(of:inverse:)``.
    @discardableResult mutating func join(_ side: Database.Relationship.Side, inverse: Database.Relationship.Side?) -> String {
        links[Self.shown(side)] = (side: side, inverse: inverse)
        return Self.shown(side)
    }

    /// The rows `condition` selects, which binds `arguments`, for a test no `Predicate` spells.
    init(condition: String, arguments: [String] = []) {
        self.condition = condition
        self.arguments = arguments
        input = Database.Row.ID.self
        types = [:]
        variable = nil
    }
}

extension PredicateSQL {
    /// Where a variable's value is in SQL.
    struct Scope {
        /// The path in the input's JSON of what a key path from the variable's value reads, or `nil` for a computed one.
        let path: (AnyKeyPath) -> JSONRepresentation.Path?
        /// The path of the variable's value in the input's JSON, which each read within it drops, such as `$.stops[0]`
        /// for an element of `stops`.
        let prefix: JSONRepresentation.Path
        /// The SQL holding the variable's value: the row's JSONB, or an element `json_each` reads.
        var document: String
        /// The SQL of the row's id, when the variable is a whole value, whose relationships can be read.
        var id: String? = nil
        /// How many subqueries deep the variable is: 0 for the predicate's own.
        let level: Int
    }

    /// A relationship an expression reads: the property and its other side, the table of the type it refers to, and the SQL of the id
    /// of the value it is of, with that value's ``Scope/level``.
    typealias Relation = (side: Database.Relationship.Side, inverse: Database.Relationship.Side?, target: String, id: String, level: Int)

    /// A stored value an expression reads: the variable it starts from, and the key path from that variable's value.
    typealias Read = (variable: PredicateExpressions.VariableID, keyPath: AnyKeyPath)

    /// A constant as JSON, to look at, and for a list or an object, as the JSONB `JSONBEncoder` writes, as a stored
    /// value of its type is written, to bind; a scalar binds by its JSON, and its JSONB may be empty.
    typealias Constant = (json: JSONRepresentation, jsonb: Data)

    /// The table-valued function that reads a list's elements: `jsonb_each` keeps a list or object element as JSONB,
    /// so reading inside it parses nothing, but SQLite has it only from 3.51; `json_each` hands it over as text.
    static let each: String = sqlite3_libversion_number() >= 3_051_000 ? "jsonb_each" : "json_each"

    /// The locale JSON's numbers are written in, `.` for the decimal point whatever the user's, made once rather than
    /// for every comparison of a `Decimal` SQLite runs.
    static let posix: Locale = Locale(identifier: "en_US_POSIX")

    /// Runs `body` where false can select a value, as under `!`, so nothing in it may unwrap or subscript: see
    /// ``unwraps``.
    mutating func withoutUnwrapping<R>(_ body: (inout PredicateSQL) throws -> R) rethrows -> R {
        let unwrapped: Bool = unwraps
        unwraps = false
        defer { unwraps = unwrapped }
        return try body(&self)
    }

    /// `expression` as a part SQLite can run.
    /// - Throws: A ``DatabaseError`` naming it when SQLite cannot.
    func part(_ expression: Any) throws -> any SQLExpression {
        guard let expression = expression as? any SQLExpression else { throw unsupported(expression) }
        return expression
    }

    /// `expression`'s value as SQL, which an operator can take as its operand without parentheses: a value, a call, or
    /// a parenthesized expression.
    mutating func sql(_ expression: Any) throws -> String {
        try part(expression).sql(in: &self)
    }

    /// The stored value `expression` reads, or `nil` when it reads none, such as a constant or a comparison.
    mutating func read(_ expression: Any) -> Read? {
        (expression as? any SQLExpression)?.read(in: &self)
    }

    /// `expression`, a `Bool`, as a condition: `1` or `0`, never `NULL`. A stored `Bool` is true when it holds `true`.
    mutating func condition(of expression: Any) throws -> String {
        let expression: any SQLExpression = try part(expression)
        if let read = expression.read(in: &self) { return "(\(try sql(of: read)) IS 1)" }
        let value: String = try expression.sql(in: &self)
        return expression.isStored ? "(\(value) IS 1)" : value
    }

    /// `expression`, the predicate's own `Bool`, as the conditions a `WHERE` joins with `AND`, where `NULL` fails as `0`
    /// does: each side of an `&&` on its own, and an ordering bare, so an index on what it reads can serve it.
    ///
    /// Each one that tests a stored value of the predicate's own value against a constant also keeps that value as an
    /// index column, in ``equalities`` or ``orderings``.
    mutating func terms(of expression: Any) throws -> [String] {
        let expression: any SQLExpression = try part(expression)
        if let (lhs, rhs): (Any, Any) = expression.conjunction { return try terms(of: lhs) + terms(of: rhs) }
        if !isRelated, let sides: (lhs: Any, rhs: Any) = expression.disjunction { return [try either(sides)] }
        let term: String = try expression.term(in: &self)
        // A row is found by its id through the table's own index.
        if term == idTest {
            if depth == 0 { isByID = true }
            return [term]
        }
        // Kept once translated, so only what the condition spells as it is, and only at the top, where SQLite can
        // search an index for it: under `!` it cannot. A list or object compares as `json()` text, which no
        // index on the stored value serves.
        if !term.hasPrefix("(json("), let indexed: (column: String, isEquality: Bool) = expression.column(in: &self) {
            if indexed.isEquality { equalities.append(indexed.column) } else {
                orderings.append(indexed.column)
                if !isRelated { ranges[indexed.column] = ranges[indexed.column].map { (tests: String) -> String in tests + " AND " + term } ?? term }
            }
        }
        return [term]
    }

    /// An `||` of `sides`, at the predicate's top, spelled so that SQLite can search an index for each side:
    ///
    ///     // $0.name == "Ann" || $0.age > 60, where … tests that the row holds a value:
    ///     // ((… AND ((document ->> '$.name') IS ?1 COLLATE SWIFT)) OR (… AND ((document ->> '$.age') > ?2)))
    ///
    /// SQLite takes an index that leaves deletions out only where the side itself does, whatever is tested beside the `||`.
    private mutating func either(_ sides: (lhs: Any, rhs: Any)) throws -> String {
        let outside = (equalities: equalities, orderings: orderings, ranges: ranges, alternatives: alternatives, testsValue: testsValue, page: page, isByID: isByID)
        // One inside a side is part of it, not one a page weighs.
        if isPage { page = page ?? (searched: "", walked: "") }
        var spelled: [String] = []
        var columns: [[String]] = []
        var isServed: Bool = true
        /// Translates `side`, or each side of it when it is an `||` too.
        func translate(_ side: Any, _ query: inout PredicateSQL) throws {
            if let (lhs, rhs): (Any, Any) = (side as? any SQLExpression)?.disjunction {
                // Swift tests the right only when the left is false, so only the left's false can select where Swift throws.
                try query.withoutUnwrapping { (query: inout PredicateSQL) throws -> Void in try translate(lhs, &query) }
                return try translate(rhs, &query)
            }
            (query.equalities, query.orderings, query.isByID) = ([], [], false)
            spelled.append(try query.terms(of: side).joined(separator: " AND "))
            let column: [String] = query.equalities + query.orderings.prefix(1)
            // A row is found by its id through the table's own index.
            guard !query.isByID else { return }
            if column.isEmpty { isServed = false } else if !columns.contains(column) { columns.append(column) }
        }
        try withoutUnwrapping { (query: inout PredicateSQL) throws -> Void in try translate(sides.lhs, &query) }
        try translate(sides.rhs, &self)
        // What an `||` inside a side found says nothing of this one.
        (equalities, orderings, ranges, alternatives, testsValue, page, isByID) = outside
        // A page weighs searching for one `||` against walking its sort, and tests any other as it goes.
        isServed = isServed && columns.count <= Database.indexesPerTable && (!isPage || page == nil)
        if isServed {
            testsValue = true
            if alternatives.isEmpty { alternatives = columns }
        }
        let document: String? = isServed ? variable.flatMap { (variable: PredicateExpressions.VariableID) -> String? in scopes[variable]?.document } : nil
        let isValue: String = document.map { (document: String) -> String in Self.isValue(document) + " AND " } ?? ""
        func joined(_ isValue: String) -> String { "(" + spelled.map { (side: String) -> String in "(\(isValue)\(side))" }.joined(separator: " OR ") + ")" }
        let searched: String = joined(isValue)
        if isServed, isPage || page == nil { page = (searched: searched, walked: joined("")) }
        return searched
    }

    /// `read` as an index column, when it is a stored value of the predicate's own value, of `type`, compared with
    /// `constant`, a constant, or with no constant for a `Bool` tested alone: the SQL its test spells, with the
    /// collation it compares text by. Otherwise `nil`, as for a `Decimal`, which compares through `decimal_compare`,
    /// which no index serves. The constant is not encoded again to look at it: the caller has left out a list or an
    /// object, which compare as JSON text.
    mutating func column(of read: Read?, against constant: (any SQLExpression)?, of type: Any.Type) -> String? {
        guard let read, read.variable == variable, constant?.isConstant ?? true else { return nil }
        let unwrapped: Any.Type = Self.unwrapped(type)
        guard unwrapped != Decimal.self, unwrapped == String.self || !(unwrapped is any TextArray.Type) else { return nil }
        // An index spells the columns without the name a relationship's query gives the row.
        let value: String? = isRelated
            ? (try? stored(read)).flatMap { (_, path: JSONRepresentation.Path) -> String? in try? self.value(at: path, in: Database.Connection.document) }
            : try? sql(of: read)
        return value.map { (value: String) -> String in value + Self.collation(type) }
    }

    /// Where `read`'s value is stored: its variable's scope, and its path within the variable's value.
    mutating func stored(_ read: Read) throws -> (scope: Scope, path: JSONRepresentation.Path) {
        guard var scope: Scope = scopes[read.variable], let path: JSONRepresentation.Path = scope.path(read.keyPath),
              path.starts(with: scope.prefix) else {
            throw unsupported(because: "reads \(type(of: read.keyPath).valueType) of \(type(of: read.keyPath).rootType), which is not stored")
        }
        reach = min(reach, scope.level)
        // Bare, its columns would be the related row's there.
        if isRelated, scope.level == 0 { scope.document = "coalesce(shown.ours, shown.theirs)" }
        return (scope, JSONRepresentation.Path(path.dropFirst(scope.prefix.count)))
    }

    /// The SQL value at `path` in the JSONB `document`: the document itself for no path, and otherwise read with `->>`,
    /// which gives a scalar as its SQL value, `true` and `false` as `1` and `0`, a list or object as its JSON text, and
    /// `NULL` for `null` or a missing key.
    func value(at path: JSONRepresentation.Path, in document: String) throws -> String {
        guard !path.isEmpty else { return document }
        guard let location: String = path.sqlLiteral else { throw unsupported(because: "reads a key holding \"") }
        return "(\(document) ->> \(location))"
    }

    /// The SQL value of the stored value `read`.
    mutating func sql(of read: Read) throws -> String {
        let own: Bool = read.variable == variable
        if own, let value: String = values[read.keyPath] { return value }
        let (scope, path): (Scope, JSONRepresentation.Path) = try stored(read)
        let value: String = try value(at: path, in: scope.document)
        if own { values[read.keyPath] = value }
        return value
    }

    /// The arguments that hand the stored list `read` to `json_each` or `json_array_length` in place: its document,
    /// and its path in it, such as `document, '$.tags'`.
    mutating func list(_ read: Read) throws -> String {
        let (scope, path): (Scope, JSONRepresentation.Path) = try stored(read)
        guard !path.isEmpty else { return scope.document }
        guard let location: String = path.sqlLiteral else { throw unsupported(because: "reads a key holding \"") }
        return "\(scope.document), \(location)"
    }

    /// `constant` as SQL: `NULL`, or a numbered parameter binding an integer, a number or text, or `json(?N)` binding a
    /// list or object as JSONB, which reads back as the JSON text `->>` gives a stored one.
    mutating func bind(_ constant: Constant) throws -> String {
        switch constant.json {
        case .null:
            return "NULL"
        case .bool(let condition):
            arguments.append(Int64(condition ? 1 : 0))
        case .number(let text):
            // An integer binds exactly, since a `Double` rounds past 2^53.
            if let integer: Int64 = Int64(text) {
                arguments.append(integer)
            } else if let number: Double = Double(text) {
                arguments.append(number)
            } else {
                throw unsupported(because: "uses the number \(text), which the database cannot hold")
            }
        case .string(let text):
            arguments.append(text)
        case .array, .object:
            arguments.append(constant.jsonb)
            return "json(?\(arguments.count))"
        }
        return "?\(arguments.count)"
    }

    /// Whether `lhs` and `rhs`, both of `type`, are equal, or are not without `isEqual`: text as `String`'s `==` says,
    /// including strings in arrays. Compare Decimal operands using their exact text.
    /// Other containers compare using SQLite's rendered JSON.
    mutating func equality(_ lhs: any SQLExpression, _ rhs: any SQLExpression, of type: Any.Type, isEqual: Bool) throws -> String {
        guard type == String.self || !(Self.unwrapped(type) is any UnorderedCollection.Type) else {
            throw unsupported(because: "compares \(type) values, whose JSON lists their elements in no set order")
        }
        for (side, other): (any SQLExpression, any SQLExpression) in [(lhs, rhs), (rhs, lhs)] where other.isConstant {
            if let count: String = try relatedCount(side, isEqual ? "=" : "!=", other) { return count }
            if let equal: String = try relatedEquality(side, other, of: type) { return isEqual ? equal : "(NOT \(equal))" }
        }
        let constants: [JSONRepresentation?] = [lhs.constant?.json, rhs.constant?.json]
        // `!=` holds for a `NULL`, as an optional's `==` does unless it compares with a value, so either could select
        // where Swift throws.
        let comparesWithValue: Bool = constants.contains { (json: JSONRepresentation?) -> Bool in json != nil && json != .null }
        if unwraps, !isEqual || (type is any OptionalType.Type && !comparesWithValue) {
            return try withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.equality(lhs, rhs, of: type, isEqual: isEqual) }
        }
        // A failed unwrap reads NULL, which must never equal another failed one: `IS` only for real optionals and a
        // comparison with a value, where an index on the column serves it.
        let optional: Bool = type is any OptionalType.Type
        let symbol: String = isEqual ? (optional || comparesWithValue ? "IS" : "=") : "IS NOT"
        let hasNil: Bool = constants.contains(.null)
        let unwrapped: Any.Type = Self.unwrapped(type)
        let decimal: Bool = unwrapped == Decimal.self
        if !hasNil, decimal || unwrapped != String.self && unwrapped is any TextArray.Type {
            let comparison: String
            let match: Int
            if decimal {
                comparison = try decimalComparison(lhs, rhs)
                match = 0
            } else {
                comparison = "swift_array_equal(json(\(try sql(lhs))), json(\(try sql(rhs))))"
                match = 1
            }
            if optional, !comparesWithValue {
                // Both functions return NULL when either side is missing, as two nils are equal in Swift.
                let bothNil: String = "(\(try sql(lhs)) IS NULL AND \(try sql(rhs)) IS NULL)"
                let equal: String = "((\(comparison) IS \(match)) OR \(bothNil))"
                return isEqual ? equal : "(NOT \(equal))"
            }
            return "(\(comparison) \(symbol) \(match))"
        }
        let isContainer: Bool = constants.contains { (json: JSONRepresentation?) -> Bool in
            switch json {
            case .array?, .object?: true
            default: false
            }
        }
        if isContainer { return "(json(\(try sql(lhs))) \(symbol) json(\(try sql(rhs))))" }
        return "(\(try sql(lhs)) \(symbol) \(try sql(rhs))\(Self.collation(type)))"
    }

    /// `lhs` and `rhs`, numbers of `type`, combined by `symbol`: as integers for an integer type, and in floating point
    /// for a `Double`, so `2.0` stays a `Double`.
    mutating func arithmetic(_ lhs: Any, _ symbol: String, _ rhs: Any, of type: Any.Type) throws -> String {
        if type is any BinaryInteger.Type { return "(\(try sql(lhs)) \(symbol) \(try sql(rhs)))" }
        // Only a `Double`, since SQLite computes in 64 bits, and a `Float` rounds each step to 32.
        guard type == Double.self, symbol != "/", symbol != "%" else {
            throw unsupported(because: "does arithmetic on \(type) values, which the database cannot do exactly as Swift does")
        }
        return "(CAST(\(try sql(lhs)) AS REAL) \(symbol) CAST(\(try sql(rhs)) AS REAL))"
    }

    /// Whether some element of the stored array or set `sequence`, of type `list`, or with `all` every one, meets
    /// `test`, which reads the element as `variable`.
    mutating func elements(
        of sequence: Any, _ list: Any.Type, as variable: PredicateExpressions.VariableID, meet test: Any, all: Bool
    ) throws -> String {
        if let found: String = try holding(sequence, as: variable, where: { (query: inout PredicateSQL, _: String) throws -> [String] in
            all ? ["(NOT \(try query.condition(of: test)))"] : try query.terms(of: test)
        }) { return all ? "(NOT \(found))" : found }
        /// The key path to a collection's first element, which every placeholder holds, to find where elements are
        /// stored. A set's placeholder holds one element too, so it is found the same way.
        func firstElement<List: Collection>(of list: List.Type) -> AnyKeyPath { \List.first! }
        guard let read = read(sequence), let collection = type(of: read.keyPath).valueType as? any Collection.Type, !(collection is any SQLObject.Type),
              let first: AnyKeyPath = read.keyPath.appending(path: firstElement(of: collection)) else {
            throw unsupported(because: "tests the elements of a \(list) that is not a stored array or set")
        }
        let (scope, path): (Scope, JSONRepresentation.Path) = try stored(read)
        let source: String = try self.list(read)
        let parent: (AnyKeyPath) -> JSONRepresentation.Path? = scope.path
        let alias: String = "e\(depth)"
        depth += 1
        defer { depth -= 1 }
        var prefix: JSONRepresentation.Path = scope.prefix
        prefix.append(contentsOf: path)
        prefix.append(.index(0))
        scopes[variable] = Scope(
            path: { (keyPath: AnyKeyPath) -> JSONRepresentation.Path? in first.appending(path: keyPath).flatMap(parent) },
            prefix: prefix,
            document: "\(alias).value",
            level: depth
        )
        let met: String = try withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.condition(of: test) }
        return all
            ? "(NOT EXISTS (SELECT 1 FROM \(Self.each)(\(source)) AS \(alias) WHERE NOT \(met)))"
            : "EXISTS (SELECT 1 FROM \(Self.each)(\(source)) AS \(alias) WHERE \(met))"
    }

    /// The smallest or largest element, by `function`, `min` or `max`, of the stored array or set `sequence`, whose
    /// elements are of type `element`, or `NULL` when it has none, as `min()` gives `nil`.
    mutating func extreme(_ function: String, of sequence: Any, _ list: Any.Type, _ element: Any.Type) throws -> String {
        // Text orders as Swift does only through a collation, which SQLite's `min` and `max` do not take from a column.
        guard Self.unwrapped(element) != String.self, Self.orders(element) else {
            throw unsupported(because: "finds the \(function) of \(element) values, which the database cannot order as their < does")
        }
        guard let read = read(sequence), !(list is any SQLObject.Type) else {
            throw unsupported(because: "finds the \(function) of a \(list) that is not a stored array or set")
        }
        let alias: String = "e\(depth)"
        return "(SELECT \(function)(\(alias).value) FROM \(Self.each)(\(try self.list(read))) AS \(alias))"
    }

    /// The value of the stored `[String: Value]` `dictionary` for `key`, a constant, or `NULL` when it holds none.
    mutating func value(in dictionary: Any, for key: Any, of type: Any.Type) throws -> String {
        guard type == String.self, let read = read(dictionary), case .string(let name)? = (key as? any SQLExpression)?.constant?.json else {
            throw unsupported(because: "reads a dictionary that is not a stored [String: Value] by a constant key")
        }
        let location: (scope: Scope, path: JSONRepresentation.Path) = try stored(read)
        var path: JSONRepresentation.Path = location.path
        path.append(.key(name))
        return try value(at: path, in: location.scope.document)
    }

    /// Whether SQLite orders values of `type` as Swift's `<` does: integers of up to 64 bits and floating-point numbers
    /// by value, `Date`s by time, `UUID`s and ``Timestamp``s by their uppercase text, whose bytes order as their own, and text
    /// with the `SWIFT` collation.
    static func orders(_ type: Any.Type) -> Bool {
        let type: Any.Type = unwrapped(type)
        if let integer = type as? any FixedWidthInteger.Type { return integer.bitWidth <= 64 }
        return type is any BinaryFloatingPoint.Type || type == Date.self || type == UUID.self || type == Timestamp.self || type == String.self
    }

    /// `lhs` against `rhs`, two `Decimal`s, as `-1`, `0` or `1`, or `NULL` when either is missing, which
    /// `decimal_compare` works out from each one's exact text, since SQLite reads a stored `Decimal` as a `Double`,
    /// which rounds past 15 digits.
    mutating func decimalComparison(_ lhs: Any, _ rhs: Any) throws -> String {
        var sides: [String] = []
        for side: Any in [lhs, rhs] {
            if let read = read(side) {
                // The stored JSON number's own text, with `->` where every other read takes `->>`.
                let (scope, path): (Scope, JSONRepresentation.Path) = try stored(read)
                guard let location: String = path.sqlLiteral else { throw unsupported(because: "reads a key holding \"") }
                sides.append(path.isEmpty ? scope.document : "(\(scope.document) -> \(location))")
            } else if case .number(let text)? = (side as? any SQLExpression)?.constant?.json {
                arguments.append(text)
                sides.append("?\(arguments.count)")
            } else {
                sides.append(try sql(side))
            }
        }
        return "decimal_compare(\(sides[0]), \(sides[1]))"
    }

    /// ` COLLATE SWIFT` for text, which then compares as `String` does, and nothing for anything else.
    static func collation(_ type: Any.Type) -> String {
        unwrapped(type) == String.self ? " COLLATE SWIFT" : ""
    }

    /// The type an `Optional` of any depth wraps, or `type` itself.
    static func unwrapped(_ type: Any.Type) -> Any.Type {
        (type as? any OptionalType.Type).map { (optional: any OptionalType.Type) -> Any.Type in unwrapped(optional.wrappedType) } ?? type
    }

    /// The error for a predicate that uses `expression`, named by its type, such as `CollectionRangeSubscript`.
    func unsupported(_ expression: Any) -> DatabaseError {
        unsupported(because: "uses \(String(describing: type(of: expression)).prefix { $0 != "<" })")
    }

    /// The error for a predicate that does what `reason` says.
    func unsupported(because reason: String) -> DatabaseError {
        DatabaseError(code: SQLITE_MISUSE, message: "A Predicate<\(input)> \(reason), which the database cannot run.")
    }
}

/// Text, or a nested array of it, optional or not.
private protocol TextElement {}
extension String: TextElement {}
extension Optional: TextElement where Wrapped: TextElement {}
private protocol TextArray: TextElement {}
extension Array: TextElement, TextArray where Element: TextElement {}

/// A collection whose JSON lists its elements in no set order, so two equal ones can differ as text.
private protocol UnorderedCollection {}

extension Set: UnorderedCollection {}

extension Dictionary: UnorderedCollection {}

extension SortDescriptor {
    /// How the database orders text by this descriptor, or nil where that is as ``compare(_:_:)`` does: see ``Swift/String/compareComposed(_:)``.
    var composed: ((Compared, Compared) -> ComparisonResult)? {
        guard stringComparator == nil || stringComparator == .lexical else { return nil }
        let isReverse: Bool = order == .reverse
        func compare(_ left: String?, _ right: String?) -> ComparisonResult {
            // Nil sorts first.
            guard let first: String = isReverse ? right : left else { return (isReverse ? left : right) == nil ? .orderedSame : .orderedAscending }
            guard let second: String = isReverse ? left : right else { return .orderedDescending }
            return first.compareComposed(second)
        }
        if let text: KeyPath<Compared, String> = keyPath as? KeyPath<Compared, String> {
            return { (left: Compared, right: Compared) -> ComparisonResult in compare(left[keyPath: text], right[keyPath: text]) }
        }
        if let text: KeyPath<Compared, String?> = keyPath as? KeyPath<Compared, String?> {
            return { (left: Compared, right: Compared) -> ComparisonResult in compare(left[keyPath: text], right[keyPath: text]) }
        }
        return nil
    }
}

extension SortDescriptor where Compared: Decodable {
    /// This descriptor as an `ORDER BY` term on the JSONB `document`, or `nil` when SQLite cannot sort exactly as it
    /// does, such as by a computed property, or by a value whose Swift order is not its stored order, such as a `Comparable` struct.
    ///
    ///     SortDescriptor(\Note.rank, order: .reverse).sql(on: "document")   // (document ->> '$.rank') DESC
    ///
    /// Text sorts with the collation of the descriptor's comparator: `SWIFT` for `String`'s own `<`, `LEXICAL`, and
    /// on Apple platforms, which alone have them, `LOCALIZED` and `LOCALIZED_STANDARD`, so `SortDescriptor(\.title)`
    /// sorts as the Finder does there. A `Decimal` sorts by its exact text, numbers, `Date`s, `UUID`s and ``Timestamp``s by value,
    /// and an enum by the place its own `<` gives each case.
    /// `nil` sorts first, as in Swift, and last in reverse.
    func sql(on document: String) -> String? {
        guard let keyPath, let path = JSONRepresentation.Path(keyPath: keyPath), PredicateSQL.isStored(keyPath, at: path) else { return nil }
        return term(at: path, in: document).map { (term: (value: String, order: String)) -> String in "\(term.value) \(term.order)" }
    }

    /// The value at `path` of the JSONB `document`, which this sorts by, and the collation and direction that order it, or `nil` as
    /// ``sql(on:)`` says.
    func term(at path: JSONRepresentation.Path, in document: String) -> (value: String, order: String)? {
        guard let keyPath, let location: String = path.sqlLiteral else { return nil }
        let direction: String = order == .forward ? "ASC" : "DESC"
        let type: Any.Type = PredicateSQL.unwrapped(Swift.type(of: keyPath).valueType)
        if type == Decimal.self {
            // The stored number's own text, with `->` where a `Double` would round past 15 digits.
            return (value: "CAST(\(path.isEmpty ? document : "(\(document) -> \(location))") AS TEXT)", order: "COLLATE DECIMAL \(direction)")
        }
        let value: String = path.isEmpty ? document : "(\(document) ->> \(location))"
        guard PredicateSQL.orders(type) else { return PredicateSQL.cases(of: type).map { (cases: String) -> (value: String, order: String) in (value: "(CASE \(value) \(cases) END)", order: direction) } }
        guard type == String.self else { return (value: value, order: direction) }
        let collation: String
        if let comparator: String.StandardComparator = stringComparator {
            if comparator == .lexical {
                collation = "LEXICAL"
            } else {
                #if canImport(Darwin)
                if comparator == .localized {
                    collation = "LOCALIZED"
                } else if comparator == .localizedStandard {
                    collation = "LOCALIZED_STANDARD"
                } else {
                    return nil
                }
                #else
                return nil
                #endif
            }
        } else {
            collation = "SWIFT"
        }
        return (value: value, order: "COLLATE \(collation) \(direction)")
    }
}

extension JSONRepresentation.Path {
    /// The path as a quoted SQLite JSON path, such as `'$.rooms[0].name'`, or `nil` when a key holds `"`, which
    /// SQLite's paths cannot quote. A key of ASCII letters, digits and underscores, not starting with a digit, is
    /// written bare, as an index's expression would be.
    var sqlLiteral: String? {
        var text: String = "'$"
        for segment: Segment in self {
            switch segment {
            case .index(let index):
                text += "[\(index)]"
            case .key(let key):
                let bytes: String.UTF8View = key.utf8
                let isBare: Bool = bytes.first.map { (byte: UInt8) -> Bool in !(0x30...0x39).contains(byte) } ?? false
                    && bytes.allSatisfy { (byte: UInt8) -> Bool in (0x61...0x7A).contains(byte) || (0x41...0x5A).contains(byte) || (0x30...0x39).contains(byte) || byte == 0x5F }
                if isBare {
                    text += "." + key
                } else {
                    guard !bytes.contains(0x22) else { return nil }
                    text += ".\"" + key.replacingOccurrences(of: "'", with: "''") + "\""
                }
            }
        }
        return text + "'"
    }
}
