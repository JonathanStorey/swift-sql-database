# swift-sql-database

A database for plain `Codable` Swift values, shaped like SwiftData: a `Database` holds your values, and a
`Database.Context` keeps your changes until you save them. A type needs no schema, no macros and no protocol beyond
`Codable` and `Identifiable`. Fields your app does not know, such as ones a newer version of the app added, survive
every edit.

The store is built for sync. Each row keeps the server's version beside your own change, so a change that arrives from
a server merges with an edit made on the device, field by field, by the merge rules of
[swift-versioning](https://github.com/JonathanStorey/swift-versioning).

## Requirements

- Swift 6.2 or later.
- macOS, iOS, tvOS, watchOS and visionOS 26 or later.
- Linux with the `libsqlite3-dev` package, version 3.45 or later.

## Adding the package

```swift
dependencies: [
    .package(url: "https://github.com/JonathanStorey/swift-sql-database", branch: "main"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "Database", package: "swift-sql-database")]),
]
```

`DatabaseUI`, a second product for SwiftUI apps, has `@Record` and `@Records`: see [SwiftUI](#swiftui). It is not there on Linux.

## A tour

`Database.playground` uses every part of the package, from a first save to two devices that sync, and prints each step, what it
checked and how long it took. Open `Package.swift` in Xcode 26 or later, build for **My Mac**, then run the playground.

## Storing values

Any `Codable` and `Identifiable` type can be stored, as it is. That holds in an app that is main-actor isolated by default, as Xcode
makes one, too: its structs, relationships and predicates need no `nonisolated`. Such a struct belongs to the main actor, so only
one marked `nonisolated` can be used from a [background context](#contexts).

```swift
import Database

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String
    var body: String = ""
    var isDone: Bool = false
}

let database: Database = try Database(at: URL.documentsDirectory.appending(path: "Notes.db"))
let context: Database.Context = database.mainContext

var note: Note = Note(title: "Groceries")
context.insert(note)
try context.save()

note.isDone = true
context.insert(note)          // Inserting a value with the same id replaces it.
context.insert([Note(title: "Plan"), Note(title: "Call Ann")])  // Many at once, which is faster than one by one.
context.delete(Note.self, id: note.id)
try context.save()
```

`context.hasChanges` says whether anything waits to be saved, as SwiftData's does.

`Database()` with no URL opens a database in memory, which lasts as long as the database and its contexts.

Of all a context does, only `save()` throws, so a view can read in its `body` with no `try`. Inserting and deleting only write the
context's drafts, which live in memory. What an app cannot answer, such as a closed database or a predicate the database cannot run,
stops it with the reason, as an array's index out of range does. `save()` merges every draft into the database in one transaction. It is all or nothing: if any draft fails,
nothing is written, and every draft still waits.

## Reading values

A context reads its own drafts first, then the database's last commit.

```swift
let one: Note? = context.fetch(Note.self, id: id)

let open: [Note] = context.fetch(
    Note.self,
    where: #Predicate { !$0.isDone },
    sortedBy: [SortDescriptor(\.title)],
    limit: 50
)

let count: Int = context.fetchCount(Note.self, where: #Predicate { !$0.isDone })
```

A count is as many values as the fetch would return, without decoding them. A value from a server that the type cannot read is in neither.

To keep a predicate in a variable, name its type `Predicate<Fields<Note>>`, where `Fields<Note>` is a `Note` as a predicate reads it.

Predicates and sorts are Foundation's `Predicate` and `SortDescriptor`, and run inside the database. Each one gives the
same answer Swift's own `evaluate` and `sorted(using:)` would. One it cannot run that way, such as a test of a computed property, stops the app with the reason, so the first run
shows it. Text
compares as `String` compares it, and a `Decimal` compares exactly.

A fetch never waits on a save running on another thread. A context reads the database's file through a read-only
attachment, from the last commit.

The second fetch of a shape in a launch asks for an index on what it filters and sorts by, and the next save builds it.
From then on, in this launch and later ones, the fetch reads through that index. A table keeps at most six such
indexes, and one no fetch has asked for in a launch gives way to a new one. An `||` gets one for each side, when every
side can use one. A sorted page of an `||` reads through its sort's index or its sides', whichever is quicker.

## Relationships

`@Reference` relates a value to one other, and `@References` to any number. The relationship is a property like any other,
and the context reads and changes it:

```swift
struct Author: Codable, Identifiable {
    var id: UUID = UUID()
    var name: String
}

struct Book: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String
    @Reference var author: Author?
    @References var tags: [Tag]
}

struct Tag: Codable, Identifiable {
    var id: String
}

let book: Book = Book(title: "Emma")
context.insert(book)
context.insert(jane, into: book.author)                   // Relates the two, and inserts Jane if she is new.

let author: Author? = context.fetch(book.author)
context.insert(ann, into: book.author)                    // Ann takes Jane's place.
context.remove(ann, from: book.author)                    // The book has no author. Ann is not deleted.

context.insert(fiction, into: book.tags)                  // Adds the tag, after the others.
context.insert([classic, short], into: book.tags)         // Adds each, in this order.
let tags: [Tag] = context.fetch(book.tags)                // In the order they were added.
let count: Int = context.fetchCount(book.tags)            // Decodes none of them.
context.remove(fiction, from: book.tags)                  // Or several: remove([fiction, classic], from: book.tags)
context.removeAll(from: book.tags)                        // The tags stay in the database.
try context.save()
```

Each of these takes the property itself. Filter or sort what a fetch returns, as in `context.fetch(book.tags).filter { … }`, or fetch the type
with a predicate, as below. Given `book.tags.filter { … }` they stop the app with the reason.

A fetch can go through one `@Reference` to another property: `context.fetch(note.author?.city)` is nil, and
`context.fetch(note.author?.books)` empty, when the note has no author.

The property itself is read-only: `book.author` names the relationship, and `fetch` reads it. Unless the book was fetched
`including:` it, as below, it reads nil, or an empty array.
It takes no default, and a value cannot be made with others, so inserting into the property is the one way to relate them. A
relationship is saved and synced as an object of its own, so changing it never changes the book or the author, and never
conflicts with an edit to either. When two devices give a book different authors, both end with the one given last. When they add different
tags, the book has them all. Deleting an author, here or on another device, leaves their books with none, unless a
[delete rule](#delete-rules) says more.

Inserting a tag into a property saves the tag too, as `context.insert(tag)` does, so the last version you insert is the one kept. The book
has it once, in its first place, and the book itself is not saved. As with any insert, an older copy of the tag undoes a later edit.

`remove` ends a relationship and keeps both values, unless a [delete rule](#delete-rules) finds an orphan. `delete` deletes a value,
and its relationships with it.

A fetch can bring what relationships refer to with each book, decoded. Name the properties to include:

```swift
let books: [Book] = context.fetch(Book.self, sortedBy: [SortDescriptor(\.title)], limit: 50, including: \.author, \.tags)
let names: [String?] = books.map { $0.author?.name }

let book: Book? = context.fetch(Book.self, id: id, including: \.author)
let author: Author? = context.fetch(books[0].author, including: \.books)   // The next level, from a book you have.

let shown: [PartialKeyPath<Book>] = [\.author, \.tags]                    // Or keep the properties as an array.
let same: [Book] = context.fetch(Book.self, including: shown)
```

A list reads them together, and an author of many of the books once, which is far faster than `context.fetch(book.author)` in each row.

A property you leave out still reads nil or empty, which does not mean that the book has none. What it includes are values, as the book
is, so fetch again after relating or editing one. They come without the values they refer to themselves, but
`context.fetch(author.books)` works on each as ever. Two copies of a book are equal only when both were fetched including the same properties and these read the same, so a book fetched with no author is not equal to one fetched without asking for it.

A predicate reads through a relationship, at any depth:

```swift
context.fetch(Book.self, where: #Predicate { $0.author == ann })
context.fetch(Book.self, where: #Predicate { $0.author?.name == "Ann" })
context.fetch(Book.self, where: #Predicate { $0.author == nil })
context.fetch(Book.self, where: #Predicate { ($0.author?.age ?? 0) > 40 })
context.fetch(Book.self, where: #Predicate { $0.tags.contains(fiction) })
context.fetch(Book.self, where: #Predicate { $0.tags.contains { $0.name == "Fiction" } })
context.fetch(Book.self, where: #Predicate { $0.tags.isEmpty })
```

Through a relationship, `==` compares two values by their ids alone, so an older copy of an author still finds their books. Swift
asks for `Equatable` to write it. An index is made on what a predicate tests of the other type too, such as the author's name.

When both types refer to each other, one side names the other with `from:`, and the two are one relationship:

```swift
struct Person: Codable, Identifiable {
    var id: UUID = UUID()
    @Reference var passport: Passport?
}

struct Passport: Codable, Identifiable {
    var id: UUID = UUID()
    @Reference(from: \Person.passport) var owner: Person?
}

context.insert(passport, into: person.passport)           // Or: insert(person, into: passport.owner)
let owner: Person? = context.fetch(passport.owner)        // The person, before any save.
```

Each side holds one value, so giving a passport to another person takes it from the first. Either side can be a
`@References` instead, for one author with many books, or many books with many tags:

```swift
struct Author: Codable, Identifiable {
    var id: UUID = UUID()
    @References(from: \Book.author) var books: [Book]
}

context.insert(emma, into: jane.books)                    // Emma's author is Jane, and no longer anyone else.
```

Only one side has a `from:`, and a side whose `from:` does not match traps on the type's first use. Without one, two references are two relationships. Adding
`from:` to a type in a later version keeps the relationships already saved.

### Delete rules

What deleting a value does to those it refers to is up to the property, on the side without a `from:`:

```swift
struct Author: Codable, Identifiable {
    var id: UUID = UUID()
    @References(deleteRule: .cascade) var books: [Book]
}

struct Book: Codable, Identifiable {
    var id: UUID = UUID()
    @Reference(from: \Author.books) var author: Author?
    @References(deleteRule: .deleteOrphans) var tags: [Tag]
}

context.delete(Author.self, id: ann.id)
try context.save()                                            // Her books are gone, and each tag that only they had.
```

| Rule | Deleting the value | Taking another out of the property |
|---|---|---|
| `.nullify`, the default | The others stay. | Both stay. |
| `.cascade` | The others are deleted too, each by its own rules. | Both stay. |
| `.deleteOrphans` | Each that nothing else refers to is deleted, by its own rules. | It is deleted if nothing else refers to it. |

Use `.cascade` for what belongs to one value, such as the notes in a folder, and `.deleteOrphans` for what several share, such
as tags. A type whose property cascades traps on its first use unless the other type has a matching `@Reference(from:)`, as
a value with two owners would be deleted with the first.

`.cascade` runs at once: `context.fetch(Book.self)` no longer shows the author's books, and `rollback()` brings them all back. An
orphan is looked for as the save starts, so a tag moved from one book to another before it stays. Only the device that deletes a value runs its rules, and what they delete syncs. A book
that another device gave the author meanwhile stays, with no author, while one that device moved to another author is deleted, as
the rule deleted the book itself.

Deleting a value and inserting one with its id again before saving does what it does with a save between: the new value has no
relationships but those made since. So does a book that went with its author: inserted again it stays, without the tags it had.

A deletion stays one. An edit another context or device made meanwhile does not bring the value back, whether the app deleted it or
a rule did. When the deletion comes from the server and the edit was made here, the app is asked which it is: see
`Database.Failure.deletedOnServer`. An author it keeps has their relationships again. Books that a rule deleted with the
author stay deleted.

### Limits

A value no context has inserted or fetched yet refers to nothing, so a new note being edited shows no tags. Insert the value before
inserting into its relationships, which stops the app otherwise. So does using the relationships of a value once a copy of it was
inserted under a new id, because the two share them: fetch both again first. In a test, write
`#require(context.fetch(book.author) as Author?)`, as the macro would otherwise read `book.author` itself. Both wrappers belong on the stored type itself, not
on a type nested in it. A predicate cannot unwrap one with `!`, compare two relationships, or read an element of a
`@References` by its place.

## Files

`@Asset` keeps a file beside a value, such as a photo, instead of in its JSON:

```swift
struct Page: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String = ""
    @Asset var scan: Data? = nil
    @Asset var drawing: Drawing? = nil
}

page.scan = data                                              // The bytes,
page.$scan = photoURL                                         // or a file you already have.
context.insert(page)
try context.save()

let data: Data? = page.scan                                   // Read from the file when it is used.
let url: URL? = page.$scan                                    // The file, as Image and AVPlayer take it.
let empty: [Page] = context.fetch(Page.self, where: #Predicate { $0.$scan == nil })
```

Saving copies the file into `Notes.db.assets`, a folder beside `Notes.db`, and names it for the checksum of its bytes. Your own file is left
alone, and must stay where it is until the save. Move or back up the folder with the database. A file you read from a
saved value belongs to the database, so set the property to change it.

Two devices that change the file merge as with any property. When only one changed it, that file wins, and when both did, this
device's does. A type that conforms to `Mergeable`, from swift-versioning, merges its content instead, from the files of all three versions:

```swift
import Versioning

struct Drawing: RawRepresentable, Mergeable {
    var rawValue: Data

    func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing {
        Drawing(rawValue: rawValue + theirs.rawValue.dropFirst(base.rawValue.count))
    }
}
```

A file that is gone by the time of the save does not stop it. The property keeps the file it had, everything else is saved,
and the value has a `Database.Failure.missingFile`. It uploads once the app saves it again, with another file or as it is:

```swift
for (id, failure): (Page.ID, Database.Failure) in context.failures(of: Page.self) where failure == .missingFile {
    // Ask for the photo again.
}
```

The same failure tells of a file that a server named but did not send. It goes once the file arrives. A drawing changed on both
devices waits for that file before it merges and uploads, so that no stroke is lost, and setting the property to nil ends the wait.

An `@Asset` belongs on the stored type itself, not on a type nested in it. For many files, make a type of one and hold them with
`@References`. Each value has its own copy of a file. One that no version of its value needs anymore is removed by the first
launch a day later.

## Contexts

`database.mainContext` is the context an app uses on its main thread, as `ModelContainer.mainContext` is. It does not
keep the database alive, so keep the database for as long as you use it.

Background work makes a context of its own, which keeps its database alive:

```swift
let background: Database.Context = Database.Context(database)
background.insert(Note(title: "Imported"))
try background.save()
```

Each context keeps its own drafts, so two contexts can edit the same value. Changes to different fields both survive,
and where both changed the same field, the later save wins.

Every save, from any context, also reaches the main context: its drafts merge with what was saved, on the main thread. A
note being edited when another device's change arrives shows that change with your edits on top, and is still a draft
until you save it. Any other context's drafts hold still until it saves, so background work never changes midway.

A value you fetched is a copy, and no save changes it. Fetch it again after a save, as inserting an older copy undoes
what was merged.

`rollback()` drops every draft a context holds.

## SwiftUI

A context is `Observable`. Put the main context in the environment, and any view that reads through it in its `body`
updates as a value it shows changes, whether by an edit, a save in any context, another device or a `rollback()`:

```swift
struct NoteList: View {
    @Environment(Database.Context.self) private var context

    var body: some View {
        let notes: [Note] = context.fetch(Note.self, sortedBy: [SortDescriptor(\.title)])
        List(notes) { (note: Note) in Text(note.title) }
    }
}

NoteList().environment(database.mainContext)
```

A property wrapper that conforms to `DynamicProperty` and reads the context from the environment updates its view the
same way. A save by another process, such as an app extension, updates views too, on Apple's platforms.

Only the views that read what changed update. A context other than the main one, such as an edit sheet's, tells its views too.

Before any save, a view also updates with the drafts it shows:

| A view that reads | Updates before a save as |
|---|---|
| `fetch(Book.self, id: id)` | that book is inserted or deleted |
| `fetch(Book.self, id: id, including: \.author)`, `fetch(book.author)`, `fetch(book.tags)` | the book or a value it comes with is, or the book gets another |
| a list, such as `fetch(Book.self, where: …, sortedBy: …)` | a book it shows is edited, or one enters, leaves or moves |
| `fetchCount(Book.self, where: …)` | a book starts or stops matching |
| `fetchCount(Book.self)`, `fetchCount(book.tags)` | there are more or fewer values, or relationships, of any type |
| `hasChanges` | it turns true or false, also as a value is typed back to what was saved |
| `failure(of: Book.self, id: id)`, `failures(of: Book.self)` | an edit answers a failure |

So an editor follows each keystroke:

```swift
struct NoteTitle: View {
    @Environment(Database.Context.self) private var context
    let id: Note.ID

    var body: some View {
        Text(context.fetch(Note.self, id: id)?.title ?? "")
    }
}
```

`@Record`, from `import DatabaseUI`, does that for one value, both ways. The view is given a plain value, and `$` makes a binding to any
of its properties:

```swift
struct NoteEditor: View {
    @Record var note: Note

    var body: some View { TextField("Title", text: $note.title) }
}

NoteEditor(note: note)
```

Its relationships read what they refer to now, at any depth, without `including:`. Each is fetched when `body` reads it, so a view
loads only what it shows:

```swift
@Record var note: Note

var body: some View {
    if let author: Author = note.author { AuthorEditor(author: author) }
    Text(note.author?.city?.name ?? "None")
    ForEach(note.tags) { (tag: Tag) in Text(tag.name) }
}
```

Every reading fetches again, so keep `note.tags` in a constant to use it twice, and count with `context.fetchCount(note.tags)`. A note fetched any other way reads as before.

They are read-only, and `$` is what edits them. `$note.author` is a record too, or nil when there is no author:

```swift
struct NoteEditor: View {
    @Record var note: Note

    var body: some View {
        TextField("Title", text: $note.title)
        if let $author = $note.author {
            TextField("Author", text: $author.name)
            Button("Remove") { $note.author = nil }                         // Deletes no author, unless by `.deleteOrphans`.
        }
    }
}
```

What `$` gives depends on the property:

```swift
$note.title     // Binding<String>, as the note stores it
$note.author    // Record<Author>?, a @Reference
$note.tags      // Record<Tag>.Collection, a @References
```

`$note.tags` is a collection of records, to edit each tag where it is, or to relate and take away tags:

```swift
List {
    ForEach($note.tags) { $tag in TextField("Name", text: $tag.name) }
        .onDelete { $note.tags.remove(atOffsets: $0) }                  // Deletes no tag, unless by `.deleteOrphans`.
    Button("Add") { $note.tags.insert(Tag(name: "New")) }
}
```

Each field writes to its tag by id, so what is typed never lands in another as the list changes. Beside `insert(_:)` there are `remove(_:)`,
`remove(atOffsets:)` and `removeAll()`. The rest is Swift's: a record is not the tag itself, so a filter reads
`$note.tags.filter { $0.wrappedValue.isPinned }`. A keystroke runs the row it is typed in alone, unless the `body`
around it reads the tags too, as that filter does.

A view that does not know the note takes an optional `@Record`, and is given the `@Reference`. It can link an author as well:

```swift
struct AuthorSection: View {
    @Record var author: Author?

    var body: some View {
        if $author != nil {
            TextField("Name", text: $author.name)
            Button("Remove") { author = nil }
        } else {
            Button("Add") { author = Author() }                             // Inserted, and linked to the note.
        }
    }
}

AuthorSection(author: note.author)
```

To choose one, a `Picker` takes `Binding($author)`, with an `Author` that is `Hashable` too, as `Picker` and `NavigationLink(value:)` ask:

```swift
Picker("Author", selection: Binding($author)) {
    Text("None").tag(nil as Author?)
    ForEach(authors) { (author: Author) in Text(author.name).tag(author) }     // From @Records.
}
```

Tag with authors from `@Records`, as one from `context.fetch` never equals a live one.

`$author.name` stops the app when there is no author, so check first. `if let $author = Record($author)` has the compiler ask for that.

Give it the property itself: nothing says whose author `nil` is, or one fetched before, so both stop the app as the view is made, as does
`note.author?.city`.

Insert a value before a view edits it: a change to one the context does not have, or no longer has, is ignored.

`@Records` does the same for a list. It takes what `context.fetch(_:where:sortedBy:limit:)` takes:

```swift
struct NoteList: View {
    @Records(where: #Predicate { !$0.isDone }, sortedBy: [SortDescriptor(\.title)], limit: 50) private var notes: [Note]

    var body: some View {
        List {
            ForEach($notes) { $note in TextField("Title", text: $note.title) }
                .onDelete { $notes.delete(atOffsets: $0) }              // Deletes the notes from the database.
        }
        Button("New") { $notes.insert(Note(title: "New")) }
        Button("More") { $notes.limit? += 50 }
    }
}
```

`notes` is a plain `[Note]`, whose relationships are live too. `$notes` is a collection of records, as `$note.tags` is, and typing in one
runs its own row alone while the note keeps its place. `limit` is how many the list begins with, and `$notes.limit` how many it shows now, or nil for all. The view
keeps it until it declares another query, as for a new search, which is set as the view is made:

```swift
@Records private var found: [Note]

init(search: String) {
    _found = Records(where: #Predicate { $0.title.contains(search) }, sortedBy: [SortDescriptor(\.title)], limit: 50)
}
```

A list follows it too, and always shows what its query would find now. The context keeps what the list shows, and puts the edited
value in its place there, so a keystroke rarely runs the query. It does run again when:

- a value leaves or enters a list with a `limit`, and only the database knows which comes next,
- a value moves to where another sorts the same, or enters a list without a sort,
- the list's predicate reads through a relationship, or an edited value is one the list's own come with.

To animate a list, put the insert or delete in `withAnimation`, not the save after it, which changes nothing the list shows.

None of this needs SwiftUI. Any code can follow a fetch:

```swift
for await title: String? in Observations({ context.fetch(Note.self, id: id)?.title }) { print(title ?? "Deleted") }
```

## When a save cannot merge

A save merges each draft with the value it was made from and the database's current value. Most changes merge without
help. A few cannot, such as a deletion here of a value another device edited, and then the row keeps a
`Database.Failure` that says why:

```swift
if let failure: Database.Failure = context.failure(of: Note.self, id: note.id) {
    // Show it beside the note. Inserting or deleting the note again saves the app's choice.
}
```

`failures(of:)` finds every stuck value of a type, keyed by id, such as after a save throws a `Database.Failure`:

```swift
let stuck: [Note.ID: Database.Failure] = context.failures(of: Note.self)
```

## Types

Nothing needs to be registered. A context learns a type the first time it inserts, deletes or fetches a value of it, and the
types that it refers to with it. The database itself knows none: it keeps what a server sends as it is, and checks and merges it
once a context that knows the type reads, saves or syncs.

Stored enums must be raw-value enums that conform to `CaseIterable`, and dictionaries must be keyed by `String`. A type
that breaks these rules is a programmer error, and traps on its first use.

## Syncing

A database syncs with one `SyncableServer`, such as CloudKit or a REST service, which it is opened with:

```swift
let database: Database = try Database(at: url, server: BookServer())
try await database.mainContext.sync()
```

A context syncs because it knows the app's types: a value changed on two devices merges by the rules of its type, then uploads.
One of a type this context has not used yet waits, and a fetch shows it merged all the same.

The server only moves values over the network, in two functions. The database decides what to send, merges what arrives, and
sends again what was not answered:

```swift
struct BookServer: SyncableServer {
    func fetchChanges(_ session: Database.Session) async throws {
        let page: Page = try await api.changes(since: session.token)
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            for book: Page.Book in page.books {
                batch.insert(json: book.json, type: "Book", id: book.id, tag: book.etag)
            }
            batch.insert(token: page.token)
        }
    }

    func sendChanges(_ session: Database.Session) async throws {
        for upload: Database.Upload in try await session.uploads(limit: 50) {
            let answer: Database.Upload.Answer = try await api.send(upload)
            try await session.transaction { $0.insert(answer, for: upload) }
        }
    }
}
```

- **An upload** says what to do: `.insert(json:)`, `.update(json:tag:)` or `.delete(tag:)`. Its `key` is for the server to keep with
  the value, so that one sent again after a lost answer is not saved twice.
- **An answer** is `.saved(tag:)`, `.conflict`, or a refusal such as `.recordTooLarge`. After a conflict the database fetches,
  merges and sends again.
- **A failure** of one record never throws. It is kept on the record's row as plain text, such as `recordTooLarge` or, for a
  download that is not JSON, `invalidData`, and the app reads it with `failures(of:)`. `sync()` throws only when the server
  cannot be reached.
- **A relationship** is an upload of its own, `upload.relationship`. A server that keeps it as a column, such as `author_id`,
  gives the column back with `insert(_:replacing:of:added:tag:)`.
- **A file** of an `@Asset` is in `upload.assets`, by property, only when the server does not have it yet. Give it back with
  `insert(json:type:id:tag:assets:)`. A server that downloads files one at a time asks `session.hasAsset(_:)` with the name in the
  JSON first. A value whose file is neither given nor here is saved with the failure `missingFile`, until the file arrives.
- **A tag** is the server's own mark of a version, such as an ETag, and **the token** marks where its changes end. Both are
  kept with the server's `name`. Opened with a server of another name, the database forgets them, keeps every value and
  syncs them all. `removeTag(type:id:)`, `removeTags()` and `removeToken()` do the same for a server that lost its data.

## Tests

`swift test` runs the unit suites and the sync scenarios. [Tests/README.md](Tests/README.md) describes every suite,
the benchmarks, and how to compare a branch's speed with `main`.
