# SwiftUI

Show and edit your values in views that stay up to date.

`SwiftRecords` adds two property wrappers. Use `@Record` for one value, and `@Records` for a list. Both work with the
context in the environment:

```swift
import SwiftRecords
import SwiftUI

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String
    var isPinned: Bool = false
    @Reference var author: Author?
    @References var tags: [Tag]
}

let container: RecordContainer = try! RecordContainer("Notes")

NoteList().environment(container.mainContext)
```

Set the environment once, at the top of your view hierarchy, and keep a reference to the `RecordContainer` for as
long as the app runs.

`RecordContainer` and `RecordContext` are the names that `SwiftRecords` gives to `Database` and `Database.Context`. They
are the same types, so everything in the other guides applies to them.

## Edit a note

Declare the note with `@Record`, and pass a plain `Note` to the view. Use `$note` to get a binding to any property:

```swift
struct NoteEditor: View {
    @Record var note: Note

    var body: some View {
        TextField("Title", text: $note.title)
        Toggle("Pinned", isOn: $note.isPinned)
    }
}

NoteEditor(note: note)
```

Each change is a draft in the context. Every view that shows the note updates right away, and nothing is written to the
database until you [save](#save-changes).

`$` gives you what each kind of property needs:

```swift
$note.title     // Binding<String>, for a stored property
$note.author    // Record<Author>?, for a @Reference
$note.tags      // Record<Tag>.Collection, for a @References
```

Insert a new note into the context before you edit it in a view. Changes to a note that isn't in the context, or that
has been deleted, are ignored.

## Show a list of notes

`@Records` accepts a predicate, a sort order and a limit, the same as `context.fetch(_:where:sortedBy:limit:)`:

```swift
struct NoteList: View {
    @Records(sortedBy: [SortDescriptor(\.title)]) private var notes: [Note]

    var body: some View {
        List {
            ForEach($notes) { $note in TextField("Title", text: $note.title) }
                .onDelete { $notes.delete(atOffsets: $0) }
        }
        Button("New") { $notes.insert(Note(title: "New")) }
    }
}
```

Use `notes` as an ordinary array of values. Use `$notes` to edit notes in place, and to insert and delete them.

The list includes unsaved edits. A note appears, disappears or moves as soon as an edit changes whether it matches or
where it sorts.

## Search a list

Set the query when the view is created, so that it changes with the search text:

```swift
struct SearchResults: View {
    @Records private var notes: [Note]

    init(search: String) {
        _notes = Records(
            where: #Predicate { search.isEmpty || $0.title.contains(search) },
            sortedBy: [SortDescriptor(\.title)],
            limit: 50
        )
    }

    var body: some View {
        List(notes) { (note: Note) in Text(note.title) }
    }
}

struct SearchableNotes: View {
    @State private var search: String = ""

    var body: some View {
        SearchResults(search: search).searchable(text: $search)
    }
}
```

## Load more as the user scrolls

Start with a limit, and raise it when more notes are needed:

```swift
@Records(sortedBy: [SortDescriptor(\.title)], limit: 50) private var notes: [Note]

Button("More") { $notes.limit? += 50 }
```

Set `$notes.limit` to nil to show every note. The limit returns to its declared value when the query changes, such as
for a new search.

## Show an author and tags

References of a `@Record` or `@Records` value are loaded as your view reads them, at any depth:

```swift
struct NoteRow: View {
    @Record var note: Note

    var body: some View {
        Text(note.title)
        Text(note.author?.city?.name ?? "No city")
        ForEach(note.tags) { (tag: Tag) in Text(tag.name) }
    }
}
```

Each read fetches the values again. To use `note.tags` more than once in a `body`, store it in a constant. To show only
how many there are, use `context.fetchCount(note.tags)`.

A note that you fetch from the context yourself has no related values unless you
[include them](References.md#show-authors-in-a-list).

## Edit an author

Unwrap `$note.author` to edit the author in place. Set it to nil to remove the author from the note:

```swift
struct NoteEditor: View {
    @Record var note: Note

    var body: some View {
        TextField("Title", text: $note.title)
        if let $author = $note.author {
            TextField("Author", text: $author.name)
            Button("Remove") { $note.author = nil }
        }
    }
}
```

To put this in a reusable view that doesn't know about notes, declare an optional `@Record` and pass it the reference:

```swift
struct AuthorSection: View {
    @Record var author: Author?

    var body: some View {
        if let $author = Record($author) {
            TextField("Name", text: $author.name)
            Button("Remove") { author = nil }
        } else {
            Button("Add") { author = Author() }
        }
    }
}

AuthorSection(author: note.author)
```

Assigning a new author inserts it and relates it to the note.

Pass the reference itself, as in `note.author`, where `note` is a `@Record`. Passing nil, a separately fetched author
or a longer path such as `note.author?.city` stops the app with an explanation.

Removing an author from a note doesn't delete the author, unless the reference uses the
[delete rule](References.md#delete-related-values) `.deleteOrphans`.

## Choose an author from a list

Create a binding for a `Picker` with `Binding($author)`:

```swift
struct AuthorPicker: View {
    @Record var author: Author?
    @Records(sortedBy: [SortDescriptor(\.name)]) private var authors: [Author]

    var body: some View {
        Picker("Author", selection: Binding($author)) {
            Text("None").tag(nil as Author?)
            ForEach(authors) { (author: Author) in Text(author.name).tag(author) }
        }
    }
}
```

`Picker` requires `Author` to conform to `Hashable`. Use authors from `@Records` as the tags. Authors from
`context.fetch` don't compare equal to the selection.

## Edit tags

```swift
List {
    ForEach($note.tags) { $tag in TextField("Name", text: $tag.name) }
        .onDelete { $note.tags.remove(atOffsets: $0) }
    Button("Add") { $note.tags.insert(Tag(name: "New")) }
}
```

Use `remove` to take a tag off the note and keep the tag itself. `removeAll()` takes them all off. By contrast,
`$notes.delete` on a `@Records` list deletes the notes from the database.

Each element of `$note.tags` is a record. To filter the collection, read its value:

```swift
$note.tags.filter { $0.wrappedValue.isPinned }
```

## Create a note and open it

```swift
@Environment(RecordContext.self) private var context
@State private var path: [Note.ID] = []

Button("New") {
    let note: Note = Note(title: "")
    context.insert(note)
    path.append(note.id)
}
```

The note stays a draft until you save, so deleting it before then leaves nothing behind. To let the user cancel a whole
set of changes, give the editor [its own context](Context.md#offer-a-cancel-button).

## Close an editor when its note is deleted

A note can be deleted while it's open, such as on another device. The editor keeps showing the last version, so dismiss
it when the note is gone:

```swift
.onChange(of: context.fetch(Note.self, id: note.id) == nil) { dismiss() }
```

## Save changes

Save when it suits your app, such as when the user taps a button or leaves the app:

```swift
Button("Save") { context.save() }
    .disabled(!context.hasChanges)

.onChange(of: scenePhase) { if scenePhase == .background { context.save() } }
```

If another save is in progress, such as a large import, yours waits for it and iOS might suspend the app first. In an
app that imports large amounts of data, import [in batches](Context.md#import-in-the-background) and request more time
with `UIApplication.beginBackgroundTask(expirationHandler:)`.

To respond when a save fails, see [Save from a button](Context.md#save-from-a-button).

## Animate a list

Rows in a `@Records` list animate automatically as they're inserted, deleted and moved, whether the change comes from an
edit, a rollback or another device.

To use another animation, or none, wrap the edit in `withAnimation`:

```swift
Button("Delete", role: .destructive) {
    withAnimation(.snappy) { context.delete(note) }
}

Button("Add") {
    withAnimation(nil) { context.insert(Note(title: "New")) }
}
```

To turn animation off for a whole list, use a transaction:

```swift
List($notes) { $note in NoteRow(note: note) }
    .transaction { $0.animation = nil }
```

A few changes need your help to animate:

- **A new search.** Animate the binding: `TextField("Search", text: $search.animation())`.
- **An edit made together with a `@State` change.** Put both in one `withAnimation`.

A very large change, such as a first download of more than a thousand values, isn't animated.

## Highlight changes from another device

When a change arrives for a note that's being edited, only the fields that changed are updated. The user's own edits,
cursor and keyboard focus stay as they were. To draw attention to the fields that changed, animate on their value:

```swift
struct Field: View {
    let title: String
    let value: String

    var body: some View {
        LabeledContent(title, value: value)
            .animation(.default, value: value)
            .phaseAnimator([false, true], trigger: value) { (field, isHighlighted: Bool) in
                field.background(.yellow.opacity(isHighlighted ? 0.45 : 0))
            } animation: { (isHighlighted: Bool) in
                isHighlighted ? .easeOut(duration: 0.15) : .easeIn(duration: 1)
            }
    }
}
```

## Read from the context directly

A view that fetches through a context in its `body` also updates automatically:

```swift
struct NoteTitle: View {
    @Environment(RecordContext.self) private var context
    let id: Note.ID

    var body: some View {
        Text(context.fetch(Note.self, id: id)?.title ?? "")
    }
}
```

Keep the context in the environment or in `@State`, rather than creating one in `body`.

A view updates only when something it read has changed:

- **One note,** with `fetch(_:id:)`, updates the view when that note changes.
- **A list,** with `fetch(_:where:sortedBy:limit:)`, updates it when a note in the list is edited, or one is added,
  removed or moved.
- **A related value,** such as `fetch(note.author)`, updates it when the author is edited or replaced.
- **A count,** with `fetchCount(_:where:)`, updates it when the number of matching notes changes.
- **The state of the context,** with `hasChanges`, `failure(of:id:)` and `failures(of:)`, updates it when that state
  changes.

On Apple platforms, this includes changes saved by another process, such as an app extension.
