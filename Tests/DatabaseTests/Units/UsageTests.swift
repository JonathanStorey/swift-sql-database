import Database
import Foundation
import Testing

/// The public surface alone, as an app that writes `import Database` sees it: this file must never import it
/// `@testable`.
@Suite struct UsageTests {
    struct Task: Codable, Equatable, Identifiable {
        var id: UUID = UUID()
        var title: String
        var isDone: Bool = false
        var label: String { title.uppercased() }
    }

    @Test func anAppStoresReadsAndDeletes() throws {
        let database: Database = try Database()
        try database.register(Task.self)
        let context: Database.Context = database.mainContext
        var task: Task = Task(title: "Groceries")
        context.insert(task)
        #expect(context.hasChanges)
        try context.save()

        task.isDone = true
        context.insert(task)
        try context.save()
        #expect(try context.fetch(Task.self, id: task.id) == task)
        #expect(try context.fetch(Task.self, where: #Predicate { $0.isDone }, sortedBy: [SortDescriptor(\.title)], limit: 5) == [task])
        #expect(try context.fetchCount(Task.self) == 1)
        #expect(try context.failure(of: Task.self, id: task.id) == nil)
        #expect(try context.failures(of: Task.self).isEmpty)

        context.delete(Task.self, id: task.id)
        try context.save()
        #expect(try Database.Context(database).fetch(Task.self).isEmpty)
        try database.close()
        #expect(!database.isOpen)
    }

    struct Person: Codable, Equatable, Identifiable {
        var id: UUID = UUID()
        var name: String
    }

    struct Errand: Codable, Identifiable {
        var id: UUID = UUID()
        var title: String
        @Reference var assignee: Person?
    }

    @Test func anAppLinksOneValueToAnother() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let ann: Person = Person(name: "Ann")
        let bob: Person = Person(name: "Bob")
        let errand: Errand = Errand(title: "Post office", assignee: ann)
        context.insert(errand)
        try context.save()
        #expect(try context.fetch(errand.assignee) == ann)

        try context.insert(bob, into: errand.assignee)
        try context.save()
        let saved: Errand = try #require(try context.fetch(Errand.self, id: errand.id))
        #expect(try context.fetch(saved.assignee) == bob)

        try context.remove(bob, from: saved.assignee)
        try context.save()
        #expect(try context.fetch(saved.assignee) == nil)
        #expect(try context.fetchCount(Person.self) == 2)
    }

    struct Album: Codable, Equatable, Identifiable {
        var id: Int
        var title: String
        @References(deleteRule: .cascade) var songs: [Song] = []
    }

    struct Song: Codable, Equatable, Identifiable {
        var id: Int
        var title: String
        @Reference(from: \Album.songs) var album: Album? = nil
        @References(deleteRule: .deleteOrphans) var moods: [Mood] = []
    }

    struct Mood: Codable, Equatable, Identifiable {
        var id: String
        @References(from: \Song.moods) var songs: [Song] = []
    }

    @Test func anAppInsertsFindsAndDeletesManyTogether() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let (calm, loud): (Mood, Mood) = (Mood(id: "calm"), Mood(id: "loud"))
        let songs: [Song] = [Song(id: 1, title: "Dawn", moods: [calm]), Song(id: 2, title: "Noon", moods: [calm, loud]), Song(id: 3, title: "Dusk", moods: [calm])]
        let album: Album = Album(id: 1, title: "Day", songs: Array(songs.prefix(2)))
        context.insert(songs)
        context.insert([album, Album(id: 2, title: "Night")])
        try context.save()

        let byTitle: [SortDescriptor<Song>] = [SortDescriptor(\.title)]
        #expect(try context.fetch(album.songs) == Array(songs.prefix(2)))
        #expect(try context.fetchCount(album.songs) == 2)
        #expect(try context.fetch(\.album, of: songs) == [1: album, 2: album])
        #expect(try context.fetch(\.moods, of: songs)[2] == [calm, loud])
        #expect(try context.fetch(Song.self, where: #Predicate { $0.album == album }, sortedBy: byTitle) == Array(songs.prefix(2)))
        #expect(try context.fetch(Song.self, where: #Predicate { $0.album?.title == "Day" && $0.moods.contains(loud) }) == [songs[1]])
        #expect(try context.fetchCount(Song.self, where: #Predicate { $0.title == "Dawn" || $0.album == nil }) == 2)
        #expect(try context.fetch(Album.self, where: #Predicate { $0.songs.isEmpty }).map(\.title) == ["Night"])

        // Its songs go with the album, and a mood with the last song that has it.
        context.delete(Album.self, id: 1)
        try context.save()
        #expect(try context.fetch(Song.self) == [songs[2]])
        #expect(try context.fetch(Mood.self) == [calm])
    }

    /// How values are stored is the library's business, so its own errors never name it.
    @Test func errorsDoNotNameTheStorage() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let errors: [DatabaseError?] = [
            #expect(throws: DatabaseError.self) { try context.fetch(Task.self, where: #Predicate { $0.label == "A" }) },
            #expect(throws: DatabaseError.self) { try context.fetch(Task.self, sortedBy: [SortDescriptor(\.label)]) },
            #expect(throws: DatabaseError.self) { try context.fetch(Task.self, limit: -1) },
            #expect(throws: DatabaseError.self) { try context.fetch(Errand(title: "").assignee) },
            #expect(throws: DatabaseError.self) { try Database(at: URL(filePath: "/missing/folder/Store.db")) },
        ]
        for error: DatabaseError? in errors {
            let description: String = try #require(error).description
            #expect(!description.localizedCaseInsensitiveContains("sql"), "\(description)")
        }
    }

    /// What a server's own package does with a value and a relationship, with no more than an app sees.
    @Test func aServerMakesAndReadsSnapshots() throws {
        let person: Person = Person(name: "Ann")
        let errand: Errand = Errand(title: "Post office")
        let snapshots: [Database.Snapshot] = try [
            Database.Snapshot(type: "Person", id: person.id.uuidString, json: String(decoding: JSONEncoder().encode(person), as: UTF8.self), tag: Data()),
            Database.Snapshot(type: "Errand", id: errand.id.uuidString, json: String(decoding: JSONEncoder().encode(errand), as: UTF8.self), tag: Data())
        ]
        let ends: [Database.Relationship.End] = snapshots.map { Database.Relationship.End(type: $0.type, id: $0.id) }
        let snapshot: Database.Snapshot = try Database.Snapshot(Database.Relationship(source: ends[1], property: "assignee", target: ends[0]), tag: Data())
        #expect(snapshots[0].relationship == nil && !snapshot.isDeleted)
        #expect(snapshot.relationship?.target.id == person.id.uuidString)
        #expect(try JSONDecoder().decode(Person.self, from: Data(#require(snapshots[0].json).utf8)) == person)
    }
}
