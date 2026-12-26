import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning

/// Its books go with it.
struct RuledAuthor: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String = ""
    @References(deleteRule: .cascade) var books: [RuledBook]
}

/// Its tags go when no other book has them.
struct RuledBook: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String = ""
    @Reference(from: \RuledAuthor.books) var author: RuledAuthor?
    @References(deleteRule: .deleteOrphans) var tags: [RuledTag]
}

struct RuledTag: Codable, Equatable, Identifiable, Sendable {
    var id: String
    @References(from: \RuledBook.tags) var books: [RuledBook]
}

extension TestDevice {
    /// All the app sees, having checked that predicates select the same: `["ann: b1 b2", "b1: fiction", "fiction"]`, a book with no author being `"- b3"` too.
    func library() throws -> Set<String> {
        var seen: Set<String> = []
        for author: RuledAuthor in try app.fetch(RuledAuthor.self) { seen.insert("\(author.id): \(try app.fetch(author.books).map(\.id).sorted().joined(separator: " "))") }
        for book: RuledBook in try app.fetch(RuledBook.self) {
            seen.insert("\(book.id): \(try app.fetch(book.tags).map(\.id).sorted().joined(separator: " "))")
            if try app.fetch(book.author) == nil { seen.insert("- \(book.id)") }
        }
        for tag: RuledTag in try app.fetch(RuledTag.self) { seen.insert(tag.id) }
        // Predicates and counts read the same, after rules deleted and gave back.
        #expect(try Set(app.fetch(RuledBook.self, where: #Predicate { $0.author == nil }).map { "- \($0.id)" }) == seen.filter { $0.hasPrefix("- ") })
        #expect(try Set(app.fetch(RuledAuthor.self, where: #Predicate { $0.books.isEmpty }).map(\.id)) == Set(app.fetch(RuledAuthor.self).filter { try app.fetchCount($0.books) == 0 }.map(\.id)))
        #expect(try app.fetchCount(RuledTag.self, where: #Predicate { !$0.books.isEmpty }) == app.fetch(RuledTag.self).count { try app.fetchCount($0.books) > 0 })
        return seen
    }
}

extension Scenarios {
    /// Delete rules on one device meeting changes made on another. Only the device that deletes runs them.
    @Suite struct Ruling {
        /// Two devices that both hold "b1" and "b2" by "ann", "b3" by "bob", and the tags "one" of the first and "two" of the
        /// first and the last.
        static func library() async throws -> (server: TestServer, phone: TestDevice, mac: TestDevice) {
            let server: TestServer = TestServer()
            let (phone, mac): (TestDevice, TestDevice) = (try TestDevice(server), try TestDevice(server))
            let (one, two): (RuledTag, RuledTag) = (RuledTag(id: "one"), RuledTag(id: "two"))
            let (ann, bob): (RuledAuthor, RuledAuthor) = (RuledAuthor(id: "ann"), RuledAuthor(id: "bob"))
            let (b1, b2, b3): (RuledBook, RuledBook, RuledBook) = (RuledBook(id: "b1"), RuledBook(id: "b2"), RuledBook(id: "b3"))
            phone.app.insert([ann, bob])
            try phone.app.insert([b1, b2], into: ann.books)
            try phone.app.insert(b3, into: bob.books)
            try phone.app.insert([one, two], into: b1.tags)
            try phone.app.insert(two, into: b3.tags)
            try phone.save()
            try await phone.sync()
            try await mac.sync()
            #expect(try mac.library() == ["ann: b1 b2", "bob: b3", "b1: one two", "b2: ", "b3: two", "one", "two"])
            return (server: server, phone: phone, mac: mac)
        }

        /// Syncs until both have heard everything, the phone first or last, then checks that they show `library` and hold the
        /// same relationships as the server, each between two values that are there.
        static func settle(_ server: TestServer, _ phone: TestDevice, _ mac: TestDevice, phoneFirst: Bool, _ library: Set<String>) async throws {
            for _ in 0..<4 { for device: TestDevice in phoneFirst ? [phone, mac] : [mac, phone] { try await device.sync() } }
            #expect(try phone.library() == library)
            #expect(try mac.library() == library)
            let live: Set<TestServer.Key> = server.live
            let held: [Database.Relationship] = try phone.relationships()
            #expect(try Set(mac.relationships().map(\.id)) == Set(held.map(\.id)))
            #expect(live.count { (key: TestServer.Key) -> Bool in key.type == Database.Relationship.table } == held.count)
            for end: Database.Relationship.End in held.flatMap({ [$0.source, $0.target] }) { #expect(live.contains(end)) }
            for device: TestDevice in [phone, mac] { #expect(try device.waiting().isEmpty) }
        }

        @Test func aDeletionAndAllItTakesReachesTheOtherDevice() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.library()
                phone.app.delete(RuledAuthor.self, id: "ann")
                try phone.save()
                let library: Set<String> = ["bob: b3", "b3: two", "two"]
                #expect(try phone.library() == library)
                // The rules ran once, on the phone, so the mac sends nothing back.
                try await phone.sync()
                let saves: Int = server.saves
                try await mac.sync()
                #expect(server.saves == saves)
                try await Self.settle(server, phone, mac, phoneFirst: true, library)
            }
        }

        /// An author deleted and inserted again in one save, as an import that replaces everything does, is a new one everywhere: the books
        /// that were theirs go, as after a deletion saved first, and one another device adds meanwhile is the new one's.
        @Test(arguments: [true, false]) func anAuthorInsertedAgainStartsOverOnBothDevices(phoneFirst: Bool) async throws {
            try await Scenarios.play(variant: "\(phoneFirst)") {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.library()
                phone.app.delete(RuledAuthor.self, id: "ann")
                let again: RuledAuthor = RuledAuthor(id: "ann", name: "Ann")
                phone.app.insert(again)
                try phone.app.insert(RuledBook(id: "b4"), into: again.books)
                let library: Set<String> = ["ann: b4", "bob: b3", "b3: two", "b4: ", "two"]
                #expect(try phone.app.fetch(RuledBook.self).map(\.id).sorted() == ["b3", "b4"])
                try phone.save()
                #expect(try phone.library() == library)
                try phone.relaunch()
                #expect(try phone.library() == library)
                let ann: RuledAuthor = try #require(try mac.app.fetch(RuledAuthor.self, id: "ann"))
                try mac.app.insert(RuledBook(id: "late"), into: ann.books)
                try mac.save()
                try await Self.settle(server, phone, mac, phoneFirst: phoneFirst, ["ann: b4 late", "bob: b3", "b3: two", "b4: ", "late: ", "two"])
                #expect(try mac.app.fetch(RuledAuthor.self, id: "ann")?.name == "Ann")
            }
        }

        /// The phone deletes an author the mac renamed, and its save says so. Inserting them again keeps them, with their books: that is the
        /// app's answer, not a new author.
        @Test func anAuthorKeptAfterAConflictKeepsTheirBooks() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.library()
                phone.app.delete(RuledAuthor.self, id: "ann")
                mac.app.insert(RuledAuthor(id: "ann", name: "Anne"))
                try mac.save()
                try await mac.sync()
                try await phone.sync()
                #expect(throws: Database.Failure.localMergeConflict) { try phone.save() }
                let ann: RuledAuthor = RuledAuthor(id: "ann", name: "Anne")
                phone.app.insert(ann)
                #expect(try phone.app.fetch(ann.books).map(\.id).sorted() == ["b1", "b2"])
                try phone.save()
                try await Self.settle(server, phone, mac, phoneFirst: true, ["ann: b1 b2", "bob: b3", "b1: one two", "b2: ", "b3: two", "one", "two"])
            }
        }

        /// What another device wrote is never deleted by a rule it did not see: the late book stays, with no author.
        @Test(arguments: [true, false]) func aBookGivenToADeletedAuthorStays(phoneFirst: Bool) async throws {
            try await Scenarios.play(variant: "\(phoneFirst)") {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.library()
                phone.app.delete(RuledAuthor.self, id: "ann")
                try phone.save()
                let ann: RuledAuthor = try #require(try mac.app.fetch(RuledAuthor.self, id: "ann"))
                let late: RuledBook = RuledBook(id: "late")
                try mac.app.insert(late, into: ann.books)
                try mac.app.insert(RuledTag(id: "new"), into: late.tags)
                try mac.save()
                try await Self.settle(server, phone, mac, phoneFirst: phoneFirst, ["bob: b3", "b3: two", "two", "late: new", "- late", "new"])
            }
        }

        /// The phone deleted the book itself, so moving it does not save it, whichever syncs first.
        @Test(arguments: [true, false]) func aBookMovedElsewhereGoesWithItsDeletion(phoneFirst: Bool) async throws {
            try await Scenarios.play(variant: "\(phoneFirst)") {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.library()
                phone.app.delete(RuledAuthor.self, id: "ann")
                try phone.save()
                let bob: RuledAuthor = try #require(try mac.app.fetch(RuledAuthor.self, id: "bob"))
                try mac.app.insert(RuledBook(id: "b1"), into: bob.books)
                try mac.save()
                try await Self.settle(server, phone, mac, phoneFirst: phoneFirst, ["bob: b3", "b3: two", "two"])
            }
        }

        /// Once the phone has heard of the move, the book is no longer the author's to take.
        @Test func aBookMovedBeforeTheDeletionStays() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.library()
                let bob: RuledAuthor = try #require(try mac.app.fetch(RuledAuthor.self, id: "bob"))
                try mac.app.insert(RuledBook(id: "b1"), into: bob.books)
                try mac.save()
                try await mac.sync()
                try await phone.sync()
                phone.app.delete(RuledAuthor.self, id: "ann")
                try phone.save()
                try await Self.settle(server, phone, mac, phoneFirst: true, ["bob: b1 b3", "b1: one two", "b3: two", "one", "two"])
            }
        }

        /// A tag deleted as an orphan while another book gets it goes, and the book does not keep a relationship to nothing.
        @Test(arguments: [true, false]) func aTagUsedWhileItWasAnOrphanGoes(phoneFirst: Bool) async throws {
            try await Scenarios.play(variant: "\(phoneFirst)") {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.library()
                let book: RuledBook = try #require(try phone.app.fetch(RuledBook.self, id: "b1"))
                try phone.app.remove(RuledTag(id: "one"), from: book.tags)
                try phone.save()
                let other: RuledBook = try #require(try mac.app.fetch(RuledBook.self, id: "b2"))
                try mac.app.insert(RuledTag(id: "one"), into: other.tags)
                try mac.save()
                try await Self.settle(server, phone, mac, phoneFirst: phoneFirst, ["ann: b1 b2", "bob: b3", "b1: two", "b2: ", "b3: two", "two"])
            }
        }

        /// The mac edits a book the phone's rule deletes. The edit waits for the app, as it does when the app deletes the book.
        @Test(arguments: [true, false]) func aBookEditedElsewhereWaitsForTheApp(phoneFirst: Bool) async throws {
            try await Scenarios.play(variant: "\(phoneFirst)") {
                let (_, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.library()
                phone.app.delete(RuledAuthor.self, id: "ann")
                try phone.save()
                mac.app.insert(RuledBook(id: "b1", title: "Edited"))
                try mac.save()
                for device: TestDevice in phoneFirst ? [phone, mac, phone] : [mac, phone, mac] { try await device.sync() }
                let waiting: TestDevice = phoneFirst ? mac : phone
                #expect(try waiting.app.failures(of: RuledBook.self) == ["b1": phoneFirst ? .deletedOnServer : .localMergeConflict])
                // The app keeps it. The author and the tag that only it had are gone.
                waiting.app.insert(RuledBook(id: "b1", title: "Edited"))
                try waiting.save()
                for _ in 0..<4 { for device: TestDevice in [phone, mac] { try await device.sync() } }
                for device: TestDevice in [phone, mac] {
                    #expect(try device.library() == ["bob: b3", "b1: two", "- b1", "b3: two", "two"])
                    #expect(try device.app.fetch(RuledBook.self, id: "b1")?.title == "Edited")
                }
            }
        }

        // MARK: A deletion taken back

        /// The phone deletes an author the mac edits. Whichever hears of it asks its app, and keeping the author keeps their books,
        /// while letting the author go leaves the books with none.
        @Test(arguments: [true, false], [true, false]) func anAuthorKeptHasTheirBooks(phoneFirst: Bool, isKept: Bool) async throws {
            try await Scenarios.play(variant: "\(phoneFirst) \(isKept)") {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Linking.pair()
                for (id, author): (String, String) in [("b2", "ann"), ("b3", "ann")] {
                    phone.app.insert(LinkedBook(id: id, title: id))
                    try phone.link(book: id, to: author)
                }
                try await phone.sync()
                try await mac.sync()
                // Before it, the phone takes one of the books away, which is meant to stay so.
                let book: LinkedBook = try #require(try phone.app.fetch(LinkedBook.self, id: "b3"))
                try phone.app.remove(LinkedAuthor(id: "ann", name: "ann"), from: book.author)
                try phone.save()
                try await Task.sleep(for: .milliseconds(3))
                if phoneFirst { try await phone.sync(); try await mac.sync() }
                phone.app.delete(LinkedAuthor.self, id: "ann")
                try phone.save()
                #expect(try phone.relationships().isEmpty)
                mac.app.insert(LinkedAuthor(id: "ann", name: "Ann"))
                try mac.save()
                for device: TestDevice in phoneFirst ? [phone, mac, phone] : [mac, phone, mac] { try await device.sync() }
                let waiting: TestDevice = phoneFirst ? mac : phone
                #expect(try waiting.app.failures(of: LinkedAuthor.self) == ["ann": phoneFirst ? .deletedOnServer : .localMergeConflict])
                if isKept { waiting.app.insert(LinkedAuthor(id: "ann", name: "Ann")) } else { waiting.app.delete(LinkedAuthor.self, id: "ann") }
                try waiting.save()
                for _ in 0..<2 { for device: TestDevice in [phone, mac] { try await device.sync() } }
                for device: TestDevice in [phone, mac] {
                    #expect(try device.app.fetch(LinkedAuthor.self, id: "ann")?.name == (isKept ? "Ann" : nil))
                    #expect(try device.author(ofBook: "b1") == (isKept ? "ann" : nil))
                    #expect(try device.author(ofBook: "b2") == (isKept ? "ann" : nil))
                    #expect(try device.author(ofBook: "b3") == nil)
                }
                try await Linking.settle(server, phone, mac)
            }
        }

        /// A book given to another author while its own is in doubt stays with the new one.
        @Test(arguments: [true, false]) func aBookGivenAwayMeanwhileDoesNotComeBack(phoneFirst: Bool) async throws {
            try await Scenarios.play(variant: "\(phoneFirst)") {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Linking.pair()
                phone.app.delete(LinkedAuthor.self, id: "ann")
                try phone.save()
                try phone.link(book: "b1", to: "bob")
                mac.app.insert(LinkedAuthor(id: "ann", name: "Ann"))
                try mac.save()
                for device: TestDevice in phoneFirst ? [phone, mac, phone] : [mac, phone, mac] { try await device.sync() }
                let waiting: TestDevice = phoneFirst ? mac : phone
                waiting.app.insert(LinkedAuthor(id: "ann", name: "Ann"))
                try waiting.save()
                try await Linking.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] { #expect(try device.author(ofBook: "b1") == "bob") }
            }
        }

        // MARK: At random

        /// Three devices relate, move, edit, delete and sync at random, settling what waits for the app at random too, then agree.
        ///
        /// On a network that fails, small pages part relationships from their values, syncs end anywhere in between, and apps quit.
        @Test(arguments: 1...24 as ClosedRange<UInt64>, [true, false]) func devicesDeletingAtRandomConverge(seed: UInt64, isReliable: Bool) async throws {
            try await Scenarios.play(variant: "seed \(seed)\(isReliable ? "" : ", unreliable")", iterations: 5) {
                var random: SeededGenerator = SeededGenerator(state: seed)
                let server: TestServer = isReliable ? TestServer() : TestServer(limit: 3, pageSize: 2)
                if !isReliable { server.with { $0.faults = SeededGenerator(state: seed) } }
                let devices: [TestDevice] = try (0..<3).map { (_: Int) throws -> TestDevice in try TestDevice(server) }
                /// Answers for the app each value that waits for it.
                func resolve(_ device: TestDevice) throws {
                    for id: String in try device.app.failures(of: RuledAuthor.self).keys.sorted() {
                        if Bool.random(using: &random) { device.app.insert(RuledAuthor(id: id, name: "kept")) } else { device.app.delete(RuledAuthor.self, id: id) }
                    }
                    for id: String in try device.app.failures(of: RuledBook.self).keys.sorted() {
                        if Bool.random(using: &random) { device.app.insert(RuledBook(id: id, title: "kept")) } else { device.app.delete(RuledBook.self, id: id) }
                    }
                    try device.save()
                }
                for step: Int in 0..<150 {
                    let device: TestDevice = devices.randomElement(using: &random)!
                    let author: RuledAuthor = RuledAuthor(id: ["ann", "bob", "carol"].randomElement(using: &random)!)
                    let book: RuledBook = RuledBook(id: ["b1", "b2", "b3", "b4"].randomElement(using: &random)!)
                    let tag: RuledTag = RuledTag(id: ["one", "two", "three"].randomElement(using: &random)!)
                    try resolve(device)
                    switch Int.random(in: 0..<(isReliable ? 12 : 13), using: &random) {
                    case 0..<3:
                        guard let author: RuledAuthor = try device.app.fetch(RuledAuthor.self, id: author.id) else { device.app.insert(author); break }
                        try device.app.insert(book, into: author.books)
                    case 3..<5:
                        guard let book: RuledBook = try device.app.fetch(RuledBook.self, id: book.id) else { device.app.insert(book); break }
                        try device.app.insert(tag, into: book.tags)
                    case 5:
                        guard let book: RuledBook = try device.app.fetch(RuledBook.self, id: book.id) else { continue }
                        try device.app.remove(tag, from: book.tags)
                    case 6: device.app.insert(RuledAuthor(id: author.id, name: "\(step)"))
                    case 7: device.app.insert(RuledBook(id: book.id, title: "\(step)"))
                    case 8: device.app.delete(RuledAuthor.self, id: author.id)
                    case 9: device.app.delete(RuledBook.self, id: book.id)
                    case 12:
                        try device.relaunch()
                        try device.database.register(RuledAuthor.self)
                        try device.database.register(RuledBook.self)
                        try device.database.register(RuledTag.self)
                    default: do { try await device.sync() } catch is TestServer.Offline {}
                    }
                    try device.save()
                }
                server.with { $0.faults = nil }
                // Until no app has anything to answer.
                for _ in 0..<12 { for device: TestDevice in devices { try await device.sync(); try resolve(device) } }
                for _ in 0..<3 { for device: TestDevice in devices { try await device.sync() } }
                let seen: Set<Set<String>> = Set(try devices.map { (device: TestDevice) throws -> Set<String> in try device.library() })
                #expect(seen.count == 1, "devices show \(seen)")
                for device: TestDevice in devices {
                    #expect(try device.waiting().isEmpty)
                    #expect(try Set(device.relationships().map(\.id)) == Set(devices[0].relationships().map(\.id)))
                }
                // Between values that are there, each book with one author.
                let values: Set<String> = Set(try devices[0].library().compactMap { (line: String) -> String? in line.split(separator: ":").first.map(String.init) })
                for relationship: Database.Relationship in try devices[0].relationships() {
                    #expect(values.contains(relationship.source.id) && values.contains(relationship.target.id), "\(relationship.source.id) \(relationship.property) \(relationship.target.id)")
                }
            }
        }
    }
}
