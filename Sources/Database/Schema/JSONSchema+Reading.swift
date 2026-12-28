import Foundation
import Versioning

extension JSONSchema {
    /// What decoding `value` as this schema's type, counting its keys, tells, from the schema alone: whether the type reads
    /// it, and whether it models every key in it, at every depth, so that nothing in it would be lost by writing it again.
    ///
    ///     let read: (reads: Bool, readsEveryKey: Bool) = schema.reading(json)
    ///
    /// A type's own checks in `init(from:)` beyond its schema are not run here: a value that passes this and fails them
    /// is found where the type reads it.
    func reading(_ value: JSONRepresentation) -> (reads: Bool, readsEveryKey: Bool) {
        guard contains(value) else { return (reads: false, readsEveryKey: false) }
        return (reads: true, readsEveryKey: models(value, in: []))
    }

    /// Whether `value` and `other`, two versions of a value of this schema's type, are the same value as the type reads
    /// them, so that writing either again writes the other: numbers by value, an optional property missing or null alike,
    /// a set's elements in any order, and keys the type does not model left out.
    func reads(_ value: JSONRepresentation?, asTheSameAs other: JSONRepresentation?) -> Bool {
        same(value, other, in: [])
    }

    /// The anchor a ``reference(_:)`` to an object of title `title` names it by, as the schema makes it.
    static func anchor(of title: String) -> String {
        String(title.enumerated().map { (index: Int, character: Character) -> Character in
            let isAllowed: Bool = character.isASCII && (character.isLetter || character == "_" || index > 0 && (character.isNumber || "-.".contains(character)))
            return isAllowed ? character : "_"
        })
    }

    /// The enclosing object a ``reference(_:)`` named `anchor` stands for, among `parents`, innermost last.
    private static func referenced(_ anchor: String, in parents: [JSONSchema]) -> JSONSchema? {
        parents.last { (parent: JSONSchema) -> Bool in parent.title.map(Self.anchor(of:)) == anchor }
    }

    /// Whether this schema models every key of `value`, which it contains, where `parents` are the enclosing objects.
    private func models(_ value: JSONRepresentation, in parents: [JSONSchema]) -> Bool {
        switch (self, value) {
        case (.annotated(let inner, _), _), (.optional(let inner), _):
            return inner.models(value, in: parents)
        case (.reference(let anchor), _):
            return Self.referenced(anchor, in: parents)?.models(value, in: parents) ?? true
        case (.object(let properties, _), .object(let fields)):
            let parents: [JSONSchema] = parents + [self]
            return fields.allSatisfy { (field: (key: String, value: JSONRepresentation)) -> Bool in
                guard let schema: JSONSchema = properties.first(where: { (property: (key: String, value: JSONSchema)) -> Bool in property.key == field.key })?.value else { return false }
                return schema.models(field.value, in: parents)
            }
        case (.dictionary(let values, _), .object(let fields)):
            return fields.allSatisfy { (field: (key: String, value: JSONRepresentation)) -> Bool in values.models(field.value, in: parents) }
        case (.array(let items), .array(let elements)), (.set(let items), .array(let elements)):
            return elements.allSatisfy { (element: JSONRepresentation) -> Bool in items.models(element, in: parents) }
        case (.tuple(let items), .array(let elements)):
            return zip(items, elements).allSatisfy { (item: JSONSchema, element: JSONRepresentation) -> Bool in item.models(element, in: parents) }
        case (.keyValuePairs(let values, let keys), .array(let elements)):
            return elements.indices.allSatisfy { (index: Int) -> Bool in (index.isMultiple(of: 2) ? keys : values).models(elements[index], in: parents) }
        default:
            // A scalar, or `any`, which keeps whatever it is given.
            return true
        }
    }

    /// Whether `value` and `other` are the same value of this schema, as ``reads(_:asTheSameAs:)`` compares them.
    private func same(_ value: JSONRepresentation?, _ other: JSONRepresentation?, in parents: [JSONSchema]) -> Bool {
        switch self {
        case .annotated(let inner, _):
            return inner.same(value, other, in: parents)
        case .optional(let inner):
            let isAbsent: (JSONRepresentation?) -> Bool = { (value: JSONRepresentation?) -> Bool in value == nil || value == .null }
            if isAbsent(value) || isAbsent(other) { return isAbsent(value) && isAbsent(other) }
            return inner.same(value, other, in: parents)
        case .reference(let anchor):
            guard let parent: JSONSchema = Self.referenced(anchor, in: parents) else { return value == other }
            return parent.same(value, other, in: parents)
        default:
            break
        }
        guard let value, let other else { return value == nil && other == nil }
        switch (self, value, other) {
        case (.object(let properties, _), .object, .object):
            let parents: [JSONSchema] = parents + [self]
            return properties.allSatisfy { (property: (key: String, value: JSONSchema)) -> Bool in
                property.value.same(value[property.key], other[property.key], in: parents)
            }
        case (.dictionary(let values, _), .object(let fields), .object(let others)):
            guard fields.count == others.count else { return false }
            return fields.allSatisfy { (field: (key: String, value: JSONRepresentation)) -> Bool in
                other[field.key].map { (theirs: JSONRepresentation) -> Bool in values.same(field.value, theirs, in: parents) } ?? false
            }
        case (.array(let items), .array(let elements), .array(let others)):
            return elements.count == others.count && zip(elements, others).allSatisfy { (pair: (JSONRepresentation, JSONRepresentation)) -> Bool in items.same(pair.0, pair.1, in: parents) }
        case (.set(let items), .array(let elements), .array(let others)):
            // A set is written in no particular order.
            return elements.count == others.count && elements.allSatisfy { (element: JSONRepresentation) -> Bool in
                others.contains { (theirs: JSONRepresentation) -> Bool in items.same(element, theirs, in: parents) }
            }
        case (.tuple(let items), .array(let elements), .array(let others)):
            return zip(items, zip(elements, others)).allSatisfy { (item: JSONSchema, pair: (JSONRepresentation, JSONRepresentation)) -> Bool in item.same(pair.0, pair.1, in: parents) }
        case (.keyValuePairs(let values, let keys), .array(let elements), .array(let others)):
            return elements.count == others.count && elements.indices.allSatisfy { (index: Int) -> Bool in
                (index.isMultiple(of: 2) ? keys : values).same(elements[index], others[index], in: parents)
            }
        case (_, .number(let text), .number(let otherText)):
            return text == otherText || (Decimal(string: text).map { (number: Decimal) -> Bool in number == Decimal(string: otherText) } ?? false)
        default:
            return value == other
        }
    }
}
