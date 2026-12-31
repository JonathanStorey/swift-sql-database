#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Versioning

extension Data {
    /// The name of a file with these bytes: their checksum, and the `extension` of the file they came from, if any.
    ///
    ///     9C….asset        9C….asset.jpg
    func assetName(extension: String = "") -> String {
        checksum(using: Digester(encoding: .bytes)).uuid.uuidString + ".asset" + (`extension`.isEmpty ? "" : "." + `extension`)
    }
}

extension StringProtocol {
    /// Whether this is an ``Foundation/Data/assetName(extension:)``. Every asset read asks, and `UUID(uuidString:)` is slow on Linux.
    var isAssetName: Bool {
        let bytes: Substring.UTF8View = Substring(self).utf8
        let (checksum, rest): (Substring.UTF8View, Substring.UTF8View) = (bytes.prefix(36), bytes.dropFirst(36))
        guard rest.starts(with: ".asset".utf8), checksum.enumerated().allSatisfy({ (offset: Int, byte: UInt8) -> Bool in
            [8, 13, 18, 23].contains(offset) ? byte == UInt8(ascii: "-") : (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte)
        }) else { return false }
        let ending: Substring.UTF8View = rest.dropFirst(6)
        return ending.isEmpty || ending.first == UInt8(ascii: ".") && Substring(ending.dropFirst()).isAssetExtension
    }

    /// Whether this is an extension a kept file can have: plain letters and digits, so that no name leads elsewhere.
    var isAssetExtension: Bool {
        (1...16).contains(utf8.count) && utf8.allSatisfy { (byte: UInt8) -> Bool in (0x30...0x39).contains(byte) || (0x61...0x7A).contains(byte) }
    }

    /// Whether this is what a value's JSON holds for a file: the folder of its row, then the file's name.
    var isAssetPath: Bool {
        let parts: [SubSequence] = split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts[0].utf8.count == 36 && (parts[0] + ".asset").isAssetName && parts[1].isAssetName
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

    /// The extension the kept file of this one has, in lowercase, or nil when it has none to keep. The `asset` of a kept file is none.
    var assetExtension: String? {
        let text: String = pathExtension.lowercased()
        return text.isAssetExtension && text != "asset" ? text : nil
    }
}

extension Database {
    /// The `@Asset` properties of a type, and the folder their files are kept in, `Notes.sqlite.assets` beside `Notes.sqlite`.
    ///
    ///     Notes.sqlite.assets/
    ///         4F…/9C….asset.jpg             a file, in the folder of its row
    ///         .changes/4F… 9C….asset.jpg    a note that the row took or let go of that file
    ///
    /// The JSON holds a file's path in that folder, so the database can move. A row's folder is named for its type and id, and is the same on every
    /// device, and a file for its bytes. No two rows share a file, so whether one is still needed is a question for one row. A
    /// note says which: it is written before a save copies a file or lets go of one, and the first launch a day later asks the
    /// row, and removes the file if none of its versions names it. So a save that fails or never ends leaves nothing for good,
    /// and what an app still shows of an old version stays for that day.
    struct Assets {
        let directory: URL
        /// The names of the properties, in the JSON, and whether the content of each merges.
        let properties: [String: Bool]

        /// How long a note is left alone.
        static let age: TimeInterval = 86_400

        init(directory: URL, properties: [String: Bool]) {
            self.directory = directory
            self.properties = properties
        }

        /// The files of the type of `schema`, in `directory`, nil when it has none or nothing is stored.
        init?(of schema: Schema, in directory: URL?) {
            guard !schema.assets.isEmpty, let directory else { return nil }
            self.init(directory: directory, properties: schema.assets)
        }

        /// The `@Asset` properties `schema` tells of, and whether the content of each merges.
        /// - Throws: `DecodingError` for one that is not on the stored value itself, as a server keeps each beside the record.
        static func properties(of schema: JSONSchema) throws -> [String: Bool] {
            /// How many are at any depth of `schema`.
            func count(in schema: JSONSchema) -> Int {
                switch schema {
                case .annotated(let schema, let annotations): count(in: schema) + (annotations.contains(.keyword("asset")) ? 1 : 0)
                case .optional(let schema), .array(let schema), .set(let schema): count(in: schema)
                case .dictionary(let values, let keys), .keyValuePairs(let values, let keys): count(in: values) + count(in: keys)
                case .tuple(let elements): elements.reduce(0) { $0 + count(in: $1) }
                case .object(let fields, _): fields.reduce(0) { $0 + count(in: $1.value) }
                default: 0
                }
            }
            let all: Int = count(in: schema)
            guard all > 0 else { return [:] }
            var properties: [String: Bool] = [:]
            if case .object(let fields, _) = schema {
                for (name, value): (String, JSONSchema) in fields {
                    // Equal whatever its values, so this finds either.
                    guard let index: Set<JSONAnnotation>.Index = value.annotations.firstIndex(of: .keyword("asset")), case .keyword(_, let values) = value.annotations[index] else { continue }
                    properties[name] = values.contains("mergeable")
                }
            }
            guard all == properties.count else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "An @Asset belongs on the stored value itself, not on a type nested in it."))
            }
            return properties
        }

        /// The folder of the row with `id` in `table`.
        static func folder(of id: Row.ID, in table: String) -> String {
            var digester: Digester = Digester()
            digester.combine(table)
            digester.combine(id)
            return digester.finalize().uuid.uuidString
        }

        /// `document` with what `transform` makes of the text each property has: other text, or nil for none.
        private func map(_ document: JSONRepresentation, _ transform: (_ property: String, _ text: String) throws -> String?) rethrows -> JSONRepresentation {
            guard case .object(let fields) = document else { return document }
            return .object(try fields.compactMap { (field: (key: String, value: JSONRepresentation)) throws -> (key: String, value: JSONRepresentation)? in
                guard properties[field.key] != nil, case .string(let text) = field.value else { return field }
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
            return .object(fields + properties.keys.filter { (name: String) -> Bool in !has(name, in: Array(fields)) && has(name, in: Array(mine)) && has(name, in: Array(yours)) }.map { (name: String) -> (key: String, value: JSONRepresentation) in (key: name, value: .null) })
        }

        /// `document`, an edit of the row with `id` in `table`, with each file copied into the row's folder and its path in place of its URL.
        ///
        /// What `kept`, the row's versions with its value last, names stays, even a file that has not arrived. Any other file that cannot be read
        /// is left out, for the one in the value, if any. It `isMissing`, unless the edit has it from `base`, the version it was made from,
        /// and the row has moved on since.
        ///
        /// A file keeps its extension. One that `isReceived` has that of the name the server's version, the last of `kept`, gives it, as a
        /// download is often a temporary file without any.
        /// - Throws: An error copying a file, such as a full disk.
        func adopting(_ document: JSONRepresentation, of id: Row.ID, in table: String, keeping kept: [JSONRepresentation], from base: JSONRepresentation? = nil, isReceived: Bool = false) throws -> (document: JSONRepresentation, isMissing: Bool) {
            func text(of property: String, in version: JSONRepresentation) -> String? {
                guard case .object(let fields) = version, case .string(let text)? = fields.first(where: { $0.key == property })?.value else { return nil }
                return text
            }
            var isMissing: Bool = false
            let adopted: JSONRepresentation = try map(document) { (property: String, found: String) throws -> String? in
                let path: String = URL(string: found)?.assetPath(in: directory) ?? found
                if kept.contains(where: { (version: JSONRepresentation) -> Bool in text(of: property, in: version) == path }) { return path }
                let file: URL? = path.isAssetPath ? directory.appending(path: path) : URL(string: path)
                let name: String? = isReceived ? kept.last.flatMap { (version: JSONRepresentation) -> String? in text(of: property, in: version) } : nil
                let named: URL? = name.flatMap { (name: String) -> URL? in name.isAssetPath ? directory.appending(path: name) : nil } ?? file
                if let path: String = try file.flatMap({ (file: URL) throws -> String? in try copy(file, extension: named?.assetExtension, for: id, in: table) }) { return path }
                if kept.isEmpty || base.flatMap({ (base: JSONRepresentation) -> String? in text(of: property, in: base) }) != path { isMissing = true }
                return kept.last.flatMap { (value: JSONRepresentation) -> String? in text(of: property, in: value) }
            }
            return (document: adopted, isMissing: isMissing)
        }

        /// The properties whose content both sides changed since `base`, and must merge, but whose file on the side of `theirs` is not here yet.
        func awaited(_ ours: Data, _ theirs: Data, from base: Data?) -> Set<String> {
            guard properties.values.contains(true) else { return [] }
            let yours: [String: String] = Row.assetPaths(in: theirs)
            guard yours.contains(where: { (name: String, path: String) -> Bool in properties[name] == true && !contains(path) }) else { return [] }
            let original: [String: String] = base.map(Row.assetPaths(in:)) ?? [:]
            guard case .object(let fields)? = try? JSONBDecoder().decode(JSONRepresentation.self, from: ours) else { return [] }
            return Set(fields.compactMap { (field: (key: String, value: JSONRepresentation)) -> String? in
                // One this side never had, or let go of, has nothing to merge. A draft's is still the app's own file.
                guard properties[field.key] == true, case .string(let file) = field.value, let path: String = yours[field.key] else { return nil }
                let mine: String = URL(string: file)?.assetPath(in: directory) ?? file
                return path != original[field.key] && mine != original[field.key] && mine != path && !contains(path) ? field.key : nil
            })
        }

        /// Whether the file at `path` is here.
        private func contains(_ path: String) -> Bool {
            FileManager.default.fileExists(atPath: directory.appending(path: path).path(percentEncoded: false))
        }

        /// Copies `file` into the folder of the row with `id` in `table`, with `extension`, unless the same bytes are there, and returns its path, or nil when there
        /// is no such file to read.
        ///
        /// The copy is what is named, as the app may still change its own, and it moves into place once whole.
        private func copy(_ file: URL, extension: String?, for id: Row.ID, in table: String) throws -> String? {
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
            let path: String = folder + "/" + (try Data(contentsOf: copied, options: .alwaysMapped)).assetName(extension: `extension` ?? "")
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
            let row: JSONRepresentation = .array([.string(table), .string(id)])
            try Data(row.description.utf8).write(to: changes.appending(path: path.replacingOccurrences(of: "/", with: " ")), options: .atomic)
        }
    }
}

extension Database.Row {
    /// The paths of the files any version of this row names, read without its type, which may not be known.
    var assetPaths: Set<String> {
        var paths: Set<String> = []
        for version: Data in [ours, theirs, base, upload?.sent].compactMap({ $0 }) { paths.formUnion(Self.assetPaths(in: version).values) }
        return paths
    }

    /// The path of each file `version` names, by property.
    static func assetPaths(in version: Data) -> [String: String] {
        guard version.range(of: Data(".asset".utf8)) != nil, case .object(let fields)? = try? JSONBDecoder().decode(JSONRepresentation.self, from: version) else { return [:] }
        return fields.reduce(into: [:]) { (paths: inout [String: String], field: (key: String, value: JSONRepresentation)) -> Void in
            if case .string(let text) = field.value, text.isAssetPath { paths[field.key] = text }
        }
    }

    /// `document` with the files that `other` names for `properties`, or none where it names none.
    static func replacing(_ properties: Set<String>, of document: Data, with other: Data?) throws -> Data {
        guard case .object(let fields) = try JSONBDecoder().decode(JSONRepresentation.self, from: document) else { return document }
        let paths: [String: String] = other.map(assetPaths(in:)) ?? [:]
        return try JSONBEncoder().encode(JSONRepresentation.object(fields.compactMap { (field: (key: String, value: JSONRepresentation)) -> (key: String, value: JSONRepresentation)? in
            guard properties.contains(field.key) else { return field }
            return paths[field.key].map { (path: String) -> (key: String, value: JSONRepresentation) in (key: field.key, value: .string(path)) }
        }))
    }

    /// The paths of the files this row names that are not in `directory`.
    func missingAssets(in directory: URL) -> Set<String> {
        assetPaths.filter { (path: String) -> Bool in !FileManager.default.fileExists(atPath: directory.appending(path: path).path(percentEncoded: false)) }
    }

    /// The files in `directory` of what this row has in flight, by property, but for those the server's version has in the same property.
    func unsentAssets(in directory: @autoclosure () -> URL?) -> [String: URL] {
        guard let sent: Data = upload?.sent else { return [:] }
        let paths: [String: String] = Self.assetPaths(in: sent)
        guard !paths.isEmpty, let directory: URL = directory() else { return [:] }
        // The one it was made from, as well as one that arrived since.
        let known: [[String: String]] = [theirs, base].compactMap { $0 }.map(Self.assetPaths(in:))
        return paths.filter { (name: String, path: String) -> Bool in
            !known.contains { (version: [String: String]) -> Bool in version[name] == path }
        }.mapValues { (path: String) -> URL in directory.appending(path: path) }.filter { (_: String, file: URL) -> Bool in
            FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
        }
    }
}

extension Database.Connection {
    /// `document`, the server's version of the row with `id` in `table`, with each of `files`, by property, copied into the row's folder and
    /// named in it. One that cannot be read leaves the name the server gave.
    mutating func adopt(_ files: [String: URL], for document: Data, of id: Database.Row.ID, in table: String) throws -> Data {
        guard let assetsDirectory, case .object(var fields) = try JSONBDecoder().decode(JSONRepresentation.self, from: document) else { return document }
        let original: JSONRepresentation = .object(fields)
        for (name, file): (String, URL) in files {
            let value: JSONRepresentation = .string(file.absoluteString)
            if let index: Int = fields.firstIndex(where: { $0.key == name }) { fields[index].value = value } else { fields.append((key: name, value: value)) }
        }
        let assets: Database.Assets = Database.Assets(directory: assetsDirectory, properties: files.mapValues { (_: URL) -> Bool in false })
        let adopted: JSONRepresentation = try assets.adopting(.object(fields), of: id, in: table, keeping: [original], isReceived: true).document
        return adopted == original ? document : try JSONBEncoder().encode(adopted)
    }

    /// Notes each file that `stored` names and `written`, about to take its place in `table`, does not.
    mutating func noteAssets(of stored: Database.Row?, replacedBy written: Database.Row?, in table: String) throws(DatabaseError) {
        guard let assetsDirectory, let stored else { return }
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
                    if try fetch(id: Database.Row.ID(id: row[1]), in: table)?.assetPaths.contains(path) != true {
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
