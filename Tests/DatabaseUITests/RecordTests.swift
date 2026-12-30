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
        /// Stored in the note, and so no relationship.
        var photos: [Photo] = []
        @Reference var author: Author?
        @References var tags: [Tag]
    }

    struct Author: Codable, Identifiable {
        var id: Int
        var name: String = ""
        @Reference var city: City?
    }

    struct City: Codable, Identifiable {
        var id: Int
        var name: String = ""
    }

    struct Tag: Codable, Identifiable {
        var id: String
        var name: String = ""
    }

    struct Photo: Codable, Identifiable {
        var id: Int
        var name: String = ""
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

    init() async throws {
        database = try Database()
        context = database.mainContext
        context.insert([Note(id: 1, title: "One"), Note(id: 2, title: "Two")])
        try await context.save()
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
        try await other.save()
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
        try await context.save()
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

    /// A note with what it refers to, each author and tag in a view with a `@Record` of its own.
    struct Page: View {
        struct AuthorEditor: View {
            @Record var author: Author
            let log: Log
            var body: some View {
                let _: Void = { log.titleBinding = $author.name }()
                TextField("Author", text: $author.name)
            }
        }

        struct TagEditor: View {
            @Record var tag: Tag
            var body: some View { TextField("Tag", text: $tag.name) }
        }

        @Record var note: Note
        let log: Log

        var body: some View {
            let _: Void = { log.bodies += 1 }()
            VStack {
                if let author: Author = note.author { AuthorEditor(author: author, log: log) }
                TextField("City", text: .constant(note.author?.city?.name ?? "None"))
                ForEach(note.tags) { (tag: Tag) in TagEditor(tag: tag) }
            }
        }
    }

    @Test func aViewShowsWhatItsValueRefersTo() async throws {
        let note: Note = try #require(note(1))
        let log: Log = Log()
        // A plain copy, which says nothing of its author.
        let window: NSWindow = window(Page(note: note, log: log))
        defer { window.close() }
        func shows(_ texts: String..., sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await update(window) { fields(window.contentView).map(\.stringValue) == texts }
            #expect(fields(window.contentView).map(\.stringValue) == texts, sourceLocation: sourceLocation)
        }
        try await shows("None")

        let ann: Author = Author(id: 1, name: "Ann")
        context.insert(ann, into: note.author)
        try await shows("Ann", "None")
        context.insert(City(id: 1, name: "Bath"), into: ann.city)
        context.insert([Tag(id: "a", name: "A"), Tag(id: "b", name: "B")], into: note.tags)
        try await shows("Ann", "Bath", "A", "B")

        // Typed in the author's own view, saved elsewhere, renamed, and taken away.
        log.titleBinding?.wrappedValue = "Ann B"
        try await shows("Ann B", "Bath", "A", "B")
        #expect(context.fetch(Author.self, id: 1)?.name == "Ann B")
        try await context.save()
        let other: Database.Context = Database.Context(database)
        other.insert(City(id: 1, name: "London"))
        other.insert(Tag(id: "a", name: "A2"))
        try await other.save()
        try await shows("Ann B", "London", "A2", "B")
        context.remove(Tag(id: "a"), from: note.tags)
        context.remove(ann, from: note.author)
        try await shows("None", "B")
    }

    /// A note's tags and photos, each edited in place, and what its buttons and swipes would do.
    struct TagList: View {
        final class Log {
            var bodies: Int = 0
            var names: [String: Binding<String>] = [:]
            var rows: [String] = []
            var insert: ([Tag]) -> Void = { _ in }
            var removeAt: (IndexSet) -> Void = { _ in }
            var remove: (Tag) -> Void = { _ in }
            var removeAll: () -> Void = {}
        }

        @Record var note: Note
        let log: Log

        var body: some View {
            let _: Void = {
                log.bodies += 1
                log.insert = { (tags: [Tag]) -> Void in $note.tags.insert(tags) }
                log.removeAt = { (offsets: IndexSet) -> Void in $note.tags.remove(atOffsets: offsets) }
                log.remove = { (tag: Tag) -> Void in $note.tags.remove(tag) }
                log.removeAll = { () -> Void in $note.tags.removeAll() }
            }()
            VStack {
                ForEach($note.tags) { $tag in
                    let _: Void = { log.names[tag.id] = $tag.name }()
                    TextField("Tag", text: $tag.name)
                }
                .onDelete { $note.tags.remove(atOffsets: $0) }
                ForEach($note.tags.filter { $0.wrappedValue.name.hasPrefix("B") }) { $tag in TextField("Filtered", text: $tag.name) }
                ForEach($note.photos) { $photo in TextField("Photo", text: $photo.name) }
            }
        }
    }

    @Test func aViewEditsTheTagsOfItsNote() async throws {
        let note: Note = try #require(note(1))
        let log: TagList.Log = TagList.Log()
        let window: NSWindow = window(TagList(note: note, log: log))
        defer { window.close() }
        func shows(_ texts: String..., sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await update(window) { fields(window.contentView).map(\.stringValue) == texts }
            #expect(fields(window.contentView).map(\.stringValue) == texts, sourceLocation: sourceLocation)
        }
        try await update(window) { log.bodies > 0 }
        log.insert([Tag(id: "a", name: "A"), Tag(id: "b", name: "B"), Tag(id: "c", name: "C")])
        try await shows("A", "B", "C", "B")

        // Each by its id, also one whose place has changed or that is in the list no more.
        log.names["b"]?.wrappedValue = "B2"
        try await shows("A", "B2", "C", "B2")
        let last: Binding<String> = try #require(log.names["c"])
        log.removeAt([0])
        try await shows("B2", "C", "B2")
        last.wrappedValue = "C2"
        try await shows("B2", "C2", "B2")
        #expect(context.fetch(note.tags).map(\.id) == ["b", "c"] && context.fetch(Tag.self, id: "a")?.name == "A")
        context.delete(Tag.self, id: "c")
        last.wrappedValue = "Late"
        #expect(context.fetch(Tag.self, id: "c") == nil)
        try await shows("B2", "B2")

        // An array of its own is a plain binding.
        context.insert(Note(id: 1, photos: [Photo(id: 1, name: "Sea")]))
        try await shows("B2", "B2", "Sea")

        // Removed, they stay in the database.
        log.remove(Tag(id: "b"))
        try await shows("Sea")
        log.insert([Tag(id: "a", name: "A"), Tag(id: "b", name: "B")])
        try await shows("A", "B", "B", "Sea")
        log.removeAll()
        try await shows("Sea")
        #expect(context.fetchCount(Tag.self) == 2)

        // Nor does one come to a note that is gone.
        context.delete(Note.self, id: 1)
        log.insert([Tag(id: "late")])
        #expect(context.fetch(Tag.self, id: "late") == nil)
    }

    /// Tags alone, which log each time one's row runs.
    struct PlainRows: View {
        @Record var note: Note
        let log: TagList.Log
        var body: some View {
            let _: Void = { log.bodies += 1 }()
            VStack {
                ForEach($note.tags) { $tag in
                    let _: Void = {
                        log.rows.append(tag.id)
                        log.names[tag.id] = $tag.name
                    }()
                    TextField("Tag", text: $tag.name)
                }
            }
        }
    }

    @Test func aKeystrokeRunsItsOwnRow() async throws {
        let note: Note = try #require(note(1))
        context.insert(["a", "b", "c"].map { (id: String) -> Tag in Tag(id: id, name: id) }, into: note.tags)
        let log: TagList.Log = TagList.Log()
        let window: NSWindow = window(PlainRows(note: note, log: log))
        defer { window.close() }
        try await update(window) { fields(window.contentView).map(\.stringValue) == ["a", "b", "c"] }
        log.rows = []
        log.bodies = 0
        log.names["b"]?.wrappedValue = "typed"
        try await update(window) { fields(window.contentView).map(\.stringValue) == ["a", "typed", "c"] }
        #expect(fields(window.contentView).map(\.stringValue) == ["a", "typed", "c"])
        #expect(log.bodies == 0 && Set(log.rows) == ["b"], "\(log.bodies) \(log.rows)")
        // One more, one gone, and one deleted.
        context.insert(Tag(id: "d", name: "d"), into: note.tags)
        context.delete(Tag.self, id: "a")
        try await update(window) { fields(window.contentView).map(\.stringValue) == ["typed", "c", "d"] }
        #expect(fields(window.contentView).map(\.stringValue) == ["typed", "c", "d"])
    }

    /// As an app has them, in a `List`.
    struct TagRows: View {
        @Record var note: Note
        var body: some View { List($note.tags) { $tag in TextField("Tag", text: $tag.name) } }
    }

    @Test func aListShowsTheTagsOfItsNote() async throws {
        let note: Note = try #require(note(1))
        context.insert([Tag(id: "a", name: "A"), Tag(id: "b", name: "B")], into: note.tags)
        let window: NSWindow = window(TagRows(note: note))
        defer { window.close() }
        try await update(window) { fields(window.contentView).map(\.stringValue) == ["A", "B"] }
        #expect(fields(window.contentView).map(\.stringValue) == ["A", "B"])
    }

    /// A note's author, if it has one, in a view that links and unlinks it.
    struct AuthorSection: View {
        final class Log {
            var pages: Int = 0
            var sections: Int = 0
            var name: Binding<String>?
            var link: (Author?) -> Void = { _ in }
            /// Whether `$author == nil` says there is none, as the last run of the view had it.
            var isNone: Bool?
            /// As a `Picker` takes it, from the last run of the view.
            var choice: Binding<Author?>?
        }

        @Record var author: Author?
        let log: Log

        var body: some View {
            let _: Void = {
                log.sections += 1
                log.link = { (new: Author?) -> Void in author = new }
                log.isNone = $author == nil
                log.choice = Binding($author)
            }()
            if $author != nil {
                let _: Void = { log.name = $author.name }()
                TextField("Author", text: $author.name)
                TextField("City", text: .constant(author?.city?.name ?? "None"))
            } else {
                TextField("Author", text: .constant("Nobody"))
            }
        }
    }

    struct AuthorPage: View {
        @Record var note: Note
        let log: AuthorSection.Log

        var body: some View {
            let _: Void = { log.pages += 1 }()
            VStack {
                TextField("Title", text: $note.title)
                AuthorSection(author: note.author, log: log)
            }
        }
    }

    /// Shows the author of the note it is told to.
    struct AuthorSwitcher: View {
        @Environment(Database.Context.self) private var context
        let choice: Switcher.Choice
        let log: AuthorSection.Log
        var body: some View { if let note: Note = context.fetch(Note.self, id: choice.id) { AuthorPage(note: note, log: log) } }
    }

    @Test func aViewLinksAndUnlinksAnAuthor() async throws {
        let log: AuthorSection.Log = AuthorSection.Log()
        let choice: Switcher.Choice = Switcher.Choice()
        let window: NSWindow = window(AuthorSwitcher(choice: choice, log: log))
        defer { window.close() }
        func shows(_ texts: String..., sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await update(window) { fields(window.contentView).map(\.stringValue) == texts }
            #expect(fields(window.contentView).map(\.stringValue) == texts, sourceLocation: sourceLocation)
        }
        try await shows("One", "Nobody")
        #expect(log.isNone == true)
        log.link(Author(id: 1, name: "Ann"))
        try await shows("One", "Ann", "None")
        #expect(log.isNone == false)

        // Typed, which runs the author's view alone, edited elsewhere, and with a relationship of its own.
        log.pages = 0
        log.name?.wrappedValue = "Ann B"
        try await shows("One", "Ann B", "None")
        #expect(log.pages == 0)
        context.insert(Author(id: 1, name: "Edited"))
        let edited: Author = try #require(context.fetch(Author.self, id: 1))
        context.insert(City(id: 1, name: "Bath"), into: edited.city)
        try await shows("One", "Edited", "Bath")

        // Another note, which has none yet, and back.
        choice.id = 2
        try await shows("Two", "Nobody")
        log.link(Author(id: 2, name: "Bob"))
        try await shows("Two", "Bob", "None")
        choice.id = 1
        try await shows("One", "Edited", "Bath")
        log.link(nil)
        try await shows("One", "Nobody")
        #expect(context.fetchCount(Author.self) == 2)
        choice.id = 2
        try await shows("Two", "Bob", "None")

        // Chosen in a picker.
        #expect(log.choice?.wrappedValue?.name == "Bob")
        log.choice?.wrappedValue = context.fetch(Author.self, id: 1)
        try await shows("Two", "Edited", "Bath")
        #expect(log.choice?.wrappedValue?.name == "Edited")
        log.choice?.wrappedValue = nil
        try await shows("Two", "Nobody")
        #expect(log.choice?.wrappedValue == nil && context.fetchCount(Author.self) == 2)

        // Nothing comes to a note that is gone.
        context.delete(Note.self, id: 2)
        log.link(Author(id: 3))
        #expect(context.fetch(Author.self, id: 3) == nil && note(2) == nil)
    }

    /// Without a view of its own.
    struct InlineAuthor: View {
        @Record var note: Note
        let log: AuthorSection.Log

        var body: some View {
            let _: Void = {
                log.sections += 1
                log.link = { (new: Author?) -> Void in $note.author = new.map(Record.init(wrappedValue:)) }
            }()
            if let $author = $note.author {
                let _: Void = { log.name = $author.name }()
                TextField("Author", text: $author.name)
            }
        }
    }

    @Test func aNoteHandsOutTheRecordOfItsAuthor() async throws {
        let log: AuthorSection.Log = AuthorSection.Log()
        let window: NSWindow = window(InlineAuthor(note: try #require(note(1)), log: log))
        defer { window.close() }
        try await update(window) { log.sections > 0 }
        log.link(Author(id: 1, name: "Ann"))
        try await update(window) { fields(window.contentView).map(\.stringValue) == ["Ann"] }
        #expect(fields(window.contentView).map(\.stringValue) == ["Ann"])
        // Edited elsewhere and typed, then another, which the old binding does not write to.
        context.insert(Author(id: 1, name: "Edited"))
        try await update(window) { fields(window.contentView).map(\.stringValue) == ["Edited"] }
        #expect(fields(window.contentView).map(\.stringValue) == ["Edited"])
        let first: Binding<String> = try #require(log.name)
        first.wrappedValue = "Typed"
        try await update(window) { fields(window.contentView).map(\.stringValue) == ["Typed"] }
        #expect(fields(window.contentView).map(\.stringValue) == ["Typed"])
        log.link(Author(id: 2, name: "Bob"))
        try await update(window) { fields(window.contentView).map(\.stringValue) == ["Bob"] }
        first.wrappedValue = "Late"
        #expect(fields(window.contentView).map(\.stringValue) == ["Bob"] && context.fetch(Author.self, id: 2)?.name == "Bob")

        // One it has already is linked as it is now, not as given.
        log.link(Author(id: 1, name: "Old copy"))
        try await update(window) { fields(window.contentView).map(\.stringValue) == ["Late"] }
        #expect(fields(window.contentView).map(\.stringValue) == ["Late"])
        log.link(nil)
        try await update(window) { fields(window.contentView).isEmpty }
        #expect(fields(window.contentView).isEmpty && context.fetchCount(Author.self) == 2)
        context.delete(Note.self, id: 1)
        log.link(Author(id: 3))
        #expect(context.fetch(Author.self, id: 3) == nil)
    }
}
#endif
