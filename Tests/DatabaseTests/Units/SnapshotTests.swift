@testable import Database
import Foundation
import Testing
import Versioning

/// Snapshots: uploads as a server reads them, and a server's versions as it makes them.
@Suite struct SnapshotTests {
    struct Author: Codable, Equatable, Identifiable {
        var id: Int
        var name: String
    }

    struct Book: Codable, Equatable, Identifiable {
        var id: UUID = UUID()
        var title: String
        var added: Date = Date(timeIntervalSinceReferenceDate: 1.5)
        @Reference var author: Author?
    }

    /// A type of a server's own, holding part of a book.
    struct BookRequest: Decodable, Equatable {
        var title: String
    }

    let database: Database
    let app: Database.Context
    let inbox: Database.Context

    init() throws {
        database = try Database()
        app = Database.Context(database)
        inbox = Database.Context(database)
    }

    /// Every upload waiting, as a server gets them.
    private func pending() throws -> [Database.Snapshot] {
        try inbox.fetchPending().map { (pending: (type: String, row: Database.Row)) throws -> Database.Snapshot in
            try #require(try Database.Snapshot(type: pending.type, row: pending.row))
        }
    }

    /// Every upload waiting, each answered as saved under `tag`.
    private func upload(as tag: String) throws -> [Database.Snapshot] {
        let snapshots: [Database.Snapshot] = try pending()
        for snapshot: Database.Snapshot in snapshots {
            try inbox.insert(uploaded: Database.Row(id: #require(snapshot.pending).id, schema: nil, modified: Date(), upload: snapshot.pending?.upload), tag: Data(tag.utf8), type: snapshot.type)
        }
        try inbox.save()
        return snapshots
    }

    /// Keeps `snapshot`, a server's version of the record `id`, as a download does.
    private func download(_ snapshot: Database.Snapshot, id: JSONRepresentation) throws {
        try inbox.insert(json: #require(snapshot.json), id: id, tag: #require(snapshot.tag), type: snapshot.type)
    }

    /// What a server reads `json` as.
    private func decode<T: Decodable>(_ json: String?, as type: T.Type = T.self) throws -> T {
        try JSONDecoder().decode(type, from: Data(#require(json).utf8))
    }

    // MARK: Uploads

    @Test func aNewValueHasItsFieldsAndNoServerVersion() throws {
        let book: Book = Book(title: "Emma")
        app.insert(book)
        try app.save()
        let snapshot: Database.Snapshot = try #require(try pending().first)
        #expect(snapshot.type == "SnapshotTests.Book")
        #expect(snapshot.id == book.id.uuidString)
        #expect(snapshot.tag == nil)
        #expect(snapshot.uploadID != nil)
        #expect(snapshot.serverJSON == nil)
        #expect(snapshot.relationship == nil)
        #expect(!snapshot.isDeleted)
        #expect(snapshot.assets.isEmpty)
        #expect(snapshot.json == #"{"id":"\#(book.id.uuidString)","title":"Emma","added":1.5}"#)
        #expect(try decode(snapshot.json) == BookRequest(title: "Emma"))
        #expect(try decode(snapshot.json) == book)
    }

    @Test func anEditHasTheServersJSONAndItsTag() throws {
        app.insert(Author(id: 7, name: "Jane"))
        try app.save()
        _ = try upload(as: "1")
        app.insert(Author(id: 7, name: "Jane Austen"))
        try app.save()
        let snapshot: Database.Snapshot = try #require(try pending().first)
        #expect(snapshot.tag == Data("1".utf8))
        #expect(snapshot.json == #"{"id":7,"name":"Jane Austen"}"#)
        #expect(snapshot.serverJSON == #"{"id":7,"name":"Jane"}"#)
    }

    /// An upload stays what was sent, under one key, while the value and the server's version move on.
    @Test func anUploadInFlightKeepsWhatWasSent() throws {
        app.insert(Author(id: 7, name: "Jane"))
        try app.save()
        _ = try upload(as: "1")
        app.insert(Author(id: 7, name: "Second"))
        try app.save()
        let first: Database.Snapshot = try #require(try pending().first)
        app.insert(Author(id: 7, name: "Third"))
        try app.save()
        try download(Database.Snapshot(type: "SnapshotTests.Author", id: "7", json: #"{"id":7,"name":"Elsewhere"}"#, tag: Data("2".utf8)), id: .number("7"))
        try inbox.save()
        let again: Database.Snapshot = try #require(try pending().first)
        #expect(again.uploadID == first.uploadID)
        #expect(again.tag == Data("1".utf8))
        #expect(again.json == #"{"id":7,"name":"Second"}"#)
        #expect(again.serverJSON == #"{"id":7,"name":"Elsewhere"}"#)
    }

    @Test func aDeletionHasOnlyTheServersJSON() throws {
        app.insert(Author(id: 7, name: "Jane"))
        try app.save()
        _ = try upload(as: "1")
        app.delete(Author.self, id: 7)
        try app.save()
        let snapshot: Database.Snapshot = try #require(try pending().first)
        #expect(snapshot.isDeleted)
        #expect(snapshot.json == nil)
        #expect(snapshot.serverJSON == #"{"id":7,"name":"Jane"}"#)
    }

    /// A row with nothing in flight is no upload.
    @Test func aRowInSyncIsNoUpload() throws {
        let row: Database.Row = try Database.Row(Author(id: 7, name: "Jane"))
        #expect(try Database.Snapshot(type: "Author", row: row) == nil)
    }

    // MARK: Relationships

    /// A relationship is a snapshot of its own beside the values it relates, which never mention it, and its deletion still
    /// tells which they were.
    @Test func aRelationshipIsASnapshotOfItsOwn() throws {
        let jane: Author = Author(id: 7, name: "Jane")
        let book: Book = Book(title: "Emma", author: jane)
        app.insert(book)
        try app.save()
        let snapshots: [Database.Snapshot] = try upload(as: "1")
        #expect(snapshots.count == 3 && snapshots.count { $0.relationship != nil } == 1)
        let snapshot: Database.Snapshot = try #require(snapshots.first { $0.relationship != nil })
        let relationship: Database.Relationship = try #require(snapshot.relationship)
        #expect(relationship.property == "author")
        #expect(snapshot.id == relationship.id.uuidString)
        #expect(relationship.source == Database.Relationship.End(type: "SnapshotTests.Book", id: book.id.uuidString))
        #expect(relationship.target == Database.Relationship.End(type: "SnapshotTests.Author", id: "7"))
        // Its ends name their values as the snapshots of those do.
        for end: Database.Relationship.End in [relationship.source, relationship.target] {
            #expect(snapshots.contains { $0.type == end.type && $0.id == end.id })
        }

        try app.remove(jane, from: book.author)
        try app.save()
        let deletion: Database.Snapshot = try #require(try pending().first)
        #expect(deletion.isDeleted)
        #expect(deletion.relationship?.id == relationship.id)
        #expect(deletion.relationship?.source == relationship.source && deletion.relationship?.target == relationship.target)
    }

    /// A server that keeps only a column, such as `author_id`, makes the same relationship again from it.
    @Test func aRelationshipMadeAgainIsRead() throws {
        let book: Book = Book(title: "Emma")
        let source: Database.Snapshot = try Database.Snapshot(type: "SnapshotTests.Book", id: book.id.uuidString, json: String(decoding: JSONEncoder().encode(book), as: UTF8.self), tag: Data("1".utf8))
        let target: Database.Snapshot = Database.Snapshot(type: "SnapshotTests.Author", id: "7", json: #"{"id":7,"name":"Jane"}"#, tag: Data("1".utf8))
        let relationship: Database.Relationship = Database.Relationship(source: .init(type: source.type, id: source.id), property: "author", target: .init(type: target.type, id: target.id))
        let again: Database.Relationship = Database.Relationship(source: relationship.source, property: "author", target: relationship.target, added: .distantPast)
        #expect(relationship.id == again.id)
        try download(source, id: .string(source.id))
        try download(target, id: .number(target.id))
        try download(Database.Snapshot(relationship, tag: Data("1".utf8)), id: .string(relationship.id.uuidString))
        try inbox.save()
        let fetched: Book = try #require(try app.fetch(Book.self, id: book.id))
        #expect(try app.fetch(fetched.author) == Author(id: 7, name: "Jane"))
    }

    // MARK: A server's versions

    @Test func aDownloadHoldsWhatItIsGiven() {
        let json: String = #"{"id":7,"name":"Zoë \"Z\""}"#
        let snapshot: Database.Snapshot = Database.Snapshot(type: "SnapshotTests.Author", id: "7", json: json, tag: Data("1".utf8))
        #expect(snapshot.type == "SnapshotTests.Author" && snapshot.id == "7" && snapshot.json == json && snapshot.tag == Data("1".utf8))
        #expect(snapshot.uploadID == nil && snapshot.serverJSON == nil && snapshot.relationship == nil && !snapshot.isDeleted)
    }

    @Test func aServersDeletionHasNoJSON() throws {
        let snapshot: Database.Snapshot = Database.Snapshot(type: "Author", id: "7", json: nil, tag: Data())
        #expect(snapshot.isDeleted)
        #expect(snapshot.tag == Data())
    }

    /// The files of a download stay with it.
    @Test func aDownloadKeepsItsFiles() throws {
        let files: [String: URL] = ["cover": URL(filePath: "/tmp/cover")]
        #expect(Database.Snapshot(type: "Author", id: "7", json: "{}", tag: Data(), assets: files).assets == files)
    }

    /// A record under a relationship's name that is not one is no relationship, rather than an error.
    @Test func whatIsNotARelationshipReadsAsNone() throws {
        let relationship: Database.Relationship = Database.Relationship(source: .init(type: "Book", id: "1"), property: "author", target: .init(type: "Author", id: "7"))
        let snapshot: Database.Snapshot = try Database.Snapshot(relationship, tag: Data())
        #expect(snapshot.relationship?.id == relationship.id)
        #expect(Database.Snapshot(type: snapshot.type, id: snapshot.id, json: "{}", tag: Data()).relationship == nil)
        #expect(Database.Snapshot(type: snapshot.type, id: snapshot.id, json: nil, tag: Data()).relationship == nil)
    }

    /// A field this version of the app does not know, and a number no `Double` holds, are handed out as they arrived.
    @Test func nothingIsLostOnTheWay() throws {
        let json: String = #"{"id":7,"name":"Jane","later":{"list":[1,null,true]},"big":18446744073709551615}"#
        let sent: Data = try JSONBEncoder().encode(parsing: json)
        let row: Database.Row = Database.Row(id: .number("7"), schema: nil, modified: Date(), ours: sent, upload: Database.Row.Upload(key: UUID(), tag: nil, creates: true, sent: sent))
        #expect(try Database.Snapshot(type: "Author", row: row)?.json == json)
    }
}
