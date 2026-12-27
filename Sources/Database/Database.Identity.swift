import Foundation
import Versioning

extension Database {
    /// Where a stored type, and each `Identifiable` type in it, keeps what its `id` is made of in its JSON, learned once
    /// from the type so that a row's JSON tells its ids without the type that reads it.
    ///
    ///     let identity: Database.Identity = Database.Identity(for: Tag.self)   // root: $.name, as `id` is `name`
    ///
    /// An element's id is known by the fields it is computed from, so `"\(section)-\(number)"` matches elements by
    /// `section` and `number`. The stored type's own id is checked against a row's key when one field holds it whole, or
    /// it is text that those fields spell, such as `"record-" + key`; any other is checked where the type itself reads
    /// the row, as ``Context/fetch(_:id:)`` does, and ``verifies`` is false.
    struct Identity: Sendable, Equatable {
        /// Whether the stored type is `Identifiable`, so a row's JSON has an id to check at all.
        var isIdentifiable: Bool = false
        /// The path of the field that is the stored type's `id`, nil when it is not `Identifiable` or no one field is it.
        var root: JSONRepresentation.Path? = nil
        /// How the stored type's `id` spells its fields, when it is text made of them and no one field is it.
        var template: [Piece]? = nil
        /// The paths of the fields each `Identifiable` object type in it computes its `id` from, inside the object, by the
        /// anchor its schema gives the object, as ``JSONSchema/objectAnchor`` reads it: nil for a type whose id depends on
        /// no field, or for two types of one anchor that do not agree.
        var elements: [String: [JSONRepresentation.Path]?] = [:]

        /// A part of an id's text: as written, or a field's value, as `"\(field)"` writes it.
        enum Piece: Sendable, Equatable {
            case text(String)
            case field(JSONRepresentation.Path)
        }

        /// Whether a row's JSON alone tells whether it is that of the row's key, as ``matches(_:id:)`` checks: a value of a
        /// type for which it does not is never stamped without its type reading it.
        var verifies: Bool { !isIdentifiable || root != nil || template != nil }

        /// A type with nothing to identify.
        init() {}

        /// Learns `type`'s ids from its placeholder, whose every scalar is unique. Encoding it finds each `Identifiable`
        /// value and its id; changing one field at a time, and reading the value again, finds the fields each id is made
        /// of. A `Bool` or enum, which may not take any other value, is flipped as the placeholder's own copies flip it.
        init<T: Codable>(for type: T.Type) {
            isIdentifiable = type is any Identifiable.Type
            // Decoded as the schema is, so relationships are heard and kept out of the way.
            let scope: Database.Relationship.Scope = Database.Relationship.Scope(isDecoding: true, isLearning: true)
            Database.Relationship.Scope.$current.withValue(scope) { () -> Void in
                guard let recorded = try? JSONSchema.placeholder(for: type),
                      let found: [JSONBEncoding.Identified] = try? JSONBEncoder().identified(in: recorded.value),
                      !found.isEmpty,
                      let tree: JSONRepresentation = try? JSONBDecoder().decode(JSONRepresentation.self, from: JSONBEncoder().encode(recorded.value)) else { return }
                /// The id of the value at `at` in `value`, as encoding it finds it.
                func id(at path: JSONRepresentation.Path, in value: T) -> JSONRepresentation? {
                    (try? JSONBEncoder().identified(in: value))?.first { (item: JSONBEncoding.Identified) -> Bool in Self.path(item.codingPath) == path }?.id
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
                    // Each field the id is made of, changed alone: the value then, or nil for a flipped flag, and its id.
                    var trials: [(edited: JSONRepresentation?, id: JSONRepresentation?)] = []
                    for leaf: JSONRepresentation.Path in Self.leaves(of: value) {
                        let absolute: JSONRepresentation.Path = at + leaf
                        let trial: (edited: JSONRepresentation?, id: JSONRepresentation?)
                        if let flipped: T = flags[absolute] {
                            trial = (edited: nil, id: id(at: at, in: flipped))
                        } else if let other: JSONRepresentation = Self.other(than: value[leaf]) {
                            var edited: JSONRepresentation = tree
                            edited[absolute] = other
                            trial = (edited: edited, id: (try? JSONBDecoder().decode(type, from: JSONBEncoder().encode(edited))).flatMap { (read: T) -> JSONRepresentation? in id(at: at, in: read) })
                        } else {
                            trial = (edited: nil, id: nil)
                        }
                        // A field that cannot change without the value failing to read counts, so that ids it may tell
                        // apart are never taken as one.
                        if trial.id != original {
                            components.append(leaf)
                            trials.append(trial)
                        }
                    }
                    if at.isEmpty, root == nil, case .string(let text) = original,
                       let pieces: [Piece] = Self.template(of: text, from: components, in: tree),
                       trials.allSatisfy({ (trial: (edited: JSONRepresentation?, id: JSONRepresentation?)) -> Bool in
                           // Kept only when it spells the id of every value tried.
                           guard let edited: JSONRepresentation = trial.edited, case .string(let spelled)? = trial.id else { return false }
                           return Self.render(pieces, from: edited) == spelled
                       }) {
                        template = pieces
                    }
                    let learned: [JSONRepresentation.Path]? = components.isEmpty ? nil : components
                    let anchor: String = JSONSchema.anchor(of: title)
                    if let known: [JSONRepresentation.Path]? = elements[anchor], known != learned {
                        elements[anchor] = .some(nil)
                    } else {
                        elements[anchor] = learned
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

        /// The pieces that spell `id` with the text of each of `components` in `tree` once, in order; nil when one is not a
        /// string or an integer, or is not in it exactly once.
        private static func template(of id: String, from components: [JSONRepresentation.Path], in tree: JSONRepresentation) -> [Piece]? {
            guard !components.isEmpty else { return nil }
            var found: [(range: Range<String.Index>, path: JSONRepresentation.Path)] = []
            for path: JSONRepresentation.Path in components {
                guard let text: String = Self.text(of: tree[path]), !text.isEmpty else { return nil }
                let ranges: [Range<String.Index>] = id.ranges(of: text)
                guard ranges.count == 1 else { return nil }
                found.append((range: ranges[0], path: path))
            }
            found.sort { (lhs: (range: Range<String.Index>, path: JSONRepresentation.Path), rhs: (range: Range<String.Index>, path: JSONRepresentation.Path)) -> Bool in lhs.range.lowerBound < rhs.range.lowerBound }
            var pieces: [Piece] = []
            var start: String.Index = id.startIndex
            for (range, path): (Range<String.Index>, JSONRepresentation.Path) in found {
                guard range.lowerBound >= start else { return nil }
                if range.lowerBound > start { pieces.append(.text(String(id[start..<range.lowerBound]))) }
                pieces.append(.field(path))
                start = range.upperBound
            }
            if start < id.endIndex { pieces.append(.text(String(id[start...]))) }
            return pieces
        }

        /// The id `pieces` spell with the fields of `value`, nil when one is missing or neither text nor an integer.
        private static func render(_ pieces: [Piece], from value: JSONRepresentation) -> String? {
            var spelled: String = ""
            for piece: Piece in pieces {
                switch piece {
                case .text(let text): spelled += text
                case .field(let path):
                    guard let text: String = Self.text(of: value[path]) else { return nil }
                    spelled += text
                }
            }
            return spelled
        }

        /// A field's value as `"\(field)"` writes it: a string as it is, an integer in digits; nil for anything else.
        private static func text(of value: JSONRepresentation?) -> String? {
            switch value {
            case .string(let text): text
            case .number(let text): (Int64(text) ?? Double(text).flatMap { (number: Double) -> Int64? in Int64(exactly: number) }).map(String.init)
            default: nil
            }
        }

        /// Whether `value`, a row's JSON, is that of the row with key `id`: true when the type has no id, or one that its
        /// JSON does not tell, as ``verifies`` says, or `value` lacks what it is made of. Whether such a value reads at all
        /// is for its schema to say.
        func matches(_ value: JSONRepresentation, id: Database.Row.ID) -> Bool {
            guard isIdentifiable else { return true }
            if let root {
                guard let written: JSONRepresentation = value[root] else { return true }
                return Self.key(written) == Self.key(id)
            }
            guard let template, let spelled: String = Self.render(template, from: value) else { return true }
            return id == .string(spelled)
        }

        /// What tells an element of the `Identifiable` object type `anchor` from another, read from `value`, its JSON: the
        /// fields its id is made of. Nil when the type is not known to be `Identifiable`, or its id depends on no field.
        func id(of value: JSONRepresentation, anchor: String?) -> AnyHashable? {
            guard let anchor, let components: [JSONRepresentation.Path] = elements[anchor] ?? nil else { return nil }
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
    /// The anchor of the object this schema holds, through optionals, annotations and a reference to an enclosing one: what
    /// ``Database/Identity/elements`` knows its id by.
    var objectAnchor: String? {
        switch self {
        case .annotated(let inner, _), .optional(let inner): inner.objectAnchor
        case .reference(let anchor): anchor
        default: title.map(Self.anchor(of:))
        }
    }
}
