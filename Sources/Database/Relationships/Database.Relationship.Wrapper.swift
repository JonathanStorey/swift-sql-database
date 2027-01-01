import Foundation
import Synchronization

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

extension Database.Relationship.Wrapper {
    /// The type of the property: `Target?`, or `[Target]`.
    static var valueType: Any.Type { isToOne ? Target?.self : [Target].self }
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
    /// Whether its own value was fetched with the values it refers to, even when there are none.
    var isIncluded: Bool { included != nil }

    /// The values it refers to now, when its own value is a live one, as ``Database/Context/fetch(_:live:)`` returns, or nil when it is not.
    var live: [Target]? { owner.context?.values(of: self) }

    /// Whether its property reads a value, and not nil or empty.
    var isRead: Bool { (included ?? live)?.isEmpty == false }

    /// Whether both were fetched with the same values in the same order, or neither with any. One fetched with none is not the same as
    /// one fetched without them, nor is a live one, whatever it reads now. Those that are not `Equatable` are compared by their ids alone.
    func reads(sameAs other: Self) -> Bool {
        guard owner.context === other.owner.context else { return false }
        // Nearly every value: fetched without them.
        if owner.included.isEmpty, other.owner.included.isEmpty { return true }
        guard let values: [Target] = included, let others: [Target] = other.included else { return isIncluded == other.isIncluded }
        func isEqual<Value: Equatable>(as type: Value.Type) -> Bool { values as? [Value] == others as? [Value] }
        guard let type: any Equatable.Type = Target.self as? any Equatable.Type else { return values.map(\.id) == others.map(\.id) }
        return isEqual(as: type)
    }
}

// MARK: - Encoding

extension KeyedEncodingContainer {
    /// Omits the relationship, which is stored separately.
    public mutating func encode<Target>(_ value: Reference<Target>, forKey key: Key) throws { value.encoded(at: codingPath, forKey: key) }

    /// Omits the relationships, which are stored separately.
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
    /// Creates a reference without reading the JSON, because relationships are stored separately.
    public func decode<Target>(_ type: Reference<Target>.Type, forKey key: Key) throws -> Reference<Target> { Reference(decodedAt: codingPath, forKey: key) }

    /// Creates references without reading the JSON, because relationships are stored separately.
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

// MARK: - What a value and its context tell each other

extension Database.Relationship {
    /// Which value a relationship belongs to, shared by every copy of that value: empty until a context inserts or fetches it.
    final class Owner: Sendable {
        /// A value as its relationships know it: its table, its id as text, and what its type declares, which is
        /// the dictionary in its ``Database/Schema``, as a context that never used the type may be handed the value.
        typealias Value = (type: String, id: String, relationships: Database.Relationship.Properties)

        private typealias State = (value: Value?, property: String?, isAmbiguous: Bool)

        /// How many became ambiguous since launch, so what a context keeps of a list is fetched again then.
        static let copies: Atomic<Int> = Atomic(0)

        private let state: Mutex<State>
        /// By property, the values a fetch included, each an array of the property's `Target`. Written only before the
        /// fetch returns the value this belongs to, so reading it needs no lock.
        nonisolated(unsafe) var included: [String: Any] = [:]
        /// The context a live value's relationships are read through, and nil for any other value. Written as ``included`` is, and weak, as a
        /// value never keeps its context.
        nonisolated(unsafe) weak var context: Database.Context?

        init() {
            state = Mutex((value: nil, property: nil, isAmbiguous: false))
        }

        /// The owner of every relationship of a value read from the database, a live one when there is a `context`.
        init(_ value: Value, context: Database.Context?) {
            state = Mutex((value: value, property: nil, isAmbiguous: false))
            if let context { self.context = context }
        }

        /// Takes `value` as the one this belongs to, as its property `property` when this is the owner of one alone.
        /// A copy inserted under another id makes it ambiguous, as the original shares it.
        func adopt(_ value: Value, property: String?) {
            state.withLock { (state: inout State) -> Void in
                if let known: Value = state.value {
                    if known.type != value.type || known.id != value.id, !state.isAmbiguous {
                        state.isAmbiguous = true
                        Self.copies.add(1, ordering: .relaxed)
                    }
                    return
                }
                state.value = value
                state.property = property
            }
        }

        /// Where the property `property` of the value is, or the one property this is the owner of, or nil when no context
        /// has inserted or fetched the value. Traps when a copy of it was inserted under another id, as the two share this and nothing tells
        /// which is meant.
        func place(at property: String?, isToOne: Bool) -> (place: Database.Relationship.Place, relationships: Database.Relationship.Properties)? {
            let state: State = state.withLock { (state: inout State) -> State in state }
            guard let value: Value = state.value, let name: String = property ?? state.property else { return nil }
            precondition(!state.isAmbiguous, "The relationship belongs to a \(value.type) that was copied under another id. Fetch the value again.")
            return (place: (id: value.id, side: (type: value.type, property: name, isToOne: isToOne)), relationships: value.relationships)
        }
    }

    /// What a context and the relationships of a value tell each other while the context encodes, decodes or names it.
    ///
    /// A wrapper cannot see the value it is in, nor a `Codable` container the context, so the context leaves this where both
    /// find it for the length of one synchronous call, as `withObservationTracking` learns what its closure reads.
    final class Scope: @unchecked Sendable {
        @TaskLocal static var current: Scope?

        /// The value being inserted or read.
        var value: Owner.Value? {
            didSet { shared = nil }
        }
        /// The owner the relationships of the value being read share, made for the first of them.
        var owner: Owner? {
            if shared == nil { shared = value.map { (value: Owner.Value) -> Owner in Owner(value, context: context) } }
            return shared
        }
        private var shared: Owner? = nil
        /// While a value is decoded, the owner of each default that a decoded relationship then replaces.
        let unused: Owner?
        /// What one of those defaults is declared with, as ``Wrapper/declare(from:deleteRule:)`` hears it.
        typealias Declared = (wrapper: any Wrapper.Type, from: AnyKeyPath?, deleteRule: DeleteRule)
        /// All of them, in the order of the properties, or nil when the type is known already.
        var declared: [Declared]?
        /// Whether a value is being decoded, which locks the context.
        var isDecoding: Bool { unused != nil }
        /// The relationships an autoclosure read.
        var read: [any Wrapper] = []
        /// The context each of them reads what it refers to now through, or nil when they are only named.
        private(set) var reader: Database.Context?
        /// What each reads instead, an array of its `Target`, of which one that refers to one value reads the first.
        private var samples: Any?
        /// What the last of them read: through ``reader`` a `Target` or nil, or an array of them, kept so that no other takes its ``storage``.
        private(set) var last: Any?
        /// Whether the last of them refers to no value, so that nothing goes on through it.
        private(set) var isStopped: Bool = false
        /// Where the values of the last of them are, when it refers to many. No other array is there, not even another empty one.
        private var storage: UnsafeRawPointer?
        /// The context whose live values are being read, if they are.
        private let context: Database.Context?

        /// For inserting `value`, for reading it when `isDecoding`, or for learning what a type declares when `isLearning` too.
        init(value: Owner.Value? = nil, isDecoding: Bool = false, isLearning: Bool = false) {
            self.value = value
            unused = isDecoding ? Owner() : nil
            declared = isLearning ? [] : nil
            context = isDecoding && !isLearning ? Self.current?.context : nil
        }

        /// For reading live values of `context`: each value decoded within this scope is one.
        init(live context: Database.Context) {
            unused = nil
            self.context = context
        }

        /// For reading what each relationship an autoclosure names refers to now.
        convenience init(reader: Database.Context) {
            self.init()
            self.reader = reader
        }

        /// For reading what each `@Reference` an autoclosure names refers to now, and naming a `@References` after them as if it referred to
        /// `values`, which reads none of its own.
        convenience init<Target>(reader: Database.Context, reading values: [Target]) {
            self.init(reader: reader)
            samples = values
        }

        /// For naming one as if it referred to `values`.
        convenience init<Target>(reading values: [Target]) {
            self.init()
            samples = values
        }

        /// The relationship `reference` names, such as `book.author`, and what its value's type declares, or nil
        /// when no context has inserted or fetched that value. Traps when it is not exactly one relationship.
        ///
        /// Of none, `team.lead?.mentor` reads only the lead, and where both are a `Person` that is what `team.lead` reads too. Only when it
        /// refers to a `sample` does it go on, and `book.author ?? book.editor` only when it does not, so it is read as each.
        /// Neither tells whoever reads now of what it refers to, as a live one read here would.
        static func place<Target>(of reference: () -> Target?, sample: Target?) -> (place: Database.Relationship.Place, relationships: Database.Relationship.Properties)? {
            let scope: Scope = Scope(reading: [Target]())
            _ = scope.name(reference)
            guard let sample else { return scope.place(as: Target?.self) }
            let further: Scope = Scope(reading: [sample])
            _ = further.name(reference)
            return (further.read.count > 1 ? further : scope).place(as: Target?.self)
        }

        /// As ``place(of:)`` of one value, for one that refers to many, such as `book.tags`. In debug builds, a `sample` of what it can refer
        /// to tells `Array(book.tags.prefix(3))` from it too, which of no values is the same array.
        static func place<Target>(of references: () -> [Target], sample: Target?) -> (place: Database.Relationship.Place, relationships: Database.Relationship.Properties)? {
            let scope: Scope = Scope()
            let values: [Target] = scope.name(references)
            let place: (place: Database.Relationship.Place, relationships: Database.Relationship.Properties)? = scope.place(as: [Target].self)
            precondition(scope.isLast(values), misuse(of: [Target].self))
            assert(sample.map { (sample: Target) -> Bool in isItself(references, of: sample) } ?? true, misuse(of: [Target].self))
            return place
        }

        /// Whether `references` returns all it reads, when that is many copies of `sample`.
        static func isItself<Target>(_ references: () -> [Target], of sample: Target) -> Bool {
            let scope: Scope = Scope(reading: Array(repeating: sample, count: 1_000))
            return scope.isLast(scope.name(references))
        }

        /// The one relationship read, of a property of `type`.
        private func place(as type: Any.Type) -> (place: Database.Relationship.Place, relationships: Database.Relationship.Properties)? {
            precondition(read.count == 1, "The \(type) given reads \(read.count) relationships. Name one, such as book.author.")
            let wrapper: any Wrapper = read[0]
            // One that stopped at a nil on its way, such as `note.author?.city`, read only the first.
            precondition(Swift.type(of: wrapper).valueType == type, "The \(type) given goes through another relationship. Read that one first, then name one of its value.")
            return wrapper.owner.place(at: wrapper.property, isToOne: Swift.type(of: wrapper).isToOne)
        }

        /// Runs `property`, and learns which relationships it reads, in order, such as that of `book.author`. Traps when it reads none.
        func name<Value>(_ property: () -> Value) -> Value {
            let value: Value = Self.$current.withValue(self) { () -> Value in property() }
            precondition(!read.isEmpty, "The \(Value.self) given is not a @Reference or @References property of a value, such as book.author.")
            return value
        }

        /// What `reference` reads while it is named.
        func read<Target>(_ reference: Reference<Target>) -> Target? {
            goOn(to: reference)
            // Decoding has the context locked.
            guard let reader else { return (samples as? [Target] ?? reference.included ?? (isDecoding ? nil : reference.live))?.first }
            let value: Target? = reader.values(of: reference, areLive: false).first
            last = value
            isStopped = value == nil
            return value
        }

        /// What `references` reads while it is named: only what its value was fetched with, unless there is a ``reader``.
        func read<Target>(_ references: References<Target>) -> [Target] {
            goOn(to: references)
            var values: [Target] = samples as? [Target] ?? reader?.values(of: references, areLive: false) ?? references.included ?? []
            if values.isEmpty { values.reserveCapacity(1) }
            last = values
            storage = values.withUnsafeBufferPointer { (values: UnsafeBufferPointer<Target>) -> UnsafeRawPointer? in UnsafeRawPointer(values.baseAddress) }
            return values
        }

        /// Adds `wrapper` to those read. With a ``reader``, only one that refers to a value leads to another.
        private func goOn<Relationship: Wrapper>(to wrapper: Relationship) {
            if reader != nil, let previous: any Wrapper = read.last {
                precondition(!isStopped, "The \(Relationship.valueType) given reads \(read.count + 1) relationships. Name one, such as book.author.")
                precondition(type(of: previous).isToOne, Self.misuse(of: Relationship.valueType))
            }
            read.append(wrapper)
        }

        /// Whether `values` is what the last relationship read, itself, and not a filtered or sorted copy.
        func isLast<Target>(_ values: [Target]) -> Bool {
            type(of: read[read.count - 1]).valueType == [Target].self
                && values.withUnsafeBufferPointer { (values: UnsafeBufferPointer<Target>) -> Bool in UnsafeRawPointer(values.baseAddress) == storage }
        }

        /// Why an app cannot give anything else.
        static func misuse(of type: Any.Type) -> String {
            "The \(type) given is not a relationship itself, such as note.tags. Fetch that, then filter, sort or count what it returns."
        }
    }
}

extension Database.Relationship {
    /// Where the one `@Reference` is that `reference` names, such as `note.author`, for a view to keep, or nil when no context has inserted or
    /// fetched its value. Traps when it names none, or several.
    package static func place<Target: Codable & Identifiable>(of reference: () -> Target?) -> Place? where Target.ID: Codable {
        // A sample tells `team.lead?.mentor` from `team.lead`, but takes long to make.
        assert({ () -> Bool in
            _ = Scope.place(of: reference, sample: try? declarations(of: Target.self).value)
            return true
        }())
        return Scope.place(of: reference, sample: nil)?.place
    }
}

extension Database.Relationship.Wrapper {
    /// What a property of this kind declares, with these arguments.
    static func declaration(from inverse: AnyKeyPath? = nil, deleteRule: DeleteRule = .nullify) -> Database.Relationship.Declaration {
        // The wrappers do not require it of `Target`, as ``Reference`` tells.
        guard let type: any Codable.Type = Target.self as? any Codable.Type else {
            preconditionFailure("\(Target.self) is not Codable, or is isolated to an actor this is not running on, so nothing can refer to it.")
        }
        return (target: Database.tableName(for: Target.self), type: type, isToOne: isToOne, deleteRule: deleteRule,
                // Found later, as the two types may name each other.
                inverse: inverse.map { (keyPath: AnyKeyPath) -> (() throws -> Database.Relationship.Inverse) in { () throws -> Database.Relationship.Inverse in try Database.Relationship.inverse(keyPath, of: type) } })
    }
}
