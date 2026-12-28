/// What deleting a value does to the values a ``Reference`` or ``References`` property of it refers to.
///
///     struct Author: Codable, Identifiable {
///         var id: UUID = UUID()
///         @References(deleteRule: .cascade) var books: [Book]
///     }
///
///     struct Book: Codable, Identifiable {
///         var id: UUID = UUID()
///         @Reference(from: \Author.books) var author: Author?
///         @References(deleteRule: .deleteOrphans) var tags: [Tag]
///     }
///
///     context.delete(Author.self, id: ann.id)
///     context.fetch(Book.self)                    // Her books are gone.
///     try context.save()                          // So is each tag that only they had.
///
/// Whatever the rule, every relationship of a deleted value ends with it, at once. ``Database/Context/rollback()`` brings all of it
/// back until ``Database/Context/save()``, which saves all of it or nothing.
///
/// Only the device that deletes a value runs its rules, and what they delete syncs as any deletion does. A deletion that arrives from
/// a server runs none, so a book another device gave the author meanwhile stays, without an author.
public enum DeleteRule: String, Sendable {
    /// The values stay, and no longer refer to the deleted one.
    case nullify
    /// The values are deleted too, at once, each by its own rules.
    ///
    /// Only for values that belong to one other: the type referred to has a `@Reference(from:)` that names the property. The
    /// first use of the type traps when it has none. Taking a value out of the property deletes nothing.
    case cascade
    /// Each value that nothing else refers to is deleted as the context saves, by its own rules.
    ///
    /// Taking a value out of the property, or putting another in its place, does the same. What a save leaves is what counts, so a
    /// tag moved from one book to another in one save stays. A value's own one-sided relationships do not keep it.
    ///
    /// A context knows the rule once it has inserted, fetched or deleted a value of the type that declares it. One that has not, and is
    /// only handed such a value by another, leaves what it takes out of the property.
    case deleteOrphans
}
