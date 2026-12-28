import Foundation
@testable import Database
import Testing

/// What a `@Reference` costs: on a type that has one, and on the one lookup behind each read, as links grow.
extension Benchmarks {
    @Suite struct Relationships {
        struct Author: Codable, Equatable, Identifiable, Sendable {
            var id: UUID = UUID()
            var name: String
        }

        struct Plain: Codable, Identifiable, Sendable {
            var id: UUID = UUID()
            var title: String
            var pages: Int
        }

        struct One: Codable, Identifiable, Sendable {
            var id: UUID = UUID()
            var title: String
            var pages: Int
            @Reference var author: Author?
        }

        struct Three: Codable, Identifiable, Sendable {
            var id: UUID = UUID()
            var title: String
            var pages: Int
            @Reference var author: Author?
            @Reference var editor: Author?
            @Reference var translator: Author?
        }

        /// The two sides of a pair.
        struct First: Codable, Identifiable, Sendable {
            var id: UUID = UUID()
            var title: String
            var pages: Int
            @Reference var second: Second?
        }

        struct Second: Codable, Identifiable, Sendable {
            var id: UUID = UUID()
            var title: String
            var pages: Int
            @Reference(from: \First.second) var first: First?
        }

        /// Inserting, saving and fetching a value with `name`, against the same value with fewer relationships, none linked.
        static func values<T: Codable & Identifiable & Sendable>(_ name: String, _ make: (Int) -> T) throws where T.ID == UUID {
            let values: [T] = (0..<1_000).map(make)
            let count: Double = Double(values.count)
            let database: Database = try Database()
            let context: Database.Context = Database.Context(database)
            for value: T in values { context.insert(value) }
            try context.save()
            var found: Int = 0
            let insert: Double = Benchmark.nanoseconds(10) { for value: T in values { context.insert(value) } }
            context.rollback()
            let single: Double = Benchmark.nanoseconds(10) { for value: T in values where context.fetch(T.self, id: value.id) != nil { found += 1 } }
            let list: Double = Benchmark.nanoseconds(20) { context.forgetLists(); found += context.fetch(T.self).count }
            #expect(found == 5 * 30 * values.count)
            Benchmark.check("\(name): insert again", nanoseconds: insert / count)
            Benchmark.check("\(name): fetch by id", nanoseconds: single / count)
            Benchmark.check("\(name): list, per value", nanoseconds: list / count)
        }

        @Test func holdingReferences() throws {
            try Self.values("No @Reference") { Plain(title: "Book \($0)", pages: $0) }
            try Self.values("One @Reference") { One(title: "Book \($0)", pages: $0) }
            try Self.values("One @Reference(from:)") { Second(title: "Book \($0)", pages: $0) }
            try Self.values("Three @References") { Three(title: "Book \($0)", pages: $0) }
        }

        /// A thousand values inserted in one call, against one call each, that share ten authors: per value, with a save.
        @Test(arguments: [true, false]) func insertingLinked(isTogether: Bool) throws {
            let authors: [Author] = (0..<10).map { Author(name: "Author \($0)") }
            let clock: ContinuousClock = ContinuousClock()
            var (insert, save): (Double, Double) = (.infinity, .infinity)
            for _ in 0..<5 {
                let context: Database.Context = Database.Context(try Database())
                let books: [One] = (0..<1_000).map { One(title: "Book \($0)", pages: $0) }
                insert = min(insert, Benchmark.nanoseconds(clock.measure { if isTogether { context.insert(books) } else { for book: One in books { context.insert(book) } } }))
                for (index, book): (Int, One) in books.enumerated() { context.insert(authors[index % 10], into: book.author) }
                save = min(save, Benchmark.nanoseconds(try clock.measure { try context.save() }))
                #expect(context.fetchCount(One.self, where: #Predicate { $0.author != nil }) == books.count)
            }
            let name: String = "1,000 with an author \(isTogether ? "together" : "one by one")"
            Benchmark.check("\(name): insert, per value", nanoseconds: insert / 1_000)
            Benchmark.check("\(name): save, per value", nanoseconds: save / 1_000)
        }

        /// A pair read and changed from either side, on a store of `count` links.
        @Test(arguments: [100, 10_000, 100_000]) func pairing(count: Int) throws {
            let database: Database = try Database()
            let context: Database.Context = Database.Context(database)
            let firsts: [First] = (0..<count).map { First(title: "First \($0)", pages: $0) }
            let seconds: [Second] = (0..<count).map { Second(title: "Second \($0)", pages: $0) }
            for first: First in firsts { context.insert(first) }
            for second: Second in seconds { context.insert(second) }
            try context.save()

            let name: String = "\(count) pairs"
            let clock: ContinuousClock = ContinuousClock()
            let link: Duration = clock.measure { for (first, second): (First, Second) in zip(firsts, seconds) { context.insert(second, into: first.second) } }
            Benchmark.check("\(name): link, per pair", nanoseconds: Benchmark.nanoseconds(link) / Double(count))
            try context.save()

            let sample: [Int] = Array(stride(from: 0, to: count, by: count / 100))
            var found: Int = 0
            let near: Double = Benchmark.nanoseconds(20) { for index: Int in sample where context.fetch(firsts[index].second) != nil { found += 1 } }
            Benchmark.check("\(name): fetch(first.second)", nanoseconds: near / 100)
            let far: Double = Benchmark.nanoseconds(20) { for index: Int in sample where context.fetch(seconds[index].first) != nil { found += 1 } }
            Benchmark.check("\(name): fetch(second.first)", nanoseconds: far / 100)
            // The part of each that is reading the value itself, from as large a table.
            let byID: Double = Benchmark.nanoseconds(20) { for index: Int in sample where context.fetch(Second.self, id: seconds[index].id) != nil { found += 1 } }
            Benchmark.check("\(name): fetch(Second.self, id:)", nanoseconds: byID / 100)
            #expect(found == 3 * 5 * 20 * sample.count)

            var turn: Int = 0
            let swap: Double = try Benchmark.nanoseconds(1) {
                turn += 1
                for index: Int in sample {
                    context.insert(firsts[(index + turn) % count], into: seconds[index].first)
                    try context.save()
                }
            }
            Benchmark.check("\(name): replace from the other side and save, one per save", nanoseconds: swap / 100)
        }

        /// One value's list, and the items that each refer back to their owner.
        struct Owner: Codable, Identifiable, Sendable {
            var id: UUID = UUID()
            var name: String
            @References var items: [Item]
        }

        struct Item: Codable, Identifiable, Sendable {
            var id: UUID = UUID()
            var title: String
            var pages: Int
            @Reference(from: \Owner.items) var owner: Owner?
        }

        /// Lists of `size` values each, in a store of ten thousand links.
        @Test(arguments: [10, 1_000, 10_000]) func listing(size: Int) throws {
            let count: Int = 10_000
            let database: Database = try Database()
            let context: Database.Context = Database.Context(database)
            let owners: [Owner] = (0..<count / size).map { Owner(name: "Owner \($0)") }
            for owner: Owner in owners { context.insert(owner) }
            let items: [Item] = (0..<count).map { Item(title: "Item \($0)", pages: $0) }
            for item: Item in items { context.insert(item) }
            context.insert(items[0], into: owners[0].items)
            try context.save()

            let name: String = "Lists of \(size)"
            let clock: ContinuousClock = ContinuousClock()
            let add: Duration = clock.measure { for (index, item) in items.enumerated() { context.insert(item, into: owners[index / size].items) } }
            Benchmark.check("\(name): add, per value", nanoseconds: Benchmark.nanoseconds(add) / Double(count))
            let save: Duration = try clock.measure { try context.save() }
            Benchmark.check("\(name): save, per value", nanoseconds: Benchmark.nanoseconds(save) / Double(count))

            // About a thousand values a round, or one list when it is longer.
            let sample: ArraySlice<Owner> = owners.prefix(max(1, 1_000 / size))
            let each: Double = Double(sample.count * size)
            var found: Int = 0
            let fetch: Double = Benchmark.nanoseconds(3) { for owner: Owner in sample { found += context.fetch(owner.items).count } }
            #expect(found == 5 * 3 * sample.count * size)
            Benchmark.check("\(name): fetch(owner.items), per value", nanoseconds: fetch / each)
            let together: Double = Benchmark.nanoseconds(3) { context.forgetLists(); found += context.fetch(Owner.self, limit: sample.count, including: \.items).count }
            Benchmark.check("\(name): fetch(Owner.self, including: \\.items), per value", nanoseconds: together / each)
            let including: Double = Benchmark.nanoseconds(3) { for owner: Owner in sample { found += context.fetch(Owner.self, id: owner.id, including: \.items)?.items.count ?? 0 } }
            Benchmark.check("\(name): fetch(Owner.self, id:, including: \\.items), per value", nanoseconds: including / each)
            let counted: Double = Benchmark.nanoseconds(3) { for owner: Owner in sample { found += context.fetchCount(owner.items) } }
            Benchmark.check("\(name): fetchCount(owner.items), per value", nanoseconds: counted / each)

            // The owners of a hundred rows on screen.
            let rows: [Item] = stride(from: 0, to: count, by: count / 100).map { (index: Int) -> Item in items[index] }
            let one: Double = Benchmark.nanoseconds(10) { for row: Item in rows where context.fetch(row.owner) != nil { found += 1 } }
            Benchmark.check("\(name): 100 owners, fetch(item.owner) each", nanoseconds: one)
            let ids: [UUID] = rows.map(\.id)
            let listed: Double = Benchmark.nanoseconds(10) { context.forgetLists(); found += context.fetch(Item.self, where: #Predicate { ids.contains($0.id) }).count }
            Benchmark.check("\(name): 100 items, fetch(Item.self)", nanoseconds: listed)
            let all: Double = Benchmark.nanoseconds(10) { context.forgetLists(); found += context.fetch(Item.self, where: #Predicate { ids.contains($0.id) }, including: \.owner).count }
            Benchmark.check("\(name): 100 items, fetch(Item.self, including: \\.owner)", nanoseconds: all)
        }

        /// Its articles go with it.
        struct Magazine: Codable, Identifiable, Sendable {
            var id: UUID = UUID()
            @References(deleteRule: .cascade) var articles: [Article]
        }

        struct Article: Codable, Identifiable, Sendable {
            var id: UUID = UUID()
            var title: String
            @Reference(from: \Magazine.articles) var magazine: Magazine?
            @References(deleteRule: .deleteOrphans) var topics: [Topic]
        }

        struct Topic: Codable, Identifiable, Sendable {
            var id: UUID = UUID()
            var name: String
            @References(from: \Article.topics) var articles: [Article]
        }

        /// One magazine of `size` articles, each with a topic of its own and one that all share. Each costs about half as much
        /// again among ten thousand as among a hundred, and never in step with how many there are.
        @Test(arguments: [100, 1_000, 10_000]) func ruling(size: Int) throws {
            let database: Database = try Database()
            let context: Database.Context = Database.Context(database)
            let shared: Topic = Topic(name: "Shared")
            let magazine: Magazine = Magazine()
            let articles: [Article] = (0..<size).map { (index: Int) -> Article in Article(title: "Article \(index)") }
            for (index, article): (Int, Article) in articles.enumerated() {
                context.insert(article)
                context.insert([shared, Topic(name: "\(index)")], into: article.topics)
            }
            // One more, so the shared topic is looked up as an orphan and stays.
            let article: Article = Article(title: "Other")
            context.insert(article)
            context.insert([shared], into: article.topics)
            context.insert(magazine)
            for article: Article in articles { context.insert(article, into: magazine.articles) }
            try context.save()

            let name: String = "Magazine of \(size)"
            let clock: ContinuousClock = ContinuousClock()
            var removal: Duration = .zero
            for article: Article in articles.prefix(50) {
                context.remove(shared, from: article.topics)
                removal += try clock.measure { try context.save() }
            }
            Benchmark.check("\(name): remove a shared topic, save", nanoseconds: Benchmark.nanoseconds(removal) / 50)
            context.delete(Magazine.self, id: magazine.id)
            let deletion: Duration = try clock.measure { try context.save() }
            Benchmark.check("\(name): delete with its articles, save, per article", nanoseconds: Benchmark.nanoseconds(deletion) / Double(size))
            #expect(context.fetchCount(Article.self) == 1)
            #expect(context.fetchCount(Topic.self) == 1)
            #expect(context.fetchCount(Database.Relationship.self) == 1)
        }

        struct Note: Codable, Equatable, Identifiable, Sendable {
            var id: UUID = UUID()
            var title: String
            var date: Double
            var body: String = String(repeating: "Words ", count: 30)
            @Reference var writer: Writer?
            @References var labels: [Label]
        }

        struct Writer: Codable, Equatable, Identifiable, Sendable {
            var id: UUID = UUID()
            var name: String
            var age: Int
        }

        struct Label: Codable, Equatable, Identifiable, Sendable {
            var id: UUID = UUID()
            var name: String
            @References(from: \Note.labels) var notes: [Note]
        }

        /// What selects among `count` notes through what they refer to: five notes to a writer, a label on a quarter of them, one on
        /// a hundredth, and one of two hundred others on each. A fiftieth have no writer, and as many have two labels more. Milliseconds, except where it says so.
        @Test(arguments: [1_000, 20_000]) func selecting(count: Int) throws {
            let database: Database = try Database()
            let context: Database.Context = Database.Context(database)
            let writers: [Writer] = (0..<count / 5).map { Writer(name: "Writer \($0)", age: $0 % 80) }
            let labels: [Label] = (0..<202).map { Label(name: "Label \($0)") }
            for writer: Writer in writers { context.insert(writer) }
            for label: Label in labels { context.insert(label) }
            for index: Int in 0..<count {
                let others: [Label] = (index % 4 == 0 ? [labels[0]] : []) + (index % 100 == 1 ? [labels[1]] : []) + (index % 50 == 4 ? [labels[2 + (index + 1) % 200], labels[2 + (index + 2) % 200]] : [])
                let note: Note = Note(title: "Note \(index)", date: Double(index &* 7_919 % count))
                context.insert(note)
                if index % 50 != 3 { context.insert(writers[index % writers.count], into: note.writer) }
                context.insert(others + [labels[2 + index % 200]], into: note.labels)
            }
            try context.save()

            let newest: [SortDescriptor<Note>] = [SortDescriptor(\.date, order: .reverse)]
            let (common, rare, writer): (Label, Label, Writer) = (labels[0], labels[1], writers[writers.count / 2])
            let (name, label): (String, String) = (writer.name, rare.name)
            let ids: [UUID] = context.fetch(Note.self, limit: 50).map(\.id)
            let id: UUID = ids[25]
            var found: Int = 0
            func measure(_ title: String, _ predicate: Predicate<Note>, expecting expected: Int, limit: Int? = nil, times: Int = 3) throws {
                let first: Int = context.fetch(Note.self, where: predicate, sortedBy: limit == nil ? [] : newest, limit: limit).count
                #expect(first == expected, "\(title)")
                let time: Double = Benchmark.nanoseconds(times) { context.forgetLists(); found += context.fetch(Note.self, where: predicate, sortedBy: limit == nil ? [] : newest, limit: limit).count }
                Benchmark.check("\(count) notes: \(title)", nanoseconds: time)
            }
            func measureCount(_ title: String, _ predicate: Predicate<Note>, expecting expected: Int) throws {
                #expect(context.fetchCount(Note.self, where: predicate) == expected, "count \(title)")
                let time: Double = Benchmark.nanoseconds(1) { context.forgetLists(); found += context.fetchCount(Note.self, where: predicate) }
                Benchmark.check("\(count) notes: count \(title)", nanoseconds: time)
            }
            // Learned once, as a context does.
            var types: [String: Database.Schema] = [:]
            _ = types[Note.self]
            let translate: Double = try Benchmark.nanoseconds(1_000) { found += try PredicateSQL(#Predicate<Note> { $0.writer?.name == name }, on: Database.Connection.document, types: types).arguments.count }
            Benchmark.check("\(count) notes: translate writer?.name == name", nanoseconds: translate)
            for isIndexed: Bool in [false, true] {
                let suffix: String = isIndexed ? ", indexed" : ""
                try measure("id == id" + suffix, #Predicate { $0.id == id }, expecting: 1, times: 50)
                try measure("50 ids.contains(id)" + suffix, #Predicate { ids.contains($0.id) }, expecting: 50, times: 10)
                try measure("writer == writer" + suffix, #Predicate { $0.writer == writer }, expecting: 5, times: 50)
                try measure("writer?.name == name" + suffix, #Predicate { $0.writer?.name == name }, expecting: 5)
                try measure("(writer?.age ?? 0) > 78" + suffix, #Predicate { ($0.writer?.age ?? 0) > 78 }, expecting: count / 5 / 80 * 5 , times: 1)
                try measure("labels.contains(rare)" + suffix, #Predicate { $0.labels.contains(rare) }, expecting: count / 100)
                try measure("labels.contains { name == rare }" + suffix, #Predicate { $0.labels.contains { $0.name == label } }, expecting: count / 100)
                try measure("labels.contains(common)" + suffix, #Predicate { $0.labels.contains(common) }, expecting: count / 4, times: 1)
                try measure("50 newest, labels.contains(rare)" + suffix, #Predicate { $0.labels.contains(rare) }, expecting: min(50, count / 100), limit: 50)
                try measure("50 newest, labels.contains(common)" + suffix, #Predicate { $0.labels.contains(common) }, expecting: 50, limit: 50)
                try measure("50 newest, no labels.isEmpty" + suffix, #Predicate { !$0.labels.isEmpty }, expecting: 50, limit: 50, times: 1)
                try measure("writer == nil" + suffix, #Predicate { $0.writer == nil }, expecting: count / 50, times: 1)
                try measure("labels.count > 2" + suffix, #Predicate { $0.labels.count > 2 }, expecting: count / 50, times: 1)
                try measure("writer == writer || labels.contains(rare)" + suffix, #Predicate { $0.writer == writer || $0.labels.contains(rare) }, expecting: 5 + count / 100)
                try measureCount("labels.contains(common)" + suffix, #Predicate { $0.labels.contains(common) }, expecting: count / 4)
                try measureCount("writer == nil" + suffix, #Predicate { $0.writer == nil }, expecting: count / 50)
                // The indexes asked for by then.
                context.insert(writer)
                context.insert(Writer(name: "New", age: 0))
                try context.save()
            }
        }

        /// Each operation on a store of `count` links, to a hundred authors, so each has a hundredth of them.
        @Test(arguments: [100, 10_000, 100_000]) func linking(count: Int) throws {
            let clock: ContinuousClock = ContinuousClock()
            let database: Database = try Database()
            let context: Database.Context = Database.Context(database)
            let authors: [Author] = (0..<100).map { Author(name: "Author \($0)") }
            for author: Author in authors { context.insert(author) }
            let books: [One] = (0..<count).map { One(title: "Book \($0)", pages: $0) }
            for book: One in books { context.insert(book) }
            // Makes the table of links, so no step pays for its first use.
            context.insert(authors[0], into: books[0].author)
            try context.save()

            let name: String = "\(count) links"
            let each: Double = Double(count)
            let link: Duration = clock.measure { for (index, book) in books.enumerated() { context.insert(authors[index % 100], into: book.author) } }
            Benchmark.check("\(name): link, per link", nanoseconds: Benchmark.nanoseconds(link) / each)
            let save: Duration = try clock.measure { try context.save() }
            Benchmark.check("\(name): save, per link", nanoseconds: Benchmark.nanoseconds(save) / each)

            // A hundred books across the store, so no lookup is of what the last one read.
            let sample: [One] = stride(from: 0, to: count, by: count / 100).map { (index: Int) -> One in books[index] }
            var found: Int = 0
            let fetch: Double = Benchmark.nanoseconds(20) { for book: One in sample where context.fetch(book.author) != nil { found += 1 } }
            #expect(found == 5 * 20 * sample.count)
            Benchmark.check("\(name): fetch(book.author)", nanoseconds: fetch / 100)
            let byID: Double = Benchmark.nanoseconds(20) { for author: Author in authors where context.fetch(Author.self, id: author.id) != nil { found += 1 } }
            Benchmark.check("\(name): fetch(Author.self, id:)", nanoseconds: byID / 100)

            var turn: Int = 0
            let replace: Double = try Benchmark.nanoseconds(1) {
                turn += 1
                for (index, book) in sample.enumerated() {
                    context.insert(authors[(index + turn) % 100], into: book.author)
                    try context.save()
                }
            }
            Benchmark.check("\(name): replace and save, one per save", nanoseconds: replace / 100)
            #expect(context.fetchCount(Database.Relationship.self) == count)

            // An author no book refers to, then those every hundredth book does.
            let strangers: [Author] = (0..<100).map { Author(name: "Stranger \($0)") }
            for author: Author in strangers { context.insert(author) }
            try context.save()
            let unlinked: Duration = try clock.measure { for author: Author in strangers { context.delete(Author.self, id: author.id); try context.save() } }
            Benchmark.check("\(name): delete a value with no links", nanoseconds: Benchmark.nanoseconds(unlinked) / 100)
            let linked: Duration = try clock.measure { for author: Author in authors { context.delete(Author.self, id: author.id) }; try context.save() }
            Benchmark.check("\(name): delete the authors, per link", nanoseconds: Benchmark.nanoseconds(linked) / each)
            #expect(context.fetchCount(Database.Relationship.self) == 0)
        }
    }
}
