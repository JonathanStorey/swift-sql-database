@testable import Database
import Foundation
import Testing

/// `URLComponents` writes an object of its own, and its decoding traps on what is not valid, such as an empty scheme.
@Suite struct URLComponentsTests {
    struct Bookmark: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        var title: String = ""
        var link: URLComponents
        var other: URLComponents? = nil
        var more: [URLComponents] = []
    }
    /// One it is the id of.
    struct Page: Codable, Equatable, Identifiable, Sendable { var id: String { link.path }; var link: URLComponents }

    @Test func theyAreStoredFetchedAndMerged() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database), other: Database.Context = Database.Context(database)
        var link: URLComponents = try #require(URLComponents(string: "https://user:word@example.com:8080/a/b?c=d#e"))
        var bookmark: Bookmark = Bookmark(id: 1, link: link, other: link, more: [link, URLComponents()])
        context.insert([bookmark, Bookmark(id: 2, link: URLComponents())])
        context.insert(Page(link: link))
        try context.save()
        #expect(context.fetch(Bookmark.self) == [bookmark, Bookmark(id: 2, link: URLComponents())])
        #expect(context.fetch(Page.self, id: "/a/b")?.link == link)

        // One changes the link, and another the title.
        link.host = "example.org"
        other.insert(Bookmark(id: 1, title: "Title", link: bookmark.link, other: bookmark.other, more: bookmark.more))
        bookmark.link = link
        context.insert(bookmark)
        try other.save()
        try context.save()
        bookmark.title = "Title"
        #expect(context.fetch(Bookmark.self, id: 1) == bookmark)
    }
}
