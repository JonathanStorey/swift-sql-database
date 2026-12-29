@testable import Database
import Foundation
import Testing
import Versioning

/// Uploads as a server reads them.
@Suite struct UploadTests {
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

    let database: Database
    let app: Database.Context
    let inbox: Inbox

    init() throws {
        database = try Database()
        app = Database.Context(database)
        inbox = Inbox(database)
    }

    /// Every upload waiting, as a server gets them.
    private func pending() throws -> [Database.Upload] {
        try inbox.database.fetchPending().map { (pending: (type: String, row: Database.Row)) throws -> Database.Upload in
            try #require(try Database.Upload(type: pending.type, row: pending.row))
        }
    }

    /// The row an answer to `upload` names.
    private func row(of upload: Database.Upload) -> Database.Row {
        Database.Row(id: upload.pending.id, schema: nil, modified: Date(), upload: upload.pending.upload)
    }

    /// Every upload waiting, each answered as saved under `tag`.
    private func upload(as tag: String) throws -> [Database.Upload] {
        let uploads: [Database.Upload] = try pending()
        for upload: Database.Upload in uploads {
            try inbox.insert(.saved(tag: Data(tag.utf8)), for: row(of: upload), type: upload.type)
        }
        try inbox.save()
        return uploads
    }

    // MARK: Values

    @Test func aNewValueIsAnInsert() throws {
        let book: Book = Book(title: "Emma")
        app.insert(book)
        try app.save()
        let upload: Database.Upload = try #require(try pending().first)
        #expect(upload.type == "UploadTests.Book")
        #expect(upload.id == book.id.uuidString)
        #expect(upload.relationship == nil)
        #expect(upload.assets.isEmpty)
        #expect(upload.change == .insert(json: #"{"id":"\#(book.id.uuidString)","title":"Emma","added":1.5}"#))
        // A plain decoder reads it, a date included.
        guard case .insert(let json) = upload.change else { return }
        #expect(try JSONDecoder().decode(Book.self, from: Data(json.utf8)) == book)
    }

    @Test func anEditIsAnUpdateOfTheServersVersion() throws {
        app.insert(Author(id: 7, name: "Jane"))
        try app.save()
        _ = try upload(as: "1")
        app.insert(Author(id: 7, name: "Jane Austen"))
        try app.save()
        let upload: Database.Upload = try #require(try pending().first)
        #expect(upload.id == "7")
        #expect(upload.change == .update(json: #"{"id":7,"name":"Jane Austen"}"#, tag: Data("1".utf8)))
    }

    /// An upload stays what was sent, under one key, while the value and the server's version move on.
    @Test func anUploadInFlightKeepsWhatWasSent() throws {
        app.insert(Author(id: 7, name: "Jane"))
        try app.save()
        _ = try upload(as: "1")
        app.insert(Author(id: 7, name: "Second"))
        try app.save()
        let first: Database.Upload = try #require(try pending().first)
        app.insert(Author(id: 7, name: "Third"))
        try app.save()
        inbox.insert(json: #"{"id":7,"name":"Elsewhere"}"#, id: "7", tag: Data("2".utf8), type: "UploadTests.Author")
        try inbox.save()
        let again: Database.Upload = try #require(try pending().first)
        #expect(again.key == first.key)
        #expect(again.change == .update(json: #"{"id":7,"name":"Second"}"#, tag: Data("1".utf8)))
    }

    @Test func aDeletionNamesTheVersionItDeletes() throws {
        app.insert(Author(id: 7, name: "Jane"))
        try app.save()
        _ = try upload(as: "1")
        app.delete(Author.self, id: 7)
        try app.save()
        #expect(try #require(try pending().first).change == .delete(tag: Data("1".utf8)))
    }

    /// A value deleted while its first upload runs, which the server then does not save, was never there to delete.
    @Test(arguments: [true, false]) func aValueTheServerNeverSavedIsNotDeletedThere(isRefused: Bool) throws {
        app.insert(Author(id: 7, name: "Jane"))
        try app.save()
        let upload: Database.Upload = try #require(try pending().first)
        app.delete(Author.self, id: 7)
        try app.save()
        if isRefused {
            try inbox.insert(.serverRejected, for: row(of: upload), type: upload.type)
        } else {
            try inbox.insert(.conflict, for: row(of: upload), type: upload.type)
        }
        try inbox.save()
        #expect(try inbox.database.fetchPending().isEmpty)
        #expect(app.fetch(Author.self, id: 7) == nil)
    }

    /// A row with nothing in flight is no upload.
    @Test func aRowInSyncIsNoUpload() throws {
        #expect(try Database.Upload(type: "Author", row: Database.Row(Author(id: 7, name: "Jane"))) == nil)
    }

    /// A field this version of the app does not know, and a number no `Double` holds, are handed out as they arrived.
    @Test func nothingIsLostOnTheWay() throws {
        let json: String = #"{"id":7,"name":"Jane","later":{"list":[1,null,true]},"big":18446744073709551615}"#
        let sent: Data = try JSONBEncoder().encode(parsing: json)
        let row: Database.Row = Database.Row(id: "7", schema: nil, modified: Date(), ours: sent, upload: Database.Row.Upload(key: UUID(), tag: nil, creates: true, sent: sent))
        #expect(try Database.Upload(type: "Author", row: row)?.change == .insert(json: json))
    }

    // MARK: Relationships

    /// A relationship is an upload of its own beside the values it relates, which never mention it, and its deletion still tells
    /// which they were, also once the server deleted it too.
    @Test func aRelationshipIsAnUploadOfItsOwn() throws {
        let jane: Author = Author(id: 7, name: "Jane")
        let book: Book = Book(title: "Emma")
        app.insert(book)
        app.insert(jane, into: book.author)
        try app.save()
        let uploads: [Database.Upload] = try upload(as: "1")
        #expect(uploads.count == 3 && uploads.count { $0.relationship != nil } == 1)
        let upload: Database.Upload = try #require(uploads.first { $0.relationship != nil })
        let relationship: Database.Relationship = try #require(upload.relationship)
        #expect(relationship.property == "author")
        #expect(upload.id == relationship.id.uuidString)
        #expect(relationship.source == Database.Relationship.End(type: "UploadTests.Book", id: book.id.uuidString))
        #expect(relationship.target == Database.Relationship.End(type: "UploadTests.Author", id: "7"))
        // Its ends name their values as the uploads of those do.
        for end: Database.Relationship.End in [relationship.source, relationship.target] {
            #expect(uploads.contains { $0.type == end.type && $0.id == end.id })
        }

        app.remove(jane, from: book.author)
        try app.save()
        for isDeletedElsewhere: Bool in [false, true] {
            if isDeletedElsewhere {
                inbox.delete(id: upload.pending.id, tag: Data("2".utf8), type: upload.type)
                try inbox.save()
            }
            let deletion: Database.Upload = try #require(try pending().first)
            #expect(deletion.change == .delete(tag: Data("1".utf8)))
            #expect(deletion.relationship?.id == relationship.id)
            #expect(deletion.relationship?.source == relationship.source && deletion.relationship?.target == relationship.target)
        }
    }

    /// A server that keeps only a column, such as `author_id`, makes the same relationship again from it.
    @Test func aRelationshipMadeAgainIsRead() throws {
        let book: Book = Book(title: "Emma")
        let tag: Data = Data("1".utf8)
        let relationship: Database.Relationship = Database.Relationship(source: .init(type: "UploadTests.Book", id: book.id.uuidString), property: "author", target: .init(type: "UploadTests.Author", id: "7"))
        let again: Database.Relationship = Database.Relationship(source: relationship.source, property: "author", target: relationship.target, added: .distantPast)
        #expect(relationship.id == again.id)
        try inbox.insert(json: JSONRepresentation(book).description, id: book.id.uuidString, tag: tag, type: "UploadTests.Book")
        inbox.insert(json: #"{"id":7,"name":"Jane"}"#, id: "7", tag: tag, type: "UploadTests.Author")
        try inbox.insert(json: JSONRepresentation(relationship).description, id: relationship.id.uuidString, tag: tag, type: Database.Relationship.table)
        try inbox.save()
        let fetched: Book = try #require(app.fetch(Book.self, id: book.id))
        #expect(app.fetch(fetched.author) == Author(id: 7, name: "Jane"))
    }

    /// A record under a relationship's name that is not one is no relationship, rather than an error.
    @Test func whatIsNotARelationshipReadsAsNone() throws {
        let sent: Data = try JSONBEncoder().encode(parsing: "{}")
        let row: Database.Row = Database.Row(id: "x", schema: nil, modified: Date(), ours: sent, upload: Database.Row.Upload(key: UUID(), tag: nil, creates: true, sent: sent))
        #expect(try #require(try Database.Upload(type: Database.Relationship.table, row: row)).relationship == nil)
    }

    /// A newer version from the server arrives before it refuses an edit: what the two merge to is shown everywhere, and sent next.
    @Test func aRefusalOfWhatHasSinceMergedIsNone() throws {
        let type: String = Database.tableName(for: Note.self)
        inbox.insert(json: #"{"id":"n","title":"One","body":"","likes":0}"#, id: "n", tag: Data("1".utf8), type: type)
        try inbox.save()
        app.insert(Note(id: "n", title: "Mine"))
        try app.save()
        let sent: Database.Upload = try #require(try pending().first)
        inbox.insert(json: #"{"id":"n","title":"One","body":"Theirs","likes":0}"#, id: "n", tag: Data("2".utf8), type: type)
        try inbox.insert(.permissionDenied, for: row(of: sent), type: type)
        try inbox.save()
        #expect(app.fetch(Note.self, id: "n") == Note(id: "n", title: "Mine", body: "Theirs"))
        #expect(app.fetch(Note.self) == [Note(id: "n", title: "Mine", body: "Theirs")])
        #expect(app.failures(of: Note.self).isEmpty)
        try app.reconcile()
        let merged: Database.Upload = try #require(try pending().first)
        #expect(merged.change != sent.change)
        // Refused again, with nothing newer, it stays so.
        try inbox.insert(.permissionDenied, for: row(of: merged), type: type)
        try inbox.save()
        #expect(app.failure(of: Note.self, id: "n") == .permissionDenied)
    }
}
