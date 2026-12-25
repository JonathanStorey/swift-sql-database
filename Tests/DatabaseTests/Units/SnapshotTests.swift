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
            try inbox.insert(uploaded: Database.Row(id: snapshot.id, schema: nil, modified: Date(), upload: snapshot.pending), tag: Data(tag.utf8), type: snapshot.type)
        }
        try inbox.save()
        return snapshots
    }

    /// Keeps `snapshot`, a server's version, as a download does.
    private func download(_ snapshot: Database.Snapshot) throws {
        let tag: Data = try #require(snapshot.tag)
        if let value: JSONRepresentation = snapshot.value {
            try inbox.insert(json: value.description, id: snapshot.id, tag: tag, type: snapshot.type)
        } else {
            try inbox.delete(id: snapshot.id, tag: tag, type: snapshot.type)
        }
    }

    // MARK: Uploads

    @Test func aNewValueHasItsFieldsAndNoServerVersion() throws {
        let book: Book = Book(title: "Emma")
        app.insert(book)
        try app.save()
        let snapshot: Database.Snapshot = try #require(try pending().first)
        #expect(snapshot.type == "SnapshotTests.Book")
        #expect(snapshot.id == .string(book.id.uuidString))
        #expect(snapshot.tag == nil)
        #expect(snapshot.uploadID != nil)
        #expect(snapshot.serverValue == nil)
        #expect(snapshot.relationship == nil)
        #expect(!snapshot.isDeleted)
        #expect(snapshot.assets.isEmpty)
        #expect(snapshot.value == ["id": .string(book.id.uuidString), "title": "Emma", "added": 1.5])
        #expect(try snapshot.value?.decode(BookRequest.self) == BookRequest(title: "Emma"))
        #expect(try snapshot.value?.decode() == book)
    }

    @Test func anEditHasTheServersValueAndItsTag() throws {
        app.insert(Author(id: 7, name: "Jane"))
        try app.save()
        _ = try upload(as: "1")
        app.insert(Author(id: 7, name: "Jane Austen"))
        try app.save()
        let snapshot: Database.Snapshot = try #require(try pending().first)
        #expect(snapshot.tag == Data("1".utf8))
        #expect(snapshot.value == ["id": 7, "name": "Jane Austen"])
        #expect(snapshot.serverValue == ["id": 7, "name": "Jane"])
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
        try download(Database.Snapshot(Author(id: 7, name: "Elsewhere"), tag: Data("2".utf8)))
        try inbox.save()
        let again: Database.Snapshot = try #require(try pending().first)
        #expect(again.uploadID == first.uploadID)
        #expect(again.tag == Data("1".utf8))
        #expect(again.value == ["id": 7, "name": "Second"])
        #expect(again.serverValue == ["id": 7, "name": "Elsewhere"])
    }

    @Test func aDeletionHasOnlyTheServersValue() throws {
        app.insert(Author(id: 7, name: "Jane"))
        try app.save()
        _ = try upload(as: "1")
        app.delete(Author.self, id: 7)
        try app.save()
        let snapshot: Database.Snapshot = try #require(try pending().first)
        #expect(snapshot.isDeleted)
        #expect(snapshot.value == nil)
        #expect(snapshot.serverValue == ["id": 7, "name": "Jane"])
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
        #expect(snapshot.id == .string(relationship.id.uuidString))
        let ends: [Database.Relationship.End] = try [Database.Snapshot(book, tag: Data()), Database.Snapshot(jane, tag: Data())].map { (value: Database.Snapshot) -> Database.Relationship.End in
            Database.Relationship.End(type: value.type, id: value.id)
        }
        #expect([relationship.source, relationship.target] == ends)
        #expect(relationship.target.id == "7")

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
        let source: Database.Snapshot = try Database.Snapshot(book, tag: Data("1".utf8))
        let target: Database.Snapshot = Database.Snapshot(type: "SnapshotTests.Author", id: .number("7"), value: ["id": 7, "name": "Jane"], tag: Data("1".utf8))
        let relationship: Database.Relationship = Database.Relationship(source: .init(type: source.type, id: source.id), property: "author", target: .init(type: target.type, id: target.id))
        let again: Database.Relationship = Database.Relationship(source: relationship.source, property: "author", target: relationship.target, added: .distantPast)
        #expect(relationship.id == again.id)
        for snapshot: Database.Snapshot in [source, target, try Database.Snapshot(relationship, tag: Data("1".utf8))] { try download(snapshot) }
        try inbox.save()
        let fetched: Book = try #require(try app.fetch(Book.self, id: book.id))
        #expect(try app.fetch(fetched.author) == Author(id: 7, name: "Jane"))
    }

    // MARK: A server's versions

    /// Made from a value or from its fields, it is the same.
    @Test func bothInitializersMakeTheSameValue() throws {
        let author: Author = Author(id: 7, name: "Zoë \"Z\"")
        let tag: Data = Data("1".utf8)
        let typed: Database.Snapshot = try Database.Snapshot(author, tag: tag)
        let fields: Database.Snapshot = Database.Snapshot(type: typed.type, id: typed.id, value: ["id": 7, "name": "Zoë \"Z\""], tag: tag)
        for snapshot: Database.Snapshot in [typed, fields] {
            #expect(snapshot.type == "SnapshotTests.Author" && snapshot.id == .number("7"))
            #expect(snapshot.tag == tag && snapshot.uploadID == nil && snapshot.serverValue == nil && snapshot.relationship == nil)
            #expect(try snapshot.value?.decode() == author)
            #expect(snapshot.value == typed.value)
        }
    }

    @Test func aServersDeletionHasNoValue() throws {
        let snapshot: Database.Snapshot = Database.Snapshot(type: "Author", id: .number("7"), value: nil, tag: Data())
        #expect(snapshot.isDeleted)
        #expect(snapshot.tag == Data())
        // Swift takes this `nil` for JSON's null.
        let isGone: Bool = true
        let value = isGone ? nil : JSONRepresentation.object([])
        #expect(Database.Snapshot(type: "Author", id: .number("7"), value: value, tag: Data()).isDeleted)
    }

    /// The files of a download stay with it.
    @Test func aDownloadKeepsItsFiles() throws {
        let files: [String: URL] = ["cover": URL(filePath: "/tmp/cover")]
        #expect(try Database.Snapshot(Author(id: 7, name: "Jane"), tag: Data(), assets: files).assets == files)
        #expect(Database.Snapshot(type: "Author", id: .number("7"), value: [:], tag: Data(), assets: files).assets == files)
    }

    /// A record under a relationship's name that is not one is no relationship, rather than an error.
    @Test func whatIsNotARelationshipReadsAsNone() throws {
        let relationship: Database.Relationship = Database.Relationship(source: .init(type: "Book", id: "1"), property: "author", target: .init(type: "Author", id: "7"))
        let snapshot: Database.Snapshot = try Database.Snapshot(relationship, tag: Data())
        #expect(snapshot.relationship?.id == relationship.id)
        #expect(Database.Snapshot(type: snapshot.type, id: snapshot.id, value: ["id": "x"], tag: Data()).relationship == nil)
        #expect(Database.Snapshot(type: snapshot.type, id: snapshot.id, value: nil, tag: Data()).relationship == nil)
    }

    /// A field this version of the app does not know, and a number no `Double` holds, are handed out as they arrived.
    @Test func nothingIsLostOnTheWay() throws {
        let json: String = #"{"id":7,"name":"Jane","later":{"list":[1,null,true]},"big":18446744073709551615}"#
        let sent: Data = try JSONBEncoder().encode(parsing: json)
        let row: Database.Row = Database.Row(id: .number("7"), schema: nil, modified: Date(), ours: sent, upload: Database.Row.Upload(key: UUID(), tag: nil, creates: true, sent: sent))
        #expect(try Database.Snapshot(type: "Author", row: row)?.value?.description == json)
    }
}
