# Working with a context

A `Database.Context` is where an app reads and changes its values. It keeps your changes, called drafts, in memory until you save them,
and reads its own drafts first, then what the database last saved.

The examples share one type:

```swift
struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String
    var body: String = ""
    var isDone: Bool = false
}
```

**In this guide:** [store a note](#store-a-note) · [edit it](#edit-a-note) · [delete it](#delete-a-note) · [undo](#undo-what-was-not-saved) ·
[find notes](#find-notes) · [search](#search-as-the-user-types) · [count](#count-without-loading) ·
[import in the background](#import-in-the-background) · [a new note that waits for Save](#let-an-editor-be-cancelled) · [wait for another save](#save-while-another-save-is-under-way) ·
[keep a photo](#keep-a-photo-with-a-note) · [a save that fails](#handle-a-save-that-fails) ·
[follow a value without SwiftUI](#follow-a-value-without-swiftui) · [what can be stored](#what-can-be-stored)

## Store a note

```swift
context.insert(Note(title: "Groceries"))
context.insert([Note(title: "Plan"), Note(title: "Call Ann")])      // Many at once, which is faster than one by one.
try await context.save()
```

A save writes every draft in one transaction. It is all or nothing: if any draft fails, nothing is written, and every draft still waits.

Of all a context does, only a save can fail, so a view can read in its `body` with no `try`. What an app cannot answer, such as a
predicate the database cannot run, stops it with the reason, as an array's index out of range does.

## Edit a note

A fetched note is a copy. Change it, then insert it again: a value with the same id replaces the one before.

```swift
if var note: Note = context.fetch(Note.self, id: id) {
    note.isDone = true
    context.insert(note)
}
```

Fetch it when you edit it, rather than keeping a copy. Inserting an older copy undoes what was changed since.

`context.hasChanges` says whether anything waits to be saved, as SwiftData's does. It turns false again when an edit is typed back.

## Delete a note

```swift
context.delete(Note.self, id: note.id)
```

The note is gone from every fetch of this context at once, and from the database at the next save. A
[delete rule](Relationships.md#delete-what-belongs-to-a-value) can take others with it.

## Undo what was not saved

```swift
context.rollback()
```

This drops every draft the context holds, deletions too.

## Find notes

One note, by its id:

```swift
let note: Note? = context.fetch(Note.self, id: id)
```

Or a list, with Foundation's `#Predicate` and `SortDescriptor`:

```swift
let open: [Note] = context.fetch(
    Note.self,
    where: #Predicate { !$0.isDone },
    sortedBy: [SortDescriptor(\.title)],
    limit: 50
)
```

Both run inside the database, and give the answer Swift's own `evaluate` and `sorted(using:)` would. Text compares as `String` compares it,
a `Decimal` compares exactly, and an enum sorts by its own `<`. Both can [read through relationships](Relationships.md#find-notes-by-author-or-tag) too. A predicate the database cannot run, such as a test of a computed property, stops the app with the
reason, so the first run shows it.

A sort may be by anything. What the database cannot order, such as a computed property or a struct of your own, Swift sorts:

```swift
let notes: [Note] = context.fetch(Note.self, sortedBy: [SortDescriptor(\.title.count)], limit: 50)
```

That reads every note the predicate selects, whatever the `limit`, so it suits hundreds of values rather than many thousands. A debug build says so
once for each such sort. Store the value, here the title's length, to have a long list sorted in the database.

There are no indexes to declare. The second fetch of a shape in a launch asks for an index on what it filters and sorts by, and the next save
builds it. From then on, in later launches too, the fetch reads through that index. A table keeps at most six, and one that no
fetch asked for in a launch gives way to a new one. An `||` gets one for each side, when every side can use one.

A fetch never waits on a save running on another thread. It reads the last one that finished.

### Keep values in the order they were made

A `Timestamp` is a `UUID` that begins with the time. It makes an id that no other device makes, sorts in the order the values were made,
and tells when that was, so a note needs no date beside it:

```swift
struct Entry: Codable, Identifiable {
    var id: Timestamp = Timestamp()
    var title: String
}

let newest: [Entry] = context.fetch(Entry.self, sortedBy: [SortDescriptor(\.id, order: .reverse)], limit: 20)
let made: Date? = newest.first?.id.date
```

## Search as the user types

A predicate can test what it captures too, so one covers the empty search:

```swift
func notes(matching search: String) -> [Note] {
    context.fetch(Note.self, where: #Predicate { search.isEmpty || $0.title.contains(search) })
}
```

To keep a predicate in a variable, name its type `Predicate<Fields<Note>>`, where `Fields<Note>` is a `Note` as a predicate reads it:

```swift
let isOpen: Predicate<Fields<Note>> = #Predicate { !$0.isDone }
```

## Count without loading

```swift
let open: Int = context.fetchCount(Note.self, where: #Predicate { !$0.isDone })
```

A count is as many notes as the fetch would return, without decoding them. A note from a server that the type cannot read is in neither.

## Import in the background

A view should not wait while thousands of notes are decoded and inserted. Give that work a context of its own:

```swift
@concurrent func importNotes(from url: URL, into database: Database) async throws {
    let background: Database.Context = Database.Context(database)
    background.insert(try JSONDecoder().decode([Note].self, from: Data(contentsOf: url)))
    try await background.save()
}
```

- **Views show nothing of it until the save.** Then the notes appear at once in every view whose list they belong to.
- **Both can edit the same note.** Each context keeps its own drafts, and saving [merges](Merging.md) them.
- **The main context keeps up by itself.** Every save, from any context, also reaches it, and its drafts merge with what was saved, on the main
  thread. A note being typed in when another device's change arrives shows that change with your edits on top, and is still a draft until you save it.
- **Any other context holds still** until it saves, so background work never changes midway.

A context you make keeps its database alive. `mainContext` does not, so keep the `Database` for as long as you use it.

Xcode makes new apps main-actor isolated by default, and their structs with them. Such a struct can be stored as it is, but only one
marked `nonisolated` can be used in the background:

```swift
nonisolated struct Note: Codable, Identifiable { … }
```

The wrappers `@Reference`, `@References` and `@Asset` need nothing more. An older compiler, such as Swift 6.2, refuses any wrapper in a struct marked so.
There, put the struct inside a `nonisolated enum` instead.

Save a large import in batches of a few thousand, as only one save writes at a time.

If you have no such work, the main context is enough. Saving a few notes from it takes well under a frame.

## Save while another save is under way

Only one save writes at a time. A save waits its turn without holding up the thread, for as long as the other takes, so views stay alive meanwhile,
and what the user types while it waits is saved too. Reading never waits.

In an `async` function, `try await` it. Cancelling the task ends the wait, and every draft is still there:

```swift
try await context.save()
```

In the `main.swift` of a script or a command-line tool, call it from an `async` function of your own. Written straight at the top level, Swift picks the
form for buttons, which does not wait there and drops the error, with only a warning.

In a button, or any other code on the main actor that is not `async`, leave that out. With no other save under way, it has saved by the time it returns:

```swift
Button("Save") { context.save() }
```

A closure tells when it is done, and what went wrong. There is rarely more to do than say so, as every draft still waits:

```swift
Button("Save") {
    isSaving = true
    context.save { result in
        isSaving = false
        if case .failure(let error) = result { message = error.localizedDescription }
    }
}
if isSaving { ProgressView() }
```

## Let an editor be cancelled

A draft in the main context shows everywhere at once. When a new note should join the list only as the user taps Save, or an edit should show only
then, give the sheet a context of its own. It is on the main thread too, and nothing else reads its drafts:

```swift
struct NoteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var context: Database.Context
    @State private var note: Note

    /// Edits `note`, or a new one.
    init(note: Note? = nil, database: Database) {
        let context: Database.Context = Database.Context(database)
        let edited: Note = note ?? Note(title: "")
        if note == nil { context.insert(edited) }
        _context = State(initialValue: context)
        _note = State(initialValue: edited)
    }

    var body: some View {
        NoteEditor(note: note)                                      // Has a `@Record var note: Note`.
            .environment(context)
        Button("Cancel") { dismiss() }                              // Its drafts go with it.
        Button("Save") {
            context.save { result in
                if case .success = result { dismiss() }             // Say why not in your app.
            }
        }
    }
}
```

The view that opens it needs only its own context, whose `container` is the database:

```swift
@Environment(Database.Context.self) private var context
@State private var isAdding: Bool = false

Button("New") { isAdding = true }
    .sheet(isPresented: $isAdding) { NoteSheet(database: context.container) }
```

- **The save shows the note** in every list it belongs to, with its author and tags.
- **It saves the sheet's drafts alone.** What waits in the main context goes on waiting.
- **It starts from what is saved.** An author that the main context has not saved yet is not in the sheet, so save the main context before opening it.
- **Nothing is lost.** If the note changes elsewhere while the sheet is open, saving [merges](Merging.md) the two.

For an editor that shows each keystroke in the list behind it, use the main context, and [`rollback()`](#undo-what-was-not-saved) for everything at once.

## Keep a photo with a note

`@Asset` keeps a file beside a value, instead of in its JSON. The property is the file's URL, and the type in `<…>` is what the file holds:

```swift
struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String = ""
    @Asset<Data> var photo: URL?                                    // A photo, video or PDF.
    @Asset<String> var transcript: URL?                             // A text file.
    @Asset<[Step]> var steps: URL?                                  // A JSON file.
}

try note.$photo.write(data, withExtension: "jpeg")                  // The bytes,
note.$photo.url = photoURL                                          // or a file you already have.
context.insert(note)
try await context.save()

let url: URL? = note.photo                                          // The file, as ShareLink, AVPlayer and Image I/O take it.
let data: Data? = try note.$photo.read()                            // What it holds, or nil without a file.
let empty: [Note] = context.fetch(Note.self, where: #Predicate { $0.photo == nil })
note.$photo.url = nil                                               // No photo.
```

`note.photo` can only be read, as with a `@Reference`, so it takes no `= nil` and is no argument of `Note(…)`. Everything else is on `$photo`. `read()` and `write(_:)` convert by type:

| Type | The file holds |
|---|---|
| `Data` | the bytes |
| `String` | the text, in UTF-8 |
| a `RawRepresentable` type of either, such as [`Drawing`](Merging.md#merge-a-drawing) | its raw value |
| any other `Codable` type | its JSON |

`read()` throws when the file is missing or holds something else, and `write(_:)` when the disk is full. Both take the time the file needs, so read a large
one off the main actor:

```swift
let photo: Asset<Data> = note.$photo
let data: Data? = try await Task.detached { try photo.read() }.value
```

In a view, show a thumbnail of the file, made off the main thread. `AsyncImage` decodes a photo at its full size, which makes a list of large ones scroll
poorly:

```swift
import ImageIO

struct Thumbnail: View {
    let url: URL?
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
        }
        .task(id: url) { image = await Self.image(at: url, pixels: 300) }
    }

    @concurrent private nonisolated static func image(at url: URL?, pixels: Int) async -> CGImage? {
        guard let url, let source: CGImageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary)
    }
}

Thumbnail(url: note.photo)
```

Saving copies the file into `Notes.db.assets`, a folder beside `Notes.db`, and names it for the checksum of its bytes, with the extension it had:
`trip.jpg` becomes `9C….asset.jpg`. The next fetch gives the new URL, and a view with [`@Record` or `@Records`](SwiftUI.md) shows it by itself. Your own file
is left alone, and must stay where it is until the save. Move or back up the folder with the database. The file of a saved value belongs to the
database, so write or set another to change it.

Bytes do not tell what kind of file they are, and Quick Look, sharing and `AVPlayer` go by the extension, so name it when you write `Data`. A photo picker
knows it:

```swift
let data: Data? = try await item.loadTransferable(type: Data.self)          // item: PhotosPickerItem
let kind: String? = item.supportedContentTypes.first?.preferredFilenameExtension
if let data { try note.$photo.write(data, withExtension: kind) }
```

Left out, it is the extension of the file being replaced. The first gets `txt` for text, `json` for JSON, and none for `Data`.

A file that is gone by the time of the save does not stop it. The property keeps the file it had, everything else is saved,
and the value has the failure `missingFile`. It uploads once the app saves it again, with another file or as it is:

```swift
for (id, failure): (Note.ID, Database.Failure) in context.failures(of: Note.self) where failure == .missingFile {
    // Ask for the photo again.
}
```

The same failure tells of a file that a server named but did not send. It goes once the file arrives.

For many photos, make a type of one and hold them with [`@References`](Relationships.md). An `@Asset` belongs on the stored type itself, not on a
type nested in it. Each value has its own copy of a file. One that no version of its value needs anymore is removed by the first
launch a day later. A file can also [merge](Merging.md#merge-a-drawing).

## Handle a save that fails

A save fails with one of two kinds of error.

A `DatabaseError` is about the whole database, such as a full disk. Its `localizedDescription` is SQLite's reason, and saving again later is all there
is to do.

A `Database.Failure` is about one row, which keeps it, so an app can show it beside the note after the launch that met it:

```swift
do {
    try await context.save()
} catch is Database.Failure {
    let stuck: [Note.ID: Database.Failure] = context.failures(of: Note.self)
}

if let failure: Database.Failure = context.failure(of: Note.self, id: note.id) {
    // Inserting or deleting the note again saves the app's choice.
}
```

| Failure | The row is stuck because |
|---|---|
| `missingFile` | the file of an `@Asset` was gone at the save, or a server named one and did not send it |
| `schemaMismatch` | what the merge gave cannot be read as the app's type |
| `invalidData` | the stored value is broken, or the server sent something that is not JSON |
| `serverMergeConflict` | the server's newer version and the change here could not be merged |
| `deletedOnServer` | it was edited here and deleted on the server: insert it again to keep it, or delete it |
| `permissionDenied`, `serverValidationFailed`, `recordTooLarge`, `serverRejected` | the server refused it |

The `failure` column of the row holds the same word as plain text, so a look into the file with any SQLite tool shows what is stuck and why.

## Follow a value without SwiftUI

A context is `Observable`, so any code can follow a fetch:

```swift
for await title: String? in Observations({ context.fetch(Note.self, id: id)?.title }) { print(title ?? "Deleted") }
```

## What can be stored

Any `Codable` and `Identifiable` type, as it is, with two rules that Swift's compiler does not check. Stored enums must be raw-value enums that conform to
`CaseIterable`, and dictionaries must be keyed by `String`. A type that breaks them traps on its first use.

The database itself knows no types. It keeps what a server sends as it is, and checks and merges it once a context that knows the type
reads, saves or syncs.
