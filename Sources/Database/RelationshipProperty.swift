#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Versioning

/// What ``Reference`` and ``References`` share: which property of which value each is, learned as a context encodes and decodes
/// the value.
protocol RelationshipProperty<Target> {
    associatedtype Target: Codable & Identifiable & SendableMetatype where Target.ID: Codable

    /// Whether the property refers to one value, or to many.
    static var isToOne: Bool { get }
    var origin: Origin { get }
    var property: String? { get }
    init(origin: Origin, property: String?)
}

extension RelationshipProperty {
    /// What the property declares without an argument.
    var declaration: Database.Declaration {
        (target: Database.tableName(for: Target.self), type: Target.self, isToOne: Self.isToOne, inverse: nil, deleteRule: .nullify)
    }

    /// The origin of a property declared with `targets`, and with the `from:` that `inverse` finds or a `deleteRule`, if any.
    static func origin(for targets: [Target], inverse: (() throws -> Database.Inverse)? = nil, deleteRule: DeleteRule = .nullify) -> Origin {
        // Swift gives a property its default before a decoded one replaces it, which is where a type tells the arguments.
        guard let linking: Linking = Linking.current, let unused: Origin = linking.unused else { return Origin(linking: targets) }
        linking.declared?.append((target: Database.tableName(for: Target.self), type: Target.self, isToOne: isToOne, inverse: inverse, deleteRule: deleteRule))
        return unused
    }

    /// The property of `Target` that `keyPath` reads, for a `from:`.
    static func inverse<Value>(_ keyPath: KeyPath<Target, Value>) throws -> Database.Inverse {
        let (value, declared): (Target, [String: Database.Declaration]) = try Database.declarations(of: Target.self)
        let linking: Linking = Linking()
        _ = Linking.$current.withValue(linking) { () -> Value in value[keyPath: keyPath] }
        guard linking.read.count == 1, let property: String = linking.read[0].property, let declaration: Database.Declaration = declared[property] else {
            throw DatabaseError(code: SQLITE_MISUSE, message: "\(keyPath) is not a @Reference or @References property of \(Target.self).")
        }
        return (property: property, target: declaration.target, isAnswer: declaration.inverse != nil)
    }

    /// The property `key` names, of the value a context is reading.
    init(decodedAt path: [any CodingKey], forKey key: any CodingKey) {
        guard path.isEmpty, let linking: Linking = Linking.current, let origin: Origin = linking.origin else {
            self.init(origin: Origin(), property: nil)
            return
        }
        self.init(origin: origin, property: key.stringValue)
    }

    /// Learns that it is the property `key` names of the value a context is inserting, and hands over what makes its relationships.
    func encoded(at path: [any CodingKey], forKey key: any CodingKey) {
        guard path.isEmpty, let linking: Linking = Linking.current, let value: Origin.Value = linking.value else { return }
        if let pending: Origin.Pending = origin.adopt(value, property: property == nil ? key.stringValue : nil) {
            let place: Database.Place = (id: value.id, side: (type: value.type, property: key.stringValue, isToOne: Self.isToOne))
            linking.pending.append { (context: Database.Context) throws -> Void in try pending(context, place, value.relationships) }
        }
    }
}
