#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Dispatch
public import Foundation
import Synchronization
import Versioning

/// A store of `Codable` and `Identifiable` values, in a file or in memory.
///
///     let database: Database = try Database("Notes")
///     let context: Database.Context = database.mainContext
///
/// Create one when your app launches, and keep a reference to it for as long as the app runs. Read and change its values through
/// a ``Context``, such as the ``mainContext``.
///
/// You don't need to declare or register the types you store. Any type that conforms to `Codable` and `Identifiable` works, as
/// long as its enums have raw values and conform to `CaseIterable`, and its dictionaries have `String` keys.
///
/// You can use a database from any thread. Its file closes when the database and every context created with ``Context/init(_:)``
/// have been released.
public final class Database: Sendable {
    /// The location of the database file, or nil if the database is in memory.
    public let url: URL?

    /// How long a transaction waits for another process's.
    static let busyTimeoutMilliseconds: Int32 = 5_000
    /// The most statements a connection keeps before a list fetch compiles a new one: see
    /// ``Connection/statement(listing:)``.
    static let statementLimit: Int = 256

    /// The connection and its statements. Every statement runs while holding it.
    let connection: Mutex<Connection>
    /// Held through each transaction, outside of ``connection``. So a save that waits for no other finds one under way by this, and still
    /// waits out the moment that a look at what other processes saved holds the connection, which every save of this process's own brings.
    private let saving: Mutex<Void> = Mutex(())
    /// Every context made for it, to tell of each commit: nil once it is gone.
    let contexts: Mutex<[@Sendable () -> Context?]> = Mutex([])
    /// The indexes list fetches asked for in this launch, and the ones the next commit builds: see ``index(_:on:)``.
    let indexes: Mutex<IndexRequests> = Mutex((asked: [:], wanted: [:]))
    /// The main context, created the first time it is asked for.
    let main: Mutex<Context?> = Mutex(nil)
    /// The server this syncs with, if any, and what it works with.
    let remote: Mutex<(server: any SyncableServer, session: Session)?> = Mutex(nil)
    /// Watches the file for what other processes save, on Apple's platforms: see ``watch(_:)``.
    let watcher: Mutex<(any DispatchSourceProtocol)?> = Mutex(nil)
    /// The URI a context attaches this database by, read-only: its file's, or its shared database in memory's.
    let readOnlyURI: String
    /// Where the files of `@Asset` properties are kept, or nil for a context's drafts: see ``Assets``.
    let assetsPath: String?
    var assetsDirectory: URL? { assetsPath.map { (path: String) -> URL in URL(filePath: path, directoryHint: .isDirectory) } }
    /// Where a database in memory keeps its files, found once, as opening one takes little more than finding it.
    private static let temporaryPath: String = URL.temporaryDirectory.path(percentEncoded: false)

    /// Opens the database with a name, and creates it if it doesn't exist.
    ///
    ///     let database: Database = try Database("Notes")
    ///
    /// The file is in a folder of its own for your app in the Application Support folder, and its name ends in `.database`. On tvOS, the
    /// folder is in Caches, which the system can empty when it needs space. To find the file, read ``url``. To choose another location,
    /// such as one that your app shares with an extension, use ``init(at:server:)``.
    ///
    /// - Parameters:
    ///   - name: The name of the file, without a folder or an extension.
    ///   - server: The server to sync with when you call ``Context/sync()``, or nil if the database doesn't sync.
    /// - Throws: A ``DatabaseError`` if the file can't be opened, or a Cocoa error if its folder can't be created.
    public convenience init(_ name: String, server: (any SyncableServer)? = nil) throws {
        precondition(!name.isEmpty && !name.contains("/"), "\"\(name)\" can't be the name of a database file. To choose its folder, use init(at:).")
        #if os(tvOS)
        // The only folder an app can write to there.
        let directory: FileManager.SearchPathDirectory = .cachesDirectory
        #else
        let directory: FileManager.SearchPathDirectory = .applicationSupportDirectory
        #endif
        // All the apps of a Mac share Application Support, unless they are sandboxed. A command line tool has no bundle.
        let app: String = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let folder: URL = try FileManager.default.url(for: directory, in: .userDomainMask, appropriateFor: nil, create: true).appending(path: app, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try self.init(at: folder.appending(path: name + ".database", directoryHint: .notDirectory), server: server)
    }

    /// Opens the database at a file URL, and creates it if it doesn't exist.
    ///
    /// If you open the database with a server whose ``SyncableServer/name`` differs from the previous one, every value is kept and
    /// synced with the new server.
    ///
    /// - Parameters:
    ///   - url: The location of the database file. Files of ``Asset`` properties are kept in a folder beside it.
    ///   - server: The server to sync with when you call ``Context/sync()``, or nil if the database doesn't sync.
    /// - Throws: A ``DatabaseError`` if the file can't be opened.
    public convenience init(at url: URL, server: (any SyncableServer)? = nil) throws {
        let path: String = url.path(percentEncoded: false)
        // A URI's path is percent-encoded, so a `?` or `#` in a file's name stays part of it.
        let encoded: String = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        try self.init(path: path, readOnlyURI: "file:\(encoded)?mode=ro", assetsPath: path + ".assets", url: url)
        connection.withLock { (connection: inout Connection) -> Void in connection.removeUnusedAssets(notedBefore: Date(timeIntervalSinceNow: -Assets.age)) }
        watch(path)
        if let server { open(server) }
    }

    /// Opens an empty database in memory.
    ///
    ///     let database: Database = try Database()
    ///
    /// Use it for previews and tests. Its contents last until the database and every context created with ``Context/init(_:)`` have
    /// been released.
    ///
    /// - Parameter server: The server to sync with when you call ``Context/sync()``, or nil if the database doesn't sync.
    /// - Throws: A ``DatabaseError`` if the database can't be opened.
    public convenience init(server: (any SyncableServer)? = nil) throws {
        // Shared under a name no other database has, through SQLite's `memdb`, which shares a database in memory
        // among the process's connections when its name begins with `/`: so a context attaches it as it attaches a
        // file, and reads it in the same queries as its drafts. It has no write-ahead log, so a read waits on a write.
        let id: String = UUID().uuidString
        let name: String = "/\(id)"
        // Its files are temporary, and go with it.
        try self.init(path: "file:\(name)?vfs=memdb", readOnlyURI: "file:\(name)?vfs=memdb&mode=ro", assetsPath: Self.temporaryPath + (Self.temporaryPath.hasSuffix("/") ? "" : "/") + id + ".assets")
        if let server { open(server) }
    }

    /// Makes the session `server` works with, and starts it in the background: ``Context/sync()`` waits for that, and tries again if it
    /// failed.
    private func open(_ server: any SyncableServer) {
        let session: Session = Session(self)
        remote.withLock { (remote: inout (server: any SyncableServer, session: Session)?) -> Void in remote = (server: server, session: session) }
        Task { () async -> Void in try? await session.start(server) }
    }

    /// Opens the database at `path`, a file's path or a `file:` URI, which a context attaches by `readOnlyURI`; a
    /// context's own drafts open at `":memory:"`, private to their connection, with no URI to attach them by.
    init(path: String, readOnlyURI: String, assetsPath: String? = nil, url: URL? = nil) throws {
        self.url = url
        self.readOnlyURI = readOnlyURI
        self.assetsPath = assetsPath
        var handle: OpaquePointer? = nil
        // URIs so a database in memory can be shared and a context can attach its container read-only; a plain path,
        // as every `init(at:)` passes, never begins with `file:`, so it opens as a path.
        let flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_EXRESCODE | SQLITE_OPEN_URI
        let code: Int32 = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK else {
            // SQLite usually returns a handle even on failure, holding the message; it must still be closed.
            let message: String = handle.map { (handle: OpaquePointer) -> String in String(cString: sqlite3_errmsg(handle)) } ?? String(cString: sqlite3_errstr(code))
            sqlite3_close(handle)
            throw DatabaseError(code: code, message: "\(message) (\(path))")
        }
        // A lock another connection holds is waited for rather than failed: a context's read of a container in memory
        // while a transaction writes it, or a write while another process writes the file. Set first, as switching a
        // new file to its write-ahead log takes a lock too, when the app and its extension open it at once.
        var tuned: Int32 = sqlite3_busy_timeout(handle, Self.busyTimeoutMilliseconds)
        // A file commits by appending to a write-ahead log, synced to disk only at checkpoints: still safe if the app
        // crashes, and readers no longer wait on the writer. Without it, each commit of SQLite's default rollback
        // journal waits on the disk several times. A database in memory keeps its own journal and ignores both.
        //
        // A transaction's changed pages wait in memory until they pass `cache_spill` pages, then go to the log. Apple's
        // SQLite waits for 20,000 pages, about 80 MB. At 500, a large save streams its rows to the file instead.
        //
        // SQLite does not wait where two connections switch a new file to its log at once, as an app and its extension that start together do.
        let deadline: ContinuousClock.Instant = .now + .milliseconds(Int(Self.busyTimeoutMilliseconds))
        while tuned == SQLITE_OK {
            tuned = sqlite3_exec(handle, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_spill=500", nil, nil, nil)
            guard tuned & 0xFF == SQLITE_BUSY, .now < deadline else { break }
            Thread.sleep(forTimeInterval: 0.005)
            tuned = SQLITE_OK
        }
        // The collations and functions predicates and sorts call, on every connection, so a context's own queries
        // find them too.
        if tuned == SQLITE_OK { tuned = PredicateSQL.register(on: handle) }
        guard tuned == SQLITE_OK else {
            let message: String = String(cString: sqlite3_errmsg(handle))
            sqlite3_close(handle)
            throw DatabaseError(code: tuned, message: "\(message) (\(path))")
        }
        var opened: Connection = Connection(handle: handle, assetsPath: assetsPath)
        // Drafts in memory have no indexes.
        if path != ":memory:" {
            opened.rebuildStaleIndexes()
            try? opened.startFollowing()
        }
        connection = Mutex(opened)
    }

    deinit {
        main.withLock { (main: inout Context?) -> Void in main?.isOutliving.store(true, ordering: .releasing) }
        watcher.withLock { (watcher: inout (any DispatchSourceProtocol)?) -> Void in watcher?.cancel() }
        connection.withLock { (connection: inout Connection) -> Void in connection.close() }
        if let assetsPath, readOnlyURI.hasSuffix("?vfs=memdb&mode=ro"), FileManager.default.fileExists(atPath: assetsPath) { try? FileManager.default.removeItem(atPath: assetsPath) }
    }

    // MARK: Telling the contexts

    /// Tells every context but the one that saved what a commit `changed`, on the main thread. Every transaction that changed a value does, a
    /// server's and another process's included. Commits before the main thread is free are told of together.
    func signal(_ changed: Changes, from saving: Context?) {
        for context: Context in listeners(to: saving) { context.hear(changed) }
    }

    /// Every context but the one that saves.
    private func listeners(to saving: Context?) -> [Context] {
        contexts.withLock { (contexts: inout [@Sendable () -> Context?]) -> [Context] in
            contexts.compactMap { (context: @Sendable () -> Context?) -> Context? in context() }
        }.filter { (context: Context) -> Bool in context !== saving }
    }

    /// Whether ``close()`` closed the connection, read without its lock, as a context checks it before every read
    /// and must never wait on a save.
    private let closed: Atomic<Bool> = Atomic(false)

    /// Whether the connection is open.
    var isOpen: Bool {
        !closed.load(ordering: .acquiring)
    }

    /// Closes the writer and invalidates associated contexts. Closing twice is harmless.
    /// Reads already in progress may finish. Contexts release their attached readers
    /// when destroyed. Use a new database and new contexts to reopen the file.
    ///
    /// Internal, as an app lets go of the database instead: contexts share it, and one that a view still reads would trap.
    func close() throws {
        try connection.withLock { (connection: inout Connection) throws -> Void in
            guard let open: OpaquePointer = connection.handle else { return }
            // SQLite refuses to close while statements are unfinalized, so they go first.
            for statement: OpaquePointer in connection.statements.values { sqlite3_finalize(statement) }
            connection.statements = [:]
            let code: Int32 = sqlite3_close(open)
            guard code == SQLITE_OK else {
                throw DatabaseError(code: code, message: String(cString: sqlite3_errmsg(open)))
            }
            connection.handle = nil
            watcher.withLock { (watcher: inout (any DispatchSourceProtocol)?) -> Void in watcher?.cancel() }
            closed.store(true, ordering: .releasing)
        }
    }
}

/// An error that affects the whole database, such as a full disk.
///
/// An error that affects a single value is a ``Database/Failure`` instead.
public struct DatabaseError: Error, CustomStringConvertible {
    /// The SQLite result code, extended where SQLite has a more specific one, such as `SQLITE_CANTOPEN` (14).
    let code: Int32
    /// A description of what went wrong.
    public let message: String

    public var description: String { "Database error \(code): \(message)" }
}

extension DatabaseError: LocalizedError {
    /// The error's ``message``, which `localizedDescription` returns.
    public var errorDescription: String? { message }
}

extension DatabaseError {
    /// The error SQLite reported on `handle`, with its message.
    init(code: Int32, handle: OpaquePointer) {
        self.init(code: code, message: String(cString: sqlite3_errmsg(handle)))
    }

    /// The error for a save that does not wait for the one under way.
    static let busy: DatabaseError = DatabaseError(code: SQLITE_BUSY, message: "Another save is under way.")
    /// The error for using a database after ``Database/close()``.
    static let closed: DatabaseError = DatabaseError(code: SQLITE_MISUSE, message: "The database is closed.")

    /// Thrown when a server or an app calls something it cannot, as `message` says.
    static func misuse(_ message: String) -> DatabaseError { DatabaseError(code: SQLITE_MISUSE, message: message) }
}

// MARK: - Transactions

extension Database {
    /// Runs `body` inside one SQLite transaction, in one hold of the lock: BEGIN before it and COMMIT
    /// after it. If `body` throws, or the commit fails, the transaction rolls back and the error is rethrown.
    ///
    /// Every operation on a ``Connection`` plays by the same rules, so a context's save and a
    /// server's batch of changes are all transactions alike:
    /// - An operation finishes, or throws having written nothing. Letting the error escape `body` rolls the whole
    ///   transaction back; catching it, as a sync might for one bad record, keeps the rest.
    /// - An operation throws only when it cannot do what it was asked: a database error, invalid input such as a
    ///   table name or text that is not JSON, or a write made here that would lose data, a ``Database/Failure``.
    /// - A fact from the server never throws for one row's sake. Downloads and confirmations store what they
    ///   were given and stamp any ``Database/Failure`` on its row, so one record cannot block the rest.
    ///
    /// A stamp written in a transaction that then rolls back is rolled back with it; the operation that wrote it writes
    /// it again.
    ///
    /// After a commit, and once the lock is free, the contexts hear what it changed: see ``signal(_:from:)``. One that saves names itself as
    /// `context`, as it tells its own readers.
    ///
    /// The transaction takes SQLite's write lock as it begins. Another process on the same file, such as an app extension, may hold it: then
    /// this waits for that save, for up to `timeout` milliseconds. With none it waits for no save of this process either, and throws
    /// ``DatabaseError/busy``. One that began by reading could not wait, as what it read would be old
    /// by then. The lock is held before a file of an `@Asset` property is copied, too, so that no launch of another process takes it for an
    /// unused one until the row that names it is saved.
    /// `R` is `Sendable` because `Mutex.withLock(_:)` sends its result out of the lock.
    func transaction<R: Sendable>(for context: Context? = nil, timeout: Int32 = busyTimeoutMilliseconds, _ body: (inout Connection) throws -> R) throws -> R {
        // One made meanwhile may have read what this changes, so it is told of anything.
        var unnamed: Changes = Changes()
        unnamed.insertAll()
        let isHeard: Bool = !listeners(to: context).isEmpty
        func run(_ connection: inout sending Connection) throws -> sending (R, Changes?) {
            guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
            // Other processes hear of it by the file.
            let isKept: Bool = connection.log.last != nil
            connection.written = isHeard || isKept ? Changes() : nil
            let writes: Int64 = sqlite3_total_changes64(handle)
            sqlite3_busy_timeout(handle, timeout)
            defer { sqlite3_busy_timeout(handle, Self.busyTimeoutMilliseconds) }
            try connection.run("BEGIN IMMEDIATE")
            do {
                let result: R = try body(&connection)
                // Also what changes nothing they show, such as a tag, or they would take anything to have changed.
                let saved: Int64? = if isKept, let written: Changes = connection.written, sqlite3_total_changes64(handle) != writes { try connection.keep(written) } else { nil }
                try connection.run("COMMIT")
                // One of another process may be between, still to be read.
                if let saved, saved - 1 == connection.log.last { connection.log.last = saved }
                buildWantedIndexes(&connection)
                return (result, connection.written)
            } catch {
                // A failed COMMIT leaves the transaction open, so it rolls back too.
                sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
                // A table created inside the transaction is gone again, but a statement compiled against it would be
                // kept and fail on its next step instead of creating the table. Rolling back is rare, so every kept
                // statement is dropped and compiled again on next use.
                for statement: OpaquePointer in connection.statements.values { sqlite3_finalize(statement) }
                connection.statements = [:]
                connection.stamped = [:]
                throw error
            }
        }
        func save(_: inout sending Void) throws -> sending (R, Changes?) { try connection.withLock(run) }
        guard let (result, written): (R, Changes?) = try timeout > 0 ? saving.withLock(save) : saving.withLockIfAvailable(save) else { throw DatabaseError.busy }
        if written?.isEmpty != true { signal(written ?? unnamed, from: context) }
        return result
    }
}
