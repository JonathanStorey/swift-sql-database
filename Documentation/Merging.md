# Merging changes

Two people, two devices or two contexts can edit the same note at the same time. The database keeps the version each edit was made from, so it can
tell what each side changed, and puts both changes into one note. You write no code for this, and nobody is asked.

Changes merge at three moments: when a context saves over another's save, when the main context hears of a save made elsewhere, and
when a change arrives from a server.

**In this guide:** [two different fields](#two-people-edit-different-fields) · [the same field](#two-people-edit-the-same-field) ·
[every default](#what-each-type-does-by-default) · [a checklist](#merge-a-checklist) · [lines](#merge-a-list-of-plain-values) ·
[a counter](#count-without-losing-any) · [text](#merge-text-word-by-word) · [a drawing](#merge-a-drawing) ·
[deletions](#delete-what-another-edits) · [what cannot merge](#when-a-merge-is-not-possible)

## Two people edit different fields

Both edits stay. Here the main context saves first:

```swift
var mine: Note = context.fetch(Note.self, id: id)!
var theirs: Note = other.fetch(Note.self, id: id)!          // `other` is a second context.

mine.title = "Shopping"
theirs.isPinned = true
context.insert(mine)
other.insert(theirs)

try await context.save()
try await other.save()

context.fetch(Note.self, id: id)                            // "Shopping", and pinned.
```

## Two people edit the same field

One has to win, and it is the later save. When both give the note a title, it has the second one. Between a device and a server, the device that
is merging counts as the later one.

Only what conflicts is decided so. The rest of the note still has both sides' changes.

## What each type does by default

| Property | Before | First saves | Later saves | Result |
|---|---|---|---|---|
| `String`, `Int`, `Bool`, `Date`, an enum, an optional | `"Groceries"` | `"Groceries today"` | `"My groceries"` | `"My groceries"`, the later one |
| `Set<String>` | home | adds food | replaces home with work | food, work |
| `[String]` | Milk, Eggs, Bread | adds Tea at the end | adds Jam at the start | Jam, Milk, Eggs, Bread, Tea |
| `[String: Int]` | milk 2 | adds eggs 3 | changes milk to 1 | milk 1, eggs 3 |
| `[Step]`, where `Step` is `Identifiable` | Buy, Cook | ticks Buy | renames Buy to Buy food | Buy food, ticked |
| a nested struct | Oslo, First Street | changes the city | changes the street | both changed |
| `@Reference` | Jane | Ann | Bob | Bob, the one given last |
| `@References` | fiction | adds classic | adds short | all three |
| `@Asset` | a photo | another photo | leaves it | the first's photo |

So a set and a dictionary merge by what each side added and took away, and a struct merges property by property, at any depth. Relationships
never conflict with an edit of the note, as each is saved on its own.

## Merge a checklist

Give the elements an id. Then each merges with its own other version, property by property, whatever is added around it:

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

One person ticks "Buy" while another renames it to "Buy food" and adds "Eat". The note has "Buy food", ticked, then "Eat".

When one side deletes a step that the other edits, the later save decides, as for a whole note: a step it deletes is gone, and one it edits stays.

If the steps are worth finding on their own, or many people edit them, make them values of their own and hold them with
[`@References`](Relationships.md) instead.

## Merge a list of plain values

Elements without an id merge as the lines of a file do in Git. What each side adds is kept, and what either removes is gone,
unless the other changed that very element:

| Milk, Eggs, Bread | First saves | Later saves | Result |
|---|---|---|---|
| Both add at the end | adds Tea | adds Jam | Milk, Eggs, Bread, Jam, Tea |
| One removes, one changes another | removes Milk | Bread becomes Rye | Eggs, Rye |
| Both change the same one | Eggs becomes 6 eggs | Eggs becomes 12 eggs | Milk, 12 eggs, Bread |

## Count without losing any

By default the later number wins, which is wrong for a counter: two likes on two devices should make two. Make the number a type of
its own, and say how it merges with `Mergeable`, from [swift-versioning](https://github.com/JonathanStorey/swift-versioning):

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

From 10, one side adds 2 and the other 5, and the note has 17. It is stored as a plain number.

`self` is the version being saved, `theirs` the one already there, and `base` the one both were made from.

## Merge text word by word

The same way, two edits of one paragraph can both stay:

```swift
struct Prose: RawRepresentable, Codable, Mergeable {
    var rawValue: String

    func merging(with theirs: Prose, from base: Prose) throws(MergeConflict) -> Prose {
        try merging(with: theirs, from: base, using: .rawValue(.byWord(favoring: .ours)))
    }
}
```

| | |
|---|---|
| Before | Buy milk and eggs today |
| First saves | Buy **oat** milk and eggs today |
| Later saves | Buy milk and eggs **tomorrow** |
| Result | Buy oat milk and eggs tomorrow |

`favoring: .ours` has the later save win where both change the same word. It is no default, because a sentence made from two people's words can say what neither
meant. Use it for long notes, and leave titles alone.

Other strategies to give to `using:`

| Strategy | Keeps |
|---|---|
| `.maximum()` | the larger, such as a high score or the last date something was read |
| `.sum()` | both changes to a number, added |
| `.trueWins()` | `true` if either is, such as "has been seen" |
| `.union()` | every element of two sets that either side still has |
| `.byWord()`, `.byElement()` | both sides' words, or elements |
| `.default(favoring: .theirs)` | what this guide describes, with the earlier save winning instead |

`.rawValue(_:)` puts any of them inside a `RawRepresentable` type. swift-versioning's README has them all. Nothing here is limited to them: the
function is yours, and can compare the three versions as it likes.

## Merge a drawing

The file of an [`@Asset`](Context.md#keep-a-photo-with-a-note) merges as any property does: the side that changed it wins, and the later save if both did.
A `Mergeable` type merges its content instead, from the files of all three versions:

```swift
struct Drawing: RawRepresentable, Codable, Mergeable {
    var rawValue: Data

    func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing {
        Drawing(rawValue: rawValue + theirs.rawValue.dropFirst(base.rawValue.count))        // Both sides' new strokes.
    }
}

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    @Asset<Drawing> var drawing: URL?
    @Asset<Prose> var story: URL?
}
```

`Prose` from [above](#merge-text-word-by-word) merges in a file as it does in a property. A plain `@Asset<String>` is replaced as a whole.

A drawing changed on both devices waits for the other's file before it merges and uploads, so that no stroke is lost. Setting
`note.$drawing.url` to nil ends the wait.

## Delete what another edits

Between two contexts, the later save decides here too:

- One edits the note and saves, then the other deletes it and saves. The note is gone.
- One deletes the note and saves, then the other saves its edit. The note is back, so that no work is lost to a deletion its author never saw.

With a server:

- Deleted here and edited there, it stays deleted.
- Edited here and deleted there, the app is asked, by the failure `deletedOnServer`. Insert the note again to keep it, or delete it.

## When a merge is not possible

The rules above settle nearly everything, but two sides can each be right and make a value the type cannot read, such as when its `init(from:)` refuses the
two together. Nothing is written over then. The row keeps both versions and a `Database.Failure` that says why, for the app to show and settle: see
[Handle a save that fails](Context.md#handle-a-save-that-fails).

A `merging(with:from:)` that throws `MergeConflict` does not stop a save. The value being saved wins.
