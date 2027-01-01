public import Database

/// The store that holds an app's values.
///
///     @main struct NotesApp: App {
///         private let container: RecordContainer = try! RecordContainer("Notes")
///
///         var body: some Scene {
///             WindowGroup { NoteList().environment(container.mainContext) }
///         }
///     }
///
/// This is the `Database` class. Create one when your app launches, and keep it for as long as the app runs.
public typealias RecordContainer = Database

/// An in-memory workspace where views read and change the values of a container.
///
///     @Environment(RecordContext.self) private var context
///
///     Button("New") { context.insert(Note(title: "")) }
///     Button("Save") { context.save() }
///
/// This is the `Database.Context` class. Changes are drafts until the context saves.
public typealias RecordContext = Database.Context
