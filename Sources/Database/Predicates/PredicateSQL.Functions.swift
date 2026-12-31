#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Versioning

extension PredicateSQL {
    /// A Swift `String` method that a predicate tests text with, by the name of its SQL function.
    ///
    /// SQL must call the method itself, as Swift compares characters in its own way: `"cafe\u{301}"` holds the single character `"é"`, so
    /// it starts with `"caf"` but does not contain `"e"`.
    enum StringMethod: String, CaseIterable {
        /// `contains(_:)`, which `Collection` declares for any characters, so every string contains the empty string.
        case contains
        /// `starts(with:)`.
        case startsWith = "starts_with"
        /// `localizedStandardContains(_:)`, which ignores case and diacritics as the Finder's search does, and never matches the empty
        /// string. Only a predicate on Apple platforms can call it.
        case localizedStandardContains = "localized_standard_contains"
    }

    /// Adds to the SQLite connection `handle` the collations and functions that predicates and sorts call, so SQL
    /// filters and sorts exactly as Swift does, and returns `SQLITE_OK` or the first error's code. Every connection a
    /// ``Database`` opens has them, a context's drafts included.
    ///
    /// - Collations `SWIFT`, for `String`'s own `<` and `==`, and `LEXICAL`, for `String.StandardComparator.lexical`, both by
    ///   ``Swift/String/compareComposed(_:_:)``,
    ///   and on Apple platforms `LOCALIZED` and `LOCALIZED_STANDARD`, whose indexes a file rebuilds when it opens under
    ///   another locale.
    /// - Functions `contains`, `starts_with` and, on Apple platforms, `localized_standard_contains`, as
    ///   ``StringMethod`` names them: `1` when the first text argument's method holds for the second.
    /// - `decimal_compare(_:_:)` and the `DECIMAL` collation, which compare two numbers' text as `Decimal` does.
    /// - `character_count(_:)`, `String.count`, where SQLite's `length()` counts Unicode scalars.
    ///
    /// ASCII text skips making `String`s: `String`'s `<` compares Unicode scalars, which ASCII bytes are, and text
    /// without a carriage return, which `"\r\n"` joins into one character, holds one character per byte.
    static func register(on handle: OpaquePointer?) -> Int32 {
        // The context pointer numbers each collation from 1, since a C callback captures nothing.
        #if canImport(Darwin)
        let collations: [String] = ["SWIFT", "LEXICAL", "LOCALIZED", "LOCALIZED_STANDARD"]
        #else
        let collations: [String] = ["SWIFT", "LEXICAL"]
        #endif
        for (index, name): (Int, String) in collations.enumerated() {
            let code: Int32 = sqlite3_create_collation_v2(handle, name, SQLITE_UTF8, UnsafeMutableRawPointer(bitPattern: index + 1), { context, lhsCount, lhsBytes, rhsCount, rhsBytes in
                let lhs: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: lhsBytes, count: Int(lhsCount))
                let rhs: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: rhsBytes, count: Int(rhsCount))
                let kind: Int = Int(bitPattern: context)
                #if canImport(Darwin)
                if kind > 2 {
                    let comparator: String.StandardComparator = kind == 3 ? .localized : .localizedStandard
                    return Int32(comparator.compare(String(decoding: lhs, as: UTF8.self), String(decoding: rhs, as: UTF8.self)).rawValue)
                }
                #endif
                return Int32(String.compareComposed(lhs, rhs).rawValue)
            }, nil)
            guard code == SQLITE_OK else { return code }
        }

        // Each function tests text with the `String` method it is named after. The context pointer numbers them from 1.
        for (index, method): (Int, StringMethod) in StringMethod.allCases.enumerated() {
            let code: Int32 = sqlite3_create_function_v2(handle, method.rawValue, 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, UnsafeMutableRawPointer(bitPattern: index + 1), { context, _, arguments in
                guard let arguments, sqlite3_value_type(arguments[0]) == SQLITE_TEXT, sqlite3_value_type(arguments[1]) == SQLITE_TEXT,
                      let stringBytes = sqlite3_value_text(arguments[0]), let otherBytes = sqlite3_value_text(arguments[1]) else {
                    return sqlite3_result_int(context, 0)
                }
                let string: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: stringBytes, count: Int(sqlite3_value_bytes(arguments[0])))
                let other: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: otherBytes, count: Int(sqlite3_value_bytes(arguments[1])))
                let method: StringMethod = StringMethod.allCases[Int(bitPattern: sqlite3_user_data(context)) - 1]
                let isPlain: (UnsafeRawBufferPointer) -> Bool = { (bytes: UnsafeRawBufferPointer) -> Bool in
                    bytes.allSatisfy { (byte: UInt8) -> Bool in byte < 0x80 && byte != 0x0D }
                }
                var result: Bool
                if method != .localizedStandardContains, !other.isEmpty, isPlain(string), isPlain(other) {
                    // One character per byte, so characters match where bytes do.
                    if method == .startsWith {
                        result = string.starts(with: other)
                    } else {
                        result = string.count >= other.count && (0...(string.count - other.count)).contains { (start: Int) -> Bool in
                            string[start..<start + other.count].elementsEqual(other)
                        }
                    }
                } else {
                    let text: String = String(decoding: string, as: UTF8.self)
                    let pattern: String = String(decoding: other, as: UTF8.self)
                    switch method {
                    case .contains:
                        // The expression a predicate builds, since it calls `Collection.contains(_:)`, which Foundation's
                        // `StringProtocol.contains(_:)` would shadow here, and the two differ on the empty string.
                        let expression = PredicateExpressions.CollectionContainsCollection(base: PredicateExpressions.Value(text), other: PredicateExpressions.Value(pattern))
                        result = (try? expression.evaluate(PredicateBindings())) ?? false
                    case .startsWith:
                        result = text.starts(with: pattern)
                    case .localizedStandardContains:
                        #if canImport(Darwin)
                        result = text.localizedStandardContains(pattern)
                        #else
                        result = false
                        #endif
                    }
                }
                sqlite3_result_int(context, result ? 1 : 0)
            }, nil, nil, nil)
            guard code == SQLITE_OK else { return code }
        }

        // Two arrays of text, as JSON, equal as Swift compares them: escapes decoded, and text compared as `String`
        // compares it, so canonically equivalent spellings match, at any depth.
        let arrays: Int32 = sqlite3_create_function_v2(handle, "swift_array_equal", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, arguments in
            guard let arguments, let left: UnsafePointer<UInt8> = sqlite3_value_text(arguments[0]),
                  let right: UnsafePointer<UInt8> = sqlite3_value_text(arguments[1]) else { return sqlite3_result_null(context) }
            let a: UnsafeBufferPointer<UInt8> = UnsafeBufferPointer(start: left, count: Int(sqlite3_value_bytes(arguments[0])))
            let b: UnsafeBufferPointer<UInt8> = UnsafeBufferPointer(start: right, count: Int(sqlite3_value_bytes(arguments[1])))
            if a.elementsEqual(b) { return sqlite3_result_int(context, 1) }
            // Different ASCII with no escapes cannot be the same text spelled another way.
            let plain: (UInt8) -> Bool = { (byte: UInt8) -> Bool in byte < 128 && byte != UInt8(ascii: "\\") }
            if a.allSatisfy(plain), b.allSatisfy(plain) { return sqlite3_result_int(context, 0) }
            guard let lhs: JSONRepresentation = try? JSONRepresentation(parsing: String(decoding: a, as: UTF8.self)),
                  let rhs: JSONRepresentation = try? JSONRepresentation(parsing: String(decoding: b, as: UTF8.self)) else {
                return sqlite3_result_null(context)
            }
            sqlite3_result_int(context, lhs == rhs ? 1 : 0)
        }, nil, nil, nil)
        guard arrays == SQLITE_OK else { return arrays }

        // `Decimal`'s `<`, as -1, 0 or 1, from each side's text, such as a stored JSON number read with `->`, so prices
        // compare exactly as Swift compares them. `NULL` when either is missing or no number.
        let compare: Int32 = sqlite3_create_function_v2(handle, "decimal_compare", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, arguments in
            var decimals: [Decimal] = []
            for index: Int in 0..<2 {
                guard let arguments, sqlite3_value_type(arguments[index]) != SQLITE_NULL, let bytes = sqlite3_value_text(arguments[index]),
                      let decimal = Decimal(string: String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(arguments[index]))), as: UTF8.self),
                                            locale: PredicateSQL.posix) else {
                    return sqlite3_result_null(context)
                }
                decimals.append(decimal)
            }
            sqlite3_result_int(context, decimals[0] < decimals[1] ? -1 : decimals[0] == decimals[1] ? 0 : 1)
        }, nil, nil, nil)
        guard compare == SQLITE_OK else { return compare }

        // `Decimal`'s `<` on two stored JSON numbers' text, so a sort by a price orders exactly as Swift does. Text that
        // is no number, such as `null` for `nil`, sorts first, as `nil` does in Swift.
        let order: Int32 = sqlite3_create_collation_v2(handle, "DECIMAL", SQLITE_UTF8, nil, { _, lhsCount, lhsBytes, rhsCount, rhsBytes in
            let lhs: Decimal? = Decimal(string: String(decoding: UnsafeRawBufferPointer(start: lhsBytes, count: Int(lhsCount)), as: UTF8.self), locale: PredicateSQL.posix)
            let rhs: Decimal? = Decimal(string: String(decoding: UnsafeRawBufferPointer(start: rhsBytes, count: Int(rhsCount)), as: UTF8.self), locale: PredicateSQL.posix)
            switch (lhs, rhs) {
            case (nil, nil): return 0
            case (nil, _): return -1
            case (_, nil): return 1
            case (let lhs?, let rhs?): return lhs < rhs ? -1 : lhs == rhs ? 0 : 1
            }
        }, nil)
        guard order == SQLITE_OK else { return order }

        // The key of the row whose id is the text a relationship holds, as `Database.Connection.bind(_:to:at:)` binds it.
        let key: Int32 = sqlite3_create_function_v2(handle, "row_key", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, arguments in
            guard let arguments else { return sqlite3_result_null(context) }
            if sqlite3_value_type(arguments[0]) == SQLITE_INTEGER { return sqlite3_result_value(context, arguments[0]) }
            guard let bytes: UnsafePointer<UInt8> = sqlite3_value_text(arguments[0]) else { return sqlite3_result_null(context) }
            let text: UnsafeBufferPointer<UInt8> = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(arguments[0])))
            if let id: UUID = UUID(utf8: text, isCaseSensitive: true) {
                withUnsafeBytes(of: id.uuid) { (bytes: UnsafeRawBufferPointer) -> Void in sqlite3_result_blob(context, bytes.baseAddress, 16, Database.Connection.transient) }
            } else if let integer: Int64 = Int64(canonical: text) {
                sqlite3_result_int64(context, integer)
            } else {
                sqlite3_result_value(context, arguments[0])
            }
        }, nil, nil, nil)
        guard key == SQLITE_OK else { return key }

        // The other way: a row's key as the text a relationship holds.
        let text: Int32 = sqlite3_create_function_v2(handle, "row_text", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, arguments in
            guard let arguments else { return sqlite3_result_null(context) }
            if sqlite3_value_type(arguments[0]) == SQLITE_BLOB {
                guard sqlite3_value_bytes(arguments[0]) == 16, let bytes: UnsafeRawPointer = sqlite3_value_blob(arguments[0]) else { return sqlite3_result_null(context) }
                let text: String = UUID(uuid: bytes.loadUnaligned(as: uuid_t.self)).text
                sqlite3_result_text(context, text, Int32(text.utf8.count), Database.Connection.transient)
            } else {
                sqlite3_result_text(context, sqlite3_value_text(arguments[0]), sqlite3_value_bytes(arguments[0]), Database.Connection.transient)
            }
        }, nil, nil, nil)
        guard text == SQLITE_OK else { return text }

        // `String.count`, which counts characters, where SQLite's `length()` counts scalars. `NULL` for anything else.
        return sqlite3_create_function_v2(handle, "character_count", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, arguments in
            guard let arguments, sqlite3_value_type(arguments[0]) == SQLITE_TEXT, let bytes = sqlite3_value_text(arguments[0]) else {
                return sqlite3_result_null(context)
            }
            let text: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(arguments[0])))
            // One character per byte in ASCII without a carriage return.
            if text.allSatisfy({ (byte: UInt8) -> Bool in byte < 0x80 && byte != 0x0D }) { return sqlite3_result_int64(context, Int64(text.count)) }
            sqlite3_result_int64(context, Int64(String(decoding: text, as: UTF8.self).count))
        }, nil, nil, nil)
    }
}
