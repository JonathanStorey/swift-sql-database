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
    @Reference(from: \LinkedPerson.passport) var owner: LinkedPerson?
}

/// A shelf holds many films, each on one shelf, and a film has many genres, each of many films.
struct LinkedShelf: Codable, Equatable, Identifiable, Sendable {
    var id: String
    @References var films: [LinkedFilm]
}

struct LinkedFilm: Codable, Equatable, Identifiable, Sendable {
    var id: String
    @Reference(from: \LinkedShelf.films) var shelf: LinkedShelf?
    @References var genres: [LinkedGenre]
}

struct LinkedGenre: Codable, Equatable, Identifiable, Sendable {
    var id: String
    @References(from: \LinkedFilm.genres) var films: [LinkedFilm]
}

extension TestDevice {
    /// What the app sees of every film: `"f1": "shelf: genre genre"`, having checked that the shelves and the genres show the
    /// same from their side, one at a time and all at once.
    func films() throws -> [String: String] {
        let films: [LinkedFilm] = try app.fetch(LinkedFilm.self)
        let shelves: [String: LinkedShelf] = try app.fetch(\.shelf, of: films)
        let genres: [String: [LinkedGenre]] = try app.fetch(\.genres, of: films)
        var onShelves: Set<String> = []
        for shelf: LinkedShelf in try app.fetch(LinkedShelf.self) {
            let held: [LinkedFilm] = try app.fetch(shelf.films)
            #expect(try app.fetchCount(shelf.films) == held.count)
            for film: LinkedFilm in held { onShelves.insert("\(film.id) \(shelf.id)") }
        }
        #expect(onShelves == Set(shelves.map { (film: String, shelf: LinkedShelf) -> String in "\(film) \(shelf.id)" }))
        var ofGenres: Set<String> = []
        for genre: LinkedGenre in try app.fetch(LinkedGenre.self) {
            for film: LinkedFilm in try app.fetch(genre.films) { ofGenres.insert("\(film.id) \(genre.id)") }
        }
        #expect(ofGenres == Set(genres.flatMap { (film: String, genres: [LinkedGenre]) -> [String] in genres.map { (genre: LinkedGenre) -> String in "\(film) \(genre.id)" } }))
        return Dictionary(uniqueKeysWithValues: films.map { (film: LinkedFilm) -> (String, String) in
            (film.id, "\(shelves[film.id]?.id ?? "none"): \((genres[film.id] ?? []).map(\.id).joined(separator: " "))")
        })
    }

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
        static func pair() async throws -> (server: TestServer, phone: TestDevice, mac: TestDevice) {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            phone.app.insert(LinkedAuthor(id: "bob", name: "bob"))
            let book: LinkedBook = LinkedBook(id: "b1", title: "Emma")
            phone.app.insert(book)
            try phone.app.insert(LinkedAuthor(id: "ann", name: "ann"), into: book.author)
            try phone.save()
            try await phone.sync()
            try await mac.sync()
            return (server: server, phone: phone, mac: mac)
        }

        /// Syncs until both have heard everything, then checks that they agree with each other and with the server, that
        /// nothing waits, and that no link is left from or to a value that is gone.
        static func settle(_ server: TestServer, _ devices: TestDevice...) async throws {
            for _ in 0..<3 { for device: TestDevice in devices { try await device.sync() } }
            let books: String = Database.tableName(for: LinkedBook.self)
            let authors: String = Database.tableName(for: LinkedAuthor.self)
            let held: [Set<UUID>] = try devices.map { (device: TestDevice) throws -> Set<UUID> in Set(try device.relationships().map(\.id)) }
            let live: Set<TestServer.Key> = server.live
            #expect(held.allSatisfy { (ids: Set<UUID>) -> Bool in ids == held[0] })
            #expect(live.count { (key: TestServer.Key) -> Bool in key.type == Database.Relationship.table } == held[0].count)
            for relationship: Database.Relationship in try devices[0].relationships() {
                #expect(relationship.source.type == books && live.contains(relationship.source))
                #expect(relationship.target.type == authors && live.contains(relationship.target))
            }
            for device: TestDevice in devices { #expect(try device.waiting().isEmpty) }
        }

        @Test func aLinkReachesTheOtherDevice() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                #expect(try mac.author(ofBook: "b1") == "ann")
                let before: Int = server.saves
                try mac.link(book: "b1", to: "bob")
                try await mac.sync()
                // The new link and the deletion of the old one: neither the book nor an author is sent.
                #expect(server.saves == before + 2)
                try await phone.sync()
                #expect(try phone.author(ofBook: "b1") == "bob")
                try await Self.settle(server, phone, mac)
            }
        }

        @Test func aRemovedLinkIsRemovedOnTheOtherDevice() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                let book: LinkedBook = try #require(try phone.app.fetch(LinkedBook.self, id: "b1"))
                try phone.app.remove(LinkedAuthor(id: "ann", name: "ann"), from: book.author)
                try phone.save()
                try await phone.sync()
                try await mac.sync()
                #expect(try mac.author(ofBook: "b1") == nil)
                #expect(try mac.app.fetchCount(LinkedAuthor.self) == 2)
                try await Self.settle(server, phone, mac)
            }
        }

        /// Linking changes neither value, so an edit to the book on one device and a link on the other never meet.
        @Test func aLinkAndAnEditOfTheSameBookBothSurvive() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                try phone.link(book: "b1", to: "bob")
                var book: LinkedBook = try #require(try mac.app.fetch(LinkedBook.self, id: "b1"))
                book.title = "Emma, revised"
                mac.app.insert(book)
                try mac.save()
                try await Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] {
                    #expect(try device.app.fetch(LinkedBook.self, id: "b1")?.title == "Emma, revised")
                    #expect(try device.author(ofBook: "b1") == "bob")
                }
            }
        }

        @Test func twoDevicesLinkingOneBookAgreeOnTheLast() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                try phone.link(book: "b1", to: "carol")
                try mac.link(book: "b1", to: "bob")
                // The later link wins, though the earlier one syncs last.
                try await mac.sync()
                try await Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] { #expect(try device.author(ofBook: "b1") == "bob") }
                // Clearing it does not bring the other back.
                let book: LinkedBook = try #require(try phone.app.fetch(LinkedBook.self, id: "b1"))
                try phone.app.remove(LinkedAuthor(id: "bob", name: "bob"), from: book.author)
                try phone.save()
                try await Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] { #expect(try device.author(ofBook: "b1") == nil) }
                #expect(try phone.relationships().isEmpty)
            }
        }

        /// Deleting the author two devices last agreed on leaves the book with none, not with the one that lost.
        @Test func deletingTheAuthorThatWonLeavesNone() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                try phone.link(book: "b1", to: "carol")
                try mac.link(book: "b1", to: "bob")
                try await Self.settle(server, phone, mac)
                phone.app.delete(LinkedAuthor.self, id: "bob")
                try phone.save()
                try await Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] { #expect(try device.author(ofBook: "b1") == nil) }
                #expect(try mac.relationships().isEmpty)
            }
        }

        @Test func aLinkAddedWhileAnotherDeviceRemovedTheOldOneStays() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                try mac.link(book: "b1", to: "bob")
                let book: LinkedBook = try #require(try phone.app.fetch(LinkedBook.self, id: "b1"))
                try phone.app.remove(LinkedAuthor(id: "ann", name: "ann"), from: book.author)
                try phone.save()
                try await Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] { #expect(try device.author(ofBook: "b1") == "bob") }
            }
        }

        /// One device clears the author while the other clears it and gives the same one again. The two touch one
        /// relationship, and the one given again stays, with nothing left waiting for the app.
        @Test(arguments: [true, false]) func anAuthorGivenAgainOutlivesItsRemovalElsewhere(removalFirst: Bool) async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                for device: TestDevice in [phone, mac] {
                    let book: LinkedBook = try #require(try device.app.fetch(LinkedBook.self, id: "b1"))
                    try device.app.remove(LinkedAuthor(id: "ann", name: "ann"), from: book.author)
                    try device.save()
                }
                try mac.link(book: "b1", to: "ann")
                for _ in 0..<4 { for device: TestDevice in removalFirst ? [phone, mac] : [mac, phone] { try await device.sync() } }
                for device: TestDevice in [phone, mac] {
                    #expect(try device.author(ofBook: "b1") == "ann")
                    #expect(try device.relationships().count == 1)
                    #expect(try device.app.failures(of: Database.Relationship.self).isEmpty)
                }
                try await Self.settle(server, phone, mac)
            }
        }

        @Test func deletingAnAuthorClearsItOnEveryDevice() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                phone.app.delete(LinkedAuthor.self, id: "ann")
                try phone.save()
                try await Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] {
                    #expect(try device.author(ofBook: "b1") == nil)
                    #expect(try device.app.fetch(LinkedBook.self, id: "b1") != nil)
                }
                #expect(try mac.relationships().isEmpty)
            }
        }

        @Test func anAuthorDeletedWhileTheBookMovedToAnotherKeepsTheMove() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                phone.app.delete(LinkedAuthor.self, id: "ann")
                try phone.save()
                try mac.link(book: "b1", to: "bob")
                try await Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] { #expect(try device.author(ofBook: "b1") == "bob") }
            }
        }

        /// The phone deletes an author before it hears that the mac gave a new book to them, in both sync orders.
        @Test(arguments: [true, false]) func aBookByAnAuthorDeletedElsewhereHasNone(deletionFirst: Bool) async throws {
            try await Scenarios.play(variant: "\(deletionFirst)") {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                phone.app.delete(LinkedAuthor.self, id: "ann")
                try phone.save()
                let book: LinkedBook = LinkedBook(id: "b2", title: "Persuasion")
                mac.app.insert(book)
                try mac.app.insert(LinkedAuthor(id: "ann", name: "ann"), into: book.author)
                try mac.save()
                if deletionFirst { try await phone.sync() } else { try await mac.sync() }
                try await Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] {
                    #expect(try device.app.fetch(LinkedBook.self, id: "b2")?.title == "Persuasion")
                    #expect(try device.author(ofBook: "b2") == nil)
                }
                #expect(try phone.relationships().isEmpty)
            }
        }

        /// The phone renames Ann while the Mac makes her the author of another book. The Mac's copy is as it has her, so relating her
        /// is no edit and the new name stays on both, whichever syncs first. A copy it renamed is an edit, and the last to sync names her.
        @Test(arguments: [true, false], [true, false]) func anAuthorRenamedWhileLinkedElsewhere(renameFirst: Bool, isEdited: Bool) async throws {
            try await Scenarios.play(variant: "\(renameFirst) \(isEdited)") {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                phone.app.insert(LinkedAuthor(id: "ann", name: "Ann Smith"))
                try phone.save()
                let book: LinkedBook = LinkedBook(id: "b2", title: "Persuasion")
                mac.app.insert(book)
                try mac.app.insert(LinkedAuthor(id: "ann", name: isEdited ? "Annie" : "ann"), into: book.author)
                try mac.save()
                if renameFirst { try await phone.sync() } else { try await mac.sync() }
                try await Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] {
                    #expect(try device.app.fetch(LinkedAuthor.self, id: "ann")?.name == (isEdited && renameFirst ? "Annie" : "Ann Smith"))
                    #expect(try device.author(ofBook: "b1") == "ann")
                    #expect(try device.author(ofBook: "b2") == "ann")
                }
            }
        }

        /// The phone changes its copy of an author before each insert into a book, saving and syncing between them or only at the end. Both
        /// devices and the server end with the last version, and the book has one author.
        @Test(arguments: [true, false]) func anAuthorChangedBetweenInsertsStaysAsItWasLast(isSyncedBetween: Bool) async throws {
            try await Scenarios.play(variant: "\(isSyncedBetween)") {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                let book: LinkedBook = LinkedBook(id: "b2", title: "Persuasion")
                phone.app.insert(book)
                var author: LinkedAuthor = LinkedAuthor(id: "jane", name: "")
                for name: String in ["first", "second", "third"] {
                    author.name = name
                    try phone.app.insert(author, into: book.author)
                    guard isSyncedBetween else { continue }
                    try phone.save()
                    try await Self.settle(server, phone, mac)
                    #expect(try mac.app.fetch(LinkedAuthor.self, id: "jane")?.name == name)
                }
                try phone.save()
                try await Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] {
                    #expect(try device.app.fetch(LinkedAuthor.self, id: "jane")?.name == "third")
                    #expect(try device.author(ofBook: "b2") == "jane")
                }
            }
        }

        /// The server writes its JSON its own way, and with a field this version of the app does not know. An author fetched from it and
        /// related as they are is no edit: only the relationship uploads.
        @Test func anAuthorAsTheServerWroteThemIsNoEdit() async throws {
            try await Scenarios.play {
                let (_, phone, _): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                try await phone.session.transaction { (batch: inout Database.Batch) throws -> Void in
                    batch.insert(json: #"{"born":1775,"name":"Jane","id":"jane"}"#, type: Database.tableName(for: LinkedAuthor.self), id: "jane", tag: Data([1]))
                }
                let jane: LinkedAuthor = try #require(try phone.app.fetch(LinkedAuthor.self, id: "jane"))
                let book: LinkedBook = try #require(try phone.app.fetch(LinkedBook.self, id: "b1"))
                try phone.app.insert(jane, into: book.author)
                try phone.save()
                #expect(try phone.author(ofBook: "b1") == "jane")
                let waiting: Set<String> = Set(try phone.waiting().map(\.type))
                #expect(waiting == [Database.Relationship.table])
            }
        }

        /// Each device makes an author with one id under another name, unseen by the other, and gives them a book. The two are one
        /// author with both books, and the name is that of the last to sync.
        @Test(arguments: [true, false]) func twoDevicesMakeTheSameAuthor(phoneFirst: Bool) async throws {
            try await Scenarios.play(variant: "\(phoneFirst)") {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                for (device, id): (TestDevice, String) in [(phone, "b2"), (mac, "b3")] {
                    let book: LinkedBook = LinkedBook(id: id, title: id)
                    device.app.insert(book)
                    try device.app.insert(LinkedAuthor(id: "new", name: "of \(id)"), into: book.author)
                    try device.save()
                }
                if phoneFirst { try await phone.sync() } else { try await mac.sync() }
                try await Self.settle(server, phone, mac)
                for device: TestDevice in [phone, mac] {
                    #expect(try device.app.fetch(LinkedAuthor.self, id: "new")?.name == (phoneFirst ? "of b3" : "of b2"))
                    for id: String in ["b2", "b3"] { #expect(try device.author(ofBook: id) == "new") }
                }
            }
        }

        /// A link can arrive in an earlier page than the values it joins, and nothing drops it.
        @Test func aLinkThatArrivesBeforeItsValuesWaitsForThem() async throws {
            try await Scenarios.play {
                let (server, _, _): (TestServer, TestDevice, TestDevice) = try await Self.pair()
                let changes: [(key: TestServer.Key, record: TestServer.Record)] = server.changes(since: 0).changes
                let late: TestDevice = try TestDevice(server)
                for isRelationship: Bool in [true, false] {
                    try await late.session.transaction { (batch: inout Database.Batch) throws -> Void in
                        for (key, record): (TestServer.Key, TestServer.Record) in changes where (key.type == Database.Relationship.table) == isRelationship {
                            batch.insert(json: try #require(record.json), type: key.type, id: key.id, tag: record.tag)
                        }
                    }
                    #expect(try late.author(ofBook: "b1") == (isRelationship ? nil : "ann"))
                }
                #expect(try late.waiting().isEmpty)
            }
        }

        @Test func linksSurviveARelaunch() async throws {
            try await Scenarios.play(iterations: 10) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    let book: LinkedBook = LinkedBook(id: "b1", title: "Emma")
                    phone.app.insert(book)
                    try phone.app.insert(LinkedAuthor(id: "ann", name: "ann"), into: book.author)
                    try phone.save()
                    try phone.relaunch()
                    #expect(try phone.author(ofBook: "b1") == "ann")
                    // Deleting the author in a launch that never linked anything still clears the link.
                    phone.app.delete(LinkedAuthor.self, id: "ann")
                    try phone.save()
                    #expect(try phone.relationships().isEmpty)
                    try await Self.settle(server, phone)
                }
            }
        }

        /// A launch that has changed no relationship merges those that arrive, as no app can register their type.
        @Test func aRelationshipMergesInALaunchThatMadeNone() async throws {
            try await Scenarios.play(iterations: 10) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let (phone, mac): (TestDevice, TestDevice) = (try TestDevice(server, at: url), try TestDevice(server))
                    let ann: LinkedAuthor = LinkedAuthor(id: "ann", name: "ann")
                    let emma: LinkedBook = LinkedBook(id: "b1", title: "Emma")
                    phone.app.insert(emma)
                    try phone.app.insert(ann, into: emma.author)
                    try phone.save()
                    try await phone.sync()
                    try await mac.sync()
                    // Both remove the author, and the mac gives the same one again.
                    for device: TestDevice in [phone, mac] {
                        let book: LinkedBook = try #require(try device.app.fetch(LinkedBook.self, id: "b1"))
                        try device.app.remove(ann, from: book.author)
                        try device.save()
                    }
                    try mac.link(book: "b1", to: "ann")
                    try await mac.sync()
                    try phone.relaunch()
                    try await phone.sync()
                    #expect(try phone.author(ofBook: "b1") == "ann")
                    try await Self.settle(server, phone, mac)
                }
            }
        }

        /// Two devices that both hold the people "ann" and "bob" and the passports "p1" and "p2", none linked.
        static func owners() async throws -> (server: TestServer, phone: TestDevice, mac: TestDevice) {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            for id: String in ["ann", "bob"] { phone.app.insert(LinkedPerson(id: id)) }
            for id: String in ["p1", "p2"] { phone.app.insert(LinkedPassport(id: id)) }
            try phone.save()
            try await phone.sync()
            try await mac.sync()
            return (server: server, phone: phone, mac: mac)
        }

        /// Each device gives one passport to another person, one of them from the passport's side. The later has it.
        @Test func onePassportGivenToTwoPeopleGoesToTheLast() async throws {
            try await Scenarios.play {
                let (_, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.owners()
                let ann: LinkedPerson = try #require(try phone.app.fetch(LinkedPerson.self, id: "ann"))
                try phone.app.insert(LinkedPassport(id: "p1"), into: ann.passport)
                try phone.save()
                let passport: LinkedPassport = try #require(try mac.app.fetch(LinkedPassport.self, id: "p1"))
                try mac.app.insert(LinkedPerson(id: "bob"), into: passport.owner)
                try mac.save()
                try await mac.sync()
                for _ in 0..<3 { for device: TestDevice in [phone, mac] { try await device.sync() } }
                for device: TestDevice in [phone, mac] { #expect(try device.passports() == ["bob": "p1"]) }
                // Deleting the person who won leaves the passport with none, not with the one who lost.
                phone.app.delete(LinkedPerson.self, id: "bob")
                try phone.save()
                for _ in 0..<3 { for device: TestDevice in [phone, mac] { try await device.sync() } }
                for device: TestDevice in [phone, mac] { #expect(try device.passports().isEmpty) }
                #expect(try mac.relationships().isEmpty)
            }
        }

        /// Two devices that both hold the film "f1" on no shelf, the shelves "s1" and "s2", and the genres "a" to "d".
        static func films() async throws -> (server: TestServer, phone: TestDevice, mac: TestDevice) {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            phone.app.insert(LinkedFilm(id: "f1"))
            for id: String in ["s1", "s2"] { phone.app.insert(LinkedShelf(id: id)) }
            for id: String in ["a", "b", "c", "d"] { phone.app.insert(LinkedGenre(id: id)) }
            try phone.save()
            try await phone.sync()
            try await mac.sync()
            return (server: server, phone: phone, mac: mac)
        }

        /// Many films imported together bring the shelves and genres they were made with, each once, to the other device.
        @Test func filmsImportedTogetherArriveWithTheirLists() async throws {
            try await Scenarios.play(iterations: 10) {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.films()
                let genres: [LinkedGenre] = ["a", "b", "new"].map { (id: String) -> LinkedGenre in LinkedGenre(id: id) }
                let films: [LinkedFilm] = (1...30).map { (index: Int) -> LinkedFilm in LinkedFilm(id: "f\(index)") }
                func add() throws {
                    phone.app.insert(films)
                    for (index, film): (Int, LinkedFilm) in zip(1..., films) {
                        if !index.isMultiple(of: 3) { try phone.app.insert(LinkedShelf(id: "s\(index % 3)"), into: film.shelf) }
                        try phone.app.insert(Array(genres.prefix(index % 4)), into: film.genres)
                    }
                }
                try add()
                let imported: [String: String] = try phone.films()
                #expect(imported.count == 30 && imported["f3"] == "none: a b new" && imported["f4"] == "s1: " && imported["f5"] == "s2: a")
                try phone.save()
                // The same import again changes nothing.
                try add()
                try phone.save()
                try await phone.sync()
                let saves: Int = server.saves
                try await mac.sync()
                for device: TestDevice in [phone, mac] { try await device.sync() }
                #expect(server.saves == saves)
                let new: LinkedGenre = genres[2]
                for device: TestDevice in [phone, mac] {
                    #expect(try device.films() == imported)
                    #expect(try device.app.fetchCount(LinkedFilm.self, where: #Predicate { $0.genres.contains(new) || $0.shelf == nil }) == 14)
                    #expect(try device.waiting().isEmpty)
                }
            }
        }

        /// Both add to one list: every value is there on both, one both added once, where the later put it.
        @Test func whatTwoDevicesAddToOneListAllStays() async throws {
            try await Scenarios.play {
                let (_, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.films()
                for (device, ids): (TestDevice, [String]) in [(phone, ["a", "b"]), (mac, ["c", "a", "d"])] {
                    let film: LinkedFilm = try #require(try device.app.fetch(LinkedFilm.self, id: "f1"))
                    for id: String in ids { try device.app.insert(LinkedGenre(id: id), into: film.genres) }
                    try device.save()
                }
                for _ in 0..<3 { for device: TestDevice in [phone, mac] { try await device.sync() } }
                for device: TestDevice in [phone, mac] {
                    #expect(try device.films() == ["f1": "none: b c a d"])
                    #expect(try device.relationships().count == 4)
                    #expect(try device.waiting().isEmpty)
                }
                // Removing the one both added removes it everywhere.
                let film: LinkedFilm = try #require(try mac.app.fetch(LinkedFilm.self, id: "f1"))
                try mac.app.remove(LinkedGenre(id: "a"), from: film.genres)
                try mac.save()
                for _ in 0..<2 { for device: TestDevice in [mac, phone] { try await device.sync() } }
                for device: TestDevice in [phone, mac] { #expect(try device.films() == ["f1": "none: b c d"]) }
            }
        }

        /// One device removes a value from a list while the other removes it and adds it again. The two touch one
        /// relationship, and the one made again stays, last, with nothing left waiting for the app.
        @Test(arguments: [true, false]) func aValueAddedAgainOutlivesItsRemovalElsewhere(removalFirst: Bool) async throws {
            try await Scenarios.play {
                let (_, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.films()
                let film: LinkedFilm = try #require(try phone.app.fetch(LinkedFilm.self, id: "f1"))
                for id: String in ["a", "b"] { try phone.app.insert(LinkedGenre(id: id), into: film.genres) }
                try phone.save()
                try await phone.sync()
                try await mac.sync()
                try phone.app.remove(LinkedGenre(id: "a"), from: film.genres)
                try phone.save()
                let same: LinkedFilm = try #require(try mac.app.fetch(LinkedFilm.self, id: "f1"))
                try mac.app.remove(LinkedGenre(id: "a"), from: same.genres)
                try mac.save()
                try mac.app.insert(LinkedGenre(id: "a"), into: same.genres)
                try mac.save()
                for _ in 0..<4 { for device: TestDevice in removalFirst ? [phone, mac] : [mac, phone] { try await device.sync() } }
                for device: TestDevice in [phone, mac] {
                    #expect(try device.films() == ["f1": "none: b a"])
                    #expect(try device.relationships().count == 2)
                    #expect(try device.waiting().isEmpty)
                    #expect(try device.app.failures(of: Database.Relationship.self).isEmpty)
                }
            }
        }

        /// One device removes a value from a list while the other adds another: both hold.
        @Test func aRemovalAndAnAdditionToOneListBothHold() async throws {
            try await Scenarios.play {
                let (_, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.films()
                let film: LinkedFilm = try #require(try phone.app.fetch(LinkedFilm.self, id: "f1"))
                for id: String in ["a", "b"] { try phone.app.insert(LinkedGenre(id: id), into: film.genres) }
                try phone.save()
                try await phone.sync()
                try await mac.sync()
                try phone.app.remove(LinkedGenre(id: "a"), from: film.genres)
                try phone.save()
                let same: LinkedFilm = try #require(try mac.app.fetch(LinkedFilm.self, id: "f1"))
                try mac.app.insert(LinkedGenre(id: "c"), into: same.genres)
                try mac.save()
                for _ in 0..<3 { for device: TestDevice in [phone, mac] { try await device.sync() } }
                for device: TestDevice in [phone, mac] { #expect(try device.films() == ["f1": "none: b c"]) }
            }
        }

        /// Each device puts one film on another shelf. The later has it, and the link that lost is deleted everywhere.
        @Test func oneFilmPutOnTwoShelvesIsOnTheLast() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.films()
                for (device, id): (TestDevice, String) in [(phone, "s1"), (mac, "s2")] {
                    let shelf: LinkedShelf = try #require(try device.app.fetch(LinkedShelf.self, id: id))
                    try device.app.insert(LinkedFilm(id: "f1"), into: shelf.films)
                    try device.save()
                }
                for _ in 0..<3 { for device: TestDevice in [mac, phone] { try await device.sync() } }
                for device: TestDevice in [phone, mac] {
                    #expect(try device.films() == ["f1": "s2: "])
                    #expect(try device.relationships().count == 1)
                }
                let live: Int = server.live.count { $0.type == Database.Relationship.table }
                #expect(live == 1)
            }
        }

        /// A list counts only the values that are here, as a link can arrive in an earlier page than its value.
        @Test func aListLeavesOutValuesNotHereYet() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Self.films()
                let film: LinkedFilm = try #require(try phone.app.fetch(LinkedFilm.self, id: "f1"))
                for id: String in ["a", "b"] { try phone.app.insert(LinkedGenre(id: id), into: film.genres) }
                try phone.save()
                try await phone.sync()
                let changes: [(key: TestServer.Key, record: TestServer.Record)] = server.changes(since: 0).changes
                let late: TestDevice = try TestDevice(server)
                for isGenre: Bool in [false, true] {
                    try await late.session.transaction { (batch: inout Database.Batch) throws -> Void in
                        for (key, record): (TestServer.Key, TestServer.Record) in changes where (key.type == Database.tableName(for: LinkedGenre.self)) == isGenre {
                            batch.insert(json: try #require(record.json), type: key.type, id: key.id, tag: record.tag)
                        }
                    }
                    let film: LinkedFilm = try #require(try late.app.fetch(LinkedFilm.self, id: "f1"))
                    #expect(try late.app.fetch(film.genres).map(\.id) == (isGenre ? ["a", "b"] : []))
                    #expect(try late.app.fetchCount(film.genres) == (isGenre ? 2 : 0))
                }
            }
        }

        /// Three devices fill, move, empty, delete and sync at random from every side, then agree on every list and its order.
        @Test(arguments: 1...12 as ClosedRange<UInt64>) func devicesFillingListsAtRandomConverge(seed: UInt64) async throws {
            try await Scenarios.play(variant: "seed \(seed)", iterations: 4) {
                var random: SeededGenerator = SeededGenerator(state: seed)
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.films()
                let devices: [TestDevice] = [phone, mac, try TestDevice(server)]
                for _ in 0..<150 {
                    let device: TestDevice = devices.randomElement(using: &random)!
                    let shelf: LinkedShelf = LinkedShelf(id: ["s1", "s2"].randomElement(using: &random)!)
                    let film: LinkedFilm = LinkedFilm(id: ["f1", "f2", "f3"].randomElement(using: &random)!)
                    let genre: LinkedGenre = LinkedGenre(id: ["a", "b", "c", "d"].randomElement(using: &random)!)
                    let shown: (shelf: LinkedShelf?, film: LinkedFilm?, genre: LinkedGenre?) = (
                        try device.app.fetch(LinkedShelf.self, id: shelf.id), try device.app.fetch(LinkedFilm.self, id: film.id), try device.app.fetch(LinkedGenre.self, id: genre.id)
                    )
                    switch Int.random(in: 0..<14, using: &random) {
                    case 0, 1: if let shown: LinkedShelf = shown.shelf { try device.app.insert(film, into: shown.films) }
                    case 2: if let shown: LinkedFilm = shown.film { try device.app.insert(shelf, into: shown.shelf) }
                    case 3, 4: if let shown: LinkedFilm = shown.film { try device.app.insert(genre, into: shown.genres) }
                    case 5: if let shown: LinkedGenre = shown.genre { try device.app.insert(film, into: shown.films) }
                    case 6: if let shown: LinkedShelf = shown.shelf { try device.app.remove(film, from: shown.films) }
                    case 7: if let shown: LinkedFilm = shown.film { try device.app.remove(genre, from: shown.genres) }
                    case 8:
                        if Bool.random(using: &random) { device.app.delete(LinkedGenre.self, id: genre.id) } else { device.app.delete(LinkedShelf.self, id: shelf.id) }
                    case 9: device.app.delete(LinkedFilm.self, id: film.id)
                    default: try await device.sync()
                    }
                    try device.save()
                    _ = try device.films()
                }
                for _ in 0..<5 { for device: TestDevice in devices { try await device.sync() } }
                let seen: Set<[String: String]> = Set(try devices.map { (device: TestDevice) throws -> [String: String] in try device.films() })
                #expect(seen.count == 1, "devices show \(seen)")
                let held: [Set<UUID>] = try devices.map { (device: TestDevice) throws -> Set<UUID> in Set(try device.relationships().map(\.id)) }
                #expect(held.allSatisfy { (ids: Set<UUID>) -> Bool in ids == held[0] })
                // One link for each value a list shows, at most: none that lost, and none twice.
                let shown: Int = seen.first?.values.reduce(0) { (count: Int, film: String) -> Int in
                    count + (film.hasPrefix("none") ? 0 : 1) + film.split(separator: ": ").dropFirst().flatMap { $0.split(separator: " ") }.count
                } ?? 0
                #expect(held[0].count == shown)
            }
        }

        /// Three devices pair, part, delete and sync at random from either side, then agree.
        @Test(arguments: 1...12 as ClosedRange<UInt64>) func devicesPairingAtRandomConverge(seed: UInt64) async throws {
            try await Scenarios.play(variant: "seed \(seed)", iterations: 5) {
                var random: SeededGenerator = SeededGenerator(state: seed)
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.owners()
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
                    default: try await device.sync()
                    }
                    try device.save()
                    _ = try device.passports()
                }
                for _ in 0..<4 { for device: TestDevice in devices { try await device.sync() } }
                let seen: Set<[String: String]> = Set(try devices.map { (device: TestDevice) throws -> [String: String] in try device.passports() })
                #expect(seen.count == 1, "devices show \(seen)")
                let held: [Set<UUID>] = try devices.map { (device: TestDevice) throws -> Set<UUID> in Set(try device.relationships().map(\.id)) }
                #expect(held.allSatisfy { (ids: Set<UUID>) -> Bool in ids == held[0] })
            }
        }

        /// While three devices fill, move, empty, delete and sync at random, saved or not, every predicate that reads a relationship selects
        /// what the fetch of that relationship shows, whatever has yet to merge, arrive or save.
        @Test(arguments: 1...12 as ClosedRange<UInt64>) func predicatesSelectWhatFetchesShow(seed: UInt64) async throws {
            try await Scenarios.play(variant: "seed \(seed)", iterations: 2) {
                var random: SeededGenerator = SeededGenerator(state: seed)
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Self.films()
                let devices: [TestDevice] = [phone, mac, try TestDevice(server)]
                for person: String in ["ann", "bob"] { phone.app.insert(LinkedPerson(id: person)) }
                for _ in 0..<100 {
                    let device: TestDevice = devices.randomElement(using: &random)!
                    let app: Database.Context = device.app
                    let shelf: LinkedShelf = LinkedShelf(id: ["s1", "s2"].randomElement(using: &random)!)
                    let film: LinkedFilm = LinkedFilm(id: ["f1", "f2", "f3"].randomElement(using: &random)!)
                    let genre: LinkedGenre = LinkedGenre(id: ["a", "b", "c", "d"].randomElement(using: &random)!)
                    let passport: LinkedPassport = LinkedPassport(id: ["p1", "p2"].randomElement(using: &random)!)
                    let person: LinkedPerson = LinkedPerson(id: ["ann", "bob"].randomElement(using: &random)!)
                    switch Int.random(in: 0..<14, using: &random) {
                    case 0, 1: if let shown: LinkedShelf = try app.fetch(LinkedShelf.self, id: shelf.id) { try app.insert(film, into: shown.films) }
                    case 2: if let shown: LinkedFilm = try app.fetch(LinkedFilm.self, id: film.id) { try app.insert(shelf, into: shown.shelf) }
                    case 3, 4: if let shown: LinkedFilm = try app.fetch(LinkedFilm.self, id: film.id) { try app.insert(genre, into: shown.genres) }
                    case 5: if let shown: LinkedFilm = try app.fetch(LinkedFilm.self, id: film.id) { try app.remove(genre, from: shown.genres) }
                    case 6, 7: if let shown: LinkedPerson = try app.fetch(LinkedPerson.self, id: person.id) { try app.insert(passport, into: shown.passport) }
                    case 8: if let shown: LinkedPassport = try app.fetch(LinkedPassport.self, id: passport.id) { try app.insert(person, into: shown.owner) }
                    case 9: if Bool.random(using: &random) { app.delete(LinkedGenre.self, id: genre.id) } else { app.delete(LinkedShelf.self, id: shelf.id) }
                    case 10:
                        app.delete(LinkedPerson.self, id: person.id)
                        // Several at once, one of them then given values of its own.
                        let other: LinkedFilm = LinkedFilm(id: "f\(Int.random(in: 1...3, using: &random))")
                        app.insert([film, other])
                        try app.insert(shelf, into: other.shelf)
                        try app.insert(genre, into: other.genres)
                    default: try await device.sync()
                    }
                    if Bool.random(using: &random) { try device.save() }

                    for film: LinkedFilm in try app.fetch(LinkedFilm.self) {
                        let id: String = film.id
                        let genres: [LinkedGenre] = try app.fetch(film.genres)
                        let isShelved: Bool = try app.fetch(film.shelf)?.id == shelf.id
                        #expect(try app.fetchCount(LinkedFilm.self, where: #Predicate { $0.id == id && $0.genres.contains(genre) }) == (genres.contains { $0.id == genre.id } ? 1 : 0))
                        #expect(try app.fetchCount(LinkedFilm.self, where: #Predicate { $0.id == id && $0.genres.isEmpty }) == (genres.isEmpty ? 1 : 0))
                        #expect(try app.fetchCount(LinkedFilm.self, where: #Predicate { $0.id == id && $0.shelf == shelf }) == (isShelved ? 1 : 0))
                        #expect(try app.fetch(LinkedFilm.self, where: #Predicate { $0.genres.contains(genre) }, sortedBy: [SortDescriptor(\.id)], limit: 1).map(\.id)
                            == app.fetch(LinkedFilm.self, sortedBy: [SortDescriptor(\.id)]).filter { try app.fetch($0.genres).contains { $0.id == genre.id } }.prefix(1).map(\.id))
                    }
                    // Listed at once, where those of one film above are tested alone.
                    let films: [LinkedFilm] = try app.fetch(LinkedFilm.self)
                    func ids(_ predicate: Predicate<LinkedFilm>) throws -> Set<String> { Set(try app.fetch(LinkedFilm.self, where: predicate).map(\.id)) }
                    #expect(try ids(#Predicate { $0.genres.contains(genre) }) == Set(films.filter { try app.fetch($0.genres).contains { $0.id == genre.id } }.map(\.id)))
                    #expect(try ids(#Predicate { $0.genres.isEmpty }) == Set(films.filter { try app.fetch($0.genres).isEmpty }.map(\.id)))
                    #expect(try ids(#Predicate { $0.genres.count >= 2 }) == Set(films.filter { try app.fetch($0.genres).count >= 2 }.map(\.id)))
                    #expect(try ids(#Predicate { $0.shelf == shelf }) == Set(films.filter { try app.fetch($0.shelf)?.id == shelf.id }.map(\.id)))
                    let other: LinkedGenre = LinkedGenre(id: "a")
                    let either: Set<String> = Set(try films.filter { try app.fetch($0.shelf)?.id == shelf.id || app.fetch($0.genres).contains { $0.id == other.id } }.map(\.id))
                    #expect(try ids(#Predicate { $0.shelf == shelf || $0.genres.contains(other) }) == either)
                    #expect(try app.fetchCount(LinkedFilm.self, where: #Predicate { $0.shelf == shelf || $0.genres.contains(other) }) == either.count)
                    #expect(try app.fetchCount(LinkedFilm.self, where: #Predicate { !($0.shelf == shelf || $0.genres.contains(other)) }) == films.count - either.count)
                    #expect(try ids(#Predicate { $0.shelf == nil }) == Set(films.filter { try app.fetch($0.shelf) == nil }.map(\.id)))
                    #expect(try Set(app.fetch(LinkedShelf.self, where: #Predicate { $0.films.count < 2 }).map(\.id)) == Set(app.fetch(LinkedShelf.self).filter { try app.fetch($0.films).count < 2 }.map(\.id)))
                    #expect(try Set(app.fetch(LinkedPassport.self, where: #Predicate { $0.owner == person }).map(\.id)) == Set(app.fetch(LinkedPassport.self).filter { try app.fetch($0.owner)?.id == person.id }.map(\.id)))
                    #expect(try Set(app.fetch(LinkedPerson.self, where: #Predicate { $0.passport == nil }).map(\.id)) == Set(app.fetch(LinkedPerson.self).filter { try app.fetch($0.passport) == nil }.map(\.id)))
                }
            }
        }

        /// Three devices link, clear, delete and sync at random, then agree.
        @Test(arguments: 1...12 as ClosedRange<UInt64>) func devicesLinkingAtRandomConverge(seed: UInt64) async throws {
            try await Scenarios.play(variant: "seed \(seed)", iterations: 5) {
                var random: SeededGenerator = SeededGenerator(state: seed)
                let server: TestServer = TestServer()
                let devices: [TestDevice] = try (0..<3).map { (_: Int) throws -> TestDevice in try TestDevice(server) }
                let books: [String] = ["b1", "b2", "b3"]
                for book: String in books { devices[0].app.insert(LinkedBook(id: book, title: book)) }
                try devices[0].save()
                for device: TestDevice in devices { try await device.sync() }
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
                    default: try await device.sync()
                    }
                }
                for _ in 0..<4 { for device: TestDevice in devices { try await device.sync() } }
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
