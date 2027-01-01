/// A type that syncs a database with a backend, such as CloudKit or a REST service.
///
///     struct BookServer: SyncableServer {
///         func fetchChanges(_ session: Database.Session) async throws {
///             let page: Page = try await api.changes(since: session.token)
///             try await session.transaction { (batch: inout Database.Batch) throws -> Void in
///                 for book: Page.Book in page.books {
///                     batch.insert(json: book.json, type: "Book", id: book.id, tag: book.etag)
///                 }
///                 batch.insert(token: page.token)
///             }
///         }
///
///         func sendChanges(_ session: Database.Session) async throws {
///             for upload: Database.Upload in try await session.uploads(limit: 50) {
///                 let answer: Database.Upload.Answer = try await api.send(upload)
///                 try await session.transaction { $0.insert(answer, for: upload) }
///             }
///         }
///     }
///
/// Open the database with your server, then sync from a context:
///
///     let database: Database = try Database(at: url, server: BookServer())
///     try await database.mainContext.sync()
///
/// Your server only transfers data. The database decides what to send, merges what arrives and keeps track of what the server has.
/// It calls one of these methods at a time.
///
/// If a method throws, ``Database/Context/sync()`` stops and throws the same error. Nothing is lost, and the next sync sends
/// whatever wasn't answered.
public protocol SyncableServer: Sendable {
    /// A name that identifies the server.
    ///
    /// If you open a database with a server of another name, every value is synced with the new server from the beginning. The default
    /// is the name of the type. If one type connects to several places, give each its own name, such as `"BookServer staging"`.
    var name: String { get }

    /// Prepares the server when the database opens.
    ///
    /// Implement this method if your server syncs on its own, for example with `CKSyncEngine`, and keep the session for later use. If it
    /// throws, the next ``Database/Context/sync()`` calls it again. The default implementation does nothing.
    func start(_ session: Database.Session) async throws

    /// Downloads the changes made since `session.token`, and saves them with the new token.
    func fetchChanges(_ session: Database.Session) async throws

    /// Uploads changes from `session.uploads(limit:)`, and saves the server's answers.
    ///
    /// You can send a limited number at a time. The database calls this method again until nothing is left.
    func sendChanges(_ session: Database.Session) async throws
}

extension SyncableServer {
    public var name: String { Database.tableName(for: Self.self) }

    public func start(_ session: Database.Session) async throws {}
}
