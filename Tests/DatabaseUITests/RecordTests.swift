#if canImport(AppKit)
import AppKit
import Database
import DatabaseUI
import SwiftUI
import Testing

/// `@Record` in real SwiftUI views, through text fields and bindings as an app uses them.
@Suite struct RecordTests {
    struct Note: Codable, Identifiable {
        var id: Int
        var title: String = ""
        var cover: Cover = Cover()
        /// Named as what `Record` has inside, which must not hide it.
        var context: String = ""
    }

    struct Cover: Codable { var color: String = "white" }

    /// What a view last showed, how often its body ran, and its bindings.
    final class Log {
        var title: String = ""
        var bodies: Int = 0
        var titleBinding: Binding<String>?
        var colorBinding: Binding<String>?
        var contextBinding: Binding<String>?
        var retitle: (String) -> Void = { _ in }
    }

    struct Editor: View {
        @Record var note: Note
        let log: Log

        var body: some View {
            let _: Void = {
                log.title = note.title
                log.bodies += 1
                log.titleBinding = $note.title
                log.colorBinding = $note.cover.color
                log.contextBinding = $note.context
                log.retitle = { (title: String) -> Void in note.title = title }
            }()
            TextField("Title", text: $note.title)
        }
    }

    let database: Database
    let context: Database.Context

    init() throws {
        database = try Database()
        context = database.mainContext
        context.insert([Note(id: 1, title: "One"), Note(id: 2, title: "Two")])
        try context.save()
    }

    private func note(_ id: Int) -> Note? { context.fetch(Note.self, id: id) }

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

    @Test func aViewShowsWhatTheContextHas() async throws {
        let log: Log = Log()
        // An old copy only says which note it is.
        let window: NSWindow = window(Editor(note: Note(id: 1, title: "Old copy"), log: log))
        defer { window.close() }
        try await update(window) { fields(window.contentView).map(\.stringValue) == ["One"] }
        #expect(log.title == "One" && fields(window.contentView).map(\.stringValue) == ["One"])

        // An edit elsewhere, a rollback, and another context's save.
        context.insert(Note(id: 1, title: "Edited"))
        try await update(window) { fields(window.contentView).map(\.stringValue) == ["Edited"] }
        #expect(log.title == "Edited" && fields(window.contentView).map(\.stringValue) == ["Edited"])
        context.rollback()
        try await update(window) { log.title == "One" }
        #expect(log.title == "One")
        let other: Database.Context = Database.Context(database)
        other.insert(Note(id: 1, title: "Saved elsewhere"))
        try other.save()
        try await update(window) { log.title == "Saved elsewhere" }
        #expect(log.title == "Saved elsewhere")

        // Another note's edit runs nothing here.
        let bodies: Int = log.bodies
        context.insert(Note(id: 2, title: "Two edited"))
        try await update(window) { log.bodies > bodies + 1_000 }
        #expect(log.bodies == bodies)
    }

    @Test func aViewWritesDrafts() async throws {
        let log: Log = Log()
        let window: NSWindow = window(Editor(note: try #require(note(1)), log: log))
        defer { window.close() }
        try await update(window) { log.title == "One" }

        log.titleBinding?.wrappedValue = "Typed"
        #expect(note(1)?.title == "Typed" && log.titleBinding?.wrappedValue == "Typed" && context.hasChanges)
        try await update(window) { fields(window.contentView).map(\.stringValue) == ["Typed"] }
        #expect(fields(window.contentView).map(\.stringValue) == ["Typed"])

        // Within a nested value, with the title kept, by a name `Record` has too, and through the property itself.
        log.colorBinding?.wrappedValue = "red"
        log.contextBinding?.wrappedValue = "home"
        log.retitle("Assigned")
        #expect(note(1)?.cover.color == "red" && note(1)?.context == "home" && note(1)?.title == "Assigned")

        // Nothing is saved until the context saves.
        #expect(Database.Context(database).fetch(Note.self, id: 1)?.title == "One")
        try context.save()
        #expect(Database.Context(database).fetch(Note.self, id: 1)?.title == "Assigned")
    }

    @Test func aLateEditBringsNothingBack() async throws {
        let log: Log = Log()
        let window: NSWindow = window(Editor(note: try #require(note(1)), log: log))
        defer { window.close() }
        try await update(window) { log.title == "One" }
        context.delete(Note.self, id: 1)
        log.titleBinding?.wrappedValue = "Late"
        log.retitle("Late")
        #expect(note(1) == nil)
        try await update(window) { false }
        #expect(note(1) == nil && log.title == "One")
    }

    /// Shows the note it is told to.
    struct Switcher: View {
        final class Choice: Observable {
            private let registrar: ObservationRegistrar = ObservationRegistrar()
            private var value: Int = 1
            var id: Int {
                get { registrar.access(self, keyPath: \.id); return value }
                set { registrar.withMutation(of: self, keyPath: \.id) { value = newValue } }
            }
        }

        @Environment(Database.Context.self) private var context
        let choice: Choice
        let log: Log
        var body: some View { if let note: Note = context.fetch(Note.self, id: choice.id) { Editor(note: note, log: log) } }
    }

    @Test func aViewFollowsTheValueItIsGiven() async throws {
        let log: Log = Log()
        let choice: Switcher.Choice = Switcher.Choice()
        let window: NSWindow = window(Switcher(choice: choice, log: log))
        defer { window.close() }
        try await update(window) { log.title == "One" }
        choice.id = 2
        try await update(window) { log.title == "Two" }
        log.titleBinding?.wrappedValue = "Second"
        #expect(note(2)?.title == "Second" && note(1)?.title == "One")
    }
}
#endif
