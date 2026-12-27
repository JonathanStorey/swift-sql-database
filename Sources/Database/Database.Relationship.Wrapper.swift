#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Versioning

extension Database.Relationship {
    /// What ``Reference`` and ``References`` share: which property of which value each is, learned as a context encodes and
    /// decodes the value.
    protocol Wrapper<Target> {
        associatedtype Target: Identifiable where Target.ID: Codable

        /// Whether the property refers to one value, or to many.
        static var isToOne: Bool { get }
        var owner: Owner { get }
        var property: String? { get }
        init(owner: Owner, property: String?)
    }
}

extension Database.Relationship.Wrapper {
    /// `Target` as the stored type it must be. The wrappers do not require it, as ``Reference`` tells.
    private static var stored: any Codable.Type {
        guard let type: any Codable.Type = Target.self as? any Codable.Type else {
            preconditionFailure("\(Target.self) is not Codable, or is isolated to an actor this is not running on, so nothing can refer to it.")
        }
        return type
    }

    /// What the property declares without an argument.
    var declaration: Database.Declaration {
        (target: Database.tableName(for: Target.self), type: Self.stored, isToOne: Self.isToOne, inverse: nil, deleteRule: .nullify)
    }

    /// The owner of a property declared with `from: keyPath`.
    static func declare<Value>(from keyPath: KeyPath<Target, Value>) -> Database.Relationship.Owner {
        declare(inverse: { () throws -> Database.Inverse in try Self.inverse(keyPath) })
    }

    /// The owner of a property declared with the `from:` that `inverse` finds or a `deleteRule`, if any.
    static func declare(inverse: (() throws -> Database.Inverse)? = nil, deleteRule: DeleteRule = .nullify) -> Database.Relationship.Owner {
        // Swift gives a property its default before a decoded one replaces it, which is where a type tells the arguments.
        guard let scope: Database.Relationship.Scope = Database.Relationship.Scope.current, let unused: Database.Relationship.Owner = scope.unused else { return Database.Relationship.Owner() }
        scope.declared?.append((target: Database.tableName(for: Target.self), type: stored, isToOne: isToOne, inverse: inverse, deleteRule: deleteRule))
        return unused
    }

    /// The property of `Target` that `keyPath` reads, for a `from:`.
    static func inverse<Value>(_ keyPath: KeyPath<Target, Value>) throws -> Database.Inverse {
        func placeholder<Stored: Codable>(of type: Stored.Type) throws -> (value: Any, declared: [String: Database.Declaration]) {
            let (value, declared): (Stored, [String: Database.Declaration]) = try Database.declarations(of: type)
            return (value: value, declared: declared)
        }
        let (any, declared): (Any, [String: Database.Declaration]) = try placeholder(of: stored)
        guard let value: Target = any as? Target else { preconditionFailure("A placeholder is of the type it was made for.") }
        let scope: Database.Relationship.Scope = Database.Relationship.Scope()
        _ = Database.Relationship.Scope.$current.withValue(scope) { () -> Value in value[keyPath: keyPath] }
        guard scope.read.count == 1, let property: String = scope.read[0].property, let declaration: Database.Declaration = declared[property] else {
            throw DatabaseError(code: SQLITE_MISUSE, message: "\(keyPath) is not a @Reference or @References property of \(Target.self).")
        }
        return (property: property, target: declaration.target, isAnswer: declaration.inverse != nil)
    }

    /// The property `key` names, of the value a context is reading.
    init(decodedAt path: [any CodingKey], forKey key: any CodingKey) {
        guard path.isEmpty, let scope: Database.Relationship.Scope = Database.Relationship.Scope.current, let owner: Database.Relationship.Owner = scope.owner else {
            self.init(owner: Database.Relationship.Owner(), property: nil)
            return
        }
        self.init(owner: owner, property: key.stringValue)
    }

    /// Learns that it is the property `key` names of the value a context is inserting.
    func encoded(at path: [any CodingKey], forKey key: any CodingKey) {
        guard path.isEmpty, let scope: Database.Relationship.Scope = Database.Relationship.Scope.current, let value: Database.Relationship.Owner.Value = scope.value else { return }
        owner.adopt(value, property: property == nil ? key.stringValue : nil)
    }
}
