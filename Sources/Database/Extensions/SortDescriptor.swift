public import Foundation

// Foundation's own initializers take only `Sendable` key paths, and those of a main-actor isolated struct are not. These take any. Each comes
// twice, as one that took both kinds would be ambiguous with Foundation's for a `Sendable` key path. Those that sort by text have no default
// order beside no comparator, as Apple's Foundation gives one to both, which would make `SortDescriptor(\.title)` ambiguous.
extension SortDescriptor where Compared: Encodable {
    /// Creates a descriptor that sorts by a property.
    ///
    ///     SortDescriptor(\.rank, order: .reverse)
    public init<Value: Comparable>(_ keyPath: KeyPath<Compared, Value>, order: SortOrder = .forward) { self.init(foundation: keyPath, order: order) }
    /// Creates a descriptor that sorts by a property.
    public init<Value: Comparable>(_ keyPath: any KeyPath<Compared, Value> & Sendable, order: SortOrder = .forward) { self.init(foundation: keyPath, order: order) }

    /// Creates a descriptor that sorts by an optional property. Nil sorts first.
    public init<Value: Comparable>(_ keyPath: KeyPath<Compared, Value?>, order: SortOrder = .forward) { self.init(foundation: keyPath, order: order) }
    /// Creates a descriptor that sorts by an optional property. Nil sorts first.
    public init<Value: Comparable>(_ keyPath: any KeyPath<Compared, Value?> & Sendable, order: SortOrder = .forward) { self.init(foundation: keyPath, order: order) }

    /// Creates a descriptor that sorts by text, in the order Foundation uses by default.
    public init(_ keyPath: KeyPath<Compared, String>) { self.init(foundation: keyPath, order: .forward) }
    /// Creates a descriptor that sorts by text.
    public init(_ keyPath: KeyPath<Compared, String>, order: SortOrder) { self.init(foundation: keyPath, order: order) }
    /// Creates a descriptor that sorts by text, compared with a comparator.
    public init(_ keyPath: KeyPath<Compared, String>, comparator: String.StandardComparator, order: SortOrder = .forward) {
        self.init(foundation: keyPath, comparator: comparator, order: order)
    }
    /// Creates a descriptor that sorts by text.
    public init(_ keyPath: any KeyPath<Compared, String> & Sendable) { self.init(foundation: keyPath, order: .forward) }
    /// Creates a descriptor that sorts by text.
    public init(_ keyPath: any KeyPath<Compared, String> & Sendable, order: SortOrder) { self.init(foundation: keyPath, order: order) }
    /// Creates a descriptor that sorts by text, compared with a comparator.
    public init(_ keyPath: any KeyPath<Compared, String> & Sendable, comparator: String.StandardComparator, order: SortOrder = .forward) {
        self.init(foundation: keyPath, comparator: comparator, order: order)
    }

    /// Creates a descriptor that sorts by optional text. Nil sorts first.
    public init(_ keyPath: KeyPath<Compared, String?>) { self.init(foundation: keyPath, order: .forward) }
    /// Creates a descriptor that sorts by optional text. Nil sorts first.
    public init(_ keyPath: KeyPath<Compared, String?>, order: SortOrder) { self.init(foundation: keyPath, order: order) }
    /// Creates a descriptor that sorts by optional text, compared with a comparator. Nil sorts first.
    public init(_ keyPath: KeyPath<Compared, String?>, comparator: String.StandardComparator, order: SortOrder = .forward) {
        self.init(foundation: keyPath, comparator: comparator, order: order)
    }
    /// Creates a descriptor that sorts by optional text. Nil sorts first.
    public init(_ keyPath: any KeyPath<Compared, String?> & Sendable) { self.init(foundation: keyPath, order: .forward) }
    /// Creates a descriptor that sorts by optional text. Nil sorts first.
    public init(_ keyPath: any KeyPath<Compared, String?> & Sendable, order: SortOrder) { self.init(foundation: keyPath, order: order) }
    /// Creates a descriptor that sorts by optional text, compared with a comparator. Nil sorts first.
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
