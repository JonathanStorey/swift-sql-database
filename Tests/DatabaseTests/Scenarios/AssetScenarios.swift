import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning

extension Scenarios {
    /// Files of `@Asset` properties: copied as a value is saved, merged, missing, and removed once no version of a value names them.
    @Suite struct Assets {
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

        private static let table: String = Database.tableName(for: Page.self)

        /// Where `database` keeps a file with `bytes` for the page with `id`.
        private func place(_ bytes: Data, of id: String = "p1", in database: Database) throws -> URL {
            try #require(database.assetsDirectory).appending(path: Database.Assets.folder(of: id, in: Self.table) + "/" + bytes.assetName())
        }

        private func isKept(_ bytes: Data, of id: String = "p1", in database: Database) throws -> Bool {
            FileManager.default.fileExists(atPath: try place(bytes, of: id, in: database).path())
        }

        /// The paths of all the files `database` keeps.
        private func files(in database: Database) throws -> Set<String> {
            let directory: String = try #require(database.assetsDirectory).path(percentEncoded: false)
            return Set((FileManager.default.enumerator(atPath: directory)?.allObjects as? [String] ?? []).filter(\.isAssetPath))
        }

        /// What the first launch after a day does.
        private func launchADayLater(_ database: Database) {
            database.connection.withLock { (connection: inout Database.Connection) -> Void in connection.removeUnusedAssets(notedBefore: .distantFuture) }
        }

        private func edit(_ context: Database.Context, id: String = "p1", _ change: (inout Page) throws -> Void) throws {
            var page: Page = try #require(context.fetch(Page.self, id: id))
            try change(&page)
            context.insert(page)
        }

        /// Receives the server's version of a page, as JSON, with a file of each of `scan` and `drawing` already in its place.
        private func receive(_ database: Database, id: String = "p1", title: String, scan: Data? = nil, drawing: Drawing? = nil, tag: UInt8) throws {
            var fields: [String: String] = ["id": id, "title": title]
            for (property, bytes): (String, Data?) in ["scan": scan, "drawing": drawing?.rawValue] {
                guard let bytes else { continue }
                let place: URL = try place(bytes, of: id, in: database)
                try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: place)
                fields[property] = try place.assetPath(in: #require(database.assetsDirectory))
            }
            let inbox: Inbox = Inbox(database)
            try inbox.insert(json: String(decoding: JSONEncoder().encode(fields), as: UTF8.self), id: id, tag: Data([tag]), type: Self.table)
            try inbox.save()
        }

        // MARK: Saving

        @Test func aFileIsCopiedWhenItsValueIsSaved() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let context: Database.Context = database.mainContext
                let source: URL = try file(Data([1]))
                var page: Page = try Page()
                page.$scan.url = source
                context.insert(page)
                #expect(context.fetch(Page.self, id: "p1")?.scan == source)
                #expect(try files(in: database).isEmpty)
                try Data([2]).write(to: source)
                try context.save()
                #expect(try Data(contentsOf: source) == Data([2]), "The app's file is left alone.")
                try FileManager.default.removeItem(at: source)
                let saved: Page = try #require(context.fetch(Page.self, id: "p1"))
                #expect(try saved.$scan.read() == Data([2]), "It is what the file held when it was saved.")
                #expect(try saved.scan?.path() == place(Data([2]), in: database).path())
                #expect(try context.fetch(Page.self).map { try $0.$scan.read() } == [Data([2])])
                context.insert(saved)
                try context.save()
                #expect(try files(in: database).count == 1)
            }
        }

        @Test func aDatabaseMovesWithItsFiles() async throws {
            try await Scenarios.play {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    do {
                        let database: Database = try Database(at: url)
                        try database.mainContext.insert(Page(scan: Data([1])))
                        try await database.mainContext.save()
                        try database.close()
                    }
                    // Once the context's reader is gone too, all of it is in the one file.
                    try Database(at: url).close()
                    let moved: URL = url.deletingLastPathComponent().appending(path: "A new place é.sqlite")
                    for suffix: String in ["", ".assets"] { try FileManager.default.moveItem(atPath: url.path() + suffix, toPath: moved.path(percentEncoded: false) + suffix) }
                    let database: Database = try Database(at: moved)
                    #expect(try database.mainContext.fetch(Page.self, id: "p1")?.$scan.read() == Data([1]))
                    try edit(database.mainContext) { $0.title = "Moved" }
                    try await database.mainContext.save()
                    #expect(try files(in: database).count == 1, "An edit of something else copies nothing.")
                    #expect(try database.mainContext.fetch(Page.self, id: "p1")?.$scan.read() == Data([1]))
                }
            }
        }

        @Test func eachValueHasItsOwnCopy() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let context: Database.Context = database.mainContext
                try context.insert(Page(scan: Data([1])))
                try context.save()
                var copy: Page = try #require(context.fetch(Page.self, id: "p1"))
                copy.id = "p2"
                context.insert(copy)
                context.delete(Page.self, id: "p1")
                try context.save()
                launchADayLater(database)
                #expect(try !isKept(Data([1]), in: database))
                #expect(try context.fetch(Page.self, id: "p2")?.$scan.read() == Data([1]), "The copy does not need the original.")
            }
        }

        /// Any other error of the disk, unlike a missing file, throws, and nothing is saved.
        @Test func aFailedCopyLeavesTheDraftReadyToRetry() async throws {
            try await Scenarios.play {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let database: Database = try Database(at: url)
                    let context: Database.Context = database.mainContext
                    try context.insert(Page(scan: Data([7])))
                    // A file in place of the folder prevents the copy.
                    let obstacle: URL = url.appendingPathExtension("assets")
                    try Data().write(to: obstacle)
                    #expect(throws: (any Error).self) { try context.save() }
                    #expect(Database.Context(database).fetch(Page.self, id: "p1") == nil)
                    #expect(try context.fetch(Page.self, id: "p1")?.$scan.read() == Data([7]))
                    try FileManager.default.removeItem(at: obstacle)
                    try await context.save()
                    #expect(try Database.Context(database).fetch(Page.self, id: "p1")?.$scan.read() == Data([7]))
                }
            }
        }

        // MARK: A missing file

        @Test func aMissingFileKeepsTheOneBeforeAndSavesTheRest() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let context: Database.Context = database.mainContext
                try context.insert(Page(title: "A", scan: Data([1])))
                try context.save()
                let gone: URL = URL.temporaryDirectory.appending(path: UUID().uuidString)
                try edit(context) { (page: inout Page) -> Void in
                    page.title = "B"
                    page.$scan.url = gone
                }
                try context.insert(Page(id: "p2", title: "New"))
                try context.save()
                let saved: Page = try #require(context.fetch(Page.self, id: "p1"))
                #expect(saved.title == "B")
                #expect(try saved.$scan.read() == Data([1]))
                #expect(context.fetch(Page.self, id: "p2")?.title == "New", "Other values are not held up.")
                #expect(context.failures(of: Page.self) == ["p1": .missingFile])
                #expect(try context.container.fetchPending().map(\.row.id) == ["p2"], "It waits for the app.")

                // The user picks another file.
                try edit(context) { try $0.$scan.write(Data([2])) }
                try context.save()
                #expect(context.failures(of: Page.self).isEmpty)
                #expect(try context.fetch(Page.self, id: "p1")?.$scan.read() == Data([2]))
                #expect(try context.container.fetchPending().count == 2)
            }
        }

        @Test func savingTheValueAgainAcceptsThatItsFileIsGone() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let context: Database.Context = database.mainContext
                var page: Page = try Page(title: "A", drawing: Drawing(1))
                page.$scan.url = URL.temporaryDirectory.appending(path: UUID().uuidString)
                context.insert(page)
                try context.save()
                #expect(context.failure(of: Page.self, id: "p1") == .missingFile)
                let saved: Page = try #require(context.fetch(Page.self, id: "p1"))
                #expect(saved.scan == nil, "It had none before.")
                #expect(try saved.$drawing.read() == Drawing(1))
                context.insert(saved)
                // As the main queue does, once it hears of the save above.
                try context.refresh()
                try context.save()
                #expect(context.failure(of: Page.self, id: "p1") == nil)
                #expect(try context.container.fetchPending().count == 1)
                // The same, of a value the server has.
                try receive(database, id: "p3", title: "C", scan: Data([3]), tag: 1)
                try edit(context, id: "p3") { $0.$scan.url = URL(string: "https://example.com/scan.png") }
                try context.save()
                #expect(context.failures(of: Page.self) == ["p3": .missingFile], "Only a file can be saved.")
                try edit(context, id: "p3") { (_: inout Page) -> Void in }
                try context.save()
                #expect(context.failures(of: Page.self).isEmpty)
                #expect(try context.fetch(Page.self, id: "p3")?.$scan.read() == Data([3]))
                #expect(try context.container.fetchPending().allSatisfy { $0.row.id != "p3" }, "Nothing changed for the server.")
            }
        }

        @Test func aFolderOrALinkToNothingIsAMissingFile() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let context: Database.Context = database.mainContext
                let folder: URL = URL.temporaryDirectory.appending(path: UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let link: URL = URL.temporaryDirectory.appending(path: UUID().uuidString)
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.appending(path: "photo"))
                for (id, url): (String, URL) in [("folder", folder), ("link", link)] {
                    var page: Page = try Page(id: id)
                    page.$scan.url = url
                    context.insert(page)
                }
                try context.save()
                #expect(context.failures(of: Page.self) == ["folder": .missingFile, "link": .missingFile])
                try Data([5]).write(to: folder.appending(path: "photo"))
                try edit(context, id: "link") { $0.$scan.url = link }
                try context.save()
                try FileManager.default.removeItem(at: folder)
                #expect(try context.fetch(Page.self, id: "link")?.$scan.read() == Data([5]), "A link's own file is copied.")
            }
        }

        // MARK: Extensions

        @Test func aFileKeepsItsExtension() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let context: Database.Context = database.mainContext
                func kept() throws -> String { try #require(context.fetch(Page.self, id: "p1")?.scan).lastPathComponent }
                var page: Page = try Page()
                for (name, ending): (String, String) in [("a.jpg", ".asset.jpg"), ("b.PNG", ".asset.png"), ("c", ".asset"), ("d.asset", ".asset"), ("e.my type", ".asset"), ("f.a/../b.mov", ".asset.mov")] {
                    let file: URL = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory).appending(path: name).standardizedFileURL
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data([1]).write(to: file)
                    page.$scan.url = file
                    context.insert(page)
                    try context.save()
                    #expect(try kept() == Data([1]).assetName(extension: String(ending.dropFirst(7))), "\(name)")
                    #expect(try context.fetch(Page.self, id: "p1")?.$scan.read() == Data([1]))
                }
                // Another page takes a copy of the same name, and new bytes are the same kind of file.
                var copy: Page = try #require(context.fetch(Page.self, id: "p1"))
                copy.id = "p2"
                context.insert(copy)
                try edit(context) { try $0.$scan.write(Data([2])) }
                try context.save()
                #expect(context.fetch(Page.self, id: "p2")?.scan?.lastPathComponent == Data([1]).assetName(extension: "mov"))
                #expect(try kept() == Data([2]).assetName(extension: "mov"))
                launchADayLater(database)
                #expect(try files(in: database).count == 2)
            }
        }

        /// A database written before files kept their extension names each `….asset`.
        @Test func aFileKeptWithoutItsExtensionStillOpens() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let context: Database.Context = database.mainContext
                try receive(database, title: "A", scan: Data([1]), drawing: Drawing(4), tag: 1)
                let page: Page = try #require(context.fetch(Page.self, id: "p1"))
                #expect(page.scan?.pathExtension == "asset")
                #expect(try page.$scan.read() == Data([1]))
                try edit(context) { $0.title = "B" }
                try context.save()
                #expect(try files(in: database).count == 2, "Neither is copied or renamed.")
                // The same photo again, now by a name that tells its kind, and a drawing that merges with the old one.
                let photo: URL = URL.temporaryDirectory.appending(path: "\(UUID()).jpg")
                try Data([1]).write(to: photo)
                try edit(context) { (page: inout Page) throws -> Void in
                    page.$scan.url = photo
                    try page.$drawing.write(Drawing(4, 2))
                }
                try context.save()
                try receive(database, title: "A", scan: Data([1]), drawing: Drawing(4, 3), tag: 2)
                let merged: Page = try #require(context.fetch(Page.self, id: "p1"))
                #expect(try merged.$scan.read() == Data([1]))
                #expect(try merged.$drawing.read() == Drawing(4, 2, 3))
                #expect(merged.title == "B")
                #expect(context.failures(of: Page.self).isEmpty)
            }
        }

        // MARK: Merging

        @Test func twoContextsDrawingAtOnceKeepBoth() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let first: Database.Context = Database.Context(database)
                let second: Database.Context = Database.Context(database)
                try first.insert(Page(drawing: Drawing(1)))
                try first.save()
                try edit(first) { try $0.$drawing.write(Drawing(1, 2)) }
                try edit(second) { try $0.$drawing.write(Drawing(1, 3)) }
                try second.save()
                try first.save()
                let page: Page = try #require(first.fetch(Page.self, id: "p1"))
                #expect(try page.$drawing.read() == Drawing(1, 2, 3))
                #expect(try page.drawing?.path() == place(Data([1, 2, 3]), in: database).path())
            }
        }

        @Test func twoFilesThatDoNotMergeKeepTheLaterSave() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let first: Database.Context = Database.Context(database)
                let second: Database.Context = Database.Context(database)
                try first.insert(Page(title: "A", scan: Data([1])))
                try first.save()
                try edit(first) { try $0.$scan.write(Data([2])) }
                try edit(second) { (page: inout Page) -> Void in
                    page.title = "B"
                    try page.$scan.write(Data([3]))
                }
                try second.save()
                try first.save()
                let page: Page = try #require(first.fetch(Page.self, id: "p1"))
                #expect(try page.$scan.read() == Data([2]))
                #expect(page.title == "B")
            }
        }

        /// The server's drawing arrives while the type is unknown, so the merge waits. A context that reads meanwhile shows it merged.
        @Test func aDrawingFromTheServerMergesWithOneMadeHere() async throws {
            try await Scenarios.play {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    do {
                        let database: Database = try Database(at: url)
                        try receive(database, title: "A", drawing: Drawing(1), tag: 1)
                        try edit(database.mainContext) { try $0.$drawing.write(Drawing(1, 2)) }
                        try await database.mainContext.save()
                        try database.close()
                    }
                    let database: Database = try Database(at: url)
                    try receive(database, title: "B", drawing: Drawing(1, 3), tag: 2)
                    let context: Database.Context = database.mainContext
                    #expect(try context.fetch(Page.self, id: "p1")?.$drawing.read() == Drawing(1, 2, 3))
                    #expect(try context.fetch(Page.self).map { try $0.$drawing.read() } == [Drawing(1, 2, 3)])
                    launchADayLater(database)
                    try database.learn(Page.self)
                    launchADayLater(database)
                    let page: Page = try #require(context.fetch(Page.self, id: "p1"))
                    #expect(try page.$drawing.read() == Drawing(1, 2, 3))
                    #expect(page.title == "B")
                    let upload: Database.Row.Upload = try #require(try context.container.fetchPending().first?.row.upload)
                    #expect(try upload.json?.contains(Data([1, 2, 3]).assetName()) == true)
                    #expect(try upload.json?.contains("file:") == false)
                }
            }
        }

        @Test func aPageMadeOnTwoDevicesKeepsBothDrawings() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                try database.mainContext.insert(Page(drawing: Drawing(1)))
                try database.mainContext.save()
                try receive(database, title: "A", drawing: Drawing(2), tag: 1)
                #expect(try database.mainContext.fetch(Page.self, id: "p1")?.$drawing.read() == Drawing(1, 2))
            }
        }

        @Test func twoFirstDrawingsOnOnePageBothStay() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                try receive(database, title: "A", tag: 1)
                try edit(database.mainContext) { try $0.$drawing.write(Drawing(1)) }
                try database.mainContext.save()
                try receive(database, title: "A", drawing: Drawing(2), tag: 2)
                #expect(try database.mainContext.fetch(Page.self, id: "p1")?.$drawing.read() == Drawing(1, 2))
            }
        }

        /// The file an old copy names is gone after a day. Saving the copy keeps the one the value has now.
        @Test func anOldCopyDoesNotBringBackAFileThatIsGone() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let context: Database.Context = database.mainContext
                try context.insert(Page(title: "A", scan: Data([1])))
                try context.save()
                let old: Database.Context = Database.Context(database)
                try edit(old) { $0.title = "B" }
                let copy: Page = try #require(old.fetch(Page.self, id: "p1"))
                try edit(context) { try $0.$scan.write(Data([2])) }
                try context.save()
                launchADayLater(database)
                try old.save()
                #expect(context.failures(of: Page.self).isEmpty)
                #expect(try context.fetch(Page.self, id: "p1")?.$scan.read() == Data([2]))
                #expect(context.fetch(Page.self, id: "p1")?.title == "B")
                // One inserted anew asks for the old file, so the app is told.
                context.insert(copy)
                try context.save()
                #expect(context.failures(of: Page.self) == ["p1": .missingFile])
                #expect(try context.fetch(Page.self, id: "p1")?.$scan.read() == Data([2]))
            }
        }

        /// A predicate tells whether a value has a file, and nothing of what it holds.
        @Test func aPredicateFindsTheValuesWithAFile() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let context: Database.Context = database.mainContext
                try context.insert([Page(scan: Data([1])), Page(id: "p2")])
                for _ in 0..<2 {
                    #expect(context.fetch(Page.self, where: #Predicate { $0.scan == nil }).map(\.id) == ["p2"])
                    #expect(context.fetch(Page.self, where: #Predicate { $0.scan != nil }).map(\.id) == ["p1"])
                    #expect(try context.fetch(Page.self, where: #Predicate { $0.scan != nil }).map { try $0.$scan.read() } == [Data([1])])
                    try context.save()
                }
            }
        }

        /// The server's new file is not here yet. Files compare by name, so an edit of the title still merges with it.
        @Test func aFileThatHasNotArrivedMergesByName() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let context: Database.Context = database.mainContext
                try receive(database, title: "A", scan: Data([1]), tag: 1)
                try edit(context) { $0.title = "B" }
                try context.save()
                try receive(database, title: "A", scan: Data([2]), tag: 2)
                try FileManager.default.removeItem(at: place(Data([2]), in: database))
                try edit(context) { $0.title = "C" }
                try context.save()
                let page: Page = try #require(context.fetch(Page.self, id: "p1"))
                #expect(page.title == "C")
                #expect(throws: (any Error).self) { try page.$scan.read() }
                #expect(try page.scan?.path() == place(Data([2]), in: database).path())
                #expect(context.failures(of: Page.self).isEmpty)
            }
        }

        /// A save from elsewhere merges into the main context's draft, which still names the app's own file.
        @Test @MainActor func anUnsavedFileStaysThroughASaveFromElsewhere() async throws {
            let database: Database = try Database()
            let context: Database.Context = database.mainContext
            try context.insert(Page(title: "A", scan: Data([1]), drawing: Drawing(1)))
            try await context.save()
            let source: URL = try file(Data([2]))
            try edit(context) { (page: inout Page) -> Void in
                page.$scan.url = source
                try page.$drawing.write(Drawing(1, 2))
            }
            let other: Database.Context = Database.Context(database)
            try edit(other) { (page: inout Page) -> Void in
                page.title = "B"
                try page.$drawing.write(Drawing(1, 3))
            }
            try await other.save()
            context.update()
            let draft: Page = try #require(context.fetch(Page.self, id: "p1"))
            #expect(draft.title == "B")
            #expect(draft.scan == source)
            #expect(try draft.$drawing.read() == Drawing(1, 2, 3))
            try await context.save()
            let saved: Page = try #require(context.fetch(Page.self, id: "p1"))
            #expect(try saved.$scan.read() == Data([2]))
            #expect(try saved.$drawing.read() == Drawing(1, 2, 3))
        }

        // MARK: Removing files

        @Test func aFileGoesOnceNoVersionNamesIt() async throws {
            try await Scenarios.play {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let database: Database = try Database(at: url)
                    let context: Database.Context = database.mainContext
                    let inbox: Inbox = Inbox(database)
                    try context.insert(Page(scan: Data([1])))
                    try await context.save()
                    let pending: (type: String, row: Database.Row) = try #require(try context.container.fetchPending().first)
                    try edit(context) { try $0.$scan.write(Data([2])) }
                    try await context.save()
                    launchADayLater(database)
                    #expect(try isKept(Data([1]), in: database), "Its upload has no answer yet.")
                    try inbox.insert(.saved(tag: Data([1])), for: pending.row, type: pending.type)
                    try inbox.save()
                    launchADayLater(database)
                    #expect(try isKept(Data([1]), in: database), "It is the server's version, which the next merge starts from.")
                    let next: (type: String, row: Database.Row) = try #require(try context.container.fetchPending().first)
                    try inbox.insert(.saved(tag: Data([2])), for: next.row, type: next.type)
                    try inbox.save()
                    // A launch the same day leaves it, as another process may still show it.
                    try Database(at: url).close()
                    #expect(try isKept(Data([1]), in: database))
                    launchADayLater(database)
                    #expect(try !isKept(Data([1]), in: database))
                    #expect(try context.fetch(Page.self, id: "p1")?.$scan.read() == Data([2]))
                    context.delete(Page.self, id: "p1")
                    try await context.save()
                    launchADayLater(database)
                    #expect(try isKept(Data([2]), in: database), "The server has yet to hear of the deletion.")
                    let deletion: (type: String, row: Database.Row) = try #require(try context.container.fetchPending().first)
                    try inbox.insert(.saved(tag: Data([3])), for: deletion.row, type: deletion.type)
                    try inbox.save()
                    launchADayLater(database)
                    #expect(try FileManager.default.contentsOfDirectory(atPath: url.path() + ".assets") == [".changes"])
                }
            }
        }

        /// The folder as each step of a save leaves it, when the app ends there.
        @Test func whatAnUnfinishedSaveLeftGoesAndNothingElse() async throws {
            try await Scenarios.play {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let database: Database = try Database(at: url)
                    try database.mainContext.insert(Page(scan: Data([1])))
                    try await database.mainContext.save()
                    let directory: URL = try #require(database.assetsDirectory)
                    // Copied in part, noted but not moved, and moved with no row saved.
                    try Data([9]).write(to: directory.appending(path: ".changes/" + UUID().uuidString))
                    for (id, isMoved): (String, Bool) in [("p1", false), ("p1", true), ("p2", true)] {
                        let bytes: Data = Data([8, isMoved ? 1 : 0])
                        let place: URL = try place(bytes, of: id, in: database)
                        try Database.Assets.note(#require(place.assetPath(in: directory)), of: id, in: Self.table, at: directory)
                        guard isMoved else { continue }
                        try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try bytes.write(to: place)
                    }
                    let other: URL = directory.appending(path: "notes.txt")
                    try Data([4]).write(to: other)
                    #expect(try files(in: database).count == 3)
                    launchADayLater(database)
                    #expect(try files(in: database) == [#require(place(Data([1]), in: database).assetPath(in: directory))])
                    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path() + ".changes").isEmpty)
                    #expect(FileManager.default.fileExists(atPath: other.path()), "It is not the database's.")
                }
            }
        }

        @Test func aLaunchDuringAnotherProcesssSaveOpensWithoutWaiting() async throws {
            try await Scenarios.play {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let app: Database = try Database(at: url)
                    let `extension`: Database = try Database(at: url)
                    try app.mainContext.insert(Page(scan: Data([1])))
                    try await app.mainContext.save()
                    try edit(app.mainContext) { try $0.$scan.write(Data([2])) }
                    try await app.mainContext.save()
                    try app.transaction { (_: inout Database.Connection) throws -> Void in
                        let clock: ContinuousClock = ContinuousClock()
                        #expect(clock.measure { launchADayLater(`extension`) } < .seconds(1))
                        #expect(try isKept(Data([1]), in: app))
                    }
                    launchADayLater(`extension`)
                    #expect(try !isKept(Data([1]), in: app))
                    #expect(try app.mainContext.fetch(Page.self, id: "p1")?.$scan.read() == Data([2]))
                }
            }
        }

        @Test func forgettingTheServerLetsGoOfItsFiles() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let session: Database.Session = Database.Session(database)
                try receive(database, title: "A", scan: Data([1]), tag: 1)
                try edit(database.mainContext) { try $0.$scan.write(Data([2])) }
                try await database.mainContext.save()
                try await session.transaction { $0.removeTags() }
                launchADayLater(database)
                #expect(try !isKept(Data([1]), in: database))
                #expect(try database.mainContext.fetch(Page.self, id: "p1")?.$scan.read() == Data([2]))
            }
        }

        @Test func aDatabaseInMemoryRemovesItsFiles() async throws {
            try await Scenarios.play {
                let directory: URL
                do {
                    let database: Database = try Database()
                    directory = try #require(database.assetsDirectory)
                    try database.mainContext.insert(Page(scan: Data([1])))
                    try await database.mainContext.save()
                    #expect(try isKept(Data([1]), in: database))
                }
                // The save tells the main context on the main queue, which holds the database while it does.
                for _ in 0..<500 where FileManager.default.fileExists(atPath: directory.path()) { try await Task.sleep(for: .milliseconds(10)) }
                #expect(!FileManager.default.fileExists(atPath: directory.path()))
            }
        }

        // MARK: At random

        /// Two contexts and a server change three pages in any order, some with files that are gone, while launches remove what they find
        /// unused. No file a version names is ever lost, each holds what its name says, and at the end none is left over.
        @Test(arguments: 1...8) func noFileIsLostOrLeftOver(seed: UInt64) async throws {
            try await Scenarios.play(variant: "\(seed)", iterations: 5) {
                var generator: SeededGenerator = SeededGenerator(state: seed)
                let database: Database = try Database()
                let contexts: [Database.Context] = [Database.Context(database), Database.Context(database)]
                let ids: [String] = ["p1", "p2", "p3"]
                func check() throws {
                    var named: Set<String> = []
                    try database.transaction { (connection: inout Database.Connection) throws -> Void in
                        try connection.forEachRow(in: Self.table) { (row: Database.Row) -> Void in named.formUnion(row.assetPaths) }
                    }
                    let kept: Set<String> = try files(in: database)
                    let lost: Set<String> = named.subtracting(kept)
                    #expect(lost.isEmpty)
                    for path: String in kept {
                        let data: Data = try Data(contentsOf: #require(database.assetsDirectory).appending(path: path))
                        #expect(path.contains(data.assetName()))
                    }
                }
                for step: UInt8 in 1...60 {
                    let id: String = ids.randomElement(using: &generator)!
                    let context: Database.Context = contexts.randomElement(using: &generator)!
                    switch Int.random(in: 0..<10, using: &generator) {
                    case 0...3:
                        var page: Page = try context.fetch(Page.self, id: id) ?? Page(id: id)
                        if Bool.random(using: &generator) {
                            // From its bytes, or a file of the app.
                            let photo: URL = URL.temporaryDirectory.appending(path: "\(UUID()).jpg")
                            try Data([step % 7]).write(to: photo)
                            if step % 2 == 0 { page.$scan.url = photo } else { try page.$scan.write(Data([step % 7])) }
                        }
                        if Bool.random(using: &generator) { 
                            // A launch here may remove the file of a draft, which a day keeps.
                            try page.$drawing.write(Drawing(rawValue: ((try? page.$drawing.read())?.rawValue ?? Data()) + [step]))
                        }
                        if Int.random(in: 0..<5, using: &generator) == 0 { page.$scan.url = URL.temporaryDirectory.appending(path: UUID().uuidString) }
                        if Int.random(in: 0..<6, using: &generator) == 0 { page.$scan.url = nil }
                        context.insert(page)
                    case 4: context.delete(Page.self, id: id)
                    case 5, 6: do { try context.save() } catch is Database.Failure { context.rollback() }
                    case 7: try receive(database, id: id, title: "\(step)", scan: Data([step % 5]), drawing: Drawing(step), tag: step)
                    case 8:
                        for (type, row): (String, Database.Row) in try contexts[0].container.fetchPending() where Bool.random(using: &generator) {
                            let inbox: Inbox = Inbox(database)
                            try inbox.insert(.saved(tag: Data([step, 1])), for: row, type: type)
                            try inbox.save()
                        }
                    default: launchADayLater(database)
                    }
                    try check()
                }
                for context: Database.Context in contexts { context.rollback() }
                for id: String in ids { contexts[0].delete(Page.self, id: id) }
                do { try contexts[0].save() } catch is Database.Failure { return }
                let inbox: Inbox = Inbox(database)
                for (type, row): (String, Database.Row) in try database.fetchPending() { try inbox.insert(.saved(tag: Data([99])), for: row, type: type) }
                try inbox.save()
                launchADayLater(database)
                try check()
                try database.transaction { (connection: inout Database.Connection) throws -> Void in
                    var named: Set<String> = []
                    try connection.forEachRow(in: Self.table) { (row: Database.Row) -> Void in named.formUnion(row.assetPaths) }
                    #expect(try files(in: database) == named)
                }
            }
        }
    }
}
