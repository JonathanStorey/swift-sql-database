import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning

extension Scenarios {
    /// Files of `@Asset` properties that travel through a server: sent once, merged, late, lost, and replaced in the middle of a sync.
    @Suite struct AssetServing {
        private struct Page: Codable, Identifiable {
            var id: String = "p1"
            var title: String = ""
            @Asset<Data> var scan: URL?
            @Asset<Drawing> var drawing: URL?

            init(id: String = "p1", title: String = "", scan: Data? = nil, drawing: Drawing? = nil) throws {
                self.id = id
                self.title = title
                if let scan { try $scan.write(scan) }
                if let drawing { try $drawing.write(drawing) }
            }
        }

        /// A page whose drawing is a set of strokes, so that merges in any order come to the same.
        private struct Sketch: Codable, Identifiable {
            struct Strokes: RawRepresentable, Codable, Mergeable {
                var rawValue: Data

                func merging(with theirs: Strokes) throws(MergeConflict) -> Strokes {
                    Strokes(rawValue: Data(Set(rawValue).union(theirs.rawValue).sorted()))
                }

                func merging(with theirs: Strokes, from base: Strokes) throws(MergeConflict) -> Strokes { try merging(with: theirs) }
            }

            var id: String
            var title: String = ""
            @Asset<Data> var photo: URL?
            @Asset<Strokes> var strokes: URL?
        }

        private func page(_ device: TestDevice, _ id: String = "p1") throws -> Page { try #require(device.app.fetch(Page.self, id: id)) }

        private func edit(_ device: TestDevice, _ change: (inout Page) throws -> Void) throws {
            var page: Page = try page(device)
            try change(&page)
            device.app.insert(page)
            try device.app.save()
        }

        private func failure(_ device: TestDevice) throws -> Database.Failure? { device.app.failure(of: Page.self, id: "p1") }

        /// Two devices that both have a page with `scan` and `drawing`.
        private func devices(_ server: TestServer, scan: Data? = nil, drawing: Drawing? = nil) async throws -> (phone: TestDevice, mac: TestDevice) {
            let (phone, mac): (TestDevice, TestDevice) = (try TestDevice(server), try TestDevice(server))
            try phone.app.insert(Page(title: "A", scan: scan, drawing: drawing))
            try await phone.app.save()
            try await phone.sync()
            try mac.database.learn(Page.self)
            try await mac.sync()
            return (phone: phone, mac: mac)
        }

        /// Sends every file again with every value, as once a lost one is found.
        private func deliverFiles(to device: TestDevice) async throws {
            device.server.with { $0.files = .all }
            try await device.forgetToken()
            try await device.sync()
        }

        // MARK: Sending

        @Test func aFileReachesTheOtherDevice() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (_, mac): (TestDevice, TestDevice) = try await devices(server, scan: Data([1]), drawing: Drawing(2))
                #expect(try page(mac).$scan.read() == Data([1]))
                #expect(try page(mac).$drawing.read() == Drawing(2))
                #expect(try failure(mac) == nil)
                #expect(server.with { $0.transfers } == (up: 2, down: 2))
            }
        }

        @Test func aFileArrivesBeforeTheAppEverUsesItsType() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (_, _): (TestDevice, TestDevice) = try await devices(server, scan: Data([1]))
                let tablet: TestDevice = try TestDevice(server)
                try await tablet.sync()
                #expect(try page(tablet).$scan.read() == Data([1]))
            }
        }

        @Test func anEditOfTheTitleSendsNoFile() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server, scan: Data([1]))
                server.with { $0.files = .missing; $0.transfers = (up: 0, down: 0) }
                try edit(mac) { $0.title = "B" }
                try await mac.sync()
                try await phone.sync()
                #expect(server.with { $0.transfers } == (up: 0, down: 0))
                #expect(try page(phone).title == "B")
                #expect(try page(phone).$scan.read() == Data([1]))
                // Only the one that changed.
                try edit(phone) { try $0.$drawing.write(Drawing(3)) }
                try await phone.sync()
                try await mac.sync()
                #expect(server.with { $0.transfers } == (up: 1, down: 1))
                #expect(try page(mac).$drawing.read() == Drawing(3))
            }
        }

        @Test func aRemovedFileIsRemovedElsewhere() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server, scan: Data([1]))
                try edit(phone) { $0.$scan.url = nil }
                try await phone.sync()
                try await mac.sync()
                #expect(try page(mac).scan == nil)
                #expect(try failure(mac) == nil)
            }
        }

        @Test func aFileWhoseAnswerWasLostIsNotLost() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server)
                try edit(phone) { try $0.$scan.write(Data([1])) }
                server.whileSending { throw TestServer.Offline() }
                await #expect(throws: TestServer.Offline.self) { try await phone.sync() }
                // The page moves on, and launches a day later find nothing that is not needed.
                try edit(phone) { try $0.$scan.write(Data([2])) }
                phone.database.connection.withLock { (connection: inout Database.Connection) -> Void in connection.removeUnusedAssets(notedBefore: .distantFuture) }
                try await phone.sync()
                try await mac.sync()
                #expect(try page(mac).$scan.read() == Data([2]))
                #expect(server.with { $0.transfers.up } == 2, "The first came back before it was sent again.")
            }
        }

        @Test func aFileReplacedDuringItsUploadIsSentNext() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server)
                try edit(phone) { try $0.$scan.write(Data([1])) }
                server.whileSending {
                    try edit(phone) { try $0.$scan.write(Data([2])) }
                    phone.database.connection.withLock { (connection: inout Database.Connection) -> Void in connection.removeUnusedAssets(notedBefore: .distantFuture) }
                }
                try await phone.sync()
                try await mac.sync()
                #expect(try page(phone).$scan.read() == Data([2]))
                #expect(try page(mac).$scan.read() == Data([2]))
            }
        }

        @Test func aServerThatLostItsDataGetsEveryFileAgain() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, _): (TestDevice, TestDevice) = try await devices(server, scan: Data([1]), drawing: Drawing(2))
                server.with { $0 = TestServer.State() }
                try await phone.session.transaction { (batch: inout Database.Batch) throws -> Void in batch.removeTags() }
                try await phone.sync()
                let tablet: TestDevice = try TestDevice(server)
                try await tablet.sync()
                #expect(try page(tablet).$scan.read() == Data([1]))
                #expect(try page(tablet).$drawing.read() == Drawing(2))
            }
        }

        /// A download is a file without an extension. The one the name in the JSON has tells the kind.
        @Test func aFileReachesTheOtherDeviceWithItsExtension() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server)
                let photo: URL = URL.temporaryDirectory.appending(path: "\(UUID()).jpg")
                try Data([1]).write(to: photo)
                try edit(phone) { $0.$scan.url = photo }
                try await phone.sync()
                try await mac.sync()
                #expect(try page(mac).scan?.lastPathComponent == Data([1]).assetName(extension: "jpg"))
                #expect(try page(mac).$scan.read() == Data([1]))
                #expect(try mac.waiting().isEmpty, "It is what the server has, so nothing goes back.")
                // The other device's next photo is the same kind of file, and is sent once.
                server.with { $0.files = .missing; $0.transfers = (up: 0, down: 0) }
                try edit(mac) { try $0.$scan.write(Data([2])) }
                try await mac.sync()
                try await phone.sync()
                #expect(try page(phone).scan?.lastPathComponent == Data([2]).assetName(extension: "jpg"))
                #expect(server.with { $0.transfers } == (up: 1, down: 1))
                // Unless it says otherwise.
                try edit(mac) { try $0.$scan.write(Data([3]), withExtension: "png") }
                try await mac.sync()
                try await phone.sync()
                #expect(try page(phone).scan?.lastPathComponent == Data([3]).assetName(extension: "png"))
            }
        }

        // MARK: Merging

        /// Text in a file merges as it does in a property.
        @Test func textWrittenOnTwoDevicesMerges() async throws {
            struct Story: Codable, Identifiable {
                struct Prose: RawRepresentable, Codable, Mergeable {
                    var rawValue: String

                    func merging(with theirs: Prose, from base: Prose) throws(MergeConflict) -> Prose {
                        try merging(with: theirs, from: base, using: .rawValue(.byWord(favoring: .ours)))
                    }
                }
                var id: String = "s1"
                @Asset<Prose> var text: URL?
                @Asset<String> var note: URL?
            }
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = (try TestDevice(server), try TestDevice(server))
                func write(_ text: String, on device: TestDevice) throws {
                    var story: Story = device.app.fetch(Story.self, id: "s1") ?? Story()
                    try story.$text.write(Story.Prose(rawValue: text))
                    try story.$note.write(text)
                    device.app.insert(story)
                    try device.app.save()
                }
                try write("The old cat sleeps.", on: phone)
                try await phone.sync()
                try mac.database.learn(Story.self)
                try await mac.sync()
                try write("The old black cat sleeps.", on: phone)
                try write("The old cat sleeps all day.", on: mac)
                for device: TestDevice in [phone, mac, phone] { try await device.sync() }
                for device: TestDevice in [phone, mac] {
                    let story: Story = try #require(device.app.fetch(Story.self, id: "s1"))
                    #expect(try story.$text.read()?.rawValue == "The old black cat sleeps all day.")
                    #expect(try story.$note.read() == "The old cat sleeps all day.", "Plain text is replaced as a whole.")
                    #expect(story.text?.pathExtension == "txt")
                    #expect(device.app.failures(of: Story.self).isEmpty)
                }
            }
        }

        @Test func drawingsMadeOnTwoDevicesMerge() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server, drawing: Drawing(1))
                try edit(phone) { try $0.$drawing.write(Drawing(1, 2)) }
                try edit(mac) { try $0.$drawing.write(Drawing(1, 3)) }
                try await phone.sync()
                try await mac.sync()
                try await phone.sync()
                #expect(try page(mac).$drawing.read() == Drawing(1, 3, 2))
                #expect(try page(phone).$drawing.read() == Drawing(1, 3, 2))
            }
        }

        @Test func ofTwoPhotosTheDeviceThatSyncsLastKeepsItsOwn() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server, scan: Data([1]))
                // Content that does not merge has no need to wait for the other's file.
                server.with { $0.files = .none }
                try edit(phone) { try $0.$scan.write(Data([2])) }
                try edit(mac) { try $0.$scan.write(Data([3])) }
                try await phone.sync()
                try await mac.sync()
                #expect(try page(mac).$scan.read() == Data([3]))
                #expect(try failure(mac) == nil)
                server.with { $0.files = .all }
                try await phone.sync()
                #expect(try page(phone).$scan.read() == Data([3]))
            }
        }

        // MARK: Files that do not arrive

        @Test func aFileThatDidNotArriveIsMissingUntilItDoes() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                server.with { $0.files = .none }
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server, scan: Data([1]))
                #expect(try failure(phone) == nil, "It has its own.")
                #expect(try failure(mac) == .missingFile)
                #expect(try page(mac).title == "A")
                #expect(throws: (any Error).self) { try page(mac).$scan.read() }
                #expect(try page(mac).scan != nil)
                // The same version once more, still without it.
                try await mac.forgetToken()
                try await mac.sync()
                #expect(try failure(mac) == .missingFile)
                try await deliverFiles(to: mac)
                #expect(try failure(mac) == nil)
                #expect(try page(mac).$scan.read() == Data([1]))
            }
        }

        @Test func aPageWithAMissingFileCanBeEdited() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                server.with { $0.files = .none }
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server, scan: Data([1]))
                try edit(mac) { $0.title = "B" }
                try await mac.sync()
                #expect(try failure(mac) == .missingFile, "It is still not here.")
                try await phone.sync()
                #expect(try page(phone).title == "B")
                #expect(try page(phone).$scan.read() == Data([1]))
                // Another takes its place.
                try edit(mac) { try $0.$scan.write(Data([2])) }
                try await mac.sync()
                #expect(try failure(mac) == nil)
                try await deliverFiles(to: phone)
                #expect(try page(phone).$scan.read() == Data([2]))
            }
        }

        @Test func aDrawingWaitsForTheOneItMergesWith() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server, drawing: Drawing(1))
                server.with { $0.files = .none }
                try edit(phone) { try $0.$drawing.write(Drawing(1, 2)) }
                try await phone.sync()
                try edit(mac) { try $0.$drawing.write(Drawing(1, 3)) }
                try await mac.sync()
                #expect(try failure(mac) == .missingFile)
                #expect(try page(mac).$drawing.read() == Drawing(1, 3), "The app still has its own.")
                try mac.relaunch()
                try mac.database.learn(Page.self)
                #expect(try failure(mac) == .missingFile)
                try await deliverFiles(to: mac)
                #expect(try failure(mac) == nil)
                #expect(try page(mac).$drawing.read() == Drawing(1, 3, 2))
                try await phone.sync()
                #expect(try page(phone).$drawing.read() == Drawing(1, 3, 2))
            }
        }

        /// What the app saves meanwhile is kept and merges too. Only letting go of the drawing ends the wait.
        @Test(arguments: [false, true]) func theAppCanEditWhileADrawingWaits(givingUp: Bool) async throws {
            try await Scenarios.play(variant: "\(givingUp)") {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server, drawing: Drawing(1))
                server.with { $0.files = .none }
                try edit(phone) { try $0.$drawing.write(Drawing(1, 2)) }
                try await phone.sync()
                try edit(mac) { try $0.$drawing.write(Drawing(1, 3)) }
                try await mac.sync()
                try edit(mac) { $0.title = "B" }
                try edit(mac) { if givingUp { $0.$drawing.url = nil } else { try $0.$drawing.write(Drawing(1, 3, 4)) } }
                #expect(try failure(mac) == (givingUp ? nil : .missingFile))
                try await mac.sync()
                #expect(try page(mac).title == "B")
                #expect(try page(mac).$drawing.read() == (givingUp ? nil : Drawing(1, 3, 4)))
                try await deliverFiles(to: mac)
                try await phone.sync()
                #expect(try page(phone).title == "B")
                #expect(try page(phone).$drawing.read() == (givingUp ? nil : Drawing(1, 3, 4, 2)))
            }
        }

        /// The other device's drawing arrives without its file while one made from the version before is still a draft.
        @Test(arguments: [false, true]) func aDraftWaitsForTheDrawingItMergesWith(isEditedBefore: Bool) async throws {
            try await Scenarios.play(variant: "\(isEditedBefore)") {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server, drawing: Drawing(1))
                var draft: Page = try page(mac)
                try draft.$drawing.write(Drawing(1, 3))
                mac.app.insert(draft)
                server.with { $0.files = .none }
                try edit(phone) { try $0.$drawing.write(Drawing(1, 2)) }
                try await phone.sync()
                if isEditedBefore {
                    // The row has an edit of its own to upload when the draft is saved.
                    let other: Database.Context = Database.Context(mac.database)
                    var page: Page = try page(mac)
                    try page.$drawing.write(Drawing(1))
                    page.title = "B"
                    other.insert(page)
                    try await mac.pull()
                    try await other.save()
                } else {
                    try await mac.pull()
                }
                // As the main context does after each save.
                try mac.app.refresh()
                try await mac.app.save()
                #expect(try failure(mac) == .missingFile)
                #expect(try page(mac).$drawing.read() == Drawing(1, 3))
                try await deliverFiles(to: mac)
                #expect(try failure(mac) == nil)
                #expect(try page(mac).$drawing.read() == Drawing(1, 3, 2))
                #expect(try page(mac).title == (isEditedBefore ? "B" : "A"))
            }
        }

        /// As above, while an edit of the title is on its way to the server.
        @Test func aDraftSavedDuringAnUploadWaitsForTheDrawingItMergesWith() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server, drawing: Drawing(1))
                var draft: Page = try page(mac)
                try draft.$drawing.write(Drawing(1, 3))
                mac.app.insert(draft)
                server.with { $0.files = .none }
                try edit(phone) { try $0.$drawing.write(Drawing(1, 2)) }
                try await phone.sync()
                try await mac.pull()
                let other: Database.Context = Database.Context(mac.database)
                var page: Page = try #require(other.fetch(Page.self, id: "p1"))
                page.title = "B"
                other.insert(page)
                try await other.save()
                let uploads: [TestDevice.Upload] = try await mac.upload()
                try await mac.app.save()
                try await mac.confirm(uploads)
                #expect(try self.page(mac).$drawing.read() == Drawing(1, 3))
                try await deliverFiles(to: mac)
                #expect(try failure(mac) == nil)
                #expect(try self.page(mac).$drawing.read() == Drawing(1, 3, 2))
                #expect(try self.page(mac).title == "B")
            }
        }

        /// What the app was not told yet, a download does not take back.
        @Test func aFileTheAppLostStaysMissingThroughADownload() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, mac): (TestDevice, TestDevice) = try await devices(server, scan: Data([1]))
                try edit(mac) {
                    $0.$scan.url = URL.temporaryDirectory.appending(path: UUID().uuidString)
                    try $0.$drawing.write(Drawing(1))
                }
                #expect(try failure(mac) == .missingFile)
                try edit(phone) { $0.title = "B" }
                try await phone.sync()
                try await mac.sync()
                #expect(try page(mac).title == "B")
                #expect(try failure(mac) == .missingFile)
                #expect(try mac.waiting().isEmpty)
                try edit(mac) { try $0.$scan.write(Data([2])) }
                try await mac.sync()
                try await phone.sync()
                #expect(try page(phone).$scan.read() == Data([2]))
                #expect(try page(phone).$drawing.read() == Drawing(1))
            }
        }

        @Test func aFileLostDuringAnUploadStaysMissingThroughItsAnswer() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let (phone, _): (TestDevice, TestDevice) = try await devices(server, scan: Data([1]))
                try edit(phone) { $0.title = "B" }
                server.whileSending { try edit(phone) { $0.$scan.url = URL.temporaryDirectory.appending(path: UUID().uuidString) } }
                try await phone.sync()
                #expect(try failure(phone) == .missingFile)
                #expect(try page(phone).$scan.read() == Data([1]))
            }
        }

        // MARK: What a server may do

        /// A server that keeps a file beside the record may give one whose bytes are not those the JSON was saved with.
        @Test func aFileIsNamedForTheBytesThatCame() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let session: Database.Session = Database.Session(database)
                let name: String = Database.Assets.folder(of: "p1", in: Database.tableName(for: Page.self)) + "/" + Data([1]).assetName()
                let other: URL = try file(Data([2]))
                try await session.transaction { (batch: inout Database.Batch) throws -> Void in
                    batch.insert(json: #"{"id":"p1","title":"A","scan":"\#(name)"}"#, type: Database.tableName(for: Page.self), id: "p1", tag: Data([1]), assets: ["scan": other, "drawing": other])
                }
                let page: Page = try #require(database.mainContext.fetch(Page.self, id: "p1"))
                #expect(try page.$scan.read() == Data([2]))
                #expect(try page.$drawing.read() == Drawing(2), "The JSON need not name it.")
                #expect(try await !session.hasAsset(name))
                #expect(try await session.hasAsset(name.replacingOccurrences(of: Data([1]).assetName(), with: Data([2]).assetName())))
                #expect(try await !session.hasAsset("../Notes.sqlite"))
                // It is the database's copy.
                try FileManager.default.removeItem(at: other)
                #expect(try database.mainContext.fetch(Page.self, id: "p1")?.$scan.read() == Data([2]))
            }
        }

        /// A file given that is not there, and a version replaced or deleted by a later one in the same batch.
        @Test func onlyTheLastVersionsFilesAreKept() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let session: Database.Session = Database.Session(database)
                let type: String = Database.tableName(for: Page.self)
                let scan: URL = try file(Data([1]))
                @Sendable func json(_ id: String) -> String {
                    #"{"id":"\#(id)","title":"","scan":"\#(Database.Assets.folder(of: id, in: type))/\#(Data([1]).assetName())"}"#
                }
                try await session.transaction { (batch: inout Database.Batch) throws -> Void in
                    batch.insert(json: json("p1"), type: type, id: "p1", tag: Data([1]), assets: ["scan": scan])
                    batch.insert(json: #"{"id":"p1","title":"B"}"#, type: type, id: "p1", tag: Data([2]))
                    batch.insert(json: json("p2"), type: type, id: "p2", tag: Data([1]), assets: ["scan": scan])
                    batch.delete(type: type, id: "p2", tag: Data([2]))
                    batch.insert(json: json("p3"), type: type, id: "p3", tag: Data([1]), assets: ["scan": URL(filePath: "/missing")])
                }
                #expect(database.mainContext.fetch(Page.self, id: "p1")?.scan == nil)
                #expect(database.mainContext.fetch(Page.self, id: "p2") == nil)
                #expect(database.mainContext.failures(of: Page.self) == ["p3": .missingFile])
            }
        }

        // MARK: At random

        /// Three devices draw, take photos and save drafts late, over a network that fails, with files that come late or not at all and
        /// launches that remove what they find unused. Once all is delivered every stroke is on every device, and no file is left over.
        @Test(arguments: 1...12) func everyStrokeSurvivesAFailingNetwork(seed: UInt64) async throws {
            try await Scenarios.play(variant: "\(seed)", iterations: 3) {
                var generator: SeededGenerator = SeededGenerator(state: seed)
                let server: TestServer = TestServer(limit: seed % 2 == 0 ? 1 : nil, pageSize: seed % 3 == 0 ? 1 : nil)
                server.with { $0.faults = SeededGenerator(state: seed &+ 100) }
                let devices: [TestDevice] = [try TestDevice(server), try TestDevice(server), try TestDevice(server)]
                for device: TestDevice in devices.dropLast() { try device.database.learn(Sketch.self) }
                let ids: [String] = ["s1", "s2"]
                var drawn: [String: Set<UInt8>] = [:]
                func clean(_ device: TestDevice) {
                    device.database.connection.withLock { (connection: inout Database.Connection) -> Void in connection.removeUnusedAssets(notedBefore: .distantFuture) }
                }
                for step: UInt8 in 1...90 {
                    let device: TestDevice = devices.randomElement(using: &generator)!
                    switch Int.random(in: 0..<10, using: &generator) {
                    case 0...4:
                        let id: String = ids.randomElement(using: &generator)!
                        // An app that hears of a missing file waits for it, or it would draw over what it cannot see.
                        guard device.app.failure(of: Sketch.self, id: id) == nil else { continue }
                        var sketch: Sketch = device.app.fetch(Sketch.self, id: id) ?? Sketch(id: id)
                        if let strokes: URL = sketch.strokes, !FileManager.default.fileExists(atPath: strokes.path()) { continue }
                        sketch.title = "\(step)"
                        if Bool.random(using: &generator) {
                            // From a file of the app or its bytes.
                            let photo: URL = URL.temporaryDirectory.appending(path: "\(UUID()).jpg")
                            try Data([step % 5]).write(to: photo)
                            if Bool.random(using: &generator) { sketch.$photo.url = photo } else { try sketch.$photo.write(Data([step % 5])) }
                        }
                        try sketch.$strokes.write(Sketch.Strokes(rawValue: (sketch.$strokes.read()?.rawValue ?? Data()) + [step]))
                        drawn[id, default: []].insert(step)
                        device.app.insert(sketch)
                        if Bool.random(using: &generator) { try await device.app.save() }
                    case 5: try await device.app.save()
                    case 6: try device.app.refresh()
                    // A draft may hold a file that no saved value names, which a day keeps. There is no day here.
                    case 7: if !device.app.hasChanges { clean(device) }
                    default:
                        let files: TestServer.Files = [.all, .missing, .none].randomElement(using: &generator)!
                        server.with { $0.files = files }
                        do { try await device.sync() } catch is TestServer.Offline {}
                    }
                }
                server.with { $0.faults = nil; $0.files = .all }
                for device: TestDevice in devices {
                    try await device.app.save()
                    try device.database.learn(Sketch.self)
                }
                for _ in 0..<3 {
                    for device: TestDevice in devices {
                        try await device.forgetToken()
                        try await device.sync()
                    }
                }
                for id: String in ids {
                    let sketches: [Sketch?] = try devices.map { (device: TestDevice) throws -> Sketch? in device.app.fetch(Sketch.self, id: id) }
                    #expect(try Set(sketches.map { try $0?.$photo.read() }).count == 1)
                    #expect(Set(sketches.map { $0?.title }).count == 1)
                    for sketch: Sketch? in sketches {
                        let strokes: Set<UInt8> = try Set(sketch?.$strokes.read()?.rawValue ?? Data())
                        #expect(strokes == drawn[id] ?? [])
                    }
                }
                for device: TestDevice in devices {
                    #expect(device.app.failures(of: Sketch.self).isEmpty)
                    #expect(try device.waiting().isEmpty)
                    clean(device)
                    var named: Set<String> = []
                    try device.database.transaction { (connection: inout Database.Connection) throws -> Void in
                        try connection.forEachRow(in: Database.tableName(for: Sketch.self)) { (row: Database.Row) -> Void in named.formUnion(row.assetPaths) }
                    }
                    let directory: String = try #require(device.database.assetsDirectory).path(percentEncoded: false)
                    let kept: Set<String> = Set((FileManager.default.enumerator(atPath: directory)?.allObjects as? [String] ?? []).filter(\.isAssetPath))
                    #expect(kept == named)
                }
            }
        }
    }
}
