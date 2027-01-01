@testable import Database
import Foundation
import Testing

/// A predicate that reads a property computed from a stored one is refused, rather than run on the stored one, which for most values is
/// the same. One that only hands a stored value on still runs.
@Suite struct ComputedFilterTests {
    struct Address: Codable, Equatable, Sendable {
        var city: String
        var street: String?
        var label: String { city.isEmpty ? "Nowhere" : city }
    }

    struct Note: Codable, Identifiable, Sendable {
        var id: Int
        var title: String
        var nickname: String?
        var isDone: Bool = false
        var rank: Int = 0
        var score: Double = 0
        var tags: [String] = []
        var marks: Set<String> = []
        var address: Address?
        var work: Address = Address(city: "Paris")
        @Asset<Data> var photo: URL?
        @Reference var author: Author?
        @References var readers: [Author]

        // Each a stored value, but for some.
        var heading: String { title.isEmpty ? "Untitled" : title }
        var name: String { nickname ?? title }
        var late: String { id > 9 ? title : "" }
        var isOver: Bool { isDone && !title.isEmpty }
        var isOut: Bool { isDone && address != nil }
        var place: Int { max(rank, 0) }
        var level: Double { score.rounded() }
        var sorted: [String] { tags.sorted() }
        var known: [String] { tags.filter { !$0.isEmpty } }
        var home: Address? { address?.city == "" ? nil : address }

        // Each a stored value as it is.
        var alias: String? { nickname }
        var isClosed: Bool { isDone }
        var words: [String] { tags }
        var office: Address { work }
        var where_: Address? { address }
    }

    struct Author: Codable, Identifiable, Sendable {
        var id: Int
        var name: String
        var nickname: String?
        var shown: String { nickname ?? name }
        var alias: String? { nickname }
    }

    /// Identified by another stored value.
    struct Page: Codable, Identifiable, Sendable {
        var slug: String
        var id: String { slug }
    }

    private static let types: [String: Database.Schema] = {
        var types: [String: Database.Schema] = [:]
        for schema: Database.Schema in [try! Database.Schema(for: Note.self), try! Database.Schema(for: Author.self), try! Database.Schema(for: Page.self)] { types[schema.table] = schema }
        return types
    }()

    private func isRefused<T: Codable>(_ predicate: Predicate<T>, _ location: SourceLocation = #_sourceLocation) {
        let error: DatabaseError? = #expect(throws: DatabaseError.self, sourceLocation: location) { try PredicateSQL(predicate, on: Database.Connection.document, types: Self.types) }
        #expect(error?.message.contains("not stored") == true, "\(error?.message ?? "")", sourceLocation: location)
    }

    @Test func aPropertyThatIsAStoredValueButForSomeIsRefused() {
        let yes: Bool = true
        isRefused(#Predicate<Note> { $0.heading == "Untitled" })
        isRefused(#Predicate<Note> { $0.name == "b" })
        isRefused(#Predicate<Note> { $0.late.contains("a") })
        isRefused(#Predicate<Note> { $0.isOver })
        isRefused(#Predicate<Note> { $0.isOut == yes })
        isRefused(#Predicate<Note> { $0.place < 3 })
        isRefused(#Predicate<Note> { $0.level == 1 })
        isRefused(#Predicate<Note> { $0.sorted.first == "a" })
        isRefused(#Predicate<Note> { $0.known.isEmpty })
        isRefused(#Predicate<Note> { $0.home == nil })
        isRefused(#Predicate<Note> { $0.home?.city == "Rome" })
        isRefused(#Predicate<Note> { $0.work.label == "Nowhere" })
        isRefused(#Predicate<Note> { $0.address?.label == "Nowhere" })
        isRefused(#Predicate<Note> { $0.address!.label == "Nowhere" })
        isRefused(#Predicate<Note> { $0.home!.city == "Rome" })
    }

    @Test func soIsOneOfARelatedValue() {
        isRefused(#Predicate<Note> { $0.author?.shown == "Ann" })
        isRefused(#Predicate<Note> { $0.readers.contains { $0.shown == "Ann" } })
    }

    @Test func aStoredValueByAnotherNameRuns() throws {
        let context: Database.Context = Database.Context(try Database())
        let file: URL = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try Data([1]).write(to: file)
        var first: Note = Note(id: 1, title: "", nickname: "b", isDone: true, tags: ["x", "y"], marks: ["m", "n"], address: Address(city: "Rome"))
        first.$photo.url = file
        context.insert([first, Note(id: 2, title: "b")])
        context.insert(Author(id: 7, name: "Ann", nickname: "A"), into: first.author)
        context.insert([Page(slug: "home"), Page(slug: "a")])
        func found(_ predicate: Predicate<Note>) -> [Int] { context.fetch(Note.self, where: predicate, sortedBy: [SortDescriptor(\.id)]).map(\.id) }
        for _ in 0..<2 {
            #expect(found(#Predicate { $0.alias == "b" }) == [1])
            #expect(found(#Predicate { $0.alias == nil }) == [2])
            #expect(found(#Predicate { $0.isClosed }) == [1])
            #expect(found(#Predicate { $0.words.contains("y") }) == [1])
            #expect(found(#Predicate { $0.words.first == "x" }) == [1])
            #expect(found(#Predicate { $0.marks.contains("m") }) == [1])
            #expect(found(#Predicate { $0.office.city == "Paris" }) == [1, 2])
            #expect(found(#Predicate { $0.office.street == nil }) == [1, 2])
            #expect(found(#Predicate { $0.where_ == nil }) == [2])
            #expect(found(#Predicate { $0.where_?.city == "Rome" }) == [1])
            #expect(found(#Predicate { $0.address?.city == "Rome" }) == [1])
            #expect(found(#Predicate { $0.address!.city == "Rome" }) == [1])
            #expect(found(#Predicate { $0.alias! == "b" }) == [1])
            #expect(found(#Predicate { $0.photo == nil }) == [2])
            #expect(found(#Predicate { $0.author?.alias == "A" }) == [1])
            #expect(context.fetch(Page.self, where: #Predicate { $0.id == "home" }).count == 1)
            try context.save()
        }
    }
}
