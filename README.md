# SwiftRecords

Store, query, merge and sync plain Swift values.

SwiftRecords keeps any type that is `Codable` and `Identifiable`. You change values through a `RecordContext`, which
holds your edits in memory until you save them, and SwiftUI views follow along.

```swift
import SwiftRecords

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String
    var isDone: Bool = false
}

let container: RecordContainer = try RecordContainer("Notes")
let context: RecordContext = container.mainContext

context.insert(Note(title: "Groceries"))
try await context.save()

let open: [Note] = context.fetch(Note.self, where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.title)])
```

## Overview

- **Plain types.** A model is a `Codable`, `Identifiable` struct. There is no schema to declare, no model macro and
  nothing to register.
- **Values, not objects.** A fetched note is a copy that never changes on its own. You can pass it to another thread as
  you would any `Sendable` value.
- **Queries in Swift.** You write `#Predicate` and `SortDescriptor`. The database runs them, gives the results Swift
  would, and creates the indexes they need.
- **Live views.** `@Record` and `@Records` show and edit values in SwiftUI. A view updates when something it reads
  changes, including edits you have not saved yet.
- **Automatic merging.** When two contexts or two devices edit the same note, both sets of changes are kept, field by
  field. You can define how your own types merge.
- **Sync with any server.** Your app works offline and syncs when it can, with CloudKit, a REST service or any other
  backend you connect.
- **Safe across versions.** Fields that your version of the app doesn't recognize are preserved when it edits a value.

## Guides

- **[Working with a context](Documentation/Context.md).** Insert, fetch, count, delete and save. Import in the
  background, offer a Cancel button and handle a failed save.
- **[SwiftUI](Documentation/SwiftUI.md).** Show and edit values with `@Record` and `@Records`.
- **[References](Documentation/References.md).** Give a note an author and tags, and choose what a deletion does
  to them.
- **[Storing files](Documentation/Files.md).** Keep photos, recordings and documents beside your values with `@Asset`.
- **[Merging changes](Documentation/Merging.md).** See what happens when two people edit the same note, and customize it.
- **[Syncing](Documentation/Syncing.md).** Connect a server.

## Getting started

### Add the package

```swift
dependencies: [
    .package(url: "https://github.com/JonathanStorey/swift-sql-database", branch: "main"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "SwiftRecords", package: "swift-sql-database"),
    ]),
]
```

Then `import SwiftRecords` wherever you use it.

### Use the database without SwiftUI

On Linux, or in code that has no views, such as a command-line tool, a server or a sync service, add the `Database`
product instead and `import Database`:

```swift
.product(name: "Database", package: "swift-sql-database"),
```

`Database` stores, queries, merges and syncs your values. `SwiftRecords` includes all of it, adds the SwiftUI property
wrappers and is available on Apple platforms.

`RecordContainer` and `RecordContext` come with `SwiftRecords`. In `Database`, the same types are named `Database` and
`Database.Context`.

### Create a container

Create one `RecordContainer` when your app launches, keep it for as long as the app runs, and share its main context
with your views:

```swift
import SwiftRecords
import SwiftUI

@main struct NotesApp: App {
    private let container: RecordContainer = try! RecordContainer("Notes")

    var body: some Scene {
        WindowGroup {
            NoteList().environment(container.mainContext)
        }
    }
}
```

The file is in your app's folder in Application Support, and `container.url` tells you where. To choose another place,
such as a folder that your app shares with a widget, use `RecordContainer(at: url)`. For previews and tests,
`RecordContainer()` opens an empty database in memory.

### Change a value and save it

```swift
var note: Note = Note(title: "Groceries")
context.insert(note)

note.isDone = true
context.insert(note)        // Replaces the note with the same id.

try await context.save()
```

Inserted and deleted values are drafts. The context shows them right away, and `save()` writes all of them or none of
them. To discard them, call `rollback()`. In code that isn't `async`, such as a button's action, call `context.save()`
without `try await`.

### Show it in a view

```swift
struct NoteList: View {
    @Records(sortedBy: [SortDescriptor(\.title)]) private var notes: [Note]

    var body: some View {
        List($notes) { $note in
            TextField("Title", text: $note.title)
        }
    }
}
```

### Resolve a name that your app also uses

If your app has its own type named `Asset` or `Reference`, put the module's name and two colons before ours:

```swift
@Database::Asset<Data> var photo: URL?
```

This requires Swift 6.3. A dot, as in `@Database.Asset`, looks inside the `Database` class instead.

For a type of your own named `Record` or `Records`, a dot is enough, as in `@SwiftRecords.Record var note: Note`.

## Requirements

- Swift 6.2 or later
- iOS, macOS, tvOS, watchOS and visionOS 26 or later
- Linux with SQLite 3.45 or later (`apt-get install libsqlite3-dev`)

## Explore the playground

`Database.playground` walks through every feature, from a first save to two devices that sync. Open `Package.swift` in
Xcode 26 or later, build for **My Mac**, then run the playground.

To work on the package itself, see [Tests/README.md](Tests/README.md).
