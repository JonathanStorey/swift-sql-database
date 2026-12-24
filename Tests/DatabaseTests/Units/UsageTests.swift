import Database
import Foundation
import Testing

/// The public surface alone, as an app that writes `import Database` sees it: this file must never import it
/// `@testable`.
@Suite struct UsageTests {
    struct Task: Codable, Equatable, Identifiable {
        var id: UUID = UUID()
        var title: String
        var isDone: Bool = false
        var label: String { title.uppercased() }
    }

    @Test func anAppStoresReadsAndDeletes() throws {
        let database: Database = try Database()
        try database.register(Task.self)
        let context: Database.Context = database.mainContext
        var task: Task = Task(title: "Groceries")
        context.insert(task)
        #expect(context.hasChanges)
        try context.save()

        task.isDone = true
        context.insert(task)
        try context.save()
        #expect(try context.fetch(Task.self, id: task.id) == task)
        #expect(try context.fetch(Task.self, where: #Predicate { $0.isDone }, sortedBy: [SortDescriptor(\.title)], limit: 5) == [task])
        #expect(try context.fetchCount(Task.self) == 1)
        #expect(try context.failure(of: Task.self, id: task.id) == nil)
        #expect(try context.failures(of: Task.self).isEmpty)

        context.delete(Task.self, id: task.id)
        try context.save()
        #expect(try Database.Context(database).fetch(Task.self).isEmpty)
        try database.close()
        #expect(!database.isOpen)
    }

    struct Person: Codable, Equatable, Identifiable {
        var id: UUID = UUID()
        var name: String
    }

    struct Errand: Codable, Identifiable {
        var id: UUID = UUID()
        var title: String
        @Reference var assignee: Person?
    }

    @Test func anAppLinksOneValueToAnother() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let ann: Person = Person(name: "Ann")
        let bob: Person = Person(name: "Bob")
        let errand: Errand = Errand(title: "Post office", assignee: ann)
        context.insert(errand)
        try context.save()
        #expect(try context.fetch(errand.assignee) == ann)

        try context.insert(bob, into: errand.assignee)
        try context.save()
        let saved: Errand = try #require(try context.fetch(Errand.self, id: errand.id))
        #expect(try context.fetch(saved.assignee) == bob)

        try context.remove(bob, from: saved.assignee)
        try context.save()
        #expect(try context.fetch(saved.assignee) == nil)
        #expect(try context.fetchCount(Person.self) == 2)
    }

    /// How values are stored is the library's business, so its own errors never name it.
    @Test func errorsDoNotNameTheStorage() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let errors: [DatabaseError?] = [
            #expect(throws: DatabaseError.self) { try context.fetch(Task.self, where: #Predicate { $0.label == "A" }) },
            #expect(throws: DatabaseError.self) { try context.fetch(Task.self, sortedBy: [SortDescriptor(\.label)]) },
            #expect(throws: DatabaseError.self) { try context.fetch(Task.self, limit: -1) },
            #expect(throws: DatabaseError.self) { try context.fetch(Errand(title: "").assignee) },
            #expect(throws: DatabaseError.self) { try Database(at: URL(filePath: "/missing/folder/Store.db")) },
        ]
        for error: DatabaseError? in errors {
            let description: String = try #require(error).description
            #expect(!description.localizedCaseInsensitiveContains("sql"), "\(description)")
        }
    }
}
