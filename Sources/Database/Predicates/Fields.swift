public import Foundation
import Synchronization
import Versioning

/// A value of `Value` as a predicate reads it: the `$0` of ``Predicate(_:)``, with the same properties as `Value`.
///
/// You name it only to keep a predicate in a variable or to pass one to a function:
///
///     let long: Predicate<Fields<Book>> = #Predicate { $0.pages > 500 }
///
/// Foundation's own `Predicate<Book>` takes each key path from `Book` itself and asks that it be `Sendable`, which it is not for a
/// type isolated to the main actor, as every plain `struct` of an app is by default. A key path from `Fields<Book>` is.
@dynamicMemberLookup
public struct Fields<Value> {
    private let value: Value
    /// Told the key path of each property read, to find what a key path from `Fields` stands for: see ``PredicateSQL``.
    private let onRead: (AnyKeyPath) -> Void

    init(_ value: Value, onRead: @escaping (AnyKeyPath) -> Void = { (_: AnyKeyPath) -> Void in }) {
        self.value = value
        self.onRead = onRead
    }

    /// A property, such as `$0.title`.
    public subscript<Property>(dynamicMember keyPath: KeyPath<Value, Property>) -> Property {
        onRead(keyPath)
        return value[keyPath: keyPath]
    }

    /// A property whose own properties are read next, such as the `size` of `$0.size.width`.
    public subscript<Property: Decodable>(dynamicMember keyPath: KeyPath<Value, Property>) -> Fields<Property> {
        onRead(keyPath)
        return Fields<Property>(value[keyPath: keyPath])
    }

    /// An optional property whose own properties are read next, such as the `author` of `$0.author?.name`.
    public subscript<Property: Decodable>(dynamicMember keyPath: KeyPath<Value, Property?>) -> Fields<Property>? {
        onRead(keyPath)
        return value[keyPath: keyPath].map { (property: Property) -> Fields<Property> in Fields<Property>(property) }
    }

    /// An array whose elements' properties are read next, such as the `tags` of `$0.tags.contains { $0.name == "Fiction" }`.
    public subscript<Element: Decodable>(dynamicMember keyPath: KeyPath<Value, [Element]>) -> [Fields<Element>] {
        onRead(keyPath)
        return value[keyPath: keyPath].map { (element: Element) -> Fields<Element> in Fields<Element>(element) }
    }
}

/// A condition on values of a type the database stores, written and spelled as Foundation's `#Predicate` is:
///
///     context.fetch(Book.self, where: #Predicate { $0.pages > 500 && $0.author?.name == "Ann" })
///
/// Swift picks this one over Foundation's wherever a fetch asks for it. The same Foundation code expands both, into a Foundation
/// `Predicate`, and this one reads the value through ``Fields``, so a type isolated to the main actor works as any other does.
///
/// `#Predicate<Book>`, with the type written out, is always Foundation's, and `#Predicate<Fields<Book>>` this one.
@freestanding(expression)
public macro Predicate<Input: FieldsProtocol>(_ body: (Input.Value) -> Bool) -> Predicate<Input>
    = #externalMacro(module: "FoundationMacros", type: "PredicateMacro") where Input.Value: Codable & Identifiable

/// ``Fields`` of any value, which lets ``Predicate(_:)`` name the value from the predicate's type. Nothing else needs to conform.
public protocol FieldsProtocol<Value> {
    associatedtype Value
}

extension Fields: FieldsProtocol {}

/// A type ``PredicateSQL`` reads as the one it stands for, as ``Fields`` does for its value.
protocol FieldsType {
    /// The value's type.
    static var type: Any.Type { get }
    /// The key path from the value itself to that value.
    static var root: AnyKeyPath { get }
    /// The key path from the value itself that `keyPath`, from its `Fields`, reads, or nil when it reads none.
    static func property(_ keyPath: AnyKeyPath) -> AnyKeyPath?
}

/// What a key path from a ``Fields`` reads, or nil for none of its value's properties. No thread can change a key path once it is made.
private struct Found: @unchecked Sendable {
    let property: AnyKeyPath?
}

/// What each key path from a ``Fields`` looked up so far reads, as finding it makes a placeholder.
private let found: Mutex<[AnyKeyPath: Found]> = Mutex([:])

extension Fields: FieldsType {
    static var type: Any.Type { Value.self }
    static var root: AnyKeyPath { \Value.self }

    static func property(_ keyPath: AnyKeyPath) -> AnyKeyPath? {
        /// Reads `keyPath` on a placeholder, which passes the key path it was made with to `onRead`.
        func find<Root: Decodable>(on type: Root.Type) -> AnyKeyPath? {
            guard let keyPath = keyPath as? PartialKeyPath<Fields<Root>>, let placeholder: Root = try? JSONSchema.placeholder(for: type).value else { return nil }
            var property: AnyKeyPath?
            withoutActuallyEscaping({ (read: AnyKeyPath) -> Void in property = read }) { (onRead: @escaping (AnyKeyPath) -> Void) -> Void in
                // In a scope of its own, as the property can be a relationship.
                _ = Database.Relationship.Scope.$current.withValue(Database.Relationship.Scope()) { () -> Any in Fields<Root>(placeholder, onRead: onRead)[keyPath: keyPath] }
            }
            return property
        }
        if let known: Found = found.withLock({ (found: inout [AnyKeyPath: Found]) -> Found? in found[keyPath] }) { return known.property }
        let read: Found = Found(property: (Value.self as? any Decodable.Type).flatMap { (type: any Decodable.Type) -> AnyKeyPath? in find(on: type) })
        found.withLock { (found: inout [AnyKeyPath: Found]) -> Void in found[keyPath] = read }
        return read.property
    }
}
