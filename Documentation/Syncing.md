# Syncing

Keep values up to date across devices with CloudKit, a REST service or any other backend.

You describe your backend with a type that conforms to `SyncableServer`. It has two jobs: download changes and upload
changes. The database decides what to send, [merges](Merging.md) what arrives, and tries again when something isn't
confirmed.

## Sync a database

Open the database with your server, then sync from a context:

```swift
let database: Database = try Database("Notes", server: NoteServer())
try await database.mainContext.sync()
```

Save before you sync, because only saved changes are uploaded.

`sync()` throws if the server can't be reached. Your app keeps working offline, and the next sync continues where this
one stopped.

## Connect your server

Implement `fetchChanges(_:)` to download and `sendChanges(_:)` to upload:

```swift
struct NoteServer: SyncableServer {
    func fetchChanges(_ session: Database.Session) async throws {
        let page: Page = try await api.changes(since: session.token)
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            for note: Page.Note in page.notes {
                batch.insert(json: note.json, type: "Note", id: note.id, tag: note.etag)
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

In this example, `api` and `Page` are your own networking code. The server gives you two kinds of marker, and the
database stores both for you:

- **A tag** identifies one version of a value, such as an ETag.
- **A token** marks a position in the server's list of changes, so that the next download starts from there.

## Upload a change

Each `Database.Upload` describes one change:

```swift
switch upload.change {
case .insert(let json):             // The server doesn't have this value yet.
case .update(let json, let tag):    // Change the version that `tag` identifies.
case .delete(let tag):              // Delete the version that `tag` identifies.
}
```

`upload.type` and `upload.id` identify the value. The JSON is in the format `JSONEncoder` writes by default, with dates
as seconds since 2001, and downloads use the same format. Keep each id exactly as it was uploaded. If your server writes
UUIDs in lowercase, pass their `uuidString` instead.

Store `upload.key` with the value. If a response is lost, the same upload is sent again with the same key, and your
server can recognize it instead of saving it twice.

Answer every upload with what happened:

- **`.saved(tag:)`.** The server saved the change as a new version.
- **`.conflict`.** The server has a newer version. The database downloads it, merges and uploads the result.
- **`.permissionDenied`, `.serverValidationFailed`, `.recordTooLarge` or `.serverRejected`.** The server refused the
  change. The value is kept on the device with the matching failure.

If the server can't be reached, throw the error instead of answering.

## Show a change the server refused

One refused value doesn't stop the others from syncing. Your app can show the reason beside it:

```swift
for (id, failure): (Note.ID, Database.Failure) in context.failures(of: Note.self) {
    print(id, failure.localizedDescription)
}
```

The value is sent again after your app changes or inserts it again. See
[Handle a save that fails](Context.md#handle-a-save-that-fails).

## Store relationships on the server

Each [relationship](Relationships.md) is an upload of its own. You have two ways to store it:

- **As a record,** like any other value. This needs no extra code.
- **As a column,** such as `author_id`. Read the details from `upload.relationship`, and store its `timestamp` beside the
  column, as a UUID or as text.

If you use a column, pass the current values back when you download the note:

```swift
let note: Database.Relationship.End = .init(type: "Note", id: row.id)
batch.insert(
    [.init(type: "Author", id: row.authorID)],
    replacing: "author", of: note, timestamp: row.timestamp, tag: row.etag
)
```

## Sync files

The files of [`@Asset`](Files.md) properties are in `upload.assets`, by property name. Only files that the server doesn't
have yet are listed. Pass them back when you download the value:

```swift
batch.insert(json: note.json, type: "Note", id: note.id, tag: note.etag, assets: ["photo": photoURL])
```

To avoid downloading a file the device already has, check `session.hasAsset(_:)` with the file's name from the JSON. If
you leave out a file that the device doesn't have, the value is saved with the failure `missingFile` until the file
arrives.

## Recover when the server loses data

- **The token expired.** Call `batch.removeToken()` to download everything again.
- **All data was erased.** Call `batch.removeTags()` to upload everything again.
- **One value is missing.** Call `batch.removeTag(type:id:)` to upload it again.

## Switch to another server

Open the database with the new server. Its `name`, which is the name of the type by default, tells the database that it's
a different one. Every value is kept and synced with the new server.

If one type connects to several places, give each its own name, such as `"NoteServer staging"`.
