#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Dispatch
import Foundation
import Synchronization

// Other processes that save to the same file, such as an app extension. The first save of one is found to have changed anything. From then on
// the file keeps what each save changed, in `_changes`, so the next is told of exactly. A file only one process saves to has no such table.

extension Database {
    /// Tells every context what other processes saved since the last time, or does nothing when they saved nothing. It runs on
    /// any thread, waiting for a save under way in this process.
    ///
    ///     database.followOthers()
    func followOthers() {
        // One that cannot be read now, as while a file is locked, is found with the next.
        guard let changed: Changes = try? connection.withLock({ (connection: inout Connection) throws -> Changes? in try connection.savedByOthers() }), !changed.isEmpty else { return }
        signal(changed, from: nil)
    }

    /// Follows every write to the file from now on, by ``followOthers()``: each goes to its write-ahead log, whichever process makes it. This
    /// process's own are among them, and end there at once.
    func watch(_ path: String) {
        #if canImport(Darwin)
        // SQLite keeps the log for as long as a connection is open, as this database's is.
        let file: Int32 = Darwin.open(path + "-wal", O_EVTONLY)
        guard file >= 0 else { return }
        let queue: DispatchQueue = DispatchQueue(label: "Database.followOthers", qos: .userInitiated)
        let source: any DispatchSourceFileSystemObject = DispatchSource.makeFileSystemObjectSource(fileDescriptor: file, eventMask: [.write, .extend], queue: queue)
        // SQLite writes to the log a moment before it lets others see the save, so the last write is looked at once more.
        let last: any DispatchSourceTimer = DispatchSource.makeTimerSource(queue: queue)
        last.setEventHandler { [weak self] in self?.followOthers() }
        last.schedule(deadline: .distantFuture)
        last.activate()
        source.setEventHandler { [weak self] in
            self?.followOthers()
            last.schedule(deadline: .now() + .milliseconds(100), leeway: .milliseconds(20))
        }
        source.setCancelHandler {
            last.cancel()
            Darwin.close(file)
        }
        source.activate()
        watcher.withLock { (watcher: inout (any DispatchSourceProtocol)?) -> Void in watcher = source }
        #endif
    }
}

extension Database.Connection {
    /// The most saves the file remembers. A process that missed more, such as an app suspended meanwhile, takes anything to have changed.
    private static var savesKept: Int64 { 100 }

    /// Takes the file as it is now for known, as nothing was read from it yet.
    mutating func startFollowing() throws {
        log.version = try dataVersion(of: "main")
        log.last = try lastSave()
    }

    /// The number of the last save the file remembers, 0 for none yet, or nil when it does not keep them.
    private mutating func lastSave() throws -> Int64? {
        guard let statement: OpaquePointer = try statement(ifTablesExist: #"SELECT max(id) FROM main."_changes""#) else { return nil }
        defer { sqlite3_reset(statement) }
        try step(statement)
        return sqlite3_column_int64(statement, 0)
    }

    /// What other processes changed in the file since this last looked, or nil when they saved nothing.
    ///
    /// A save the file does not name, as before it keeps what each changed, may have changed anything.
    mutating func savedByOthers() throws -> Database.Changes? {
        // Most looks are at this process's own saves.
        guard try dataVersion(of: "main") != log.version else { return nil }
        // One read, so that no save comes between what tells of one and what it changed.
        let changed: Database.Changes? = try snapshot { (connection: inout Database.Connection) throws -> Database.Changes? in
            let version: Int64 = try connection.dataVersion(of: "main")
            var changed: Database.Changes = Database.Changes()
            var isNamed: Bool = false
            if let last: Int64 = connection.log.last, let statement: OpaquePointer = try connection.statement(ifTablesExist: #"SELECT id, writer, changed FROM main."_changes" WHERE id > ?1 ORDER BY id"#) {
                defer { sqlite3_reset(statement) }
                try connection.check(sqlite3_bind_int64(statement, 1, last))
                while try connection.step(statement) {
                    let id: Int64 = sqlite3_column_int64(statement, 0)
                    // Some are forgotten already.
                    if connection.log.last == last, id != last + 1 { changed.insertAll() }
                    connection.log.last = id
                    guard sqlite3_column_int64(statement, 1) != connection.log.writer else { continue }
                    isNamed = true
                    if let saved: Database.Changes = Self.blob(statement, 2).flatMap({ (saved: Data) -> Database.Changes? in try? JSONBDecoder().decode(Database.Changes.self, from: saved) }) { changed.insert(saved) } else { changed.insertAll() }
                }
            }
            if !isNamed { changed.insertAll() }
            // Rows another process wrote may not be checked against their type.
            connection.stamped = [:]
            connection.log.version = version
            return changed
        }
        // Should that fail, the next save of another process tries again, and what this one changed is told all the same.
        if changed != nil, log.last == nil { try? keepSaves() }
        return changed
    }

    /// Has the file keep what each save changes, from the next one on, in this process and in others once they see this. Where another
    /// process had it do so before, the saves made here since are not among them, so one that stands for anything is.
    private mutating func keepSaves() throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        // Another process may be saving. This waits for the next save then, rather than hold up one here.
        sqlite3_busy_timeout(handle, 0)
        defer { sqlite3_busy_timeout(handle, Database.busyTimeoutMilliseconds) }
        guard let last: Int64 = try lastSave() else {
            if sqlite3_exec(handle, #"CREATE TABLE main."_changes" (id INTEGER PRIMARY KEY, writer INTEGER NOT NULL, changed BLOB NOT NULL) STRICT"#, nil, nil, nil) == SQLITE_OK { log.last = 0 }
            return
        }
        var unnamed: Database.Changes = Database.Changes()
        unnamed.insertAll()
        let own: Int64 = try keep(unnamed)
        log.last = own == last + 1 ? own : last
    }

    /// Writes what the transaction under way `changed`, for other processes, and returns the number of this save.
    mutating func keep(_ changed: Database.Changes) throws -> Int64 {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let insert: OpaquePointer = try statement(#"INSERT INTO main."_changes" (writer, changed) VALUES (?1, ?2)"#)
        defer { sqlite3_reset(insert); sqlite3_clear_bindings(insert) }
        try check(sqlite3_bind_int64(insert, 1, log.writer))
        try bind(JSONBEncoder().encode(changed), to: insert, at: 2)
        try step(insert)
        let id: Int64 = sqlite3_last_insert_rowid(handle)
        let forget: OpaquePointer = try statement(#"DELETE FROM main."_changes" WHERE id <= ?1"#)
        defer { sqlite3_reset(forget) }
        try check(sqlite3_bind_int64(forget, 1, id - Self.savesKept))
        try step(forget)
        return id
    }
}
