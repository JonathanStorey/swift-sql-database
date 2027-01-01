# Working with a context

Insert, find, change and delete values, and save them when you're ready.

A `Database.Context` is where your app reads and changes its data. Changes are kept in memory as *drafts* until you
save. Everything you read through a context includes its own drafts, so your interface always shows the latest edit.

Each database has a `mainContext` for your views. You can create more contexts for background work, or for a sheet
whose changes can be canceled.

In an app that imports `SwiftRecords`, you can also write `RecordContainer` for `Database`, and `RecordContext` for
`Database.Context`. They are the same types.

The examples in this guide use one type:

```swift
struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String
    var body: String = ""
    var isDone: Bool = false
}
```

## Create a note

```swift
context.insert(Note(title: "Groceries"))
try await context.save()
```

To insert many values, pass an array. It's faster than inserting them one at a time:

```swift
context.insert([Note(title: "Plan"), Note(title: "Call Ann")])
```

A save writes every draft in a single transaction. If anything fails, nothing is written and every draft is kept.

## Edit a note

A fetched note is a copy. Change the copy, then insert it. A value with the same id replaces the previous one:

```swift
if var note: Note = context.fetch(Note.self, id: id) {
    note.isDone = true
    context.insert(note)
}
```

Fetch the note when you're about to edit it. Inserting a copy you've held on to also restores its older values.

To find out whether there's anything to save, check `hasChanges`. It becomes `false` again if an edit is reversed.

```swift
if context.hasChanges { try await context.save() }
```

## Delete a note

```swift
context.delete(note)
```

To delete several notes at once, pass an array. If you have only an id, use `context.delete(Note.self, id: id)`.

The note disappears from everything this context fetches right away, and from the database when you save. A
[delete rule](References.md#delete-related-values) can delete related values with it.

## Discard unsaved changes

```swift
context.rollback()
```

This drops every draft in the context, including deletions.

## Find notes

Fetch one note by its id:

```swift
let note: Note? = context.fetch(Note.self, id: id)
```

Or fetch a list, with a predicate, a sort order and a limit. Each is optional:

```swift
let open: [Note] = context.fetch(
    Note.self,
    where: #Predicate { !$0.isDone },
    sortedBy: [SortDescriptor(\.title)],
    limit: 50
)
```

Results match what Swift's own comparison operators and `sorted(using:)` would give. Predicates and sorts can also
[read through a reference](References.md#find-notes-by-author-or-tag), such as an author's name.

- **Predicates use stored properties.** A predicate that tests a computed property stops the app with an explanation
  the first time it runs.
- **Sorts can use any property.** The database sorts by stored properties. For a computed property, such as
  `SortDescriptor(\.title.count)`, every matching note is loaded and sorted in memory, whatever the `limit`. That works
  well for hundreds of values. For many thousands, store the value you sort by.
- **Indexes are automatic.** When a query is repeated, the next save builds an index for it. Later launches use it too.
- **Reading never waits.** A fetch reads the most recent completed save, even while another one is being written to the
  file.

## Search as the user types

A predicate can test the values it captures, so one predicate also covers an empty search:

```swift
func notes(matching search: String) -> [Note] {
    context.fetch(Note.self, where: #Predicate { search.isEmpty || $0.title.contains(search) })
}
```

To keep a predicate in a variable, give it the type `Predicate<Fields<Note>>`:

```swift
let isOpen: Predicate<Fields<Note>> = #Predicate { !$0.isDone }
```

## Count notes

```swift
let count: Int = context.fetchCount(Note.self, where: #Predicate { !$0.isDone })
```

Counting doesn't load the notes, so it's faster than fetching them.

## Keep notes in the order they were created

Use `Timestamp` as the id. It's a `UUID` that begins with the time, so it's unique on every device, sorts in creation
order and includes the creation date:

```swift
struct Entry: Codable, Identifiable {
    var id: Timestamp = Timestamp()
    var title: String
}

let newest: [Entry] = context.fetch(Entry.self, sortedBy: [SortDescriptor(\.id, order: .reverse)], limit: 20)
let created: Date? = newest.first?.id.date
```

## Save from a button

In an `async` function, use `try await context.save()`. In a button's action, or other main actor code that isn't
`async`, call `save()` on its own:

```swift
Button("Save") { context.save() }
```

Pass a closure to find out when the save finishes and whether it succeeded:

```swift
Button("Save") {
    context.save { result in
        if case .failure = result { isShowingError = true }
    }
}
```

- **If another save is in progress,** yours waits for it without blocking the thread. Anything the user types in the
  meantime is saved too.
- **If no other save is in progress,** the save is complete by the time `context.save()` returns.
- **If the task is canceled while it waits,** `save()` throws `CancellationError` and every draft is kept.

In a command-line tool, call `try await context.save()` from an `async` function rather than from the top level of
`main.swift`, where Swift selects the version for buttons.

## Import in the background

Give a large import its own context, so that views stay responsive while it works:

```swift
@concurrent func importNotes(from url: URL, into database: Database) async throws {
    let background: Database.Context = Database.Context(database)
    background.insert(try JSONDecoder().decode([Note].self, from: Data(contentsOf: url)))
    try await background.save()
}
```

- **Views update when you save.** Until then, no other context sees the imported notes.
- **Edits made in the meantime are kept.** The save [merges](Merging.md) with whatever else was saved.
- **The main context stays current.** When any context saves, the main context merges what was saved into its own
  drafts. Other contexts merge only when they save, so background work isn't changed midway.
- **Large imports work best in batches.** Only one save writes at a time. Save a few thousand values at a time so that
  others get a turn.

A context that you create keeps its database open. The `mainContext` doesn't, so keep a reference to the `Database`
itself.

Xcode isolates the types in a new app to the main actor by default. To use one in the background, mark it `nonisolated`:

```swift
nonisolated struct Note: Codable, Identifiable { … }
```

With Swift 6.2, a struct that uses `@Reference`, `@References` or `@Asset` can't be marked this way. Declare it inside a
`nonisolated enum` instead.

## Offer a Cancel button

Drafts in the main context appear everywhere in your app at once. To keep a sheet's changes to itself until the user
taps Save, give the sheet its own context:

```swift
struct NoteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var context: RecordContext
    @State private var note: Note

    /// Edits `note`, or a new note if `note` is nil.
    init(note: Note? = nil, container: RecordContainer) {
        let context: RecordContext = RecordContext(container)
        let edited: Note = note ?? Note(title: "")
        if note == nil { context.insert(edited) }
        _context = State(initialValue: context)
        _note = State(initialValue: edited)
    }

    var body: some View {
        NoteEditor(note: note)          // Uses `@Record var note: Note`.
            .environment(context)
        Button("Cancel") { dismiss() }
        Button("Save") {
            context.save { result in
                if case .success = result { dismiss() }
            }
        }
    }
}
```

To present it, pass the container from the context you already have:

```swift
@Environment(RecordContext.self) private var context
@State private var isAdding: Bool = false

Button("New") { isAdding = true }
    .sheet(isPresented: $isAdding) { NoteSheet(container: context.container) }
```

- **Cancel discards the sheet's drafts,** because they're released with its context.
- **Save writes only the sheet's drafts.** Unsaved changes in the main context stay unsaved.
- **The sheet starts from saved data.** Save the main context first if the sheet needs its latest changes.
- **Changes made elsewhere are kept.** If the note changes while the sheet is open, saving [merges](Merging.md) both.

## Handle a save that fails

A save can fail in two ways.

**The database can't be written,** for example because the disk is full. The save throws a `DatabaseError`, whose
`localizedDescription` gives the reason. Every draft is kept, so you can save again later.

**One value can't be saved.** The save throws a `Database.Failure`. The failure is also kept with the value, so you can
show it beside the note, even after a relaunch:

```swift
do {
    try await context.save()
} catch is Database.Failure {
    let failures: [Note.ID: Database.Failure] = context.failures(of: Note.self)
}

if let failure: Database.Failure = context.failure(of: Note.self, id: note.id) {
    print(failure.localizedDescription) // "This item was deleted on the server after you changed it."
}
```

`localizedDescription` is a short message in English. To write your own, or to translate it, switch over the failure.

To resolve a failure, insert the value again to keep it, or delete it. Then save.

These failures can occur as your app saves:

- **`schemaMismatch`.** The merged value can't be decoded as your type.
- **`invalidData`.** The stored value is damaged, or a server sent something that isn't valid JSON.
- **`missingFile`.** The file of an [`@Asset`](Files.md#handle-a-missing-file) was missing. This failure doesn't stop
  the save, and everything else is saved.

These can occur as your app [syncs](Syncing.md):

- **`deletedOnServer`.** The value was edited here and deleted on the server.
- **`serverMergeConflict`.** The server's version and the local change couldn't be merged.
- **`permissionDenied`.** The server doesn't allow changes to this value.
- **`serverValidationFailed`.** The server didn't accept the contents of the value.
- **`recordTooLarge`.** The value is larger than the server allows.
- **`serverRejected`.** The server refused the value for another reason.

## Observe changes outside SwiftUI

A context is `Observable`, so any code can follow what it fetches:

```swift
for await title: String? in Observations({ context.fetch(Note.self, id: id)?.title }) {
    print(title ?? "Deleted")
}
```

## Choose types that can be stored

You can store any type that is `Codable` and `Identifiable`. Its properties need to follow two rules:

- **Enums have raw values** and conform to `CaseIterable`.
- **Dictionaries have `String` keys.**

A type that doesn't follow them stops the app the first time it's used, with an explanation.
