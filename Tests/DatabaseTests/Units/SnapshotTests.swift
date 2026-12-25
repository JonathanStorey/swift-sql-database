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
            try #require(Database.Snapshot(type: pending.type, row: pending.row))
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
        if let value: JSONRepresentation = try snapshot.value {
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
        #expect(snapshot.upload != nil)
        #expect(snapshot.theirs == nil)
        #expect(!snapshot.isDeleted)
        #expect(snapshot.assets.isEmpty)
        #expect(try snapshot.value == ["id": .string(book.id.uuidString), "title": "Emma", "added": 1.5])
        #expect(try snapshot.decode(BookRequest.self) == BookRequest(title: "Emma"))
        #expect(try snapshot.decode() == book)
    }

    @Test func anEditHasTheServersVersionAndItsTag() throws {
        app.insert(Author(id: 7, name: "Jane"))
        try app.save()
        _ = try upload(as: "1")
        app.insert(Author(id: 7, name: "Jane Austen"))
        try app.save()
        let snapshot: Database.Snapshot = try #require(try pending().first)
        #expect(snapshot.tag == Data("1".utf8))
        #expect(try snapshot.decode() == Author(id: 7, name: "Jane Austen"))
        let theirs: Database.Snapshot = try #require(snapshot.theirs)
        #expect(try theirs.decode() == Author(id: 7, name: "Jane"))
        #expect(theirs.tag == Data("1".utf8))
        #expect(theirs.type == snapshot.type && theirs.id == snapshot.id)
        #expect(theirs.upload == nil && theirs.theirs == nil)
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
        #expect(again.upload == first.upload)
        #expect(again.tag == Data("1".utf8))
        #expect(try again.decode() == Author(id: 7, name: "Second"))
        #expect(again.theirs?.tag == Data("2".utf8))
        #expect(try again.theirs?.decode() == Author(id: 7, name: "Elsewhere"))
    }

    @Test func aDeletionHasOnlyTheServersVersion() throws {
        app.insert(Author(id: 7, name: "Jane"))
        try app.save()
        _ = try upload(as: "1")
        app.delete(Author.self, id: 7)
        try app.save()
        let snapshot: Database.Snapshot = try #require(try pending().first)
        #expect(snapshot.isDeleted)
        #expect(try snapshot.value == nil)
        #expect(throws: DecodingError.self) { try snapshot.decode(Author.self) }
        #expect(try snapshot.theirs?.decode() == Author(id: 7, name: "Jane"))
    }

    /// A row with nothing in flight is no upload.
    @Test func aRowInSyncIsNoUpload() throws {
        let row: Database.Row = try Database.Row(Author(id: 7, name: "Jane"))
        #expect(Database.Snapshot(type: "Author", row: row) == nil)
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
        #expect(snapshots.count == 3 && snapshots.count(where: \.isRelationship) == 1)
        let snapshot: Database.Snapshot = try #require(snapshots.first { $0.isRelationship })
        let relationship: Database.Relationship = try snapshot.decode()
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
        #expect(deletion.isDeleted && deletion.isRelationship)
        #expect(try deletion.theirs?.decode(Database.Relationship.self).target == relationship.target)
    }

    /// A server that keeps only a column, such as `author_id`, makes the same relationship again from it.
    @Test func aRelationshipMadeAgainIsRead() throws {
        let book: Book = Book(title: "Emma")
        let source: Database.Snapshot = try Database.Snapshot(book, tag: Data("1".utf8))
        let target: Database.Snapshot = try Database.Snapshot(type: "SnapshotTests.Author", id: .number("7"), json: #"{"id":7,"name":"Jane"}"#, tag: Data("1".utf8))
        let relationship: Database.Relationship = Database.Relationship(source: .init(type: source.type, id: source.id), property: "author", target: .init(type: target.type, id: target.id))
        let again: Database.Relationship = Database.Relationship(source: relationship.source, property: "author", target: relationship.target, added: .distantPast)
        #expect(relationship.id == again.id)
        for snapshot: Database.Snapshot in [source, target, try Database.Snapshot(relationship, tag: Data("1".utf8))] { try download(snapshot) }
        try inbox.save()
        let fetched: Book = try #require(try app.fetch(Book.self, id: book.id))
        #expect(try app.fetch(fetched.author) == Author(id: 7, name: "Jane"))
    }

    // MARK: A server's versions

    /// The three ways to make one store the same value.
    @Test func everyFormMakesTheSameValue() throws {
        let author: Author = Author(id: 7, name: "Zoë \"Z\"")
        let tag: Data = Data("1".utf8)
        let typed: Database.Snapshot = try Database.Snapshot(author, tag: tag)
        let fields: Database.Snapshot = try Database.Snapshot(type: typed.type, id: typed.id, value: ["id": 7, "name": "Zoë \"Z\""], tag: tag)
        let text: Database.Snapshot = try Database.Snapshot(type: typed.type, id: typed.id, json: #"{"id": 7, "name": "Zo\u00eb \"Z\""}"#, tag: tag)
        for snapshot: Database.Snapshot in [typed, fields, text] {
            #expect(snapshot.id == .number("7"))
            #expect(snapshot.tag == tag && snapshot.upload == nil && snapshot.theirs == nil)
            #expect(try snapshot.decode() == author)
            #expect(try snapshot.value == typed.value)
        }
    }

    @Test func aServersDeletionHasNoValue() throws {
        let snapshot: Database.Snapshot = try Database.Snapshot(type: "Author", id: .number("7"), value: nil, tag: Data())
        #expect(snapshot.isDeleted)
        #expect(snapshot.tag == Data())
    }

    /// The files of a download stay with it.
    @Test func aDownloadKeepsItsFiles() throws {
        let files: [String: URL] = ["cover": URL(filePath: "/tmp/cover")]
        #expect(try Database.Snapshot(Author(id: 7, name: "Jane"), tag: Data(), assets: files).assets == files)
        #expect(try Database.Snapshot(type: "Author", id: .number("7"), json: "{}", tag: Data(), assets: files).assets == files)
        #expect(try Database.Snapshot(type: "Author", id: .number("7"), value: [:], tag: Data(), assets: files).assets == files)
    }

    @Test(arguments: ["", "{", #"{"id":7} extra"#]) func textThatIsNotJSONThrows(json: String) {
        #expect(throws: DecodingError.self) { try Database.Snapshot(type: "Author", id: .number("7"), json: json, tag: Data()) }
    }

    /// A field this version of the app does not know, and a number no `Double` holds, are handed on as they were.
    @Test func nothingIsLostOnTheWay() throws {
        let json: String = #"{"id":7,"name":"Jane","later":{"list":[1,null,true]},"big":18446744073709551615}"#
        #expect(try Database.Snapshot(type: "Author", id: .number("7"), json: json, tag: Data()).value?.description == json)
    }
}
