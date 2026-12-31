# SwiftUI

`import DatabaseUI` adds two property wrappers. `@Record` is one value a view shows and edits, and `@Records` is a list of them. Both read and write
the context in the environment, so there is nothing to load, and nothing to pass back.

```swift
import Database
import DatabaseUI
import SwiftUI

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String
    var isPinned: Bool = false
    @Reference var author: Author?
    @References var tags: [Tag]
}

NoteList().environment(database.mainContext)                // Once, at the top. Keep the database too.
```

**In this guide:** [edit a note](#edit-a-note) · [list notes](#list-notes) · [search](#search-a-list) · [load more](#load-more) ·
[show an author](#show-the-author-and-tags) · [edit an author](#edit-the-author) · [choose one](#choose-an-author-from-a-list) ·
[edit tags](#edit-the-tags) · [create a note](#create-a-note) · [close an editor](#close-an-editor-whose-note-is-gone) · [save](#save) ·
[animate a list](#animate-a-list) · [show what arrived](#show-what-another-device-changed) ·
[without the wrappers](#read-without-the-wrappers) · [what makes a view update](#what-makes-a-view-update)

## Edit a note

Give the view a plain `Note`. `note` reads it as it is now, and `$note` makes a binding to any of its properties:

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

Each keystroke is a draft in the context. Every view that shows this note follows it, before any save.

What `$` gives depends on the property:

```swift
$note.title     // Binding<String>, as the note stores it
$note.author    // Record<Author>?, a @Reference
$note.tags      // Record<Tag>.Collection, a @References
```

Insert a note before a view edits it. A change to one the context does not have, or no longer has, is ignored, so a late keystroke never brings a deleted
note back.

## List notes

`@Records` takes what `context.fetch(_:where:sortedBy:limit:)` takes:

```swift
struct NoteList: View {
    @Records(sortedBy: [SortDescriptor(\.title)]) private var notes: [Note]

    var body: some View {
        List {
            ForEach($notes) { $note in TextField("Title", text: $note.title) }
                .onDelete { $notes.delete(atOffsets: $0) }              // Deletes the notes from the database.
        }
        Button("New") { $notes.insert(Note(title: "New")) }
    }
}
```

`notes` is a plain `[Note]`. `$notes` is a collection of records, one for each, to edit them where they are. A field writes to its note by id, so what is
typed never lands in another as the list changes, and a keystroke runs its own row alone while the note keeps its place.

The list always shows what its query would find now, with your unsaved edits. An edit can bring a note in, take it out or move it.

## Search a list

Declare the query as the view is made:

```swift
struct FoundNotes: View {
    @Records private var notes: [Note]

    init(search: String) {
        _notes = Records(where: #Predicate { search.isEmpty || $0.title.contains(search) }, sortedBy: [SortDescriptor(\.title)], limit: 50)
    }

    var body: some View { List(notes) { (note: Note) in Text(note.title) } }
}

struct SearchableNotes: View {
    @State private var search: String = ""

    var body: some View { FoundNotes(search: search).searchable(text: $search) }
}
```

## Load more

`limit` is how many the list begins with, and `$notes.limit` how many it shows now, or nil for all. The view keeps it until it declares another query, as for a
new search:

```swift
@Records(sortedBy: [SortDescriptor(\.title)], limit: 50) private var notes: [Note]

Button("More") { $notes.limit? += 50 }
```

## Show the author and tags

In a `@Record` or a `@Records`, relationships are live. Each is fetched when `body` reads it, at any depth, so a view loads only what it shows:

```swift
struct NoteRow: View {
    @Record var note: Note

    var body: some View {
        Text(note.title)
        Text(note.author?.city?.name ?? "None")
        ForEach(note.tags) { (tag: Tag) in Text(tag.name) }
    }
}
```

Every reading fetches again, so keep `note.tags` in a constant to use it twice, and count with `context.fetchCount(note.tags)`. A note
fetched any other way reads no author unless [asked for](Relationships.md#show-authors-in-a-list).

## Edit the author

`$note.author` is a record too, or nil when there is none:

```swift
struct NoteEditor: View {
    @Record var note: Note

    var body: some View {
        TextField("Title", text: $note.title)
        if let $author = $note.author {
            TextField("Author", text: $author.name)
            Button("Remove") { $note.author = nil }                     // Deletes no author, unless by `.deleteOrphans`.
        }
    }
}
```

A view that does not know the note takes an optional `@Record`, and is given the property itself. It can link an author as well:

```swift
struct AuthorSection: View {
    @Record var author: Author?

    var body: some View {
        if $author != nil {
            TextField("Name", text: $author.name)
            Button("Remove") { author = nil }
        } else {
            Button("Add") { author = Author() }                         // Inserted, and linked to the note.
        }
    }
}

AuthorSection(author: note.author)                                      // `note` is a @Record.
```

`$author.name` stops the app when there is no author, so check first. `if let $author = Record($author)` has the compiler ask for that.

Nothing says whose author `nil` is, or one fetched before, or `note.author?.city`. Given one of these, the section stops the app as it is made.

## Choose an author from a list

A `Picker` takes `Binding($author)`. `Picker` and `NavigationLink(value:)` ask for an `Author` that is `Hashable` too, which Swift writes for you once its properties are:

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

Tag with authors from `@Records`, as one from `context.fetch` never equals a live one.

## Edit the tags

`$note.tags` is a collection of records, to edit each tag where it is, or to give the note tags and take them away:

```swift
List {
    ForEach($note.tags) { $tag in TextField("Name", text: $tag.name) }
        .onDelete { $note.tags.remove(atOffsets: $0) }                  // Deletes no tag, unless by `.deleteOrphans`.
    Button("Add") { $note.tags.insert(Tag(name: "New")) }
}
```

Beside `insert(_:)` there are `remove(_:)`, `remove(atOffsets:)` and `removeAll()`. The rest is Swift's. A record is not the tag itself, so a filter reads
`$note.tags.filter { $0.wrappedValue.isPinned }`. It also makes a keystroke run the whole `body`, which reads every tag then.

Note the two words. `$notes.delete` deletes notes, and `$note.tags.remove` ends a relationship.

## Create a note

Insert it, then show it:

```swift
@Environment(Database.Context.self) private var context
@State private var path: [Note.ID] = []

Button("New") {
    let note: Note = Note(title: "")
    context.insert(note)
    path.append(note.id)
}
```

It is a draft until a save, so `context.delete(Note.self, id: note.id)` leaves no trace of one the user gave up. To discard any edit as a whole, give the
editor [a context of its own](Context.md#let-an-editor-be-cancelled).

## Close an editor whose note is gone

A note can be deleted while its editor is open, by another device too. The editor goes on showing what it last had, so have it close:

```swift
.onChange(of: context.fetch(Note.self, id: note.id) == nil) { dismiss() }
```

## Save

Nothing saves by itself. Do it when an editor closes or the app goes to the background, and use `hasChanges` for a button:

```swift
Button("Save") { context.save() }.disabled(!context.hasChanges)

.onChange(of: scenePhase) { if scenePhase == .background { context.save() } }
```

With no other save under way it is done before iOS suspends the app. Behind a large import it has to wait, and is lost if iOS ends the app meanwhile. An
app that imports a lot saves [in batches](Context.md#import-in-the-background), and asks for more time with `UIApplication.beginBackgroundTask(expirationHandler:)`
around this save.

To say when it is done, or why it failed, give it a closure. Until then every draft waits, and `hasChanges` stays true:

```swift
context.save { result in
    if case .failure(let error) = result { message = error.localizedDescription }
}
```

A save changes nothing that is on screen, since views already show the drafts, except where another's edits were [merged](Merging.md) in.

## Animate a list

There is nothing to write. The rows of `@Records` come, go and move with SwiftUI's default animation, whatever the reason: an edit, a `rollback()`, a new
`limit`, or a save by another device, which no code of yours begins. Typing in a note animates nothing, unless its new title moves it.

For another animation, or none, use `withAnimation` around the edit, and not around the save after it:

```swift
Button("Delete", role: .destructive) {
    withAnimation(.snappy) { context.delete(Note.self, id: note.id) }
}

Button("Add quietly") {
    withAnimation(nil) { context.insert(Note()) }
}
```

For a list that never animates, say so on the list:

```swift
List($notes) { $note in NoteRow(note: note) }
    .transaction { $0.animation = nil }
```

What else on the screen changes with the same edit animates along, such as a count of the notes.

Three changes do not animate by themselves:

- **A new search**, as rows would slide with each letter typed. `TextField("Search", text: $search.animation())` animates it.
- **An edit right after a change to the view's own `@State`**, as in `isEditing = false; context.insert(note)`. Put both in one `withAnimation`.
- **More than a thousand values saved at once elsewhere**, as when a new device downloads everything.

## Show what another device changed

When another device's change arrives in a note that is being edited, only the fields that it changed take new values. The user's own stay, and so do the text,
the cursor and the focus of a field they typed in. SwiftUI animates a value only when it differs, so the same modifiers on every
field light up those that changed, and leave the others still:

```swift
struct Field: View {
    let title: String
    let value: String

    var body: some View {
        LabeledContent(title, value: value)
            .animation(.default, value: value)
            .phaseAnimator([false, true], trigger: value) { (field, isLit: Bool) in
                field.background(.yellow.opacity(isLit ? 0.45 : 0))
            } animation: { (isLit: Bool) in
                isLit ? .easeOut(duration: 0.15) : .easeIn(duration: 1)
            }
    }
}
```

## Read without the wrappers

A context is `Observable`, so a view that reads through it in its `body` follows what it read:

```swift
struct NoteTitle: View {
    @Environment(Database.Context.self) private var context
    let id: Note.ID

    var body: some View { Text(context.fetch(Note.self, id: id)?.title ?? "") }
}
```

A property wrapper of your own that conforms to `DynamicProperty` and reads the context from the environment does the same.

Keep a context that a view reads, in the environment or in `@State`. One made anew in each `body` is gone before it can tell the view anything.

## What makes a view update

Only the views that read what changed update, whether by an edit, a save in any context, another device or a `rollback()`. On Apple's platforms a save by
another process, such as an app extension, updates them too.

Before any save, a view also updates with the drafts it shows:

| A view that reads | Updates before a save as |
|---|---|
| `fetch(Note.self, id: id)` | that note is inserted or deleted |
| `fetch(Note.self, id: id, including: \.author)`, `fetch(note.author)`, `fetch(note.tags)` | the note or a value it comes with is, or the note gets another |
| a list, such as `fetch(Note.self, where: …, sortedBy: …)` | a note it shows is edited, or one enters, leaves or moves |
| `fetchCount(Note.self, where: …)` | a note starts or stops matching |
| `fetchCount(Note.self)`, `fetchCount(note.tags)` | there are more or fewer values, or relationships, of any type |
| `hasChanges` | it turns true or false, also as a value is typed back to what was saved |
| `failure(of: Note.self, id: id)`, `failures(of: Note.self)` | an edit answers a failure |

The context keeps what a list shows, and puts an edited value in its place there, so a keystroke rarely runs the query. It does run again when:

- a value leaves or enters a list with a `limit`, and only the database knows which comes next,
- a value moves to where another sorts the same, or enters a list without a sort,
- the list's predicate or sort reads through a relationship, or an edited value is one the list's own come with.
