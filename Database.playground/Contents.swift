/*:
 # A tour of Database

 Every step uses the database as an app does, says what it does in the console, checks the result and prints how long it took.

 1. Open the package in Xcode 26 or later, by its `Package.swift`, so that this playground is in the same workspace.
 2. Choose the scheme `swift-sql-database` and **My Mac**, and build once with ⌘B.
 3. Show the console with ⇧⌘Y, and run the playground with the play button on its last line.

 The times are of a debug build that a playground watches line by line, so compare them with one another. Those of the package's
 benchmarks are of a release build.
 */
import Database
import Foundation
import Synchronization
import Versioning

//: ## What is stored
//: Any `Codable` and `Identifiable` type, as it is.

struct Author: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var name: String
    @References(deleteRule: .cascade) var books: [Book]
}

struct Book: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var title: String
    var pages: Int = 100
    @Reference(from: \Author.books) var author: Author?
    @References(deleteRule: .deleteOrphans) var tags: [Tag]
}

struct Tag: Codable, Equatable, Identifiable {
    var id: String
}

/// A page with files beside it: a photo, and a drawing that two people can add to.
struct Page: Codable, Identifiable {
    var id: String
    var title: String = ""
    var likes: Likes = Likes(rawValue: 0)
    @Asset var photo: Data? = nil
    @Asset var drawing: Drawing? = nil
}

/// A count that adds up what each device added.
struct Likes: RawRepresentable, Codable, Equatable, Mergeable {
    var rawValue: Int

    func merging(with theirs: Likes, from base: Likes) throws(MergeConflict) -> Likes {
        Likes(rawValue: rawValue + theirs.rawValue - base.rawValue)
    }
}

/// Strokes, one byte each here, that merge by keeping what each device added.
struct Drawing: RawRepresentable, Equatable, Mergeable {
    var rawValue: Data

    func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing {
        Drawing(rawValue: rawValue + theirs.rawValue.dropFirst(base.rawValue.count))
    }
}

//: ## A server
//: Kept in memory, it does what a service on a network would: it keeps records and files, and refuses a change made from an old version.

final class MemoryServer: SyncableServer {
    struct Record {
        var json: String?
        var version: Int
    }

    struct State {
        /// The records, by type and id, in the order they last changed.
        var records: [(key: Database.Relationship.End, record: Record)] = []
        var files: [String: URL] = [:]
        var version: Int = 0
        var isOffline: Bool = false
        /// The title of a page it does not accept.
        var refused: String?
    }

    struct Offline: Error {}

    let state: Mutex<State> = Mutex(State())
    let folder: URL

    init(folder: URL) { self.folder = folder }

    private static func tag(_ version: Int) -> Data { Data(String(version).utf8) }
    private static func version(_ tag: Data?) -> Int { tag.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0 }

    /// The names of the files in `json`, by property.
    private static func files(in json: String) -> [String: String] {
        let fields: [String: Any] = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        return fields.compactMapValues { (value: Any) -> String? in (value as? String).flatMap { $0.hasSuffix(".asset") ? $0 : nil } }
    }

    func fetchChanges(_ session: Database.Session) async throws {
        let start: Int = Self.version(try await session.token)
        let page: (records: [(key: Database.Relationship.End, record: Record)], files: [String: URL], version: Int) = try state.withLock { (state: inout State) in
            if state.isOffline { throw Offline() }
            return (records: state.records.filter { $0.record.version > start }, files: state.files, version: state.version)
        }
        try await session.transaction { (batch: inout Database.Batch) throws -> Void in
            for (key, record) in page.records {
                if let json: String = record.json {
                    let files: [String: URL] = Self.files(in: json).compactMapValues { (name: String) -> URL? in page.files[name] }
                    batch.insert(json: json, type: key.type, id: key.id, tag: Self.tag(record.version), assets: files)
                } else {
                    batch.delete(type: key.type, id: key.id, tag: Self.tag(record.version))
                }
            }
            batch.insert(token: Self.tag(page.version))
        }
    }

    func sendChanges(_ session: Database.Session) async throws {
        for upload: Database.Upload in try await session.uploads(limit: 100) {
            let answer: Database.Upload.Answer = try save(upload)
            try await session.transaction { (batch: inout Database.Batch) throws -> Void in batch.insert(answer, for: upload) }
        }
    }

    private func save(_ upload: Database.Upload) throws -> Database.Upload.Answer {
        try state.withLock { (state: inout State) throws -> Database.Upload.Answer in
            if state.isOffline { throw Offline() }
            let key: Database.Relationship.End = Database.Relationship.End(type: upload.type, id: upload.id)
            let index: Int? = state.records.firstIndex { $0.key == key }
            let live: Record? = index.flatMap { state.records[$0].record.json == nil ? nil : state.records[$0].record }
            let (json, tag): (String?, Data?) = switch upload.change {
            case .insert(let json): (json, nil)
            case .update(let json, let tag): (json, tag)
            case .delete(let tag): (nil, tag)
            }
            guard tag == live.map({ Self.tag($0.version) }) else { return .conflict }
            if let refused: String = state.refused, json?.contains(refused) == true { return .recordTooLarge }
            for (property, file): (String, URL) in upload.assets {
                guard let name: String = json.flatMap({ Self.files(in: $0)[property] }), state.files[name] == nil else { continue }
                let copy: URL = folder.appending(path: UUID().uuidString)
                try FileManager.default.copyItem(at: file, to: copy)
                state.files[name] = copy
            }
            state.version += 1
            if let index { state.records.remove(at: index) }
            state.records.append((key: key, record: Record(json: json, version: state.version)))
            return .saved(tag: Self.tag(state.version))
        }
    }
}

//: ## Messages

let clock: ContinuousClock = ContinuousClock()
let started: ContinuousClock.Instant = clock.now
var chapterStart: ContinuousClock.Instant = clock.now
var chapters: [(title: String, time: Duration)] = []
var checks: (passed: Int, failed: [String]) = (passed: 0, failed: [])

func text(_ duration: Duration) -> String {
    duration.formatted(.units(allowed: [.seconds, .milliseconds, .microseconds], width: .narrow, maximumUnitCount: 1, fractionalPart: .show(length: 1)))
}

@MainActor func endChapter() {
    guard !chapters.isEmpty else { return }
    chapters[chapters.count - 1].time = clock.now - chapterStart
}

@MainActor func chapter(_ title: String) {
    endChapter()
    chapters.append((title: title, time: .zero))
    chapterStart = clock.now
    print("\n━━ \(chapters.count). \(title)")
}

/// Says what `body` does and how long it took.
@MainActor @discardableResult func step<Result>(_ message: String, _ body: () throws -> Result) rethrows -> Result {
    let start: ContinuousClock.Instant = clock.now
    let result: Result = try body()
    print("   \(message)  [\(text(clock.now - start))]")
    return result
}

/// Syncs `database`, and says how long it took.
@MainActor func sync(_ database: Database, _ name: String) async throws {
    let start: ContinuousClock.Instant = clock.now
    try await database.sync()
    print("   \(name) syncs  [\(text(clock.now - start))]")
}

@MainActor func check(_ isRight: Bool, _ message: String) {
    print(isRight ? "   ✅ \(message)" : "   ❌ \(message)")
    if isRight { checks.passed += 1 } else { checks.failed.append(message) }
}

let folder: URL = URL.temporaryDirectory.appending(path: "Database tour \(UUID().uuidString)", directoryHint: .isDirectory)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

//: ## 1. Opening

chapter("Opening a database")
let url: URL = folder.appending(path: "Library.db")
var library: Database = try step("Open a new file, Library.db") { try Database(at: url) }
check(library.isOpen, "The database is open")
try step("Register the types, which is optional, so that waiting changes merge at launch") { try library.register(Author.self, Book.self, Tag.self) }

//: ## 2. Saving

chapter("Inserting, saving and reading")
var context: Database.Context = library.mainContext
var emma: Book = Book(title: "Emma", pages: 474)
step("Insert Emma, as a draft") { context.insert(emma) }
check(context.hasChanges, "The context has a change to save")
check(try context.fetch(Book.self, id: emma.id) == emma, "The context reads its own draft")
check(try Database.Context(library).fetch(Book.self, id: emma.id) == nil, "Another context does not see it yet")
try step("Save") { try context.save() }
check(!context.hasChanges, "Nothing is left to save")
check(try Database.Context(library).fetch(Book.self, id: emma.id) == emma, "Every context sees it now")

emma.pages = 512
step("Insert Emma again, with 512 pages, which replaces it") { context.insert(emma) }
try step("Save") { try context.save() }
check(try context.fetch(Book.self, id: emma.id)?.pages == 512, "The edit is saved")

step("Delete Emma, then change our mind with rollback()") {
    context.delete(Book.self, id: emma.id)
    context.rollback()
}
check(try context.fetch(Book.self, id: emma.id) != nil, "Emma is still there")

//: ## 3. Finding

chapter("Predicates, sorting and counting, among 2,000 books")
let shelf: [Book] = (0..<2_000).map { (number: Int) -> Book in Book(title: "Book \(number)", pages: number) }
step("Insert 2,000 books in one call") { context.insert(shelf) }
try step("Save them in one transaction") { try context.save() }
let long: [Book] = try step("Fetch the 10 longest, sorted") {
    try context.fetch(Book.self, where: #Predicate { $0.pages > 1_000 }, sortedBy: [SortDescriptor(\.pages, order: .reverse)], limit: 10)
}
check(long.map(\.pages) == Array((1_990..<2_000).reversed()), "They are the 10 longest, in order")
try step("The same again, which asks for an index") {
    _ = try context.fetch(Book.self, where: #Predicate { $0.pages > 1_000 }, sortedBy: [SortDescriptor(\.pages, order: .reverse)], limit: 10)
}
try step("Save, which builds the index") {
    context.insert(Book(title: "One more", pages: 0))
    try context.save()
}
try step("The same through the index") {
    _ = try context.fetch(Book.self, where: #Predicate { $0.pages > 1_000 }, sortedBy: [SortDescriptor(\.pages, order: .reverse)], limit: 10)
}
let count: Int = try step("Count the books whose title has \"99\"") { try context.fetchCount(Book.self, where: #Predicate { $0.title.contains("99") }) }
check(count == shelf.filter { $0.title.contains("99") }.count, "Swift counts the same, \(count)")

//: ## 4. Relationships

chapter("Relationships")
let jane: Author = Author(name: "Jane")
let fiction: Tag = Tag(id: "fiction")
let classic: Tag = Tag(id: "classic")
try step("Give Emma an author and two tags") {
    context.insert(jane)
    try context.insert(jane, into: emma.author)
    try context.insert(fiction, into: emma.tags)
    try context.insert(classic, into: emma.tags)
    try context.save()
}
check(try context.fetch(emma.author)?.name == "Jane", "Emma's author is Jane")
check(try context.fetch(emma.tags).map(\.id) == ["fiction", "classic"], "Its tags are in the order they were added")
check(try context.fetch(jane.books).map(\.title) == ["Emma"], "Jane's books are the same relationship from the other side")
check(try context.fetchCount(emma.tags) == 2, "Counting them decodes none")
let byJane: [Book] = try step("Find books by the author's name") { try context.fetch(Book.self, where: #Predicate { $0.author?.name == "Jane" }) }
check(byJane.map(\.title) == ["Emma"], "It finds Emma")
let tagged: [Book] = try step("Find books with a tag") { try context.fetch(Book.self, where: #Predicate { $0.tags.contains(fiction) }) }
check(tagged.map(\.title) == ["Emma"], "It finds Emma")
let authors: [Book.ID: Author] = try step("Fetch the authors of many books together") { try context.fetch(\.author, of: [emma] + long) }
check(authors.count == 1, "Only one of the 11 has an author")

//: ## 5. Delete rules

chapter("Delete rules")
try step("Tag another book \"classic\"") {
    try context.insert(classic, into: long[0].tags)
    try context.save()
}
try step("Delete Jane, whose books go with her: .cascade") {
    context.delete(Author.self, id: jane.id)
    try context.save()
}
check(try context.fetch(Book.self, id: emma.id) == nil, "Emma went with Jane")
check(try context.fetch(Tag.self, id: "fiction") == nil, "The tag that only Emma had went too: .deleteOrphans")
check(try context.fetch(Tag.self, id: "classic") != nil, "The tag that another book has stays")

//: ## 6. Files

chapter("Files beside a value, with @Asset")
let photo: URL = folder.appending(path: "photo.jpg")
try Data("a photo".utf8).write(to: photo)
var page: Page = Page(id: "cover", title: "Cover", drawing: Drawing(rawValue: Data([1, 2])))
page.$photo = photo
try step("Save a page with a photo and a drawing") {
    context.insert(page)
    try context.save()
}
try FileManager.default.removeItem(at: photo)
let saved: Page? = try context.fetch(Page.self, id: "cover")
check(saved?.photo == Data("a photo".utf8), "The database has its own copy of the photo")
check(saved?.drawing?.rawValue == Data([1, 2]), "The drawing reads as its own type")
print("   The file: \(saved?.$photo?.lastPathComponent ?? "none")")
check(try context.fetch(Page.self, where: #Predicate { $0.$photo != nil }).count == 1, "A predicate finds the pages with a photo")

page.title = "Front cover"
try step("Save it again with a photo that is gone") {
    context.insert(page)
    try context.save()
}
check(try context.failure(of: Page.self, id: "cover") == .missingFile, "The page says missingFile, and the save did not throw")
check(try context.fetch(Page.self, id: "cover")?.title == "Front cover", "The new title is saved")
check(try context.fetch(Page.self, id: "cover")?.photo == Data("a photo".utf8), "The photo it had stays")
try step("Save it with another photo") {
    page.photo = Data("another photo".utf8)
    context.insert(page)
    try context.save()
}
check(try context.failures(of: Page.self).isEmpty, "The failure is gone")

//: ## 7. Two contexts

chapter("Two contexts that edit one value")
var book: Book = Book(title: "Persuasion", pages: 200)
context.insert(book)
try context.save()
let other: Database.Context = Database.Context(library)
try step("One changes the title, the other the pages") {
    var copy: Book = try other.fetch(Book.self, id: book.id)!
    copy.pages = 249
    other.insert(copy)
    book.title = "Persuasion, a novel"
    context.insert(book)
    try other.save()
    try context.save()
}
let merged: Book? = try context.fetch(Book.self, id: book.id)
check(merged?.title == "Persuasion, a novel" && merged?.pages == 249, "Both changes are there")
step("One deletes it while the other edits it") {
    other.delete(Book.self, id: book.id)
    book.pages = 300
    context.insert(book)
}
try context.save()
do {
    try other.save()
    check(false, "The deletion should not have been saved")
} catch let failure as Database.Failure {
    check(failure == .localMergeConflict, "The deletion throws \(failure.rawValue), so that no edit is lost")
    other.rollback()
}

//: ## 8. Launching again

chapter("Closing and opening the file again")
let before: Int = try context.fetchCount(Book.self)
try step("Close") { try library.close() }
check(!library.isOpen, "The database is closed")
library = try step("Open the same file") { try Database(at: url) }
context = library.mainContext
check(try context.fetchCount(Book.self) == before, "All \(before) books are there")
check(try context.fetch(Page.self, id: "cover")?.photo == Data("another photo".utf8), "So is the photo")

//: ## 9. Syncing

chapter("Syncing two devices through a server")
let server: MemoryServer = MemoryServer(folder: folder)
let phone: Database = try Database(server: server)
let mac: Database = try Database(server: server)
for device: Database in [phone, mac] { try device.register(Author.self, Book.self, Tag.self, Page.self) }

/// Changes the page on `device`, as its app would.
@MainActor func edit(_ device: Database, _ change: (inout Page) -> Void) throws {
    var page: Page = try device.mainContext.fetch(Page.self, id: "plan")!
    change(&page)
    device.mainContext.insert(page)
    try device.mainContext.save()
}
@MainActor func plan(_ device: Database) throws -> Page? { try device.mainContext.fetch(Page.self, id: "plan") }

try step("The phone saves a page with a drawing, and a book with an author") {
    phone.mainContext.insert(Page(id: "plan", title: "Plan", drawing: Drawing(rawValue: Data([1]))))
    let book: Book = Book(title: "Middlemarch")
    phone.mainContext.insert(book)
    try phone.mainContext.insert(Author(name: "George"), into: book.author)
    try phone.mainContext.save()
}
try await sync(phone, "The phone")
try await sync(mac, "The Mac")
check(try plan(mac)?.title == "Plan", "The page is on the Mac")
check(try plan(mac)?.drawing?.rawValue == Data([1]), "So is its file")
let arrived: Book? = try mac.mainContext.fetch(Book.self).first
check(try arrived.flatMap { (book: Book) throws -> Author? in try mac.mainContext.fetch(book.author) }?.name == "George", "So are the book and its author")

try step("Both edit the page while apart: a title, likes and strokes") {
    try edit(phone) { (page: inout Page) -> Void in
        page.title = "The plan"
        page.likes.rawValue += 1
        page.drawing = Drawing(rawValue: Data([1, 2]))
    }
    try edit(mac) { (page: inout Page) -> Void in
        page.likes.rawValue += 2
        page.drawing = Drawing(rawValue: Data([1, 3]))
    }
}
try await sync(phone, "The phone")
try await sync(mac, "The Mac")
try await sync(phone, "The phone")
for (name, device): (String, Database) in [("phone", phone), ("Mac", mac)] {
    let page: Page? = try plan(device)
    check(page?.title == "The plan" && page?.likes.rawValue == 3, "The \(name) has the title, and 3 likes")
    check(page?.drawing?.rawValue == Data([1, 3, 2]), "The \(name) has every stroke")
}

chapter("When syncing goes wrong")
server.state.withLock { $0.isOffline = true }
try edit(phone) { $0.title = "Made offline" }
do {
    try await phone.sync()
    check(false, "The sync should have thrown")
} catch is MemoryServer.Offline {
    check(true, "A sync with no network throws the server's own error")
}
server.state.withLock { $0.isOffline = false }
try await sync(phone, "Back online, the phone")
try await sync(mac, "The Mac")
check(try plan(mac)?.title == "Made offline", "Nothing was lost")

server.state.withLock { $0.refused = "Far too long" }
try edit(phone) { $0.title = "Far too long" }
try await sync(phone, "The phone, with a page the server refuses,")
check(try phone.mainContext.failure(of: Page.self, id: "plan") == .recordTooLarge, "The page says recordTooLarge, and the sync did not throw")
try edit(phone) { $0.title = "Short" }
try await sync(phone, "The phone, with a shorter title,")
check(try phone.mainContext.failures(of: Page.self).isEmpty, "The server took it")

try step("The phone deletes the page while the Mac edits it") {
    phone.mainContext.delete(Page.self, id: "plan")
    try phone.mainContext.save()
    try edit(mac) { $0.title = "Still needed" }
}
try await sync(phone, "The phone")
try await sync(mac, "The Mac")
check(try mac.mainContext.failure(of: Page.self, id: "plan") == .deletedOnServer, "The Mac's page says deletedOnServer, and waits for the app to choose")
try step("The Mac's app keeps it, by saving it again") { try edit(mac) { $0.title = "Still needed" } }
try await sync(mac, "The Mac")
try await sync(phone, "The phone")
check(try plan(phone)?.title == "Still needed", "The page is back on the phone")

//: ## The end

endChapter()
for database: Database in [library, phone, mac] { try database.close() }
try FileManager.default.removeItem(at: folder)
print("\n━━ Times")
for (title, time): (String, Duration) in chapters { print("   \(text(time).padding(toLength: 10, withPad: " ", startingAt: 0)) \(title)") }
print("\n\(checks.failed.isEmpty ? "✅ All \(checks.passed) checks passed" : "❌ \(checks.failed.count) of \(checks.passed + checks.failed.count) checks failed: \(checks.failed)") in \(text(clock.now - started))")
