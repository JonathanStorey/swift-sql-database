import Foundation
import Database

// Each side of a two-way relationship is declared once before the type it names and once after, as Swift infers the two in order.

struct Author: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    @References(from: \Book.author) var books: [Book]
}

struct Book: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var title: String
    let pages: Int
    var size: Size = Size(width: 1, height: 1)
    var note: String?
    var published: Date?
    var cover: Size?
    var format: Format = .hardcover
    var chapters: [Chapter] = []
    var words: [String] = []
    var scores: [String: Int] = [:]
    @Reference var author: Author?
    @References var tags: [Tag]
}

struct Size: Codable, Equatable {
    var width: Int
    var height: Int
}

struct Chapter: Codable, Equatable {
    var title: String
    var pages: Int
}

enum Format: String, Codable, CaseIterable {
    case hardcover, paperback
}

struct Tag: Codable, Identifiable, Equatable {
    var id: String { name }
    var name: String
    @References(from: \Book.tags) var books: [Book]
}
