#if canImport(AppKit) && canImport(SwiftUI)
import AppKit
import Database
import Foundation
import SwiftUI
import Testing

/// Views and a property wrapper written as an app writes them, with a plain `import Database`: a context passed through
/// the environment, read in a `body`, that updates when any context saves, and as a value it reads or lists is edited, or
/// comes or goes.
@MainActor @Suite(.serialized) struct ViewTests {
    struct Item: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        var title: String
        var isDone: Bool = false
    }

    /// The value with `id`, read and written through the environment's context.
    @MainActor @propertyWrapper struct Stored<Value: Codable & Identifiable>: DynamicProperty where Value.ID: Encodable {
        @Environment(Database.Context.self) private var context
        let id: Value.ID

        init(id: Value.ID) { self.id = id }

        var wrappedValue: Value? {
            get { context.fetch(Value.self, id: id) }
            nonmutating set {
                if let newValue { context.insert(newValue) } else { context.delete(Value.self, id: id) }
            }
        }
    }

    struct Note: Codable, Identifiable {
        var id: Int
        @References var tags: [Tag]
    }

    struct Tag: Codable, Identifiable {
        var id: String
    }

    /// How many tags a note has, beside it, for a saved note and for one still being made.
    struct Badges: View {
        @Environment(Database.Context.self) private var context
        let notes: [Note]
        let log: Log

        var body: some View {
            let _: Void = { log.counts = notes.map { (note: Note) -> Int in context.fetchCount(note.tags) } }()
            List(notes) { (note: Note) in Text("Note").badge(context.fetchCount(note.tags)) }
        }
    }

    /// What the views showed, and their controls.
    @MainActor final class Log {
        var list: [String] = []
        var counts: [Int] = []
        var isAnimated: Bool = false
        var editor: String = ""
        var hasChanges: Bool = false
        /// Types into the editor's title, and flips its checkbox, through its wrapper's binding.
        var type: (String) -> Void = { _ in }
        var toggle: () -> Void = {}
    }

    struct ItemList: View {
        @Environment(Database.Context.self) private var context
        let log: Log

        var body: some View {
            let items: [Item] = context.fetch(Item.self, sortedBy: [SortDescriptor(\.id)])
            let _: Void = { log.list = items.map(\.title) }()
            VStack { ForEach(items) { (item: Item) in Text(item.title) } }
                .transaction(value: items) { (transaction: inout Transaction) in log.isAnimated = transaction.animation != nil }
        }
    }

    /// Edits one item through the context, keeping no copy of its own.
    struct Editor: View {
        @Environment(Database.Context.self) private var context
        @Stored private var item: Item?
        let log: Log

        init(id: Int, log: Log) {
            _item = Stored(id: id)
            self.log = log
        }

        var body: some View {
            let _: Void = {
                log.editor = item.map { (item: Item) -> String in item.isDone ? "\(item.title) (done)" : item.title } ?? ""
                log.hasChanges = context.hasChanges
                log.type = { (title: String) -> Void in item?.title = title }
                log.toggle = { item?.isDone.toggle() }
            }()
            Text(log.editor)
        }
    }

    /// Lets SwiftUI update until `isDone`, for at most two seconds.
    func update(_ window: NSWindow, until isDone: () -> Bool) async throws {
        for _ in 0..<200 where !isDone() {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func viewsFollowEverySave() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        for id: Int in 0..<3 { context.insert(Item(id: id, title: "Item \(id)")) }
        try await context.save()
        let log: Log = Log()
        let window: NSWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: VStack { ItemList(log: log); Editor(id: 1, log: log) }.environment(context))
        defer { window.close() }
        try await update(window) { log.list.count == 3 && log.editor == "Item 1" }
        #expect(log.list == ["Item 0", "Item 1", "Item 2"])
        #expect(log.editor == "Item 1")
        #expect(!log.hasChanges)

        // An edit shows at once, both where the item is read by its id and in the list.
        log.type("Typed")
        try await update(window) { log.editor == "Typed" && log.list.contains("Typed") }
        #expect(log.editor == "Typed")
        #expect(log.list == ["Item 0", "Typed", "Item 2"])
        context.rollback()
        try await update(window) { log.editor == "Item 1" && log.list.contains("Item 1") }
        #expect(log.editor == "Item 1")
        #expect(log.list == ["Item 0", "Item 1", "Item 2"])
        log.type("Typed")
        // Another context's save, on another thread, shows with the edit on top of it, still a draft.
        try await Task.detached {
            let background: Database.Context = Database.Context(database)
            background.insert(Item(id: 1, title: "Item 1", isDone: true))
            background.insert(Item(id: 3, title: "Added"))
            try await background.save()
        }.value
        try await update(window) { log.editor == "Typed (done)" && log.list.count == 4 }
        #expect(log.editor == "Typed (done)")
        #expect(log.list == ["Item 0", "Typed", "Item 2", "Added"])
        #expect(log.hasChanges)
        #expect(!log.isAnimated)

        // An edit, animated, and the context's own save.
        withAnimation {
            log.toggle()
            log.type("Typed on")
        }
        try await context.save()
        try await update(window) { log.editor == "Typed on" && log.list.contains("Typed on") && !log.hasChanges }
        #expect(log.editor == "Typed on")
        #expect(log.list == ["Item 0", "Typed on", "Item 2", "Added"])
        #expect(!log.hasChanges)
        #expect(log.isAnimated)
        #expect(Database.Context(database).fetch(Item.self, id: 1) == Item(id: 1, title: "Typed on"))

        // The main thread hears of the save once more, and a view that shows two changes in one update animates neither.
        try await Task.sleep(for: .milliseconds(100))
        window.contentView?.layoutSubtreeIfNeeded()
        // A new item and a deleted one show in the list before any save, animated as they come and go.
        log.isAnimated = false
        withAnimation { context.insert(Item(id: 4, title: "New")) }
        try await update(window) { log.list.count == 5 && log.hasChanges }
        #expect(log.list == ["Item 0", "Typed on", "Item 2", "Added", "New"])
        #expect(log.hasChanges)
        #expect(log.isAnimated)
        context.delete(Item.self, id: 0)
        try await update(window) { log.list.count == 4 }
        #expect(log.list == ["Typed on", "Item 2", "Added", "New"])
    }

    /// A count needs no `try` in a `body`, and a note not inserted yet has no tags, until it is saved with one.
    @Test func aBadgeCountsTheTags() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let notes: [Note] = [Note(id: 1), Note(id: 2)]
        context.insert(notes[0])
        try await context.save()
        let log: Log = Log()
        let window: NSWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Badges(notes: notes, log: log).environment(context))
        defer { window.close() }
        try await update(window) { log.counts == [0, 0] }
        #expect(log.counts == [0, 0])
        context.insert(Tag(id: "Play"), into: notes[0].tags)
        context.insert(notes[1])
        context.insert([Tag(id: "Play"), Tag(id: "Work")], into: notes[1].tags)
        try await context.save()
        try await update(window) { log.counts == [1, 2] }
        #expect(log.counts == [1, 2])
    }
}
#endif
