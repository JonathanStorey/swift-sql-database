import Foundation
@testable import Database
import Testing

extension Scenarios {
    /// A thousand notes at once, on files, as an app's first sync and first launch after a busy day are. Their
    /// benchmarks guard the costs that grow with the number of rows: a page of uploads and downloads, and a first page
    /// listed over merges that waited for the app to launch.
    @Suite struct AtVolume {
        static let count: Int = 1_000

        @Test func aThousandNotesReachASecondDeviceOnFiles() async throws {
            try await Scenarios.play(iterations: 3) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    let mac: TestDevice = try TestDevice(server, at: url.deletingLastPathComponent().appending(path: "Mac.sqlite"))
                    for index: Int in 0..<AtVolume.count {
                        phone.draft(Note(id: "n\(index)", title: "Note \(index)", body: "Written on the phone"))
                    }
                    try phone.save()
                    try await phone.sync()
                    try await mac.sync()
                    #expect(server.changes(since: 0).changes.count == AtVolume.count)
                    #expect(try phone.waiting().isEmpty)
                    #expect(try mac.notes().count == AtVolume.count)
                    #expect(try mac.note("n999") == Note(id: "n999", title: "Note 999", body: "Written on the phone"))
                }
            }
        }

        /// A thousand films with a shelf and two genres each, imported in one call: three thousand relationships.
        @Test func aThousandLinkedFilmsReachASecondDeviceOnFiles() async throws {
            try await Scenarios.play(iterations: 1) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    let mac: TestDevice = try TestDevice(server, at: url.deletingLastPathComponent().appending(path: "Mac.sqlite"))
                    let shelves: [LinkedShelf] = (0..<10).map { (index: Int) -> LinkedShelf in LinkedShelf(id: "s\(index)") }
                    let genres: [LinkedGenre] = (0..<20).map { (index: Int) -> LinkedGenre in LinkedGenre(id: "g\(index)") }
                    let films: [LinkedFilm] = (0..<AtVolume.count).map { (index: Int) -> LinkedFilm in LinkedFilm(id: "f\(index)") }
                    phone.app.insert(films)
                    for (index, film): (Int, LinkedFilm) in films.enumerated() {
                        try phone.app.insert(shelves[index % 10], into: film.shelf)
                        try phone.app.insert([genres[index % 20], genres[(index + 1) % 20]], into: film.genres)
                    }
                    try phone.save()
                    try await phone.sync()
                    try await mac.sync()
                    let (shelf, genre): (LinkedShelf, LinkedGenre) = (shelves[3], genres[7])
                    for device: TestDevice in [phone, mac] {
                        #expect(try device.app.fetchCount(LinkedFilm.self) == AtVolume.count)
                        #expect(try device.app.fetchCount(shelf.films) == 100)
                        #expect(try device.app.fetchCount(genre.films) == 100)
                        // Fifty films with the genre are not on the shelf.
                        #expect(try device.app.fetchCount(LinkedFilm.self, where: #Predicate { $0.shelf == shelf || $0.genres.contains(genre) }) == 200)
                        #expect(try device.relationships().count == 3 * AtVolume.count)
                    }
                }
            }
        }

        @Test func theFirstPageAfterAThousandWaitingMergesShowsThemMerged() async throws {
            try await Scenarios.play(iterations: 3) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    let mac: TestDevice = try TestDevice(server, at: url.deletingLastPathComponent().appending(path: "Mac.sqlite"))
                    for index: Int in 0..<AtVolume.count {
                        phone.draft(Note(id: "n\(index)", title: "Note \(index)"))
                    }
                    try phone.save()
                    try await phone.sync()
                    try await mac.sync()
                    // The phone edits every title and quits before it sends them.
                    for index: Int in 0..<AtVolume.count {
                        try phone.draftEdit(note: "n\(index)") { $0.title = "Phone's note \(index)" }
                    }
                    try phone.save()
                    try phone.relaunch()
                    // The mac edits every body, and the phone downloads them before the app uses Note, so every
                    // merge waits.
                    for index: Int in 0..<AtVolume.count {
                        try mac.draftEdit(note: "n\(index)") { $0.body = "Mac's body" }
                    }
                    try mac.save()
                    try await mac.sync()
                    try await phone.pull()
                    #expect(try phone.row("n0")?.needsMerge == true)

                    // The first page settles the waiting merges in memory, and writes none.
                    let page: [Note] = try phone.notes(limit: 50)
                    #expect(page.count == 50)
                    #expect(page.allSatisfy { (note: Note) -> Bool in note.title.hasPrefix("Phone's note") && note.body == "Mac's body" })
                    #expect(try phone.row("n0")?.needsMerge == true)
                    // Registering settles them on disk, and the next sync sends each merge once.
                    try phone.register()
                    try await phone.sync()
                    try await mac.sync()
                    #expect(try mac.note("n999") == Note(id: "n999", title: "Phone's note 999", body: "Mac's body"))
                    #expect(try phone.waiting().isEmpty)
                }
            }
        }
    }
}
