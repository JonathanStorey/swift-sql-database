import Foundation
@testable import Database
import Testing
import Versioning

/// What a type's schema tells of a row's JSON, in place of decoding it as the type.
@Suite struct SchemaReadingTests {
    struct Shelf: Codable {
        var name: String
        var note: String?
        var counts: [String: Int]
        var tags: Set<String>
        var children: [Shelf]
    }

    let schema: JSONSchema = try! JSONSchema(for: Shelf.self)

    @Test func readsWhatTheTypeDecodes() {
        let json: JSONRepresentation = ["name": "A", "counts": ["x": 1], "tags": ["a"], "children": [["name": "B", "counts": [:], "tags": [], "children": []]]]
        #expect(schema.reading(json) == (reads: true, readsEveryKey: true))
        #expect(schema.reading(["name": 1, "counts": [:], "tags": [], "children": []]).reads == false)
        #expect(schema.reading(["counts": [:], "tags": [], "children": []]).reads == false)
    }

    /// A key the type does not model, at any depth, through a recursive reference too, is kept by not stamping the row.
    @Test func anUnknownKeyIsNotReadAtAnyDepth() {
        #expect(schema.reading(["name": "A", "counts": [:], "tags": [], "children": [], "extra": true]) == (reads: true, readsEveryKey: false))
        let nested: JSONRepresentation = ["name": "A", "counts": [:], "tags": [], "children": [["name": "B", "counts": [:], "tags": [], "children": [], "extra": 1]]]
        #expect(schema.reading(nested) == (reads: true, readsEveryKey: false))
    }

    @Test func theSameValueSpelledAnotherWay() {
        let ours: JSONRepresentation = ["name": "A", "counts": ["x": 1, "y": 2], "tags": ["a", "b"], "children": []]
        let theirs: JSONRepresentation = ["children": [], "tags": ["b", "a"], "counts": ["y": .number("2.0"), "x": 1], "name": "A", "note": nil, "extra": true]
        #expect(schema.reads(ours, asTheSameAs: theirs))
        var edited: JSONRepresentation = ours
        edited[["note"]] = "changed"
        #expect(!schema.reads(edited, asTheSameAs: theirs))
        edited = ours
        edited[["counts"]] = ["x": 1]
        #expect(!schema.reads(edited, asTheSameAs: theirs))
    }
}
