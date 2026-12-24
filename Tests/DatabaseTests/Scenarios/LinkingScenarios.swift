import Foundation
@testable import Database
import Synchronization
import Testing
import Versioning

/// The author a ``LinkedBook`` refers to.
struct LinkedAuthor: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
}

/// A value with a relationship, for the scenarios that link.
struct LinkedBook: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    @Reference var author: LinkedAuthor?
}

/// A pair, each of which refers to one of the other: `LinkedPassport.owner` names the first side with `from:`.
struct LinkedPerson: Codable, Equatable, Identifiable, Sendable {
    var id: String
    @Reference var passport: LinkedPassport?
}

struct LinkedPassport: Codable, Equatable, Identifiable, Sendable {
    var id: String
    @Reference(from: \LinkedPerson.passport) var owner: LinkedPerson? = nil
}

extension TestDevice {
    /// Each person who shows a passport, with its id, having checked that every passport shows the same from its side.
    func passports() throws -> [String: String] {
        var held: [String: String] = [:]
        for person: LinkedPerson in try app.fetch(LinkedPerson.self) { held[person.id] = try app.fetch(person.passport)?.id }
        var owned: [String: String] = [:]
        for passport: LinkedPassport in try app.fetch(LinkedPassport.self) {
            if let owner: LinkedPerson = try app.fetch(passport.owner) { owned[owner.id] = passport.id }
        }
        #expect(held == owned)
        return held
    }

    /// The id of the author the app sees on the book with `id`, or nil when it has none or there is no such book.
    func author(ofBook id: String) throws -> String? {
        guard let book: LinkedBook = try app.fetch(LinkedBook.self, id: id) else { return nil }
        return try app.fetch(book.author)?.id
    }

    /// Makes the author with `id` that of the book with `book`, as the app does, and saves it.
    func link(book: String, to id: String) throws {
        let book: LinkedBook = try #require(try app.fetch(LinkedBook.self, id: book))
        try app.insert(LinkedAuthor(id: id, name: id), into: book.author)
        try app.save()
    }

    /// Every link this device holds that is not deleted.
    func relationships() throws -> [Database.Relationship] {
        try app.fetch(Database.Relationship.self)
    }
}

extension Scenarios {
    /// Values that refer to others, linked on one device and read on another. A link is an object of its own, so it syncs
    /// beside the values, and the devices agree on it whatever each did meanwhile.
    @Suite struct Linking {
        /// Two devices that both hold the book "b1" by "ann", and the authors "ann" and "bob".
        static func pair() throws -> (server: TestServer, phone: TestDevice, mac: TestDevice) {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            phone.app.insert(LinkedAuthor(id: "bob", name: "bob"))
            phone.app.insert(LinkedBook(id: "b1", title: "Emma", author: LinkedAuthor(id: "ann", name: "ann")))
            try phone.save()
            try phone.sync()
            try mac.sync()
            return (server: server, phone: phone, mac: mac)
        }

        /// Syncs until both have heard everything, then checks that they agree with each other and with the server, that
        /// nothing waits, and that no link is left from or to a value that is gone.
        static func settle(_ server: TestServer, _ devices: TestDevice...) throws {
            for _ in 0..<3 { for device: TestDevice in devices { try device.sync() } }
            let books: String = Database.tableName(for: LinkedBook.self)
            let authors: String = Database.tableName(for: LinkedAuthor.self)
            let held: [Set<UUID>] = try devices.map { (device: TestDevice) throws -> Set<UUID> in Set(try device.relationships().map(\.id)) }
            let live: Set<TestServer.Key> = server.state.withLock { (state: inout TestServer.State) -> Set<TestServer.Key> in
                Set(state.records.filter { $0.value.json != nil }.keys)
            }
            #expect(held.allSatisfy { (ids: Set<UUID>) -> Bool in ids == held[0] })
            #expect(live.count { (key: TestServer.Key) -> Bool in key.type == Database.Relationship.table } == held[0].count)
            for relationship: Database.Relationship in try devices[0].relationships() {
                #expect(live.contains(TestServer.Key(type: books, id: .string(relationship.source.id))))
                #expect(live.contains(TestServer.Key(type: authors, id: .string(relationship.target.id))))
            }
            for device: TestDevice in devices { #expect(try device.waiting().isEmpty) }
        }

        @Test func aLinkReachesTheOtherDevice() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Self.pair()
                #expect(try mac.author(ofBook: "b1") == "ann")
                let before: Int = server.saves
                try mac.link(book: "b1", to: "bob")
                try mac.sync()
                // The new link and the deletion of the old one: neither the book nor an author is sent.
                #expect(server.saves == before + 2)
                try phone.sync()
                #expect(try phone.author(ofBook: "b1") == "bob")
                try Self.settle(server, phone, mac)
            }
        }

        @Test func aRemovedLinkIsRemovedOnTheOtherDevice() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Self.pair()
                let book: LinkedBook = try #require(try phone.app.fetch(LinkedBook.self, id: "b1"))
                try phone.app.remove(LinkedAuthor(id: "ann", name: "ann"), from: book.author)
                try phone.save()
                try phone.sync()
                try mac.sync()
                #expect(try mac.author(ofBook: "b1") == nil)
                #expect(try mac.app.fetchCount(LinkedAuthor.self) == 2)
                try Self.settle(server, phone, mac)
            }
        }

        /// Linking changes neither value, so an edit to the book on one device and a link on the other never meet.
        @Test func aLinkAndAnEditOfTheSameBookBothSurvive() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Self.pair()
                try phone.link(book: "b1", to: "bob")
                var book: LinkedBook = try #require(try mac.app.fetch(LinkedBook.self, id: "b1"))
                book.title = "Emma, revised"
                mac.app.insert(book)
                try mac.save()
                try Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] {
                    #expect(try device.app.fetch(LinkedBook.self, id: "b1")?.title == "Emma, revised")
                    #expect(try device.author(ofBook: "b1") == "bob")
                }
            }
        }

        @Test func twoDevicesLinkingOneBookAgreeOnTheLast() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Self.pair()
                try phone.link(book: "b1", to: "carol")
                try mac.link(book: "b1", to: "bob")
                // The later link wins, though the earlier one syncs last.
                try mac.sync()
                try Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] { #expect(try device.author(ofBook: "b1") == "bob") }
                // Clearing it does not bring the other back.
                let book: LinkedBook = try #require(try phone.app.fetch(LinkedBook.self, id: "b1"))
                try phone.app.remove(LinkedAuthor(id: "bob", name: "bob"), from: book.author)
                try phone.save()
                try Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] { #expect(try device.author(ofBook: "b1") == nil) }
                #expect(try phone.relationships().isEmpty)
            }
        }

        /// Deleting the author two devices last agreed on leaves the book with none, not with the one that lost.
        @Test func deletingTheAuthorThatWonLeavesNone() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Self.pair()
                try phone.link(book: "b1", to: "carol")
                try mac.link(book: "b1", to: "bob")
                try Self.settle(server, phone, mac)
                phone.app.delete(LinkedAuthor.self, id: "bob")
                try phone.save()
                try Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] { #expect(try device.author(ofBook: "b1") == nil) }
                #expect(try mac.relationships().isEmpty)
            }
        }

        @Test func aLinkAddedWhileAnotherDeviceRemovedTheOldOneStays() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Self.pair()
                try mac.link(book: "b1", to: "bob")
                let book: LinkedBook = try #require(try phone.app.fetch(LinkedBook.self, id: "b1"))
                try phone.app.remove(LinkedAuthor(id: "ann", name: "ann"), from: book.author)
                try phone.save()
                try Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] { #expect(try device.author(ofBook: "b1") == "bob") }
            }
        }

        /// One device clears the author while the other clears it and gives the same one again. The two touch one
        /// relationship, and the one given again stays, with nothing left waiting for the app.
        @Test(arguments: [true, false]) func anAuthorGivenAgainOutlivesItsRemovalElsewhere(removalFirst: Bool) throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Self.pair()
                for device: TestDevice in [phone, mac] {
                    let book: LinkedBook = try #require(try device.app.fetch(LinkedBook.self, id: "b1"))
                    try device.app.remove(LinkedAuthor(id: "ann", name: "ann"), from: book.author)
                    try device.save()
                }
                try mac.link(book: "b1", to: "ann")
                for _ in 0..<4 { for device: TestDevice in removalFirst ? [phone, mac] : [mac, phone] { try device.sync() } }
                for device: TestDevice in [phone, mac] {
                    #expect(try device.author(ofBook: "b1") == "ann")
                    #expect(try device.relationships().count == 1)
                    #expect(try device.app.failures(of: Database.Relationship.self).isEmpty)
                }
                try Self.settle(server, phone, mac)
            }
        }

        @Test func deletingAnAuthorClearsItOnEveryDevice() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Self.pair()
                phone.app.delete(LinkedAuthor.self, id: "ann")
                try phone.save()
                try Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] {
                    #expect(try device.author(ofBook: "b1") == nil)
                    #expect(try device.app.fetch(LinkedBook.self, id: "b1") != nil)
                }
                #expect(try mac.relationships().isEmpty)
            }
        }

        @Test func anAuthorDeletedWhileTheBookMovedToAnotherKeepsTheMove() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Self.pair()
                phone.app.delete(LinkedAuthor.self, id: "ann")
                try phone.save()
                try mac.link(book: "b1", to: "bob")
                try Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] { #expect(try device.author(ofBook: "b1") == "bob") }
            }
        }

        /// The phone deletes an author before it hears that the mac gave a new book to them, in both sync orders.
        @Test(arguments: [true, false]) func aBookByAnAuthorDeletedElsewhereHasNone(deletionFirst: Bool) throws {
            try Scenarios.play(variant: "\(deletionFirst)") {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Self.pair()
                phone.app.delete(LinkedAuthor.self, id: "ann")
                try phone.save()
                mac.app.insert(LinkedBook(id: "b2", title: "Persuasion", author: LinkedAuthor(id: "ann", name: "ann")))
                try mac.save()
                if deletionFirst { try phone.sync() } else { try mac.sync() }
                try Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] {
                    #expect(try device.app.fetch(LinkedBook.self, id: "b2")?.title == "Persuasion")
                    #expect(try device.author(ofBook: "b2") == nil)
                }
                #expect(try phone.relationships().isEmpty)
            }
        }

        /// A link can arrive in an earlier page than the values it joins, and nothing drops it.
        @Test func aLinkThatArrivesBeforeItsValuesWaitsForThem() throws {
            try Scenarios.play {
                let (server, _, _): (TestServer, TestDevice, TestDevice) = try Self.pair()
                let changes: [(key: TestServer.Key, record: TestServer.Record)] = server.changes(since: 0).changes
                let late: TestDevice = try TestDevice(server)
                for isRelationship: Bool in [true, false] {
                    for (key, record): (TestServer.Key, TestServer.Record) in changes where (key.type == Database.Relationship.table) == isRelationship {
                        try late.inbox.insert(json: #require(record.json), id: key.id, tag: TestServer.tag(record.version), type: key.type)
                    }
                    try late.inbox.save()
                    #expect(try late.author(ofBook: "b1") == (isRelationship ? nil : "ann"))
                }
                #expect(try late.waiting().isEmpty)
            }
        }

        @Test func linksSurviveARelaunch() throws {
            try Scenarios.play(iterations: 10) {
                try Scenarios.onFile { (url: URL) throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    phone.app.insert(LinkedBook(id: "b1", title: "Emma", author: LinkedAuthor(id: "ann", name: "ann")))
                    try phone.save()
                    try phone.relaunch()
                    #expect(try phone.author(ofBook: "b1") == "ann")
                    // Deleting the author in a launch that never linked anything still clears the link.
                    phone.app.delete(LinkedAuthor.self, id: "ann")
                    try phone.save()
                    #expect(try phone.relationships().isEmpty)
                    try Self.settle(server, phone)
                }
            }
        }

        /// Two devices that both hold the people "ann" and "bob" and the passports "p1" and "p2", none linked.
        static func owners() throws -> (server: TestServer, phone: TestDevice, mac: TestDevice) {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            for id: String in ["ann", "bob"] { phone.app.insert(LinkedPerson(id: id)) }
            for id: String in ["p1", "p2"] { phone.app.insert(LinkedPassport(id: id)) }
            try phone.save()
            try phone.sync()
            try mac.sync()
            return (server: server, phone: phone, mac: mac)
        }

        /// Each device gives one passport to another person, one of them from the passport's side. The later has it.
        @Test func onePassportGivenToTwoPeopleGoesToTheLast() throws {
            try Scenarios.play {
                let (_, phone, mac): (TestServer, TestDevice, TestDevice) = try Self.owners()
                let ann: LinkedPerson = try #require(try phone.app.fetch(LinkedPerson.self, id: "ann"))
                try phone.app.insert(LinkedPassport(id: "p1"), into: ann.passport)
                try phone.save()
                let passport: LinkedPassport = try #require(try mac.app.fetch(LinkedPassport.self, id: "p1"))
                try mac.app.insert(LinkedPerson(id: "bob"), into: passport.owner)
                try mac.save()
                try mac.sync()
                for _ in 0..<3 { for device: TestDevice in [phone, mac] { try device.sync() } }
                for device: TestDevice in [phone, mac] { #expect(try device.passports() == ["bob": "p1"]) }
                // Deleting the person who won leaves the passport with none, not with the one who lost.
                phone.app.delete(LinkedPerson.self, id: "bob")
                try phone.save()
                for _ in 0..<3 { for device: TestDevice in [phone, mac] { try device.sync() } }
                for device: TestDevice in [phone, mac] { #expect(try device.passports().isEmpty) }
                #expect(try mac.relationships().isEmpty)
            }
        }

        /// Three devices pair, part, delete and sync at random from either side, then agree.
        @Test(arguments: 1...12 as ClosedRange<UInt64>) func devicesPairingAtRandomConverge(seed: UInt64) throws {
            try Scenarios.play(variant: "seed \(seed)", iterations: 5) {
                var random: SeededGenerator = SeededGenerator(state: seed)
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Self.owners()
                let devices: [TestDevice] = [phone, mac, try TestDevice(server)]
                for _ in 0..<150 {
                    let device: TestDevice = devices.randomElement(using: &random)!
                    let person: LinkedPerson = LinkedPerson(id: ["ann", "bob", "carol"].randomElement(using: &random)!)
                    let passport: LinkedPassport = LinkedPassport(id: ["p1", "p2", "p3"].randomElement(using: &random)!)
                    switch Int.random(in: 0..<12, using: &random) {
                    case 0..<3:
                        guard let person: LinkedPerson = try device.app.fetch(LinkedPerson.self, id: person.id) else { device.app.insert(person); continue }
                        try device.app.insert(passport, into: person.passport)
                    case 3..<6:
                        guard let passport: LinkedPassport = try device.app.fetch(LinkedPassport.self, id: passport.id) else { device.app.insert(passport); continue }
                        try device.app.insert(person, into: passport.owner)
                    case 6:
                        guard let passport: LinkedPassport = try device.app.fetch(LinkedPassport.self, id: passport.id) else { continue }
                        try device.app.remove(person, from: passport.owner)
                    case 7: device.app.delete(LinkedPerson.self, id: person.id)
                    case 8: device.app.delete(LinkedPassport.self, id: passport.id)
                    default: try device.sync()
                    }
                    try device.save()
                    _ = try device.passports()
                }
                for _ in 0..<4 { for device: TestDevice in devices { try device.sync() } }
                let seen: Set<[String: String]> = Set(try devices.map { (device: TestDevice) throws -> [String: String] in try device.passports() })
                #expect(seen.count == 1, "devices show \(seen)")
                let held: [Set<UUID>] = try devices.map { (device: TestDevice) throws -> Set<UUID> in Set(try device.relationships().map(\.id)) }
                #expect(held.allSatisfy { (ids: Set<UUID>) -> Bool in ids == held[0] })
            }
        }

        /// Three devices link, clear, delete and sync at random, then agree.
        @Test(arguments: 1...12 as ClosedRange<UInt64>) func devicesLinkingAtRandomConverge(seed: UInt64) throws {
            try Scenarios.play(variant: "seed \(seed)", iterations: 5) {
                var random: SeededGenerator = SeededGenerator(state: seed)
                let server: TestServer = TestServer()
                let devices: [TestDevice] = try (0..<3).map { (_: Int) throws -> TestDevice in try TestDevice(server) }
                let books: [String] = ["b1", "b2", "b3"]
                for book: String in books { devices[0].app.insert(LinkedBook(id: book, title: book)) }
                try devices[0].save()
                for device: TestDevice in devices { try device.sync() }
                for _ in 0..<150 {
                    let device: TestDevice = devices.randomElement(using: &random)!
                    let author: String = ["ann", "bob", "carol", "dave"].randomElement(using: &random)!
                    let book: LinkedBook = try #require(try device.app.fetch(LinkedBook.self, id: books.randomElement(using: &random)!))
                    switch Int.random(in: 0..<10, using: &random) {
                    case 0..<4: try device.link(book: book.id, to: author)
                    case 4:
                        guard let current: LinkedAuthor = try device.app.fetch(book.author) else { continue }
                        try device.app.remove(current, from: book.author)
                        try device.save()
                    case 5:
                        device.app.delete(LinkedAuthor.self, id: author)
                        try device.save()
                    default: try device.sync()
                    }
                }
                for _ in 0..<4 { for device: TestDevice in devices { try device.sync() } }
                for book: String in books {
                    let seen: Set<String?> = Set(try devices.map { (device: TestDevice) throws -> String? in try device.author(ofBook: book) })
                    #expect(seen.count == 1, "\(book) has authors \(seen)")
                }
                let held: [Set<UUID>] = try devices.map { (device: TestDevice) throws -> Set<UUID> in Set(try device.relationships().map(\.id)) }
                #expect(held.allSatisfy { (ids: Set<UUID>) -> Bool in ids == held[0] })
            }
        }
    }
}
