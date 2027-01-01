# Relationships

Connect values to one another, such as a note to its author and tags.

Use `@Reference` to relate a value to one other value, and `@References` to relate it to any number:

```swift
struct Author: Codable, Identifiable {
    var id: UUID = UUID()
    var name: String
}

struct Tag: Codable, Identifiable {
    var id: UUID = UUID()
    var name: String
}

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String
    @Reference var author: Author?
    @References var tags: [Tag]
}
```

Create a note without its relationships, as in `Note(title: "Groceries")`, then add them through a context. Each
relationship is saved and synced separately from the values it connects, so adding a tag never conflicts with an edit of
the note.

In SwiftUI, `@Record` lets you read and change relationships with `$note.author` and `$note.tags`. See
[SwiftUI](SwiftUI.md#edit-an-author).

## Give a note an author

Insert the note, then insert the author into the note's property:

```swift
context.insert(note)
context.insert(jane, into: note.author)

let author: Author? = context.fetch(note.author)
```

This also inserts Jane herself, or updates her if she's already in the database. Inserting another author replaces her:

```swift
context.insert(ann, into: note.author)
```

To leave the note without an author, remove the current one. Neither value is deleted:

```swift
context.remove(ann, from: note.author)
```

The property is read-only and identifies the relationship. Use `context.fetch(note.author)` to get the author. The
property itself is nil unless you [include it](#show-authors-in-a-list) when you fetch the note.

You can follow several relationships at once. The result is nil, or an empty array, if the note has no author:

```swift
let city: City? = context.fetch(note.author?.city)
let books: [Book] = context.fetch(note.author?.books)
let count: Int = context.fetchCount(note.author?.books)
```

## Tag a note

```swift
context.insert(home, into: note.tags)
context.insert([food, work], into: note.tags)

let tags: [Tag] = context.fetch(note.tags)
let count: Int = context.fetchCount(note.tags)

context.remove(home, from: note.tags)
context.removeAll(from: note.tags)
```

Tags keep the order in which you add them, and a note has each tag once. Removing a tag from a note keeps the tag in the
database, unless a [delete rule](#delete-related-values) says otherwise.

To filter or sort, work with the array that `fetch` returns:

```swift
let short: [Tag] = context.fetch(note.tags).filter { $0.name.count < 5 }
```

## Show authors in a list

To load related values along with a list, name the properties to include:

```swift
let notes: [Note] = context.fetch(
    Note.self,
    sortedBy: [SortDescriptor(\.title)],
    limit: 50,
    including: \.author, \.tags
)
let names: [String?] = notes.map { $0.author?.name }
```

This is much faster than fetching the author of each note separately. You can include properties when you fetch a single
note or a relationship, too:

```swift
let note: Note? = context.fetch(Note.self, id: id, including: \.author)
let author: Author? = context.fetch(note.author, including: \.city)
```

- **Included values are copies,** like the note itself. Fetch again to see later changes.
- **Properties you don't include read as nil or empty,** whether or not the note has an author or tags.
- **Equality considers what you included.** Two copies of a note are equal only if they were fetched including the same
  properties.

## Find notes by author or tag

Predicates can read through relationships, at any depth:

```swift
context.fetch(Note.self, where: #Predicate { $0.author == ann })
context.fetch(Note.self, where: #Predicate { $0.author?.name == "Ann" })
context.fetch(Note.self, where: #Predicate { $0.author == nil })
context.fetch(Note.self, where: #Predicate { ($0.author?.age ?? 0) > 40 })
context.fetch(Note.self, where: #Predicate { $0.tags.contains(home) })
context.fetch(Note.self, where: #Predicate { $0.tags.contains { $0.name == "Home" } })
context.fetch(Note.self, where: #Predicate { $0.tags.isEmpty })
```

Comparing with a value, as in `$0.author == ann`, compares ids, so an older copy of Ann still finds her notes. Swift
requires `Author` to be `Equatable` for this comparison.

A predicate can't force-unwrap a relationship with `!`, compare two relationships with each other, or read a tag by its
index.

## Sort notes by author

```swift
let notes: [Note] = context.fetch(
    Note.self,
    sortedBy: [SortDescriptor(\.author?.name), SortDescriptor(\.title)],
    including: \.author
)
```

Notes without an author come first, or last in reverse order. You can sort through `@Reference` properties at any depth.
To sort by the number of tags, fetch the notes `including: \.tags` and sort the result.

This kind of sort looks up the author of every matching note, whatever the `limit`. For lists of many thousands, sort by
one of the note's own properties instead.

## List an author's notes

To use a relationship from both ends, declare a property in each type, and point one at the other with `from:`:

```swift
struct Author: Codable, Identifiable {
    var id: UUID = UUID()
    var name: String
    @References(from: \Note.author) var notes: [Note]
}

context.insert(note, into: jane.notes)
let author: Author? = context.fetch(note.author)        // Jane
```

The two properties are one relationship, so a change to either appears in both. Add `from:` to only one of them. Without
it, the properties are two separate relationships.

You can combine the two wrappers to describe any relationship:

- **One to many.** An author has `@References var notes`, and a note has `@Reference var author`.
- **Many to many.** A note has `@References var tags`, and a tag has `@References var notes`.
- **One to one.** A person has `@Reference var passport`, and a passport has `@Reference var owner`. Giving the passport
  to another person takes it from the first.

You can add the second property in a later version of your app. Existing relationships are kept.

## Delete related values

By default, deleting an author keeps their notes, which then have no author. To change this, set a delete rule on the
property without `from:`:

```swift
struct Author: Codable, Identifiable {
    var id: UUID = UUID()
    @References(deleteRule: .cascade) var notes: [Note]
}

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    @Reference(from: \Author.notes) var author: Author?
    @References(deleteRule: .deleteOrphans) var tags: [Tag]
}

context.delete(ann)
try await context.save()
```

This deletes Ann, her notes, and every tag that only her notes used.

- **`.nullify`** keeps the related values. This is the default.
- **`.cascade`** deletes the related values too, and applies their own delete rules. Use it for values that belong to
  one other, such as the notes in a folder. The related type needs a matching `@Reference(from:)`. Removing a note from
  the property doesn't delete the note.
- **`.deleteOrphans`** deletes each related value that nothing else refers to. Use it for shared values, such as tags.
  It also applies when you remove a value from the property.

`.cascade` takes effect right away, and `.deleteOrphans` when you save, so moving a tag from one note to another keeps
it. `rollback()` restores everything until then.

## Understand changes from two devices

Relationships merge without conflicts when people work on the same notes at the same time:

- **Each gives the note a different author.** The note has the author that was set last.
- **Each adds a different tag.** The note has both tags.
- **One removes a tag and the other adds it again.** The note has the tag.
- **One deletes the author.** The notes stay, without an author, unless a delete rule applies.
- **One deletes the author and the other edits the author's details.** The author gets the failure `deletedOnServer` on
  the device with the edit, and your app decides. See
  [Delete a note that someone else edits](Merging.md#delete-a-note-that-someone-else-edits).

A delete rule runs only on the device where the value is deleted, and what it deletes then syncs. With `.cascade`:

- **A note added to the author elsewhere in the meantime** stays, without an author.
- **A note moved to another author elsewhere in the meantime** is deleted, because the rule deleted the note itself.

## Avoid common mistakes

- **Insert a value before its relationships.** Inserting a tag into a note that isn't in the context stops the app.
- **Use the property itself.** `context.fetch(note.tags)` works, and `context.fetch(note.tags.filter { … })` stops the
  app.
- **Declare relationships on the stored type,** not on a type nested inside it.
- **Fetch again after copying a note to a new id.** The copy shares its relationships with the original until you do.
- **State the type in tests.** Write `try #require(context.fetch(note.author) as Author?)`.
