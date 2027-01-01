public import Foundation
import Synchronization
import Versioning

/// The properties of a value, as a predicate reads them.
///
/// You use this type only to name the type of a predicate, such as to keep one in a variable or pass it to a function:
///
///     let isLong: Predicate<Fields<Book>> = #Predicate { $0.pages > 500 }
///
/// Inside the predicate, `$0` has the same properties as `Value`.
@dynamicMemberLookup
public struct Fields<Value> {
    private let value: Value
    /// Told the key path of each property read, to find what a key path from `Fields` stands for: see ``PredicateSQL``.
    private let onRead: (AnyKeyPath) -> Void

    init(_ value: Value, onRead: @escaping (AnyKeyPath) -> Void = { (_: AnyKeyPath) -> Void in }) {
        self.value = value
        self.onRead = onRead
    }

    /// Accesses a property, such as `$0.title`.
    public subscript<Property>(dynamicMember keyPath: KeyPath<Value, Property>) -> Property {
        onRead(keyPath)
        return value[keyPath: keyPath]
    }

    /// Accesses a property that has properties of its own, such as `size` in `$0.size.width`.
    public subscript<Property: Decodable>(dynamicMember keyPath: KeyPath<Value, Property>) -> Fields<Property> {
        onRead(keyPath)
        return Fields<Property>(value[keyPath: keyPath])
    }

    /// Accesses an optional property that has properties of its own, such as `author` in `$0.author?.name`.
    public subscript<Property: Decodable>(dynamicMember keyPath: KeyPath<Value, Property?>) -> Fields<Property>? {
        onRead(keyPath)
        return value[keyPath: keyPath].map { (property: Property) -> Fields<Property> in Fields<Property>(property) }
    }

    /// Accesses an array whose elements have properties of their own, such as `tags` in
    /// `$0.tags.contains { $0.name == "Fiction" }`.
    public subscript<Element: Decodable>(dynamicMember keyPath: KeyPath<Value, [Element]>) -> [Fields<Element>] {
        onRead(keyPath)
        return value[keyPath: keyPath].map { (element: Element) -> Fields<Element> in Fields<Element>(element) }
    }
}

/// Creates a predicate that selects stored values.
///
///     context.fetch(Book.self, where: #Predicate { $0.pages > 500 && $0.author?.name == "Ann" })
///
/// Write the condition as you would for Foundation's `#Predicate`. This version also works with types that are isolated to the main
/// actor, and Swift chooses it when you pass a predicate to a fetch. To name its type, write `Predicate<Fields<Book>>`.
@freestanding(expression)
public macro Predicate<Input: FieldsProtocol>(_ body: (Input.Value) -> Bool) -> Predicate<Input>
    = #externalMacro(module: "FoundationMacros", type: "PredicateMacro") where Input.Value: Codable & Identifiable

/// A type that stands for the properties of a value in a predicate. Only ``Fields`` conforms to it.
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
