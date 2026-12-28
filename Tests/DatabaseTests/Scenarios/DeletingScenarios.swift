import Foundation
@testable import Database
import Testing

extension Scenarios {
    /// Deletions, and deletions meeting edits.
    @Suite struct Deleting {
        @Test func aDeletionReachesTheOtherDevice() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.delete(note: "n1")
                try await phone.sync()
                // The confirmed deletion leaves nothing behind.
                #expect(try phone.row("n1") == nil)
                #expect(server.json("n1") == nil)
                try await mac.sync()
                #expect(try mac.note("n1") == nil)
                #expect(try mac.row("n1") == nil)
            }
        }

        @Test func bothDevicesDeletingTheSameNoteSendOneDeletion() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                let before: Int = server.saves
                try phone.delete(note: "n1")
                try mac.delete(note: "n1")
                try await phone.sync()
                try await mac.sync()
                #expect(server.saves == before + 1)
                #expect(try mac.row("n1") == nil)
                #expect(try mac.waiting().isEmpty)
            }
        }

        @Test func anEditAgainstADeletionThatSyncedFirstWaitsForTheAppToRestoreIt() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.delete(note: "n1")
                try await phone.sync()
                try mac.edit(note: "n1") { $0.title = "Mac" }
                try await mac.sync()
                // The edit is kept and still reads, but waits: the row says why, and nothing is sent.
                #expect(try mac.note("n1")?.title == "Mac")
                #expect(try mac.row("n1")?.failure == .deletedOnServer)
                #expect(try mac.waiting().isEmpty)
                #expect(server.json("n1") == nil)

                // The app restores it by saving it again, unchanged: it goes back as a new record.
                try mac.insert(try #require(try mac.note("n1")))
                #expect(try mac.row("n1")?.failure == nil)
                try await mac.sync()
                try await phone.sync()
                #expect(try server.note("n1")?.title == "Mac")
                #expect(try phone.note("n1")?.title == "Mac")
            }
        }

        @Test func anEditAgainstADeletionThatSyncedFirstCanBeLetGo() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.delete(note: "n1")
                try await phone.sync()
                try mac.edit(note: "n1") { $0.title = "Mac" }
                try await mac.sync()
                // The app agrees with the deletion: deleting its edit leaves nothing to send.
                try mac.delete(note: "n1")
                try await mac.sync()
                #expect(try mac.note("n1") == nil)
                #expect(try mac.waiting().isEmpty)
                #expect(server.json("n1") == nil)
            }
        }

        /// A deletion stays one, whatever another device did meanwhile, whether or not this one has used the type since it launched.
        @Test(arguments: [true, false]) func aDeletionAgainstAnEditThatSyncedFirstWins(isRelaunched: Bool) async throws {
            try await Scenarios.play(variant: "\(isRelaunched)") {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try mac.edit(note: "n1") { $0.title = "Mac" }
                try await mac.sync()
                try phone.delete(note: "n1")
                if isRelaunched { try phone.relaunch() }
                try await phone.sync()
                #expect(try phone.row("n1") == nil)
                #expect(server.json("n1") == nil)
                try await mac.sync()
                #expect(try mac.note("n1") == nil)
                #expect(try mac.waiting().isEmpty)
            }
        }

        @Test func aNoteDeletedAndCreatedAgainReachesTheOtherDevice() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.delete(note: "n1")
                try await phone.sync()
                try phone.insert(Note(id: "n1", title: "Again"))
                try await phone.sync()
                try await mac.sync()
                #expect(try server.note("n1")?.title == "Again")
                #expect(try mac.note("n1")?.title == "Again")
                #expect(try mac.waiting().isEmpty)
            }
        }

        @Test func aNoteCreatedAndDeletedElsewhereBeforeThisDeviceSyncedNeverAppears() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                server.write(#"{"id":"n1","title":"Brief","body":"","likes":0}"#, id: "n1")
                server.write(nil, id: "n1")
                let phone: TestDevice = try TestDevice(server)
                try await phone.sync()
                #expect(try phone.rows().isEmpty)
            }
        }
    }
}
