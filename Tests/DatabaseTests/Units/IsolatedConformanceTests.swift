import Foundation
@testable import Database
import Testing
import Versioning

/// Models that belong to the main actor, conformances and all, as in an app whose code is main-actor isolated by default:
/// stored, related and read on the main actor, while merging and syncing need no type.
@MainActor @Suite struct IsolatedConformanceTests {
    @MainActor struct Tag: @MainActor Codable, @MainActor Identifiable {
        var id: String { name }
        var name: String
        var hue: Double
    }

    @MainActor struct Page: @MainActor Codable, @MainActor Identifiable {
        var id: Int
        var title: String
        @References var tags: [Tag]
    }

    @Test func storesRelatesAndReadsOnTheMainActor() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let page: Page = Page(id: 1, title: "First")
        let tag: Tag = Tag(name: "red", hue: 0)
        context.insert(page)
        context.insert(tag, into: page.tags)
        try context.save()

        let fetched: Page = try #require(context.fetch(Page.self, id: 1))
        #expect(fetched.title == "First")
        #expect(context.fetch(fetched.tags).map(\.id) == ["red"])
        #expect(context.fetch(Tag.self, id: "red")?.hue == 0)
    }

    /// A server's version is merged and checked by the schema and identity learned here, not by the type.
    @Test func aServersEditMergesWithoutTheType() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let table: String = Database.tableName(for: Tag.self)
        try database.learn(Tag.self)
        let inbox: Inbox = Inbox(database)
        inbox.insert(json: #"{"name":"red","hue":0.5,"extra":true}"#, id: "red", tag: Data([1]), type: table)
        try inbox.save()
        var tag: Tag = try #require(context.fetch(Tag.self, id: "red"))
        tag.hue = 0.75
        context.insert(tag)
        try context.save()
        let row: Database.Row = try #require(try database.fetch(id: "red", in: table))
        let json: String = try #require(try row.value.map { (bytes: Data) -> String in try JSONBDecoder().decode(JSONRepresentation.self, from: bytes).description })
        // Its edit, with the field this version does not model kept.
        #expect(json.contains(#""hue":0.75"#) && json.contains(#""extra":true"#))
    }
}
