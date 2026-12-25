import Foundation
@testable import Database
import Testing

extension Scenarios {
    /// Syncs that something happens to in the middle: the network fails, the app edits, other devices save, or many run at once.
    @Suite struct Interrupting {
        /// A long download is saved a page at a time, so when the network fails the next sync continues after the last page.
        @Test func aDownloadCutShortContinuesWhereItStopped() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer(pageSize: 2)
                let phone: TestDevice = try TestDevice(server)
                try phone.insert(Note(id: "mine", title: "Mine"))
                for index: Int in 1...5 { server.write(#"{"id":"n\#(index)","title":"\#(index)","body":"","likes":0}"#, id: "n\(index)") }
                server.whileFetching { throw TestServer.Offline() }
                await #expect(throws: TestServer.Offline.self) { try await phone.sync() }
                #expect(try phone.notes().map(\.id) == ["n1", "n2", "mine"])
                #expect(try await phone.session.token == TestServer.tag(2))
                #expect(server.saves == 0)
                try await phone.sync()
                #expect(try phone.notes().count == 6)
                #expect(try server.note("mine")?.title == "Mine")
            }
        }

        /// What the app saves while a sync sends goes in the same sync, over what was just sent.
        @Test func whatIsSavedDuringASyncGoesWithIt() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.insert(Note(id: "n2", title: "Deleted while sent"))
                try phone.edit(note: "n1") { $0.title = "First" }
                server.whileSending {
                    try phone.edit(note: "n1") { $0.title = "Second" }
                    try phone.delete(note: "n2")
                    try phone.insert(Note(id: "n3", title: "New"))
                }
                try await phone.sync()
                #expect(try server.note("n1")?.title == "Second")
                #expect(server.noteIDs == ["n1", "n3"])
                #expect(try phone.waiting().isEmpty)
                try await mac.sync()
                #expect(try mac.notes() == phone.notes())
            }
        }

        /// Another device saves between this one's download and its upload: the upload meets a conflict, and the same sync fetches,
        /// merges and sends again.
        @Test func aConflictIsMergedWithinOneSync() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                server.whileFetching { server.write(#"{"id":"n1","title":"Mac's title","body":"Body","likes":4}"#, id: "n1") }
                try await phone.sync()
                let merged: Note = Note(id: "n1", title: "Mac's title", body: "Body", likes: 5)
                #expect(server.log() == ["insert Note", "update Note", "update Note"])
                #expect(try server.note("n1") == merged)
                #expect(try phone.note("n1") == merged)
                #expect(try phone.waiting().isEmpty)
            }
        }

        /// The answers to a page are lost, the app quits, edits what it had sent, and another device builds on it. No like is
        /// lost or counted twice.
        @Test func answersLostWithTheAppCountOnce() async throws {
            try await Scenarios.play(iterations: 10) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    let mac: TestDevice = try TestDevice(server)
                    for id: String in ["n1", "n2"] { try phone.insert(Note(id: id, title: id, likes: 1)) }
                    server.whileSending { throw TestServer.Offline() }
                    await #expect(throws: TestServer.Offline.self) { try await phone.sync() }
                    try phone.relaunch()
                    try phone.register()
                    try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                    try await mac.sync()
                    for id: String in ["n1", "n2"] { try mac.edit(note: id) { $0.likes.rawValue += 1 } }
                    try await mac.sync()
                    try await phone.sync()
                    try await mac.sync()
                    #expect(try server.note("n1")?.likes.rawValue == 3)
                    #expect(try server.note("n2")?.likes.rawValue == 2)
                    #expect(try mac.notes() == phone.notes())
                }
            }
        }

        /// The answer to an edit of a book is lost, the book is given an author here and deleted elsewhere. Once the edit is answered the
        /// book is gone, and its new relationship, which no other device knew to delete, goes with it.
        @Test func aBookDeletedBeforeItsAnswerTakesItsRelationships() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Linking.pair()
                phone.app.insert(LinkedBook(id: "b1", title: "Emma, a novel"))
                try phone.save()
                server.whileSending { throw TestServer.Offline() }
                await #expect(throws: TestServer.Offline.self) { try await phone.sync() }
                try phone.link(book: "b1", to: "bob")
                try await mac.sync()
                mac.app.delete(LinkedBook.self, id: "b1")
                try mac.save()
                try await mac.sync()
                try await Linking.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] {
                    #expect(try device.app.fetch(LinkedBook.self, id: "b1") == nil)
                    #expect(try device.relationships().isEmpty)
                }
            }
        }

        /// The server loses all it had. Each device forgets its tags and gives back what it holds, edits not sent yet included.
        @Test func aServerThatLostItsDataIsFilledAgain() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Linking.pair()
                try mac.link(book: "b1", to: "bob")
                try phone.insert(Note(id: "n1", title: "Only on the phone"))
                server.with { $0 = TestServer.State() }
                for device: TestDevice in [phone, mac] { try await device.session.transaction { $0.removeTags() } }
                try await Linking.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] {
                    #expect(try device.author(ofBook: "b1") == "bob")
                    #expect(try device.note("n1")?.title == "Only on the phone")
                }
                #expect(server.live.count == 5)
            }
        }

        /// Four devices, on files, edit one note and sync all at once, each in a task of its own, so their saves conflict in every
        /// order. Every like counts once.
        @Test func devicesSyncingAtOnceCountEveryLike() async throws {
            try await Scenarios.play(iterations: 1) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let devices: [TestDevice] = try (0..<4).map { (index: Int) throws -> TestDevice in
                        try TestDevice(server, at: url.deletingLastPathComponent().appending(path: "\(index).sqlite"))
                    }
                    try devices[0].insert(Note(id: "n1", title: "Likes"))
                    for device: TestDevice in devices { try await device.sync() }
                    try await withThrowingTaskGroup(of: Void.self) { (group: inout ThrowingTaskGroup<Void, any Error>) async throws -> Void in
                        for (index, device): (Int, TestDevice) in devices.enumerated() {
                            group.addTask {
                                for step: Int in 0..<25 {
                                    try device.edit(note: "n1") { $0.likes.rawValue += 1 }
                                    try device.insert(Note(id: "\(index)-\(step)", title: "Made by \(index)"))
                                    try await device.sync()
                                }
                            }
                        }
                        try await group.waitForAll()
                    }
                    for _ in 0..<2 { for device: TestDevice in devices { try await device.sync() } }
                    #expect(try server.note("n1")?.likes.rawValue == 100)
                    #expect(server.noteIDs.count == 101)
                    for device: TestDevice in devices {
                        #expect(try device.notes() == devices[0].notes())
                        #expect(try device.waiting().isEmpty)
                    }
                }
            }
        }

        /// The app makes, edits and deletes notes without a pause while its own syncs run and another device's changes arrive.
        @Test func anAppThatNeverWaitsForItsSyncsLosesNothing() async throws {
            try await Scenarios.play(iterations: 1) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer(limit: 5, pageSize: 5)
                    let phone: TestDevice = try TestDevice(server, at: url)
                    let mac: TestDevice = try TestDevice(server, at: url.deletingLastPathComponent().appending(path: "Mac.sqlite"))
                    try await withThrowingTaskGroup(of: Void.self) { (group: inout ThrowingTaskGroup<Void, any Error>) async throws -> Void in
                        for (name, device): (String, TestDevice) in [("phone", phone), ("mac", mac)] {
                            group.addTask {
                                for index: Int in 0..<100 {
                                    try device.insert(Note(id: "\(name) \(index)", title: "Made"))
                                    try device.edit(note: "\(name) \(index - index % 5)") { $0.likes.rawValue += 1 }
                                    if index % 5 == 4 { try device.delete(note: "\(name) \(index)") }
                                    await Task.yield()
                                }
                            }
                            group.addTask { for _ in 0..<15 { try await device.sync() } }
                        }
                        try await group.waitForAll()
                    }
                    for device: TestDevice in [phone, mac, phone] { try await device.sync() }
                    #expect(server.noteIDs.count == 160)
                    #expect(try phone.notes() == mac.notes())
                    for name: String in ["phone", "mac"] { #expect(try server.note("\(name) 95")?.likes.rawValue == 5) }
                    #expect(try phone.waiting().isEmpty && mac.waiting().isEmpty)
                }
            }
        }
    }
}
