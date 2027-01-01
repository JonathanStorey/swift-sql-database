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

    /// Merges by its own rule, with no import but that of the package.
    struct Likes: RawRepresentable, Codable, Equatable, Mergeable {
        var rawValue: Int

        func merging(with theirs: Likes, from base: Likes) throws(MergeConflict) -> Likes {
            try merging(with: theirs, from: base, using: .rawValue(.sum()))
        }
    }

    struct Post: Codable, Equatable, Identifiable {
        var id: Int
        var likes: Likes
    }

    @Test func anAppMergesByItsOwnRule() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let other: Database.Context = Database.Context(database)
        context.insert(Post(id: 1, likes: Likes(rawValue: 10)))
        try await context.save()
        #expect(other.fetch(Post.self, id: 1)?.likes.rawValue == 10)
        context.insert(Post(id: 1, likes: Likes(rawValue: 12)))
        other.insert(Post(id: 1, likes: Likes(rawValue: 15)))
        try await context.save()
        try await other.save()
        #expect(Database.Context(database).fetch(Post.self) == [Post(id: 1, likes: Likes(rawValue: 17))])
    }

    /// Each says what happened, and not the number of its case.
    @Test func failuresDescribeThemselves() {
        let failures: [Database.Failure] = [
            .missingFile, .schemaMismatch, .invalidData, .serverMergeConflict, .deletedOnServer, .permissionDenied, .serverValidationFailed, .recordTooLarge, .serverRejected,
        ]
        let descriptions: Set<String> = Set(failures.map { (failure: any Error) -> String in failure.localizedDescription })
        #expect(descriptions.count == failures.count && descriptions.allSatisfy { (description: String) -> Bool in description.contains("item") })
    }

    /// As a sheet does, which has only the context of the view that opens it.
    @Test func aContextMadeFromAnothersContainerKeepsItsDraftsToItself() async throws {
        let database: Database = try Database()
        try database.learn(Task.self)
        let main: Database.Context = database.mainContext
        let sheet: Database.Context = Database.Context(main.container)
        let task: Task = Task(title: "Groceries")
        sheet.insert(task)
        #expect(main.fetch(Task.self, id: task.id) == nil && !main.hasChanges)
        try await sheet.save()
        #expect(main.fetch(Task.self, id: task.id) == task)
    }

    @Test func anAppStoresReadsAndDeletes() async throws {
        let database: Database = try Database()
        try database.learn(Task.self)
        let context: Database.Context = database.mainContext
        var task: Task = Task(title: "Groceries")
        context.insert(task)
        #expect(context.hasChanges)
        try await context.save()

        task.isDone = true
        context.insert(task)
        try await context.save()
        #expect(context.fetch(Task.self, id: task.id) == task)
        #expect(context.fetch(Task.self, where: #Predicate { $0.isDone }, sortedBy: [SortDescriptor(\.title)], limit: 5) == [task])
        #expect(context.fetchCount(Task.self) == 1)
        #expect(context.failure(of: Task.self, id: task.id) == nil)
        #expect(context.failures(of: Task.self).isEmpty)

        context.delete(task)
        try await context.save()
        #expect(Database.Context(database).fetch(Task.self).isEmpty)
    }

    /// It is kept between launches, in a folder of this app's own, and `url` tells where.
    @Test func aDatabaseOpensByName() async throws {
        let name: String = "Usage \(UUID().uuidString)?#%20"
        var database: Database? = try Database(name)
        let url: URL = try #require(database?.url)
        defer { for path: String in ["", "-wal", "-shm", ".assets"] { try? FileManager.default.removeItem(atPath: url.path(percentEncoded: false) + path) } }
        #expect(url.lastPathComponent == name + ".database" && FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
        #expect(url.deletingLastPathComponent().lastPathComponent == Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName)
        let task: Task = Task(title: "Groceries")
        database?.mainContext.insert(task)
        try await database?.mainContext.save()
        database = nil
        let again: Database = try Database(name)
        #expect(again.mainContext.fetch(Task.self) == [task])
        #expect(try Database(at: url).url == url && Database().url == nil)
    }

    /// An app closes a file by letting go of its database: a context of its own keeps the file open until it goes too.
    @Test func aDatabaseThatNothingHoldsCloses() async throws {
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url: URL = folder.appending(path: "Store.db")
        let task: Task = Task(title: "Groceries")
        var database: Database? = try Database(at: url)
        let isHeld: () -> Bool = { [weak database] () -> Bool in database != nil }
        var context: Database.Context? = try Database.Context(#require(database))
        context?.insert(task)
        try await context?.save()
        database = nil
        #expect(isHeld())
        #expect(context?.fetch(Task.self, id: task.id) == task)
        context = nil
        // A look for other processes' saves may hold it for a few milliseconds more.
        for _: Int in 0..<200 where isHeld() { try await _Concurrency.Task.sleep(for: .milliseconds(5)) }
        #expect(!isHeld())
        #expect(try Database.Context(Database(at: url)).fetch(Task.self, id: task.id) == task)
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

    @Test func anAppLinksOneValueToAnother() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let ann: Person = Person(name: "Ann")
        let bob: Person = Person(name: "Bob")
        let errand: Errand = Errand(title: "Post office")
        context.insert(errand)
        context.insert(ann, into: errand.assignee)
        try await context.save()
        #expect(context.fetch(errand.assignee) == ann)

        context.insert(bob, into: errand.assignee)
        try await context.save()
        let saved: Errand = try #require(context.fetch(Errand.self, id: errand.id))
        #expect(context.fetch(saved.assignee) == bob)

        context.remove(bob, from: saved.assignee)
        try await context.save()
        #expect(context.fetch(saved.assignee) == nil)
        #expect(context.fetchCount(Person.self) == 2)
    }

    struct Album: Codable, Equatable, Identifiable {
        var id: Int
        var title: String
        @References(deleteRule: .cascade) var songs: [Song]
    }

    struct Song: Codable, Equatable, Identifiable {
        var id: Int
        var title: String
        @Reference(from: \Album.songs) var album: Album?
        @References(deleteRule: .deleteOrphans) var moods: [Mood]
    }

    struct Mood: Codable, Equatable, Identifiable {
        var id: String
        @References(from: \Song.moods) var songs: [Song]
    }

    @Test func anAppInsertsFindsAndDeletesManyTogether() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let (calm, loud): (Mood, Mood) = (Mood(id: "calm"), Mood(id: "loud"))
        let songs: [Song] = [Song(id: 1, title: "Dawn"), Song(id: 2, title: "Noon"), Song(id: 3, title: "Dusk")]
        let album: Album = Album(id: 1, title: "Day")
        context.insert(songs)
        context.insert([album, Album(id: 2, title: "Night")])
        for song: Song in songs { context.insert(calm, into: song.moods) }
        context.insert(loud, into: songs[1].moods)
        context.insert(Array(songs.prefix(2)), into: album.songs)
        try await context.save()

        let byTitle: [SortDescriptor<Song>] = [SortDescriptor(\.title)]
        #expect(context.fetch(album.songs) == Array(songs.prefix(2)))
        #expect(context.fetchCount(album.songs) == 2)
        let shown: [Song] = context.fetch(Song.self, sortedBy: byTitle, including: \.album, \.moods)
        #expect(shown.map(\.title) == ["Dawn", "Dusk", "Noon"] && shown.map(\.album) == [album, nil, album])
        #expect(shown.last?.moods == [calm, loud])
        #expect(context.fetch(Song.self, where: #Predicate { $0.album == album }, sortedBy: byTitle) == Array(songs.prefix(2)))
        #expect(context.fetch(Song.self, where: #Predicate { $0.album?.title == "Day" && $0.moods.contains(loud) }) == [songs[1]])
        #expect(context.fetchCount(Song.self, where: #Predicate { $0.title == "Dawn" || $0.album == nil }) == 2)
        #expect(context.fetch(Album.self, where: #Predicate { $0.songs.isEmpty }).map(\.title) == ["Night"])

        // Its songs go with the album, and a mood with the last song that has it.
        context.delete(Album.self, id: 1)
        try await context.save()
        #expect(context.fetch(Song.self) == [songs[2]])
        #expect(context.fetch(Mood.self) == [calm])
    }

    /// How values are stored is the library's business, so its own errors never name it.
    @Test func errorsDoNotNameTheStorage() throws {
        let error: DatabaseError? = #expect(throws: DatabaseError.self) { try Database(at: URL(filePath: "/missing/folder/Store.db")) }
        let description: String = try #require(error).description
        #expect(!description.localizedCaseInsensitiveContains("sql"), "\(description)")
    }

    struct Page: Codable, Identifiable {
        struct Drawing: Codable, Hashable, RawRepresentable {
            var rawValue: Data
        }
        var id: UUID = UUID()
        @Asset<Data> var scan: URL?
        @Asset<Drawing> var drawing: URL?
    }

    @Test func anAppKeepsFiles() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let photo: URL = URL.temporaryDirectory.appending(path: "\(UUID()).jpg")
        try Data([1, 2]).write(to: photo)
        var page: Page = Page()
        page.$scan.url = photo
        try page.$drawing.write(Page.Drawing(rawValue: Data([3])))
        context.insert(page)
        try await context.save()
        try FileManager.default.removeItem(at: photo)
        #expect(try context.fetch(Page.self, id: page.id)?.$scan.read() == Data([1, 2]))
        #expect(try context.fetch(Page.self, id: page.id)?.$drawing.read() == page.$drawing.read())
        #expect(context.fetch(Page.self, id: page.id)?.scan?.pathExtension == "jpg")

        // The app's file is gone, so the page keeps the one it has.
        context.insert(page)
        try await context.save()
        #expect(context.failures(of: Page.self) == [page.id: .missingFile])
        #expect(try context.fetch(Page.self, id: page.id)?.$scan.read() == Data([1, 2]))
    }

    /// What a server's own package does with an upload and a relationship, with no more than an app sees.
    @Test func aServerReadsUploads() {
        func request(for upload: Database.Upload) -> String {
            switch upload.change {
            case .insert(let json): "POST \(upload.type) \(json) \(upload.key)"
            case .update(let json, let tag): "PUT \(upload.type)/\(upload.id) \(json) \(tag)"
            case .delete(let tag): "DELETE \(upload.type)/\(upload.id) \(tag) \(upload.relationship?.property ?? "")"
            }
        }
        // Only the database makes an upload, so that this compiles is the test.
        _ = request(for:)
        let relationship: Database.Relationship = Database.Relationship(source: .init(type: "Errand", id: "E1"), property: "assignee", target: .init(type: "Person", id: "P1"))
        #expect(relationship.target.id == "P1")
    }
}
