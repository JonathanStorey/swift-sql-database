extension Database.Relationship {
    /// What ``Reference`` and ``References`` share. Each only says what it declares. This file tells it which property of which value it
    /// is, and a context what it declares, as the value is encoded and decoded.
    protocol Wrapper<Target> {
        associatedtype Target: Identifiable where Target.ID: Codable

        /// Whether the property refers to one value, or to many.
        static var isToOne: Bool { get }
        var owner: Owner { get }
        var property: String? { get }
        init(owner: Owner, property: String?)
    }
}

extension Reference: Database.Relationship.Wrapper {
    static var isToOne: Bool { true }

    init(owner: Database.Relationship.Owner, property: String?) {
        self.owner = owner
        self.property = property
    }
}

extension References: Database.Relationship.Wrapper {
    static var isToOne: Bool { false }

    init(owner: Database.Relationship.Owner, property: String?) {
        self.owner = owner
        self.property = property
    }
}

// MARK: - Encoding

extension KeyedEncodingContainer {
    /// Writes nothing, as the relationship is an object of its own. Synthesized `Encodable` calls it.
    public mutating func encode<Target>(_ value: Reference<Target>, forKey key: Key) throws { value.encoded(at: codingPath, forKey: key) }

    /// Writes nothing, as each relationship is an object of its own. Synthesized `Encodable` calls it.
    public mutating func encode<Target>(_ value: References<Target>, forKey key: Key) throws { value.encoded(at: codingPath, forKey: key) }
}

extension Database.Relationship.Wrapper {
    /// Teaches the context that encodes a value what its property `key` declares, or, when it knows the type, learns from it which
    /// value this belongs to.
    fileprivate func encoded(at path: [any CodingKey], forKey key: any CodingKey) {
        // One in a struct nested in the value is no context's.
        guard path.isEmpty, let scope: Database.Relationship.Scope = Database.Relationship.Scope.current else { return }
        if scope.isLearning {
            scope.declared[key.stringValue] = declaration
        } else if let value: Database.Relationship.Owner.Value = scope.value {
            owner.adopt(value, property: property == nil ? key.stringValue : nil)
        }
    }

    /// What the property declares.
    private var declaration: Database.Declaration {
        // The wrappers do not require it of `Target`, as `Reference` tells.
        guard let type: any Codable.Type = Target.self as? any Codable.Type else {
            preconditionFailure("\(Target.self) is not Codable, or is isolated to an actor this is not running on, so nothing can refer to it.")
        }
        let arguments: Database.Relationship.Owner.Arguments = owner.arguments
        return (target: Database.tableName(for: Target.self), type: type, isToOne: Self.isToOne, deleteRule: arguments.deleteRule,
                // Found later, as the two types may name each other.
                inverse: arguments.from.map { (keyPath: AnyKeyPath) -> (() throws -> Database.Inverse) in { () throws -> Database.Inverse in try Database.inverse(keyPath, of: type) } })
    }
}

// MARK: - Decoding

extension KeyedDecodingContainer {
    /// Reads nothing from the JSON, which never holds a reference. Synthesized `Decodable` calls it.
    public func decode<Target>(_ type: Reference<Target>.Type, forKey key: Key) throws -> Reference<Target> { Reference(decodedAt: codingPath, forKey: key) }

    /// Reads nothing from the JSON, which never holds them. Synthesized `Decodable` calls it.
    public func decode<Target>(_ type: References<Target>.Type, forKey key: Key) throws -> References<Target> { References(decodedAt: codingPath, forKey: key) }
}

extension Database.Relationship.Wrapper {
    /// The property `key` names, of the value a context is reading.
    fileprivate init(decodedAt path: [any CodingKey], forKey key: any CodingKey) {
        let scope: Database.Relationship.Scope? = path.isEmpty ? Database.Relationship.Scope.current : nil
        let owner: Database.Relationship.Owner? = scope?.isLearning == true ? Database.Relationship.Owner() : scope?.owner
        self.init(owner: owner ?? Database.Relationship.Owner(), property: owner == nil ? nil : key.stringValue)
    }

    /// The owner of a property as declared, with `from:` or a `deleteRule:`, if any.
    static func declare(from inverse: AnyKeyPath? = nil, deleteRule: DeleteRule = .nullify) -> Database.Relationship.Owner {
        // Swift gives a property its default before a decoded one replaces it, so only a type being learned needs one of its own.
        let scope: Database.Relationship.Scope? = Database.Relationship.Scope.current
        if let unused: Database.Relationship.Owner = scope?.unused { return unused }
        let owner: Database.Relationship.Owner = Database.Relationship.Owner(arguments: (from: inverse, deleteRule: deleteRule))
        if let scope, scope.isLearning { scope.defaults.append((type: Self.self, owner: owner)) }
        return owner
    }
}

// MARK: - Anywhere else, such as in an array, one is null

extension Reference: Codable {
    public init(from decoder: any Decoder) throws { self.init(owner: Database.Relationship.Owner(), property: nil) }

    public func encode(to encoder: any Encoder) throws {
        var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
        try container.encodeNil()
    }
}

extension References: Codable {
    public init(from decoder: any Decoder) throws { self.init(owner: Database.Relationship.Owner(), property: nil) }

    public func encode(to encoder: any Encoder) throws {
        var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
        try container.encodeNil()
    }
}
