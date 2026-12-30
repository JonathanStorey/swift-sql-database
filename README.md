# swift-sql-database

A database for plain `Codable` Swift values, shaped like SwiftData. A `Database` holds your values, and a `Database.Context` keeps
your changes until you save them.

```swift
import Database

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String
    var isDone: Bool = false
}

let database: Database = try Database(at: URL.documentsDirectory.appending(path: "Notes.db"))
let context: Database.Context = database.mainContext

context.insert(Note(title: "Groceries"))
try await context.save()

let open: [Note] = context.fetch(Note.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.title)])
```

## What makes it different

- **Your types stay yours.** A type needs no schema, no macros and no protocol beyond `Codable` and `Identifiable`. Nothing is
  registered: a context learns a type the first time it uses one.
- **Values, not objects.** A fetched note is a copy. Nothing changes it behind your back, and it can go to another thread as any
  `Sendable` value can.
- **Changes merge.** When two contexts, or two devices, edit the same note, the edits merge field by field. You decide how a type of
  your own merges. See [Merging changes](Documentation/Merging.md).
- **Built for sync.** Each row keeps the server's version beside your own change, so an app works offline and settles later. The server
  can be CloudKit or your own. See [Syncing](Documentation/Syncing.md).
- **Nothing is lost between versions.** Fields your app does not know, such as ones a newer version of the app added, survive every edit.
- **Views follow.** A SwiftUI view that reads a note updates as that note changes, before any save, and only that view does. See
  [SwiftUI](Documentation/SwiftUI.md).
- **Queries run in SQLite, and answer as Swift does.** You write Foundation's `#Predicate` and `SortDescriptor`. The database makes the
  indexes they need by itself.

## Guides

| Guide | Read it to |
|---|---|
| [Working with a context](Documentation/Context.md) | insert, fetch, count, delete and save, import in the background, keep files, handle a failure |
| [SwiftUI](Documentation/SwiftUI.md) | show and edit notes with `@Record` and `@Records` |
| [Relationships](Documentation/Relationships.md) | give a note an author and tags, and say what a deletion does to them |
| [Merging changes](Documentation/Merging.md) | see how text, lists, sets and dictionaries merge, and merge your own with `Mergeable` |
| [Syncing](Documentation/Syncing.md) | connect a server |

## Quick start

### Requirements

- Swift 6.2 or later.
- macOS, iOS, tvOS, watchOS and visionOS 26 or later.
- Linux with the `libsqlite3-dev` package, version 3.45 or later.

### Add the package

```swift
dependencies: [
    .package(url: "https://github.com/JonathanStorey/swift-sql-database", branch: "main"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "Database", package: "swift-sql-database"),
        .product(name: "DatabaseUI", package: "swift-sql-database"),        // @Record and @Records. Not on Linux.
    ]),
]
```

### Open a database

Keep the `Database` for as long as the app runs. Its `mainContext` is the one your views use, and it does not keep the database alive.

```swift
import Database
import DatabaseUI
import SwiftUI

@main struct NotesApp: App {
    private let database: Database = try! Database(at: URL.documentsDirectory.appending(path: "Notes.db"))

    var body: some Scene {
        WindowGroup { NoteList().environment(database.mainContext) }
    }
}
```

`Database()` with no URL opens a database in memory, for previews and tests.

### Change something and save it

Inserting and deleting write drafts, which the context keeps in memory and every fetch from it already shows. A save writes them all, or none.

```swift
var note: Note = Note(title: "Groceries")
context.insert(note)

note.isDone = true
context.insert(note)                        // The same id, so this replaces it.

try await context.save()                    // Or context.rollback()
```

Outside of `async` code, such as in a button, leave out `try await`: `context.save()`.

[Working with a context](Documentation/Context.md) has the rest.

### Show it in a view

```swift
struct NoteList: View {
    @Records(sortedBy: [SortDescriptor(\.title)]) private var notes: [Note]

    var body: some View {
        List($notes) { $note in TextField("Title", text: $note.title) }
    }
}
```

Each keystroke is a draft in the context, and a save is up to you. [SwiftUI](Documentation/SwiftUI.md) has editors, authors, tags,
search and animation.

## Try it

`Database.playground` uses every part of the package, from a first save to two devices that sync, and prints each step, what it
checked and how long it took. Open `Package.swift` in Xcode 26 or later, build for **My Mac**, then run the playground.

`swift test` runs the unit suites and the sync scenarios. [Tests/README.md](Tests/README.md) describes every suite,
the benchmarks, and how to compare a branch's speed with `main`.
