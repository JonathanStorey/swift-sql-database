/// A service that keeps a ``Database``'s values in sync across devices, such as CloudKit or a REST API.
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
///                 try await session.transaction { (batch: inout Database.Batch) throws -> Void in
///                     batch.insert(answer, for: upload)
///                 }
///             }
///         }
///     }
///
///     let database: Database = try Database(at: url, server: BookServer())
///     try await database.mainContext.sync()
///
/// The server only moves values over the network. The database merges them, decides what to send and when to send it again,
/// and calls one function here at a time. An error any of them throws ends that ``Database/Context/sync()``, which throws it, and
/// loses nothing: whatever was not answered is sent again by the next one.
public protocol SyncableServer: Sendable {
    /// What tells this server from any other, which the database keeps with its token. Opened with a server of another name, it
    /// forgets every tag and token, so all its values sync with the new one from the start.
    ///
    /// The name of the type by default, so renaming the type makes it another server. Give one that serves several places a
    /// name for each, such as `"BookServer staging"`.
    var name: String { get }

    /// Called once, when the database opens, and again by the next ``Database/Context/sync()`` if it threw. Does nothing by default.
    ///
    /// A server that syncs by itself, such as one with a `CKSyncEngine`, keeps `session` and uses it at any time.
    func start(_ session: Database.Session) async throws

    /// Downloads every change since `session.token`, with the token that follows them.
    func fetchChanges(_ session: Database.Session) async throws

    /// Sends what `session.uploads(limit:)` returns, and gives the answers back. The database calls it again while more waits, so
    /// one page is enough.
    func sendChanges(_ session: Database.Session) async throws
}

extension SyncableServer {
    public var name: String { Database.tableName(for: Self.self) }

    public func start(_ session: Database.Session) async throws {}
}
