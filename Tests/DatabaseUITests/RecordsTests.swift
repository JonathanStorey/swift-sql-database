#if canImport(AppKit)
import AppKit
import Database
import DatabaseUI
import SwiftUI
import Testing

/// `@Records` in real SwiftUI views, through text fields and bindings as an app uses them.
@Suite struct RecordsTests {
    struct Author: Codable, Identifiable {
        var id: Int
        var name: String = ""
    }

    struct Note: Codable, Identifiable {
        var id: Int
        var title: String
        var body: String = ""
        @Reference var author: Author?
    }

    /// What a view last showed, how often its body and its rows ran, and what its buttons would do.
    final class Log {
        var bodies: Int = 0
        var rows: [Int] = []
        var titles: [String] = []
        var fields: [Int: Binding<String>] = [:]
        var notes: () -> Records<Note>.Collection? = { nil }
    }

    let database: Database
    let context: Database.Context

    init() async throws {
        database = try Database()
        context = database.mainContext
        context.insert((1...6).map { (id: Int) -> Note in Note(id: id, title: "\(id)") })
        try await context.save()
    }

    private func window(_ view: some View) -> NSWindow {
        let window: NSWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.environment(context))
        return window
    }

    /// Lets SwiftUI update until `isDone`, for at most two seconds. A field shows a value a little after the `body` that reads it ran.
    private func update(_ window: NSWindow, until isDone: () -> Bool) async throws {
        for _ in 0..<200 where !isDone() {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func fields(_ view: NSView?) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? (view?.subviews ?? []).flatMap(fields)
    }

    /// Notes whose title contains a text, two at first, each with a field.
    struct Search: View {
        @Records private var notes: [Note]
        let log: Log

        init(_ text: String, log: Log) {
            _notes = Records(where: #Predicate { $0.title.contains(text) }, sortedBy: [SortDescriptor(\.title)], limit: 2)
            self.log = log
        }

        var body: some View {
            let _: Void = {
                log.bodies += 1
                log.notes = { () -> Records<Note>.Collection? in $notes }
            }()
            VStack {
                ForEach($notes) { $note in
                    let _: Void = {
                        log.rows.append(note.id)
                        log.fields[note.id] = $note.title
                    }()
                    TextField("Title", text: $note.title)
                }
                .onDelete { $notes.delete(atOffsets: $0) }
            }
        }
    }

    /// Makes the search again for each text, as a search field does, and for each `other`, as any change in a parent does.
    struct Parent: View {
        @Observable final class Choice {
            var text: String = ""
            var other: Int = 0
        }

        let choice: Choice
        let log: Log
        var body: some View {
            let _: Int = choice.other
            Search(choice.text, log: log)
        }
    }

    private func shows(_ window: NSWindow, _ texts: String..., sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await update(window) { fields(window.contentView).map(\.stringValue) == texts }
        #expect(fields(window.contentView).map(\.stringValue) == texts, sourceLocation: sourceLocation)
    }

    @Test func theLimitChangesUntilAnotherSearch() async throws {
        context.insert(Note(id: 1, title: "1a"))
        context.insert(Note(id: 2, title: "2a"))
        context.insert(Note(id: 3, title: "3a"))
        let (choice, log): (Parent.Choice, Log) = (Parent.Choice(), Log())
        let window: NSWindow = window(Parent(choice: choice, log: log))
        defer { window.close() }
        try await shows(window, "1a", "2a")
        #expect(log.notes()?.limit == 2)
        log.notes()?.limit? += 2
        try await shows(window, "1a", "2a", "3a", "4")
        #expect(log.notes()?.limit == 4)
        // The same search, made again.
        let bodies: Int = log.bodies
        choice.other += 1
        try await update(window) { log.bodies > bodies }
        try await shows(window, "1a", "2a", "3a", "4")
        choice.text = "a"
        try await shows(window, "1a", "2a")
        #expect(log.notes()?.limit == 2)
        log.notes()?.limit = nil
        try await shows(window, "1a", "2a", "3a")
        choice.text = ""
        try await shows(window, "1a", "2a")
        log.notes()?.limit = nil
        try await shows(window, "1a", "2a", "3a", "4", "5", "6")
        log.notes()?.limit = 1
        try await shows(window, "1a")
    }

    @Test func aViewEditsInsertsAndDeletes() async throws {
        let log: Log = Log()
        let window: NSWindow = window(Search("", log: log))
        defer { window.close() }
        try await shows(window, "1", "2")
        // Stays where it is in the order, so its row alone runs.
        (log.rows, log.bodies) = ([], 0)
        log.fields[1]?.wrappedValue = "1 typed"
        try await shows(window, "1 typed", "2")
        #expect(log.bodies == 0 && Set(log.rows) == [1], "\(log.bodies) \(log.rows)")
        #expect(context.hasChanges && context.fetch(Note.self, id: 1)?.title == "1 typed")
        // However long someone types.
        (log.rows, log.bodies) = ([], 0)
        for count: Int in 1...40 {
            log.fields[1]?.wrappedValue = "1 typed \(count)"
            try await shows(window, "1 typed \(count)", "2")
        }
        #expect(log.bodies == 0 && Set(log.rows) == [1], "\(log.bodies) \(Set(log.rows))")
        // Moves past the page, and what is typed late still goes to it.
        let first: Binding<String> = try #require(log.fields[1])
        first.wrappedValue = "9"
        try await shows(window, "2", "3")
        first.wrappedValue = "9 late"
        #expect(context.fetch(Note.self, id: 1)?.title == "9 late" && context.fetch(Note.self, id: 2)?.title == "2")

        log.notes()?.insert(Note(id: 7, title: "0"))
        try await shows(window, "0", "2")
        log.notes()?.delete(atOffsets: [0])
        try await shows(window, "2", "3")
        log.notes()?.delete([Note(id: 2, title: ""), Note(id: 3, title: "")])
        try await shows(window, "4", "5")
        #expect(context.fetch(Note.self, sortedBy: [SortDescriptor(\.id)]).map(\.id) == [1, 4, 5, 6])
        // An edit cannot bring one back.
        log.fields[2]?.wrappedValue = "Late"
        #expect(context.fetch(Note.self, id: 2) == nil)
        context.rollback()
        try await shows(window, "1", "2")
    }

    /// All notes, as plain values with what they refer to, in a `List`.
    struct Plain: View {
        @Records(sortedBy: [SortDescriptor(\.title)]) private var notes: [Note]
        let log: Log
        var body: some View {
            let _: Void = { log.titles = notes.map { (note: Note) -> String in note.title + (note.author?.name ?? "") } }()
            List($notes) { $note in TextField("Title", text: $note.title) }
        }
    }

    @Test func aViewShowsPlainValues() async throws {
        let log: Log = Log()
        let window: NSWindow = window(Plain(log: log))
        defer { window.close() }
        try await shows(window, "1", "2", "3", "4", "5", "6")
        #expect(log.titles == ["1", "2", "3", "4", "5", "6"])
        let one: Note = try #require(context.fetch(Note.self, id: 1))
        context.insert(Author(id: 1, name: " by Ann"), into: one.author)
        try await update(window) { log.titles.first == "1 by Ann" }
        #expect(log.titles.first == "1 by Ann")
        let other: Database.Context = Database.Context(database)
        other.insert(Note(id: 2, title: "2 saved elsewhere"))
        try await other.save()
        try await update(window) { log.titles[1] == "2 saved elsewhere" }
        #expect(log.titles[1] == "2 saved elsewhere")
    }
}
#endif
