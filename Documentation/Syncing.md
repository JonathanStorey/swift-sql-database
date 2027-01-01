# Syncing

A database syncs with one `SyncableServer`, such as CloudKit or a REST service. The server only moves values over the network, in two functions. The database
decides what to send, [merges](Merging.md) what arrives, and sends again what was not answered.

**In this guide:** [start a sync](#start-a-sync) · [write a server](#write-a-server) · [answer an upload](#answer-an-upload) ·
[relationships as columns](#keep-a-relationship-as-a-column) · [files](#send-files) · [start over](#start-over)

## Start a sync

Open the database with the server, and ask a context to sync:

```swift
let database: Database = try Database(at: url, server: NoteServer())
try await database.mainContext.sync()
```

`sync()` throws only when the server cannot be reached, so an app that is offline keeps working, and syncs later.

A context syncs because it knows the app's types: a value changed on two devices merges by the rules of its type, then uploads.
One of a type this context has not used yet waits, and a fetch shows it merged all the same.

## Write a server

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

`api` and `Page` are yours: whatever talks to your server, and what it answers with.

**A tag** is the server's own mark of a version, such as an ETag, and **the token** marks where its changes end. The database keeps both, and gives them back.

## Answer an upload

An upload says what to do: `.insert(json:)`, `.update(json:tag:)` or `.delete(tag:)`. Its `key` is for the server to keep with
the value, so that one sent again after a lost answer is not saved twice.

| Answer | What the database does |
|---|---|
| `.saved(tag:)` | It is in sync. |
| `.conflict` | It fetches, merges and sends again. |
| a refusal, such as `.recordTooLarge` | It keeps the failure on the row, for the app to show. |

A failure of one record never throws. It is kept on the record's row as plain text, such as `recordTooLarge` or, for a
download that is not JSON, `invalidData`, and the app reads it with `failures(of:)`: see [Handle a save that fails](Context.md#handle-a-save-that-fails).

## Keep a relationship as a column

A [relationship](Relationships.md) is an upload of its own, `upload.relationship`. A server that keeps it as a column, such as `author_id`,
keeps the relationship's `timestamp` beside it, and gives both back with `insert(_:replacing:of:timestamp:tag:)`. A `timestamp` is a
`UUID` that begins with the time, so store it as one or as text. Values made one after another then keep their order, which a rounded date would lose.

## Send files

A file of an [`@Asset`](Context.md#keep-a-photo-with-a-note) is in `upload.assets`, by property, only when the server does not have it yet. Give it back with
`insert(json:type:id:tag:assets:)`.

The name in the JSON, such as `"4F…/9C….asset.jpg"`, has the file's extension. The file you give back needs none.

A server that downloads files one at a time asks `session.hasAsset(_:)` with the name in the JSON first. A value whose file is neither given nor here is
saved with the failure `missingFile`, until the file arrives.

## Start over

Tags and the token are kept with the server's `name`. Opened with a server of another name, the database forgets them, keeps every value and
syncs them all. `removeTag(type:id:)`, `removeTags()` and `removeToken()` do the same for a server that lost its data.
