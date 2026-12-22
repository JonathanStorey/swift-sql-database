#if canImport(AppKit) && canImport(SwiftUI)
import AppKit
import Database
import Foundation
import SwiftUI
import Testing

/// Views and a property wrapper written as an app writes them, with a plain `import Database`: a context passed through
/// the environment, read in a `body`, that updates when what it read changes.
@MainActor @Suite(.serialized) struct ViewTests {
    struct Item: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        var title: String
        var isDone: Bool = false
    }

    /// The value with `id`, read and written through the environment's context.
    @MainActor @propertyWrapper struct Stored<Value: Codable & Identifiable & SendableMetatype>: DynamicProperty where Value.ID: Encodable {
        @Environment(Database.Context.self) private var context
        let id: Value.ID

        init(id: Value.ID) { self.id = id }

        var wrappedValue: Value? {
            get { try? context.fetch(Value.self, id: id) }
            nonmutating set {
                if let newValue { context.insert(newValue) } else { context.delete(Value.self, id: id) }
            }
        }
    }

    /// What the views showed, and how often each ran its `body`.
    @MainActor final class Log {
        var titles: [Int: String] = [:]
        var bodies: [String: Int] = [:]
        var list: [String] = []
        var canSave: Bool = false
        /// Toggles the first item, through its row's wrapper.
        var toggle: () -> Void = {}
    }

    struct ItemList: View {
        @Environment(Database.Context.self) private var context
        let log: Log

        var body: some View {
            let items: [Item] = (try? context.fetch(Item.self, sortedBy: [SortDescriptor(\.id)])) ?? []
            let _: Void = {
                log.list = items.map(\.title)
                log.bodies["list", default: 0] += 1
            }()
            VStack { ForEach(items) { (item: Item) in ItemRow(id: item.id, log: log) } }
        }
    }

    struct ItemRow: View {
        @Stored private var item: Item?
        let id: Int
        let log: Log

        init(id: Int, log: Log) {
            _item = Stored(id: id)
            self.id = id
            self.log = log
        }

        var body: some View {
            let _: Void = {
                log.titles[id] = item.map { (item: Item) -> String in item.isDone ? "\(item.title) (done)" : item.title }
                log.bodies["row", default: 0] += 1
                if id == 0 { log.toggle = { item?.isDone.toggle() } }
            }()
            Text(item?.title ?? "")
        }
    }

    struct SaveButton: View {
        @Environment(Database.Context.self) private var context
        let log: Log

        var body: some View {
            let _: Void = {
                log.canSave = context.hasChanges
                log.bodies["button", default: 0] += 1
            }()
            Button("Save") { try? context.save() }.disabled(!context.hasChanges)
        }
    }

    /// Shows the views in a window, and gives them back with what they log.
    func show(_ context: Database.Context) -> (window: NSWindow, log: Log) {
        let log: Log = Log()
        let window: NSWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: VStack { ItemList(log: log); SaveButton(log: log) }.environment(context))
        window.contentView?.layoutSubtreeIfNeeded()
        return (window: window, log: log)
    }

    /// Lets SwiftUI update until `isDone`, for at most two seconds.
    func update(_ window: NSWindow, until isDone: () -> Bool) async throws {
        for _ in 0..<200 where !isDone() {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func viewsFollowTheContextInTheirEnvironment() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        for id: Int in 0..<3 { context.insert(Item(id: id, title: "Item \(id)")) }
        try context.save()
        let (window, log): (NSWindow, Log) = show(context)
        defer { window.close() }
        try await update(window) { log.titles.count == 3 }
        #expect(log.list == ["Item 0", "Item 1", "Item 2"])
        #expect(log.titles == [0: "Item 0", 1: "Item 1", 2: "Item 2"])
        #expect(!log.canSave)

        // Written through the wrapper: the row and the Save button follow.
        log.toggle()
        try await update(window) { log.titles[0] == "Item 0 (done)" && log.canSave }
        #expect(log.titles[0] == "Item 0 (done)")
        #expect(log.canSave)
        try context.save()
        try await update(window) { !log.canSave }
        #expect(!log.canSave)

        // Saved by a background context, on another thread.
        try await Task.detached {
            let background: Database.Context = Database.Context(database)
            background.insert(Item(id: 1, title: "Renamed"))
            background.insert(Item(id: 3, title: "Added"))
            try background.save()
        }.value
        try await update(window) { log.titles[1] == "Renamed" && log.titles[3] == "Added" }
        #expect(log.titles[1] == "Renamed")
        #expect(log.titles[3] == "Added")
        #expect(log.list == ["Item 0", "Renamed", "Item 2", "Added"])
    }

    /// How many bodies run, and how long the screen takes, for one change to one of 50 rows shown. Printed, not guarded.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] != nil)) func bodiesRunPerChange() async throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        for id: Int in 0..<50 { context.insert(Item(id: id, title: "Item \(id)")) }
        try context.save()
        let (window, log): (NSWindow, Log) = show(context)
        defer { window.close() }
        try await update(window) { log.titles.count == 50 }
        try await Task.sleep(for: .milliseconds(200))
        window.contentView?.layoutSubtreeIfNeeded()

        var times: [Double] = []
        log.bodies = [:]
        let changes: Int = 100
        for change: Int in 0..<changes {
            let start: ContinuousClock.Instant = ContinuousClock.now
            context.insert(Item(id: 7, title: "Change \(change)"))
            // SwiftUI updates once the main thread is free, or as the window lays out.
            while log.titles[7] != "Change \(change)" {
                window.contentView?.layoutSubtreeIfNeeded()
                await Task.yield()
                if ContinuousClock.now - start > .seconds(2) { break }
            }
            #expect(log.titles[7] == "Change \(change)")
            times.append(Double((ContinuousClock.now - start).components.attoseconds) / 1e12)
        }
        let bodies: String = log.bodies.sorted { $0.key < $1.key }.map { (name: String, count: Int) -> String in "\(name) \(Double(count) / Double(changes))" }.joined(separator: ", ")
        print("SWIFTUI one of 50 rows edited: bodies per change: \(bodies); median \(Int(times.sorted()[changes / 2])) µs until shown")
    }

    /// The values a query of the environment's context holds: what `@Records` would be.
    @MainActor @propertyWrapper struct Queried<Value: Codable & Equatable & Identifiable & Sendable>: DynamicProperty where Value.ID: Encodable {
        @MainActor final class Holder { var query: Database.Query<Value>? }

        @Environment(Database.Context.self) private var context
        @State private var holder: Holder = Holder()
        private let predicate: Predicate<Value>?
        private let sort: [SortDescriptor<Value>]

        init(where predicate: Predicate<Value>? = nil, sortedBy sort: [SortDescriptor<Value>] = []) {
            self.predicate = predicate
            self.sort = sort
        }

        var wrappedValue: [Value] { holder.query?.values ?? [] }

        nonisolated mutating func update() {
            MainActor.assumeIsolated {
                if holder.query == nil { holder.query = Database.Query(context, where: predicate, sortedBy: sort) }
            }
        }
    }

    /// What a list showed: how often its `body` ran, and whether its last update was animated.
    @MainActor final class ListLog {
        var titles: [String] = []
        var bodies: Int = 0
        var isAnimated: Bool = false
    }

    /// The items not done, by the context's own fetch.
    struct FetchedList: View {
        @Environment(Database.Context.self) private var context
        let log: ListLog

        var body: some View {
            let items: [Item] = (try? context.fetch(Item.self, where: #Predicate { (item: Item) in !item.isDone }, sortedBy: [SortDescriptor(\.id)])) ?? []
            OpenList(items: items, log: log)
        }
    }

    /// The items not done, by a query.
    struct QueriedList: View {
        @Queried(where: #Predicate { (item: Item) in !item.isDone }, sortedBy: [SortDescriptor(\.id)]) private var items: [Item]
        let log: ListLog

        var body: some View { OpenList(items: items, log: log) }
    }

    /// Not a view, so that its lines run as part of the list's own `body`.
    @ViewBuilder static func list(_ items: [Item], _ log: ListLog) -> some View {
        let _: Void = {
            log.titles = items.map(\.title)
            log.bodies += 1
        }()
        VStack { ForEach(items) { (item: Item) in Text(item.title) } }
            .transaction(value: items) { (transaction: inout Transaction) in log.isAnimated = transaction.animation != nil }
    }

    struct OpenList: View {
        let items: [Item]
        let log: ListLog
        // Closures and classes are never equal to SwiftUI, so this runs whenever the list above it does.
        var body: some View { ViewTests.list(items, log) }
    }

    func window(_ view: some View, _ context: Database.Context) -> NSWindow {
        let window: NSWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.environment(context))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    /// The same changes through a fetch in `body` and through a query. Prints what each did, and holds the query to
    /// what it promises.
    @Test func aQueryUpdatesItsViewOnlyWhenItsValuesDiffer() async throws {
        for isQuery: Bool in [false, true] {
            let database: Database = try Database()
            let context: Database.Context = database.mainContext
            for id: Int in 0..<10 { context.insert(Item(id: id, title: "Item \(id)", isDone: id >= 5)) }
            try context.save()
            let log: ListLog = ListLog()
            let window: NSWindow = isQuery ? window(QueriedList(log: log), context) : window(FetchedList(log: log), context)
            defer { window.close() }
            try await update(window) { log.titles.count == 5 }
            #expect(log.titles.count == 5)

            /// Runs `change`, lets SwiftUI settle, and prints the bodies run and whether they were animated.
            func after(_ name: String, _ change: () throws -> Void) async throws -> (bodies: Int, isAnimated: Bool) {
                (log.bodies, log.isAnimated) = (0, false)
                try change()
                try await Task.sleep(for: .milliseconds(100))
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                print("SWIFTUI \(isQuery ? "query" : "fetch"), \(name): \(log.bodies) bodies, \(log.isAnimated ? "animated" : "not animated")")
                return (bodies: log.bodies, isAnimated: log.isAnimated)
            }

            let done: (bodies: Int, isAnimated: Bool) = try await after("a done item edited") { context.insert(Item(id: 7, title: "Done", isDone: true)) }
            let saved: (bodies: Int, isAnimated: Bool) = try await after("saved") { try context.save() }
            let plain: (bodies: Int, isAnimated: Bool) = try await after("an open item edited") { context.insert(Item(id: 1, title: "Edited")) }
            #expect(log.titles[1] == "Edited")
            let animated: (bodies: Int, isAnimated: Bool) = try await after("one inserted, withAnimation") {
                withAnimation { context.insert(Item(id: 20, title: "Added")) }
            }
            #expect(log.titles.last == "Added")
            let both: (bodies: Int, isAnimated: Bool) = try await after("one deleted and one inserted, withAnimation") {
                withAnimation {
                    context.delete(Item.self, id: 20)
                    context.insert(Item(id: 21, title: "Again"))
                }
            }
            #expect(log.titles.last == "Again")
            let late: (bodies: Int, isAnimated: Bool) = try await after("a done item, then an open one, withAnimation") {
                withAnimation {
                    context.insert(Item(id: 8, title: "Done", isDone: true))
                    context.insert(Item(id: 22, title: "Late"))
                }
            }
            #expect(log.titles.last == "Late")
            let loop: (bodies: Int, isAnimated: Bool) = try await after("100 inserted in a loop, withAnimation") {
                withAnimation { for id: Int in 100..<200 { context.insert(Item(id: id, title: "Item \(id)")) } }
            }
            #expect(log.titles.count == 107)
            guard isQuery else { continue }
            #expect(done.bodies == 0)
            #expect(saved.bodies == 0)
            #expect(plain.bodies > 0 && !plain.isAnimated)
            #expect(animated.isAnimated)
            #expect(both.isAnimated)
            #expect(loop.isAnimated)
            // The first change of the turn told no one, and the second must still be animated.
            #expect(late.isAnimated)
            #expect([plain, animated, both, late, loop].allSatisfy { $0.bodies == 1 })
        }
    }
}
#endif
