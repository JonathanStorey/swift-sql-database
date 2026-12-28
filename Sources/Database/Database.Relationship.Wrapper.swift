extension Database.Relationship {
    /// What ``Reference`` and ``References`` share. Each only knows which property of which value it is, learned as a context encodes the value
    /// to insert it, or decodes it to fetch it. What the property declares is in the ``Database/Schema`` of its type, once.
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

// MARK: - Values fetched with it

extension Database.Relationship.Wrapper {
    /// The values it refers to, when its own value was fetched with them, or nil when it was not.
    var included: [Target]? { property.flatMap { (property: String) -> Any? in owner.included[property] } as? [Target] }

    /// Whether this reads what `other` does: the same values in the same order, or none. Those that are not `Equatable` are compared by
    /// their ids alone.
    func reads(sameAs other: Self) -> Bool {
        // Nearly every value: fetched with none.
        if owner.included.isEmpty, other.owner.included.isEmpty { return true }
        let (values, others): ([Target], [Target]) = (included ?? [], other.included ?? [])
        func isEqual<Value: Equatable>(as type: Value.Type) -> Bool { values as? [Value] == others as? [Value] }
        guard let type: any Equatable.Type = Target.self as? any Equatable.Type else { return values.map(\.id) == others.map(\.id) }
        return isEqual(as: type)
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
    /// Learns which value it belongs to, as a context inserts that value: the property `key` names.
    func encoded(at path: [any CodingKey], forKey key: any CodingKey) {
        guard path.isEmpty, let scope: Database.Relationship.Scope = Database.Relationship.Scope.current, let value: Database.Relationship.Owner.Value = scope.value else { return }
        owner.adopt(value, property: property == nil ? key.stringValue : nil)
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
    ///
    /// Neither this nor `encoded(at:forKey:)` is `fileprivate`: the compiler could then no longer copy the `decode` above into an app's own
    /// type, and each reference of each fetched value would look its type up as the app runs.
    init(decodedAt path: [any CodingKey], forKey key: any CodingKey) {
        guard path.isEmpty, let scope: Database.Relationship.Scope = Database.Relationship.Scope.current, let owner: Database.Relationship.Owner = scope.owner else {
            self.init(owner: Database.Relationship.Owner(), property: nil)
            return
        }
        self.init(owner: owner, property: key.stringValue)
    }

    /// The owner of a property declared with `from: inverse` or `deleteRule`, if any. Neither is kept in a value: only a context that learns
    /// the type hears them, for its ``Database/Schema``.
    static func declare(from inverse: AnyKeyPath? = nil, deleteRule: DeleteRule = .nullify) -> Database.Relationship.Owner {
        // Swift gives a property its default before a decoded one replaces it, which is where a type tells them.
        guard let scope: Database.Relationship.Scope = Database.Relationship.Scope.current, let unused: Database.Relationship.Owner = scope.unused else { return Database.Relationship.Owner() }
        scope.declared?.append((wrapper: Self.self, from: inverse, deleteRule: deleteRule))
        return unused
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
