public import Foundation

/// Foundation's own initializers take only `Sendable` key paths, which those of a main-actor isolated struct are not, as every
/// struct is in an app isolated so by default. These take any, so `SortDescriptor(\.title)` sorts by a property of such a struct too.
/// The database only finds the property a key path names, to write SQL. Each comes twice, as one that takes both kinds would be
/// ambiguous with Foundation's for a `Sendable` key path.
extension SortDescriptor where Compared: Encodable {
    /// Sorts by a value.
    public init<Value: Comparable>(_ keyPath: KeyPath<Compared, Value>, order: SortOrder = .forward) { self.init(foundation: keyPath, order: order) }
    public init<Value: Comparable>(_ keyPath: any KeyPath<Compared, Value> & Sendable, order: SortOrder = .forward) { self.init(foundation: keyPath, order: order) }

    /// Sorts by a value that may be nil, which sorts first.
    public init<Value: Comparable>(_ keyPath: KeyPath<Compared, Value?>, order: SortOrder = .forward) { self.init(foundation: keyPath, order: order) }
    public init<Value: Comparable>(_ keyPath: any KeyPath<Compared, Value?> & Sendable, order: SortOrder = .forward) { self.init(foundation: keyPath, order: order) }

    /// Sorts by text, as Foundation compares it by default or as `comparator` does. The order has no default beside no comparator, as
    /// Apple's Foundation gives one to both, which would make `SortDescriptor(\.title)` ambiguous.
    public init(_ keyPath: KeyPath<Compared, String>) { self.init(foundation: keyPath, order: .forward) }
    public init(_ keyPath: KeyPath<Compared, String>, order: SortOrder) { self.init(foundation: keyPath, order: order) }
    public init(_ keyPath: KeyPath<Compared, String>, comparator: String.StandardComparator, order: SortOrder = .forward) {
        self.init(foundation: keyPath, comparator: comparator, order: order)
    }
    public init(_ keyPath: any KeyPath<Compared, String> & Sendable) { self.init(foundation: keyPath, order: .forward) }
    public init(_ keyPath: any KeyPath<Compared, String> & Sendable, order: SortOrder) { self.init(foundation: keyPath, order: order) }
    public init(_ keyPath: any KeyPath<Compared, String> & Sendable, comparator: String.StandardComparator, order: SortOrder = .forward) {
        self.init(foundation: keyPath, comparator: comparator, order: order)
    }

    /// Sorts by text that may be nil, which sorts first.
    public init(_ keyPath: KeyPath<Compared, String?>) { self.init(foundation: keyPath, order: .forward) }
    public init(_ keyPath: KeyPath<Compared, String?>, order: SortOrder) { self.init(foundation: keyPath, order: order) }
    public init(_ keyPath: KeyPath<Compared, String?>, comparator: String.StandardComparator, order: SortOrder = .forward) {
        self.init(foundation: keyPath, comparator: comparator, order: order)
    }
    public init(_ keyPath: any KeyPath<Compared, String?> & Sendable) { self.init(foundation: keyPath, order: .forward) }
    public init(_ keyPath: any KeyPath<Compared, String?> & Sendable, order: SortOrder) { self.init(foundation: keyPath, order: order) }
    public init(_ keyPath: any KeyPath<Compared, String?> & Sendable, comparator: String.StandardComparator, order: SortOrder = .forward) {
        self.init(foundation: keyPath, comparator: comparator, order: order)
    }
}

/// Foundation's own, called where nothing says that the type is `Encodable`, or each call would be to the initializer above it. A
/// key path is immutable: the casts change only what the compiler knows of it.
extension SortDescriptor {
    private init<Value: Comparable>(foundation keyPath: KeyPath<Compared, Value>, order: SortOrder) {
        self.init(unsafeBitCast(keyPath, to: (any KeyPath<Compared, Value> & Sendable).self), order: order)
    }
    private init<Value: Comparable>(foundation keyPath: KeyPath<Compared, Value?>, order: SortOrder) {
        self.init(unsafeBitCast(keyPath, to: (any KeyPath<Compared, Value?> & Sendable).self), order: order)
    }
    private init(foundation keyPath: KeyPath<Compared, String>, order: SortOrder) {
        self.init(unsafeBitCast(keyPath, to: (any KeyPath<Compared, String> & Sendable).self), order: order)
    }
    private init(foundation keyPath: KeyPath<Compared, String?>, order: SortOrder) {
        self.init(unsafeBitCast(keyPath, to: (any KeyPath<Compared, String?> & Sendable).self), order: order)
    }
    private init(foundation keyPath: KeyPath<Compared, String>, comparator: String.StandardComparator, order: SortOrder) {
        self.init(unsafeBitCast(keyPath, to: (any KeyPath<Compared, String> & Sendable).self), comparator: comparator, order: order)
    }
    private init(foundation keyPath: KeyPath<Compared, String?>, comparator: String.StandardComparator, order: SortOrder) {
        self.init(unsafeBitCast(keyPath, to: (any KeyPath<Compared, String?> & Sendable).self), comparator: comparator, order: order)
    }
}
