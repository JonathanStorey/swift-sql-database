/// What happens to related values when the value that refers to them is deleted.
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
///     context.delete(Author.self, id: ann.id)     // Deletes her books too.
///     try await context.save()                    // Deletes the tags that only her books used.
///
/// The deleted value's relationships always end with it, whatever the rule. Until you save, ``Database/Context/rollback()``
/// restores everything.
///
/// A rule runs only on the device where the value is deleted. The deletions it makes sync like any other.
public enum DeleteRule: String, Sendable {
    /// Keep the related values.
    case nullify
    /// Delete the related values too, and apply their own delete rules.
    ///
    /// The related type needs a `@Reference(from:)` property that names this one, because each value must belong to a single owner.
    /// Removing a value from the property doesn't delete it.
    case cascade
    /// Delete each related value that nothing else refers to, and apply its own delete rules.
    ///
    /// This also applies when you remove or replace a value in the property. Orphans are found when the context saves, so a value
    /// that you move from one owner to another is kept.
    case deleteOrphans
}
