# Merging changes

Keep everyone's work when the same note is edited in two places.

Two devices, two people or two contexts can edit one note at the same time. The database keeps the version each edit
started from, works out what each side changed, and combines the changes. This is automatic, and happens when you save,
when another context saves, and when changes arrive from a server.

Each scenario below begins with a saved note and two edits. One is saved first, and the other later. When a device
merges changes from a server, its own changes count as the later ones.

## Edit different properties

Both edits are kept:

```swift
// Two contexts start from the same note.
var first: Note = context.fetch(Note.self, id: id)!
var later: Note = otherContext.fetch(Note.self, id: id)!

first.title = "Shopping"
context.insert(first)
try await context.save()

later.isPinned = true
otherContext.insert(later)
try await otherContext.save()

// The note is titled "Shopping", and it's pinned.
```

## Edit the same property

The later save wins. If the title "Groceries" becomes "Groceries today" and then "My groceries", the note is titled "My
groceries". Other properties still keep the changes from both sides.

This applies to text, numbers, dates, Boolean values, enums and optionals.

## Edit a nested value

Structs merge property by property, at any depth. If one person changes the city of an address and another changes its
street, the address has both changes.

## Edit a set or dictionary

Additions and removals from both sides are kept.

- **A set.** From "home", one person adds "food" and the other replaces "home" with "work". The set has "food" and
  "work".
- **A dictionary.** From milk 2, one person adds eggs 3 and the other changes milk to 1. The dictionary has milk 1 and
  eggs 3.

## Edit a checklist

Give the items an id by conforming them to `Identifiable`. Each item then merges on its own, property by property:

```swift
struct Step: Codable, Identifiable {
    var id: UUID = UUID()
    var text: String
    var isDone: Bool = false
}

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var steps: [Step] = []
}
```

One person checks off "Buy". Another renames it to "Buy food" and adds "Eat". The note has "Buy food", checked off,
followed by "Eat".

When one side deletes a step that the other edits, the later save decides, as for a whole note: a step it deletes is gone, and one it edits stays.

If you also want to find steps on their own, or expect many people to edit them, store them as separate values with
[`@References`](Relationships.md).

## Edit a list of text or numbers

Elements without an id merge the way lines of a file do in Git. Starting from Milk, Eggs, Bread:

- **Both add an item at the end.** One adds Tea and the other, later, adds Jam. The list is Milk, Eggs, Bread, Jam, Tea.
- **They add at different places.** One adds Tea at the end and the other adds Jam at the start. The list is Jam, Milk,
  Eggs, Bread, Tea.
- **One removes an item and the other changes another.** One removes Milk and the other changes Bread to Rye. The list
  is Eggs, Rye.
- **Both change the same item.** One changes Eggs to 6 eggs and the other, later, to 12 eggs. The list is Milk, 12 eggs,
  Bread.

## Change a relationship or a file

A relationship merges separately from the note, so it never conflicts with an edit. See
[Understand changes from two devices](Relationships.md#understand-changes-from-two-devices).

An `@Asset` keeps the file from the side that changed it, or from the later save if both did. To combine the contents of
two files, see [Merge a drawing](#merge-a-drawing).

## Delete a note that someone else edits

Between two contexts on one device, the later save decides:

- **Edited, then deleted.** The note is deleted.
- **Deleted, then edited.** The note is restored with the edit.

Between a device and a server:

- **Deleted here and edited on the server.** The note is deleted.
- **Edited here and deleted on the server.** The note has the failure `deletedOnServer`, so that your app can ask the
  user. Insert the note again to keep it, or delete it.

## Customize how a type merges

To choose your own behavior, define a type for the property and conform it to `Mergeable`. `Mergeable` is part of
[swift-versioning](https://github.com/JonathanStorey/swift-versioning), so add that package's `Versioning` product to
your target and import it.

Implement `merging(with:from:)`. In it, `self` is the later version, `theirs` is the version saved first, and `base` is
the version both started from.

### Count likes from every device

By default, the later of two numbers wins, which would lose likes. To add up the changes from both sides, use `.sum()`:

```swift
import Versioning

struct Likes: RawRepresentable, Codable, Mergeable {
    var rawValue: Int

    func merging(with theirs: Likes, from base: Likes) throws(MergeConflict) -> Likes {
        try merging(with: theirs, from: base, using: .rawValue(.sum()))
    }
}

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var likes: Likes = Likes(rawValue: 0)
}
```

Starting from 10, one side adds 2 and the other adds 5. The note has 17 likes.

### Merge text word by word

To keep two people's edits to the same paragraph, use `.byWord(favoring:)`:

```swift
struct Prose: RawRepresentable, Codable, Mergeable {
    var rawValue: String

    func merging(with theirs: Prose, from base: Prose) throws(MergeConflict) -> Prose {
        try merging(with: theirs, from: base, using: .rawValue(.byWord(favoring: .ours)))
    }
}
```

The text is "Buy milk and eggs today". One person changes it to "Buy **oat** milk and eggs today" and the other to "Buy
milk and eggs **tomorrow**". The result is "Buy oat milk and eggs tomorrow".

With `favoring: .ours`, the later save wins when both change the same word. Word-by-word merging suits long text, where
people tend to edit different parts. For a title, keep the default.

### Merge a drawing

The contents of an [`@Asset`](Files.md) file merge too, when its type is `Mergeable`:

```swift
struct Drawing: RawRepresentable, Codable, Mergeable {
    var rawValue: Data

    func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing {
        // Strokes are appended, so add the other side's new strokes to these.
        Drawing(rawValue: rawValue + theirs.rawValue.dropFirst(base.rawValue.count))
    }
}

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    @Asset<Drawing> var drawing: URL?
}
```

If the other device's file hasn't arrived yet, the merge waits for it. To stop waiting, set `note.$drawing.url` to nil,
then insert and save the note.

### Choose another strategy

These are the most useful strategies. Pass one to `merging(with:from:using:)`, inside `.rawValue(_:)` for a
`RawRepresentable` type:

- **`.maximum()`** keeps the larger value, such as a high score or the date something was last read.
- **`.sum()`** adds the changes from both sides.
- **`.trueWins()`** is `true` if either side is, such as for "has been seen".
- **`.union()`** keeps the additions of both sides of a set.
- **`.byWord()`** and **`.byElement()`** merge text by words, and arrays by elements.
- **`.default(favoring: .theirs)`** merges as described in this guide, except that the earlier save wins.

You can also compare the three versions yourself and return any result. If your method throws `MergeConflict`, the later
version is kept.

## Handle a merge that isn't possible

Occasionally, combining two valid changes gives a value that your type refuses to decode. Nothing is overwritten. Both
versions are kept, and the note has a failure that your app can show and resolve. See
[Handle a save that fails](Context.md#handle-a-save-that-fails).
