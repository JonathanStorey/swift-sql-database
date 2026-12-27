#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Dispatch
public import Foundation
import Synchronization
import Versioning

/// A store of `Codable` values, in a file or in memory.
///
/// Read and change its values through a ``Context``, such as ``mainContext``. It is safe to use from any thread, and
/// closes when ``close()`` is called or the database is deinitialized.
///
///     let database: Database = try Database(at: URL.documentsDirectory.appending(path: "Store.db"))
///     let scratch: Database = try Database()   // in memory
public final class Database: Sendable {
    static let busyTimeoutMilliseconds: Int32 = 5_000
    /// The most statements a connection keeps before a list fetch compiles a new one: see
    /// ``Connection/statement(listing:)``.
    static let statementLimit: Int = 256

    /// An open SQLite connection, nil once closed, and the statements compiled on it, keyed by their SQL. A context's holds what
    /// the context learned of its types too.
    ///
    /// One connection serves one caller at a time; the lock serializes callers, so SQLite's own locking is turned off
    /// (`SQLITE_OPEN_NOMUTEX`). Statements are compiled once and kept under the same lock. A table's shape does not
    /// change, so a kept statement stays valid; if a schema does change, SQLite recompiles it on its next step.
    ///
    /// Reached only through the database's lock, which hands it out `inout` to the database's own functions. Its
    /// methods compile and keep statements, so they are `mutating`.
    struct Connection {
        var handle: OpaquePointer?
        /// Where the files of `@Asset` properties are kept, as text until a type has one: see ``Database/Assets``.
        var assetsPath: String?
        var assetsDirectory: URL? { assetsPath.map { (path: String) -> URL in URL(filePath: path, directoryHint: .isDirectory) } }
        /// For a table whose type is not known, which may have files too: that folder, with no properties. Made once, as building a URL
        /// costs more than the rest of a small save's work for files.
        lazy var assets: Assets? = assetsDirectory.map { (directory: URL) -> Assets in Assets(directory: directory, properties: [:]) }
        var isDrafts: Bool = false
        var statements: [String: OpaquePointer] = [:]
        /// On a context's drafts, every type the context has used, and each type those refer to, by name. The one place types are
        /// known: the database's own connection never holds any.
        var types: [String: Schema] = [:]
        /// The tables written since this was last emptied. On a database's own connection, the tables the transaction
        /// under way wrote, which the main context is told of when it commits. On a context's drafts, the tables holding
        /// drafts, emptied when the drafts are cleared, so saving and listing read no table that holds none.
        var changed: Set<String> = []
        /// On a context's drafts, in what order the app changed values since it first deleted one, emptied with the drafts.
        var history: Database.History = Database.History()
        /// On a context's drafts, the tables whose rows waiting to merge in the container are settled for a list
        /// fetch, in `temp."<table>.settled"`.
        var settled: Set<String> = []
        /// On a context's drafts, the container's `data_version` when each table's rows were last settled, so a list
        /// fetch settles again only after the container commits.
        var checked: [String: Int64] = [:]
        /// On a context's drafts, the names of the indexes fetches built on each table of the container, read once after it commits:
        /// see ``builtIndexes(on:)``.
        var built: [String: [String]] = [:]
        /// On a context's drafts, the queries that named a table the container had not made yet, at that `schema_version` of
        /// its file: see ``statement(ifTablesExist:)``.
        var missing: (version: Int64, queries: Set<String>) = (version: 0, queries: [])

        /// Finalizes every kept statement and closes the connection, which is then closed for good.
        mutating func close() {
            for statement: OpaquePointer in statements.values { sqlite3_finalize(statement) }
            sqlite3_close_v2(handle)
            self = Connection(handle: nil)
        }
    }

    /// The connection and its statements. Every statement runs while holding it.
    let connection: Mutex<Connection>
    /// Whether something was saved that the main context has not merged yet: see ``signal()``.
    private let isUnseen: Atomic<Bool> = Atomic(false)
    /// The indexes list fetches asked for in this launch, and the ones the next commit builds: see ``index(_:on:)``.
    let indexes: Mutex<IndexRequests> = Mutex((asked: [:], wanted: [:]))
    /// The main context, created the first time it is asked for.
    let main: Mutex<Context?> = Mutex(nil)
    /// The server this syncs with, if any, and what it works with.
    let remote: Mutex<(server: any SyncableServer, session: Session)?> = Mutex(nil)
    /// The URI a context attaches this database by, read-only: its file's, or its shared database in memory's.
    let readOnlyURI: String
    /// Where the files of `@Asset` properties are kept, or nil for a context's drafts: see ``Assets``.
    let assetsPath: String?
    var assetsDirectory: URL? { assetsPath.map { (path: String) -> URL in URL(filePath: path, directoryHint: .isDirectory) } }
    /// Where a database in memory keeps its files, found once, as opening one takes little more than finding it.
    private static let temporaryPath: String = URL.temporaryDirectory.path(percentEncoded: false)

    /// Opens the database file at `url`, creating it if it does not exist, to sync with `server`, if any, by ``Context/sync()``.
    ///
    /// Opened with another server than the last, by its ``SyncableServer/name``, it keeps its values and syncs them all with
    /// the new one. Opened with none, it remembers the last.
    public convenience init(at url: URL, server: (any SyncableServer)? = nil) throws {
        let path: String = url.path(percentEncoded: false)
        // A URI's path is percent-encoded, so a `?` or `#` in a file's name stays part of it.
        let encoded: String = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        try self.init(path: path, readOnlyURI: "file:\(encoded)?mode=ro", assetsPath: path + ".assets")
        connection.withLock { (connection: inout Connection) -> Void in connection.removeUnusedAssets(notedBefore: Date(timeIntervalSinceNow: -Assets.age)) }
        if let server { open(server) }
    }

    /// Opens an empty database in memory, which lasts until it and every context made for it are gone.
    ///
    /// Unlike a file's, its contexts wait to read while another saves. It syncs with `server`, if any, by ``Context/sync()``.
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
    init(path: String, readOnlyURI: String, assetsPath: String? = nil) throws {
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
        // SQLite waits for 20,000 pages, about 80 MB, so a save of a large download held 86 MB more than the same save
        // on Linux, where SQLite's default spills past its 2 MB cache, about 500 pages. Both now spill there: a save
        // streams its rows to the file, at a cost on Apple platforms of under 10% in time.
        if tuned == SQLITE_OK { tuned = sqlite3_exec(handle, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_spill=500", nil, nil, nil) }
        // The collations and functions predicates and sorts call, on every connection, so a context's own queries
        // find them too.
        if tuned == SQLITE_OK { tuned = PredicateSQL.register(on: handle) }
        // An index on text keeps rows in the order its collation gave when it was built: Swift's own `String` order,
        // Foundation's lexical one, which an OS update can change, as a new Unicode version changes how some text
        // normalizes, and on Apple platforms the localized ones, which also change with the user's locale. The index
        // would then hand back pages in the old order. So the file keeps the version its indexes were built under, and
        // an open under another rebuilds every index on those collations. A file in use by another process may refuse,
        // and then the next open tries again. Drafts in memory have no indexes.
        if tuned == SQLITE_OK, path != ":memory:" {
            var statement: OpaquePointer? = nil
            var built: Int32 = 0
            if sqlite3_prepare_v2(handle, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW {
                built = sqlite3_column_int(statement, 0)
            }
            sqlite3_finalize(statement)
            if built != Database.collationVersion {
                #if canImport(Darwin)
                let collations: String = "REINDEX SWIFT; REINDEX LEXICAL; REINDEX LOCALIZED; REINDEX LOCALIZED_STANDARD"
                #else
                let collations: String = "REINDEX SWIFT; REINDEX LEXICAL"
                #endif
                sqlite3_exec(handle, "\(collations); PRAGMA user_version = \(Database.collationVersion)", nil, nil, nil)
            }
        }
        guard tuned == SQLITE_OK else {
            let message: String = String(cString: sqlite3_errmsg(handle))
            sqlite3_close(handle)
            throw DatabaseError(code: tuned, message: "\(message) (\(path))")
        }
        connection = Mutex(Connection(handle: handle, assetsPath: assetsPath))
    }

    /// The version of the order the text collations give, which ``init(path:readOnlyURI:)`` keeps in a file's
    /// `user_version`: a 32-bit FNV-1a hash of the operating system's version, which names its build, so every update
    /// counts as a change, of this library's own collation code, numbered before it, and on Apple platforms of the
    /// locale the localized collations follow, as the process launched with it.
    ///
    /// A locale changed while the app runs leaves localized indexes in the old order until the next open. iOS ends
    /// apps when the language changes, and such an index only orders a page: no filter reads through it.
    static let collationVersion: Int32 = {
        var hash: UInt32 = 2_166_136_261
        #if canImport(Darwin)
        let locale: String = " \(Locale.current.identifier) \(Locale.current.collation.identifier)"
        #else
        let locale: String = ""
        #endif
        for byte: UInt8 in "2 \(ProcessInfo.processInfo.operatingSystemVersionString)\(locale)".utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        // Never 0, a new file's own `user_version`, so a new file is stamped as it opens.
        return Int32(bitPattern: hash == 0 ? 1 : hash)
    }()

    deinit {
        connection.withLock { (connection: inout Connection) -> Void in connection.close() }
        if let assetsPath, readOnlyURI.hasSuffix("?vfs=memdb&mode=ro"), FileManager.default.fileExists(atPath: assetsPath) { try? FileManager.default.removeItem(atPath: assetsPath) }
    }

    // MARK: Telling the main context

    /// Tells the main context, on the main thread, that the database was written. Every transaction that wrote a row does, a
    /// server's included. Commits before the main thread is free are told of once.
    ///
    /// It says nothing of what was written: the context reads the row of each draft it holds again, and its observers fetch.
    func signal() {
        // One not made yet has no drafts to merge, and no one to tell.
        guard main.withLock({ (main: inout Context?) -> Bool in main != nil }), !isUnseen.exchange(true, ordering: .acquiringAndReleasing) else { return }
        // On the next turn of the main thread, so no draft changes between two lines of the code that edits it.
        DispatchQueue.main.async { [weak self] in self?.update() }
    }

    /// Merges what was saved into the main context's drafts and tells its observers, unless that was done since the last
    /// ``signal()``. On the main thread, holding no lock.
    func update() {
        guard isUnseen.exchange(false, ordering: .acquiringAndReleasing) else { return }
        main.withLock { (main: inout Context?) -> Context? in main }?.update()
    }

    /// Whether ``close()`` closed the connection, read without its lock, as a context checks it before every read
    /// and must never wait on a save.
    private let closed: Atomic<Bool> = Atomic(false)

    /// Whether the connection is open.
    public var isOpen: Bool {
        !closed.load(ordering: .acquiring)
    }

    /// Closes the writer and invalidates associated contexts. Closing twice is harmless.
    /// Reads already in progress may finish. Contexts release their attached readers
    /// when destroyed. Use a new database and new contexts to reopen the file.
    public func close() throws {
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
            closed.store(true, ordering: .releasing)
        }
    }
}

/// An error of the database itself, such as a full disk, or a fetch it cannot run exactly as Swift would.
public struct DatabaseError: Error, CustomStringConvertible {
    /// The SQLite result code, extended where SQLite has a more specific one, such as `SQLITE_CANTOPEN` (14).
    let code: Int32
    /// What went wrong, for a developer to read.
    public let message: String

    public var description: String { "Database error \(code): \(message)" }
}
