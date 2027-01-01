# Relationships

`@Reference` relates a value to one other, and `@References` to any number.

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

They take no default, and a note is made without them: `Note(title: "Groceries")`.

A relationship is saved and synced as an object of its own. Changing it never changes the note or the author, and never conflicts with an edit of either.

**In this guide:** [give a note an author](#give-a-note-an-author) · [tag a note](#tag-a-note) · [show authors in a list](#show-authors-in-a-list) ·
[find by author or tag](#find-notes-by-author-or-tag) · [reach an author's notes](#reach-an-authors-notes) ·
[delete rules](#delete-what-belongs-to-a-value) · [two devices](#when-two-devices-disagree) · [limits](#limits)

In a SwiftUI view, `@Record` does most of this with `$note.author` and `$note.tags`: see [SwiftUI](SwiftUI.md#edit-the-author).

## Give a note an author

Insert the author *into* the property, once the note itself is inserted:

```swift
context.insert(note)
context.insert(jane, into: note.author)                   // Relates the two, and inserts Jane if she is new.

let author: Author? = context.fetch(note.author)
context.insert(ann, into: note.author)                    // Ann takes Jane's place.
context.remove(ann, from: note.author)                    // The note has no author. Ann is not deleted.
```

The property itself is read-only. `note.author` names the relationship, and `context.fetch(note.author)` reads it. On its own it reads nil, unless the note was
fetched [including it](#show-authors-in-a-list).

A fetch can go through one relationship to another. It gives nil, or an empty array, when the note has no author:

```swift
let city: City? = context.fetch(note.author?.city)
let books: [Book] = context.fetch(note.author?.books)
```

## Tag a note

```swift
context.insert(home, into: note.tags)                     // Adds the tag, after the others.
context.insert([food, work], into: note.tags)             // Adds each, in this order.

let tags: [Tag] = context.fetch(note.tags)                // In the order they were added.
let count: Int = context.fetchCount(note.tags)            // Decodes none of them.

context.remove(home, from: note.tags)                     // Or several: remove([home, food], from: note.tags)
context.removeAll(from: note.tags)                        // The tags stay in the database.
```

`remove` ends a relationship and keeps both values, unless a [delete rule](#delete-what-belongs-to-a-value) finds an orphan. `delete` deletes a value, and its
relationships with it.

Inserting a tag into a property saves the tag too, as `context.insert(tag)` does, so an older copy undoes a later edit. The note has it once, in its first
place.

Each of these takes the property itself. Filter or sort what the fetch returns, as in `context.fetch(note.tags).filter { … }`. Given
`note.tags.filter { … }` they stop the app with the reason.

## Show authors in a list

A fetch can bring what relationships refer to with each note. Name the properties to include:

```swift
let notes: [Note] = context.fetch(Note.self, sortedBy: [SortDescriptor(\.title)], limit: 50, including: \.author, \.tags)
let names: [String?] = notes.map { $0.author?.name }

let note: Note? = context.fetch(Note.self, id: id, including: \.author)
let author: Author? = context.fetch(notes[0].author, including: \.city)    // The next level, from a note you have.

let shown: [PartialKeyPath<Note>] = [\.author, \.tags]                     // Or keep the properties as an array.
let same: [Note] = context.fetch(Note.self, including: shown)
```

The list reads them together, and an author of many of the notes once, which is far faster than `context.fetch(note.author)` in each row.

What it includes are values, as the note is, so fetch again after relating or editing one. They come without the values they refer to themselves, but
`context.fetch(author.city)` works on each as ever.

A property you leave out still reads nil or empty, which does not mean that the note has none. Two copies of a note are equal only when both were fetched including the
same properties and these read the same, so a note fetched with no author is not equal to one fetched without asking for it.

## Find notes by author or tag

A predicate reads through a relationship, at any depth:

```swift
context.fetch(Note.self, where: #Predicate { $0.author == ann })
context.fetch(Note.self, where: #Predicate { $0.author?.name == "Ann" })
context.fetch(Note.self, where: #Predicate { $0.author == nil })
context.fetch(Note.self, where: #Predicate { ($0.author?.age ?? 0) > 40 })
context.fetch(Note.self, where: #Predicate { $0.tags.contains(home) })
context.fetch(Note.self, where: #Predicate { $0.tags.contains { $0.name == "Home" } })
context.fetch(Note.self, where: #Predicate { $0.tags.isEmpty })
```

Here `==` compares two values by their ids alone, so an older copy of an author still finds their notes. Swift asks for `Equatable` to
write it. An index is made on what a predicate tests of the other type too, such as the author's name.

## Sort notes by author

A sort reads through a `@Reference` in the same way, at any depth:

```swift
let notes: [Note] = context.fetch(Note.self, sortedBy: [SortDescriptor(\.author?.name), SortDescriptor(\.title)], including: \.author)

@Records(sortedBy: [SortDescriptor(\.author?.name)], limit: 50) private var notes: [Note]
```

The order is the one Swift's `sorted(using:)` gives, so notes without an author come first, and last in reverse. The list follows an author's new name before
any save. A sort through `@References`, such as `\.tags.count`, or by a property computed from a
relationship, stops the app with the reason. Fetch the notes `including: \.tags` and sort what that returns.

An index holds one type's values, so it cannot hold this order, and every note is looked up even for a page of 50. Prefer a note's own property for a list of
many thousands.

## Reach an author's notes

When both types refer to each other, one side names the other with `from:`, and the two are one relationship:

```swift
struct Author: Codable, Identifiable {
    var id: UUID = UUID()
    var name: String
    @References(from: \Note.author) var notes: [Note]
}

context.insert(note, into: jane.notes)                    // The note's author is Jane, and no longer anyone else.
let author: Author? = context.fetch(note.author)          // Jane, before any save.
```

Either side can hold one or many: one author with many notes, many notes with many tags, or one to one, where giving a passport to another person takes it from
the first:

```swift
struct Person: Codable, Identifiable {
    var id: UUID = UUID()
    @Reference var passport: Passport?
}

struct Passport: Codable, Identifiable {
    var id: UUID = UUID()
    @Reference(from: \Person.passport) var owner: Person?
}
```

Only one side has a `from:`, and one that does not match traps on the type's first use. Without any, two references are two relationships. Adding `from:` to a type
in a later version keeps the relationships already saved.

## Delete what belongs to a value

What deleting a value does to those it refers to is up to the property, on the side without a `from:`:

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

context.delete(Author.self, id: ann.id)
try await context.save()                                  // Her notes are gone, and each tag that only they had.
```

| Rule | Deleting the value | Taking another out of the property |
|---|---|---|
| `.nullify`, the default | The others stay. | Both stay. |
| `.cascade` | The others are deleted too, each by its own rules. | Both stay. |
| `.deleteOrphans` | Each that nothing else refers to is deleted, by its own rules. | It is deleted if nothing else refers to it. |

Use `.cascade` for what belongs to one value, such as the notes in a folder, and `.deleteOrphans` for what several share, such
as tags. A type whose property cascades traps on its first use unless the other type has a matching `@Reference(from:)`, as
a value with two owners would be deleted with the first.

`.cascade` runs at once: `context.fetch(Note.self)` no longer shows the author's notes, and `rollback()` brings them all back. An
orphan is looked for as the save starts, so a tag moved from one note to another before it stays.

Deleting a value and inserting one with its id again before saving does what it does with a save between: the new value has no
relationships but those made since. So does a note that went with its author: inserted again it stays, without the tags it had.

## When two devices disagree

- **They give a note different authors.** Both end with the one given last.
- **They add different tags.** The note has them all.
- **One removes a tag and the other adds it again.** The note has it.
- **One deletes an author.** Their notes stay, with none, unless a delete rule says more.
- **One deletes an author whose notes cascade, while the other gives them a new note.** Only the device that deletes a value runs its rules, and what they delete
  syncs. The new note stays, with no author.
- **One deletes the author while the other moves a note to someone else.** The note is deleted, as the rule deleted the note itself.
- **One deletes an author on the server while the other edits them here.** The app is asked, by the failure
  [`deletedOnServer`](Merging.md#delete-what-another-edits). An author it keeps has their relationships again. Notes that a rule deleted with them stay deleted.

## Limits

- A value no context has inserted or fetched yet refers to nothing, so a new note shows no tags. Insert it before inserting into its
  relationships, which stops the app otherwise.
- So does using the relationships of a value once a copy of it was inserted under a new id, because the two share them. Fetch both again first.
- Both wrappers belong on the stored type itself, not on a type nested in it.
- A predicate cannot unwrap a relationship with `!`, compare two, or read an element of a `@References` by its place.
- In a test, write `#require(context.fetch(note.author) as Author?)`, as the macro would otherwise read `note.author` itself.
