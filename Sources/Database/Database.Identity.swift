import Foundation
import Versioning

extension Database {
    /// Where a stored type, and each `Identifiable` type in it, keeps what its `id` is made of in its JSON, learned once
    /// from the type so that a row's JSON tells its ids without the type that reads it.
    ///
    ///     let identity: Database.Identity = Database.Identity(for: Tag.self)   // root: $.name, as `id` is `name`
    ///
    /// An element's id is known by the fields it is computed from, so `"\(section)-\(number)"` matches elements by
    /// `section` and `number`. The stored type's own id is checked against a row's key only when one field holds it
    /// whole; any other is checked where the type itself reads the row, as ``Context/fetch(_:id:)`` does.
    struct Identity: Sendable, Equatable {
        /// Whether the stored type is `Identifiable`, so a row's JSON has an id to check at all.
        var isIdentifiable: Bool = false
        /// The path of the field that is the stored type's `id`, nil when it is not `Identifiable` or no one field is it.
        var root: JSONRepresentation.Path? = nil
        /// The paths of the fields each `Identifiable` object type in it computes its `id` from, inside the object, by the
        /// title its schema gives the object: nil for a type whose id depends on no field, or for two types of one title
        /// that do not agree.
        var elements: [String: [JSONRepresentation.Path]?] = [:]

        /// A type with nothing to identify.
        init() {}

        /// Learns `type`'s ids from its placeholder, whose every scalar is unique. Encoding it finds each `Identifiable`
        /// value and its id; changing one field at a time, and reading the value again, finds the fields each id is made
        /// of. A `Bool` or enum, which may not take any other value, is flipped as the placeholder's own copies flip it.
        init<T: Codable>(for type: T.Type) {
            isIdentifiable = type is any Identifiable.Type
            // Decoded as the schema is, so relationships are heard and kept out of the way.
            let linking: Linking = Linking(isDecoding: true, isLearning: true)
            Linking.$current.withValue(linking) { () -> Void in
                guard let recorded = try? JSONSchema.placeholder(for: type),
                      let found: [JSONBEncoding.Identified] = try? JSONBEncoder().identified(in: recorded.value),
                      !found.isEmpty,
                      let tree: JSONRepresentation = try? JSONBDecoder().decode(JSONRepresentation.self, from: JSONBEncoder().encode(recorded.value)) else { return }
                /// The id of the value at `at` in `value`, as encoding it finds it.
                func id(at at: JSONRepresentation.Path, in value: T) -> JSONRepresentation? {
                    (try? JSONBEncoder().identified(in: value))?.first { (item: JSONBEncoding.Identified) -> Bool in Self.path(item.codingPath) == at }?.id
                }
                let flags: [JSONRepresentation.Path: T] = Dictionary(recorded.flags.map { (flag: (path: JSONRepresentation.Path, value: T)) -> (JSONRepresentation.Path, T) in (flag.path, flag.value) }, uniquingKeysWith: { (first: T, _: T) -> T in first })
                for (codingPath, title, original): JSONBEncoding.Identified in found {
                    let at: JSONRepresentation.Path = Self.path(codingPath)
                    if at.isEmpty {
                        // The field that is the id whole, found by its unique placeholder.
                        root = recorded.scalars[original]
                    }
                    guard let value: JSONRepresentation = tree[at] else { continue }
                    var components: [JSONRepresentation.Path] = []
                    for leaf: JSONRepresentation.Path in Self.leaves(of: value) {
                        let absolute: JSONRepresentation.Path = at + leaf
                        let changed: JSONRepresentation?
                        if let flipped: T = flags[absolute] {
                            changed = id(at: at, in: flipped)
                        } else if let other: JSONRepresentation = Self.other(than: value[leaf]) {
                            var edited: JSONRepresentation = tree
                            edited[absolute] = other
                            changed = (try? JSONBDecoder().decode(type, from: JSONBEncoder().encode(edited))).flatMap { (read: T) -> JSONRepresentation? in id(at: at, in: read) }
                        } else {
                            changed = nil
                        }
                        // A field that cannot change without the value failing to read counts, so that ids it may tell
                        // apart are never taken as one.
                        if changed != original { components.append(leaf) }
                    }
                    let learned: [JSONRepresentation.Path]? = components.isEmpty ? nil : components
                    if let known: [JSONRepresentation.Path]? = elements[title], known != learned {
                        elements[title] = .some(nil)
                    } else {
                        elements[title] = learned
                    }
                }
            }
        }

        /// `codingPath` as a path in the value's JSON.
        private static func path(_ codingPath: [any CodingKey]) -> JSONRepresentation.Path {
            JSONRepresentation.Path(codingPath.map { (key: any CodingKey) -> JSONRepresentation.Path.Segment in
                if key is JSONBIndexKey, let index: Int = key.intValue { return .index(index) }
                return .key(key.stringValue)
            })
        }

        /// The path of every scalar in `value`, from `value`.
        private static func leaves(of value: JSONRepresentation) -> [JSONRepresentation.Path] {
            switch value {
            case .object(let fields):
                return fields.flatMap { (field: (key: String, value: JSONRepresentation)) -> [JSONRepresentation.Path] in
                    leaves(of: field.value).map { (inner: JSONRepresentation.Path) -> JSONRepresentation.Path in [.key(field.key)] + inner }
                }
            case .array(let elements):
                return elements.enumerated().flatMap { (index: Int, element: JSONRepresentation) -> [JSONRepresentation.Path] in
                    leaves(of: element).map { (inner: JSONRepresentation.Path) -> JSONRepresentation.Path in [.index(index)] + inner }
                }
            case .null:
                return []
            default:
                return [[]]
            }
        }

        /// A value of the same kind as `scalar` and unlike it, nil for one that has no other.
        private static func other(than scalar: JSONRepresentation?) -> JSONRepresentation? {
            switch scalar {
            case .string(let text): .string(text + "~")
            case .number(let text): Decimal(string: text).map { (number: Decimal) -> JSONRepresentation in .number((number + 1).description) }
            case .bool(let flag): .bool(!flag)
            default: nil
            }
        }

        /// Whether `value`, a row's JSON, is that of the row with key `id`: true when the type has no id, or one no field
        /// holds whole, or `value` lacks it, as nothing here can tell otherwise. Whether such a value reads at all is for
        /// its schema to say.
        func matches(_ value: JSONRepresentation, id: Database.Row.ID) -> Bool {
            guard isIdentifiable, let root, let written: JSONRepresentation = value[root] else { return true }
            return Self.key(written) == Self.key(id)
        }

        /// What tells an element of the `Identifiable` object type `title` from another, read from `value`, its JSON: the
        /// fields its id is made of. Nil when the type is not known to be `Identifiable`, or its id depends on no field.
        func id(of value: JSONRepresentation, title: String?) -> AnyHashable? {
            guard let title, let components: [JSONRepresentation.Path] = elements[title] ?? nil else { return nil }
            return AnyHashable(components.map { (path: JSONRepresentation.Path) -> AnyHashable in value[path].map(Self.key) ?? AnyHashable(JSONRepresentation.null) })
        }

        /// `id` as it compares with another: a number by its value, so `7` and `7.0` are one id; anything else as it is.
        private static func key(_ id: JSONRepresentation) -> AnyHashable {
            if case .number(let text) = id, let number: Decimal = Decimal(string: text) { return AnyHashable(number) }
            return AnyHashable(id)
        }
    }
}

extension JSONSchema {
    /// The title of the object this schema holds, through optionals, annotations and a reference to an enclosing one: what
    /// ``Database/Identity/elements`` knows its id by.
    var objectTitle: String? {
        switch self {
        case .annotated(let inner, _), .optional(let inner): inner.objectTitle
        case .reference(let name): name
        default: title
        }
    }
}
