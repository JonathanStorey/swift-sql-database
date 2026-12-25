#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning

/// A chore, a second type syncing beside ``Note``: its own table on every device and its own records on the server.
struct Chore: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var task: String
    var done: Bool = false
}

extension Scenarios {
    /// Lists, as an app shows them: drafts and the last sync together, sorted and limited, and a second type beside
    /// notes.
    @Suite struct Listing {
        /// How many indexes list fetches built on the notes' table of `device`.
        static func indexes(_ device: TestDevice) -> Int {
            device.database.connection.withLock { (connection: inout Database.Connection) -> Int in
                var statement: OpaquePointer? = nil
                let sql: String = "SELECT count(*) FROM main.sqlite_schema WHERE type = 'index' AND name LIKE '\(TestServer.table)(%'"
                guard sqlite3_prepare_v2(connection.handle, sql, -1, &statement, nil) == SQLITE_OK else { return -1 }
                defer { sqlite3_finalize(statement) }
                guard sqlite3_step(statement) == SQLITE_ROW else { return -1 }
                return Int(sqlite3_column_int64(statement, 0))
            }
        }

        @Test func aListShowsDraftsOverTheLatestSync() async throws {
            try await Scenarios.play {
                let (_, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.insert(Note(id: "n2", title: "Apples"))
                try phone.insert(Note(id: "n3", title: "Cherries"))
                try await phone.sync()
                try await mac.sync()
                // Drafts list in their place: an edit moves a note, and a new one joins.
                try phone.draftEdit(note: "n3") { $0.title = "Bananas" }
                phone.draft(Note(id: "n4", title: "Dates"))
                #expect(try phone.notes().map(\.title) == ["Apples", "Bananas", "Dates", "Title"])
                // The mac retitles one note and deletes another, and the pull lands under the drafts.
                try mac.edit(note: "n1") { $0.title = "Avocados" }
                try mac.delete(note: "n2")
                try await mac.sync()
                try await phone.pull()
                #expect(try phone.notes().map(\.title) == ["Avocados", "Bananas", "Dates"])
                #expect(try phone.notes(limit: 2).map(\.title) == ["Avocados", "Bananas"])
                #expect(try phone.app.fetchCount(Note.self) == 3)
                // Saved and synced, the mac lists the same.
                try phone.save()
                #expect(try phone.drafts().isEmpty)
                #expect(try phone.notes().map(\.title) == ["Avocados", "Bananas", "Dates"])
                try await phone.sync()
                try await mac.sync()
                #expect(try mac.notes() == phone.notes())
            }
        }

        @Test func aListShownTwiceReadsThroughAnIndexAfterTheNextSave() async throws {
            try await Scenarios.play(iterations: 10) {
                let phone: TestDevice = try TestDevice(TestServer())
                // Titles of two digits, so their text order is their number's: n49 is titled 50, first by title.
                for index: Int in 0..<50 { try phone.insert(Note(id: "n\(index)", title: "Title \(99 - index)")) }
                let first: [Note] = try phone.notes(limit: 10)
                #expect(first.map(\.id) == (40..<50).reversed().map { (index: Int) -> String in "n\(index)" })
                #expect(Listing.indexes(phone) == 0)
                // The second list asks for an index, and the next save builds it: a list never waits on a build.
                #expect(try phone.notes(limit: 10) == first)
                #expect(Listing.indexes(phone) == 0)
                try phone.edit(note: "n0") { $0.body = "Saved" }
                #expect(Listing.indexes(phone) == 1)
                // Read through the index, a draft over it still moves its note: n49, titled last, leaves the page.
                try phone.draftEdit(note: "n49") { $0.title = "Title 99" }
                #expect(try phone.notes(limit: 10).map(\.id) == (39..<49).reversed().map { (index: Int) -> String in "n\(index)" })
                #expect(Listing.indexes(phone) == 1)
            }
        }

        /// An app imports many notes together while offline, some of them saved before and changed elsewhere meanwhile.
        @Test func notesImportedTogetherMergeWithChangesElsewhere() async throws {
            try await Scenarios.play(iterations: 10) {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                let mac: TestDevice = try TestDevice(server)
                phone.app.insert((0..<20).map { (index: Int) -> Note in Note(id: "n\(index)", title: "Old") })
                try phone.save()
                try await phone.sync()
                try await mac.sync()
                // The mac writes to ten and deletes one, and the phone imports ten of the old and twenty new.
                mac.app.insert((0..<10).map { (index: Int) -> Note in Note(id: "n\(index)", title: "Old", body: "Mac's", likes: 1) })
                try mac.save()
                try mac.delete(note: "n15")
                try await mac.sync()
                phone.app.insert((5..<15).map { (index: Int) -> Note in Note(id: "n\(index)", title: "Imported", likes: 1) } + (20..<40).map { (index: Int) -> Note in Note(id: "n\(index)", title: "Imported") })
                #expect(try phone.app.fetchCount(Note.self) == 40)
                try phone.save()
                for _ in 0..<2 { for device: TestDevice in [phone, mac] { try await device.sync() } }
                let title: String = "Imported"
                for device: TestDevice in [phone, mac] {
                    #expect(try device.app.fetchCount(Note.self) == 39)
                    #expect(try device.app.fetchCount(Note.self, where: #Predicate { $0.title == title }) == 30)
                    #expect(try device.app.fetchCount(Note.self, where: #Predicate { $0.title == title || $0.body != "" }) == 35)
                    #expect(try device.note("n7") == Note(id: "n7", title: "Imported", body: "Mac's", likes: 2))
                    #expect(try device.waiting().isEmpty)
                }
                #expect(try phone.notes() == mac.notes())
            }
        }

        /// While three devices import, edit, delete, save, sync and relaunch at random, every list, page and count is what Swift
        /// selects from the notes fetched one at a time, whatever is drafted, waits to merge, or has an index.
        @Test(arguments: 1...12 as ClosedRange<UInt64>) func everyListAndCountIsWhatSwiftSelects(seed: UInt64) async throws {
            try await Scenarios.play(variant: "seed \(seed)", iterations: 2) {
                var random: SeededGenerator = SeededGenerator(state: seed)
                let server: TestServer = TestServer()
                let devices: [TestDevice] = try (0..<3).map { (_: Int) throws -> TestDevice in try TestDevice(server) }
                let ids: [String] = (0..<8).map { (index: Int) -> String in "n\(index)" }
                let (red, blue): (String, String) = ("Red", "Blue")
                let predicates: [Predicate<Note>?] = [
                    nil,
                    #Predicate { $0.title == red },
                    #Predicate { $0.title != red },
                    #Predicate { $0.likes.rawValue > 2 },
                    #Predicate { $0.title == red || $0.likes.rawValue > 2 },
                    #Predicate { $0.title != red || $0.body == blue },
                    #Predicate { $0.body == blue && ($0.title == red || $0.likes.rawValue < 2) },
                    #Predicate { !($0.title == red || $0.body == blue) },
                    #Predicate { ($0.likes.rawValue == 2 && ($0.title == red || $0.body == blue)) || $0.title != red },
                    #Predicate { $0.title.contains("e") || $0.id == "n1" },
                ]
                let sort: [SortDescriptor<Note>] = [SortDescriptor(\.likes.rawValue, order: .reverse), SortDescriptor(\.id)]
                for _ in 0..<80 {
                    let device: TestDevice = devices.randomElement(using: &random)!
                    func note() -> Note {
                        Note(id: ids.randomElement(using: &random)!, title: [red, blue, "Green"].randomElement(using: &random)!, body: ["", blue].randomElement(using: &random)!, likes: Int.random(in: 0..<5, using: &random))
                    }
                    switch Int.random(in: 0..<12, using: &random) {
                    case 0, 1: device.app.insert((0..<4).map { (_: Int) -> Note in note() })
                    case 2, 3: device.draft(note())
                    case 4, 5: device.draftDeletion(of: ids.randomElement(using: &random)!)
                    case 6: try await device.pull()
                    case 7: try device.relaunch()
                    default: try await device.sync()
                    }
                    if Bool.random(using: &random) {
                        // A deletion of a note edited elsewhere is let go.
                        do { try device.save() } catch Database.Failure.localMergeConflict { device.app.rollback() }
                    }

                    let shown: [Note] = try ids.compactMap { (id: String) throws -> Note? in try device.note(id) }
                    for predicate: Predicate<Note>? in predicates {
                        let expected: [Note] = try shown.filter { (note: Note) throws -> Bool in try predicate?.evaluate(note) ?? true }.sorted(using: sort)
                        let context: Comment = "\(predicate.map { "\($0)" } ?? "every note")"
                        #expect(try device.app.fetchCount(Note.self, where: predicate) == expected.count, context)
                        #expect(try device.app.fetch(Note.self, where: predicate).sorted(using: sort) == expected, context)
                        #expect(try device.app.fetch(Note.self, where: predicate, sortedBy: sort, limit: 3) == Array(expected.prefix(3)), context)
                    }
                }
                // A relaunch forgot the type, so what waits to merge does until an app registers it, as at launch.
                for device: TestDevice in devices {
                    device.app.rollback()
                    try device.register()
                }
                for _ in 0..<8 { for device: TestDevice in devices { try await device.sync(); try device.resolve() } }
                for _ in 0..<3 { for device: TestDevice in devices { try await device.sync() } }
                for device: TestDevice in devices {
                    #expect(try device.notes() == devices[0].notes())
                    #expect(try device.waiting().isEmpty)
                }
            }
        }

        @Test func aSecondTypeSyncsBesideNotes() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                let chores: String = Database.tableName(for: Chore.self)
                phone.app.insert(Chore(id: "c1", task: "Sweep"))
                phone.app.insert(Chore(id: "c2", task: "Dust"))
                // The edit's save saves the chores with it, in one transaction.
                try phone.edit(note: "n1") { $0.title = "With chores" }
                #expect(Set(try phone.waiting().map(\.type)) == [TestServer.table, chores])
                try await phone.sync()
                try await mac.sync()
                #expect(server.json("c1", type: chores) != nil)
                #expect(try mac.app.fetch(Chore.self, id: "c1") == Chore(id: "c1", task: "Sweep"))
                #expect(try mac.note("n1")?.title == "With chores")
                // The mac checks one off, and the phone lists what is left.
                mac.app.insert(Chore(id: "c1", task: "Sweep", done: true))
                try mac.save()
                try await mac.sync()
                try await phone.sync()
                let left: [Chore] = try phone.app.fetch(Chore.self, where: #Predicate<Chore> { $0.done == false })
                #expect(left == [Chore(id: "c2", task: "Dust")])
                #expect(try phone.app.fetchCount(Chore.self) == 2)
                #expect(try phone.waiting().isEmpty)
                #expect(try mac.waiting().isEmpty)
            }
        }
    }
}
