#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Versioning

extension Data {
    /// The name of a file with these bytes: their checksum.
    var assetName: String { checksum(using: Digester(encoding: .bytes)).uuid.uuidString + ".asset" }
}

extension String {
    /// Whether this is an ``Foundation/Data/assetName``. Every asset read asks, and `UUID(uuidString:)` is slow on Linux.
    var isAssetName: Bool {
        guard utf8.count == 42, hasSuffix(".asset") else { return false }
        return utf8.prefix(36).enumerated().allSatisfy { (offset: Int, byte: UInt8) -> Bool in
            [8, 13, 18, 23].contains(offset) ? byte == UInt8(ascii: "-") : (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte)
        }
    }

    /// Whether this is what a value's JSON holds for a file: the folder of its row, then the file's name.
    var isAssetPath: Bool {
        guard utf8.count == 79 else { return false }
        let parts: [Substring] = split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && (parts[0] + ".asset").isAssetName && String(parts[1]).isAssetName
    }
}

extension URL {
    /// What a value's JSON holds for this file, or nil when it is not one of those kept in `directory`.
    func assetPath(in directory: URL) -> String? {
        let (text, folder): (String, String) = (absoluteString, directory.absoluteString)
        guard text.hasPrefix(folder) else { return nil }
        let path: String = String(text.dropFirst(folder.count))
        return path.isAssetPath ? path : nil
    }
}

extension Database {
    /// The `@Asset` properties of a type, and the folder their files are kept in, `Notes.sqlite.assets` beside `Notes.sqlite`.
    ///
    ///     Notes.sqlite.assets/
    ///         4F…/9C….asset        a file, in the folder of its row
    ///         .changes/4F… 9C….asset    a note that the row took or let go of that file
    ///
    /// The JSON holds a file's path in that folder, so the database can move. A row's folder is named for its type and id, and is the same on every
    /// device, and a file for its bytes. No two rows share a file, so whether one is still needed is a question for one row. A
    /// note says which: it is written before a save copies a file or lets go of one, and the first launch a day later asks the
    /// row, and removes the file if none of its versions names it. So a save that fails or never ends leaves nothing for good,
    /// and what an app still shows of an old version stays for that day.
    struct Assets: Sendable {
        let directory: URL
        /// The names of the properties, in the JSON.
        let properties: Set<String>

        /// How long a note is left alone.
        static let age: TimeInterval = 86_400

        /// Those of `schema`, nil when it has none or nothing is stored.
        /// - Throws: `DecodingError` for one that is not on the stored value itself, as a server keeps each beside the record.
        init?(_ schema: JSONSchema, directory: URL?) throws {
            /// How many are at any depth of `json`.
            func count(in json: JSONRepresentation) -> Int {
                switch json {
                case .object(let fields): fields.reduce(0) { $0 + ($1.key == "x-asset" ? 1 : 0) + count(in: $1.value) }
                case .array(let elements): elements.reduce(0) { $0 + count(in: $1) }
                default: 0
                }
            }
            var properties: Set<String> = []
            if case .object(let fields, _) = schema {
                for (name, value): (String, JSONSchema) in fields where value.annotations.contains(.keyword("asset")) { properties.insert(name) }
            }
            guard count(in: schema.json) == properties.count else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "An @Asset belongs on the stored value itself, not on a type nested in it."))
            }
            guard !properties.isEmpty, let directory else { return nil }
            self.directory = directory
            self.properties = properties
        }

        /// The folder of the row with `id` in `table`.
        static func folder(of id: Row.ID, in table: String) -> String {
            var digester: Digester = Digester()
            digester.combine(table)
            digester.combine(id.text)
            return digester.finalize().uuid.uuidString
        }

        /// `document` with what `transform` makes of the text each property has: other text, or nil for none.
        private func map(_ document: JSONRepresentation, _ transform: (_ property: String, _ text: String) throws -> String?) rethrows -> JSONRepresentation {
            guard case .object(let fields) = document else { return document }
            return .object(try fields.compactMap { (field: (key: String, value: JSONRepresentation)) throws -> (key: String, value: JSONRepresentation)? in
                guard properties.contains(field.key), case .string(let text) = field.value else { return field }
                return try transform(field.key, text).map { (text: String) -> (key: String, value: JSONRepresentation) in (key: field.key, value: .string(text)) }
            })
        }

        /// `document` with the URL of each file in place of its path, so that a merge can read it.
        func resolving(_ document: JSONRepresentation) -> JSONRepresentation {
            map(document) { (_: String, text: String) -> String in text.isAssetPath ? directory.appending(path: text).absoluteString : text }
        }

        /// `base` with a null for each property it lacks and both sides have, so that the first files of two devices merge as any others do, rather
        /// than one side's staying because there was nothing to change.
        func emptying(_ base: JSONRepresentation, where ours: JSONRepresentation, _ theirs: JSONRepresentation) -> JSONRepresentation {
            guard case .object(let fields) = base, case .object(let mine) = ours, case .object(let yours) = theirs else { return base }
            func has(_ name: String, in fields: [(key: String, value: JSONRepresentation)]) -> Bool {
                fields.contains { (field: (key: String, value: JSONRepresentation)) -> Bool in field.key == name }
            }
            return .object(fields + properties.filter { (name: String) -> Bool in !has(name, in: Array(fields)) && has(name, in: Array(mine)) && has(name, in: Array(yours)) }.map { (name: String) -> (key: String, value: JSONRepresentation) in (key: name, value: .null) })
        }

        /// `document`, an edit of the row with `id` in `table`, with each file copied into the row's folder and its path in place of its URL.
        ///
        /// What `kept`, the row's versions with its value last, names stays, even a file that has not arrived. Any other file that cannot be read
        /// is left out, for the one in the value, if any. It `isMissing`, unless the edit has it from `base`, the version it was made from,
        /// and the row has moved on since.
        /// - Throws: An error copying a file, such as a full disk.
        func adopting(_ document: JSONRepresentation, of id: Row.ID, in table: String, keeping kept: [JSONRepresentation], from base: JSONRepresentation? = nil) throws -> (document: JSONRepresentation, isMissing: Bool) {
            func text(of property: String, in version: JSONRepresentation) -> String? {
                guard case .object(let fields) = version, case .string(let text)? = fields.first(where: { $0.key == property })?.value else { return nil }
                return text
            }
            var isMissing: Bool = false
            let adopted: JSONRepresentation = try map(document) { (property: String, found: String) throws -> String? in
                let path: String = URL(string: found)?.assetPath(in: directory) ?? found
                if kept.contains(where: { (version: JSONRepresentation) -> Bool in text(of: property, in: version) == path }) { return path }
                let file: URL? = path.isAssetPath ? directory.appending(path: path) : URL(string: path)
                if let path: String = try file.flatMap({ (file: URL) throws -> String? in try copy(file, for: id, in: table) }) { return path }
                if kept.isEmpty || base.flatMap({ (base: JSONRepresentation) -> String? in text(of: property, in: base) }) != path { isMissing = true }
                return kept.last.flatMap { (value: JSONRepresentation) -> String? in text(of: property, in: value) }
            }
            return (document: adopted, isMissing: isMissing)
        }

        /// Copies `file` into the folder of the row with `id` in `table`, unless the same bytes are there, and returns its path, or nil when there
        /// is no such file to read.
        ///
        /// The copy is what is named, as the app may still change its own, and it moves into place once whole.
        private func copy(_ file: URL, for id: Row.ID, in table: String) throws -> String? {
            let manager: FileManager = FileManager.default
            let file: URL = file.resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            guard file.isFileURL, manager.fileExists(atPath: file.path(percentEncoded: false), isDirectory: &isDirectory), !isDirectory.boolValue,
                  manager.isReadableFile(atPath: file.path(percentEncoded: false)) else { return nil }
            let folder: String = Self.folder(of: id, in: table)
            // Already the row's own.
            if let path: String = file.assetPath(in: directory), path.hasPrefix(folder) { return path }
            let changes: URL = directory.appending(path: ".changes", directoryHint: .isDirectory)
            try manager.createDirectory(at: changes, withIntermediateDirectories: true)
            let copied: URL = changes.appending(path: UUID().uuidString)
            defer { try? manager.removeItem(at: copied) }
            do { try manager.copyItem(at: file, to: copied) } catch {
                // Removed since it was found.
                guard manager.fileExists(atPath: file.path(percentEncoded: false)) else { return nil }
                throw error
            }
            let path: String = folder + "/" + (try Data(contentsOf: copied, options: .alwaysMapped)).assetName
            let place: URL = directory.appending(path: path)
            guard !manager.fileExists(atPath: place.path(percentEncoded: false)) else { return path }
            try Self.note(path, of: id, in: table, at: directory)
            try manager.createDirectory(at: directory.appending(path: folder, directoryHint: .isDirectory), withIntermediateDirectories: true)
            do { try manager.moveItem(at: copied, to: place) } catch {
                // Another reader made the same merge meanwhile.
                guard manager.fileExists(atPath: place.path(percentEncoded: false)) else { throw error }
            }
            return path
        }

        /// Notes that the row with `id` in `table` took or let go of the file at `path`, for a later launch to ask it.
        static func note(_ path: String, of id: Row.ID, in table: String, at directory: URL) throws {
            let changes: URL = directory.appending(path: ".changes", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: changes, withIntermediateDirectories: true)
            let row: JSONRepresentation = .array([.string(table), id])
            try Data(row.description.utf8).write(to: changes.appending(path: path.replacingOccurrences(of: "/", with: " ")), options: .atomic)
        }
    }
}

extension Database.Row {
    /// The paths of the files any version of this row names, read without its type, which may not be known.
    var assetPaths: Set<String> {
        var paths: Set<String> = []
        for version: Data in [ours, theirs, base, upload?.sent].compactMap({ $0 }) where version.range(of: Data(".asset".utf8)) != nil {
            guard case .object(let fields)? = try? JSONBDecoder().decode(JSONRepresentation.self, from: version) else { continue }
            for (_, value): (String, JSONRepresentation) in fields {
                if case .string(let text) = value, text.isAssetPath { paths.insert(text) }
            }
        }
        return paths
    }
}

extension Database.Connection {
    /// Takes the database's write lock for the rest of the transaction, before a file is copied, so that no launch of another process looks for unused
    /// ones until the row that names it is saved.
    mutating func lockForWriting() throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        guard sqlite3_txn_state(handle, "main") != SQLITE_TXN_WRITE else { return }
        // The one write that needs no table: the version already there.
        let code: Int32 = sqlite3_exec(handle, "PRAGMA main.user_version = \(Database.collationVersion)", nil, nil, nil)
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
    }

    /// Notes each file that `stored` names and `written`, about to take its place in `table`, does not. Nothing for a type known to have none.
    func noteAssets(of stored: Database.Row?, replacedBy written: Database.Row?, in table: String, using schema: Database.Schema?) throws(DatabaseError) {
        guard let stored, let assetsDirectory, schema == nil || schema?.assets != nil else { return }
        let paths: Set<String> = stored.assetPaths
        guard !paths.isEmpty else { return }
        do {
            for path: String in paths.subtracting(written?.assetPaths ?? []) { try Database.Assets.note(path, of: stored.id, in: table, at: assetsDirectory) }
        } catch {
            throw DatabaseError(code: SQLITE_IOERR, message: "The files of a \(table) could not be changed: \(error)")
        }
    }

    /// Removes each file noted before `date` that no version of its row names, and copies no save finished.
    ///
    /// It looks at the rows the notes name, and at no other. While another process saves it does nothing, and the next launch does it.
    mutating func removeUnusedAssets(notedBefore date: Date) {
        guard let handle, let assetsDirectory else { return }
        let manager: FileManager = FileManager.default
        let changes: URL = assetsDirectory.appending(path: ".changes", directoryHint: .isDirectory)
        guard let names: [String] = try? manager.contentsOfDirectory(atPath: changes.path(percentEncoded: false)), !names.isEmpty else { return }
        func isDue(_ file: URL) -> Bool {
            ((try? manager.attributesOfItem(atPath: file.path(percentEncoded: false)))?[.modificationDate] as? Date).map { (noted: Date) -> Bool in noted < date } ?? false
        }
        let due: [URL] = names.map { (name: String) -> URL in changes.appending(path: name) }.filter(isDue)
        guard !due.isEmpty, sqlite3_busy_timeout(handle, 0) == SQLITE_OK else { return }
        defer { sqlite3_busy_timeout(handle, Database.busyTimeoutMilliseconds) }
        guard sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return }
        defer { sqlite3_exec(handle, "ROLLBACK", nil, nil, nil) }
        // Asked again, as a save may have noted it anew before the lock was taken.
        for note: URL in due where isDue(note) {
            let path: String = note.lastPathComponent.replacingOccurrences(of: " ", with: "/")
            if path.isAssetPath {
                // One that cannot be read, or whose row cannot, is left for another launch.
                guard let data: Data = try? Data(contentsOf: note), case .array(let row)? = try? JSONRepresentation(parsing: String(decoding: data, as: UTF8.self)),
                      row.count == 2, case .string(let table) = row[0] else { continue }
                do {
                    if try fetch(id: row[1], in: table)?.assetPaths.contains(path) != true {
                        let file: URL = assetsDirectory.appending(path: path)
                        try? manager.removeItem(at: file)
                        let folder: String = file.deletingLastPathComponent().path(percentEncoded: false)
                        if try manager.contentsOfDirectory(atPath: folder).isEmpty { try manager.removeItem(atPath: folder) }
                    }
                } catch is DatabaseError { continue } catch {}
            }
            try? manager.removeItem(at: note)
        }
    }
}
