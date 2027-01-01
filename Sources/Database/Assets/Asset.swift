public import Foundation
public import Versioning

/// A file kept beside a value instead of in its JSON, such as a photo: read as its URL, and changed through its projected value.
///
///     struct Note: Codable, Identifiable {
///         var id: UUID = UUID()
///         @Asset<Data> var photo: URL?        // a photo, video or PDF
///         @Asset<String> var transcript: URL? // a text file
///     }
///
///     try note.$photo.write(data)             // the bytes
///     note.$photo.url = photoURL              // or a file you already have
///     context.insert(note)
///     try await context.save()
///
///     note.photo                              // the file, as `AVPlayer` or `ShareLink` takes it
///     let data: Data? = try note.$photo.read()
///
/// `Content` is what the file holds. `Data` is its bytes, `String` its text in UTF-8, a `RawRepresentable` type its raw value when
/// that is either of these, and any other `Codable` type its JSON.
///
/// Saving copies the file into a folder beside the database and names it for the checksum of its bytes, so the same name always
/// means the same content. It keeps its extension. The app's own file is left alone, and must stay where it is until the save.
/// When it is gone by then, the value is saved with the file it had before and a ``Database/Failure/missingFile``. A file named by
/// a saved value belongs to the database: write or set another to change it.
///
/// Two devices that change the file merge as any property does. A `Content` that conforms to `Mergeable` merges what all three
/// files hold, and between two different files of any other type, this device's stays:
///
///     struct Drawing: RawRepresentable, Codable, Mergeable {
///         var rawValue: Data
///         func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing { … }
///     }
///
/// It belongs on the stored value itself, not on a struct nested in one. For many files, make a type of one file and hold them
/// with ``References``.
@propertyWrapper
public struct Asset<Content>: Hashable, Sendable, JSONAnnotatable {
    /// The file, or nil for none. Setting it reads and copies nothing: the save does.
    public var url: URL?

    /// No file.
    public init() where Content: Codable { url = nil }

    init(file: URL?) { url = file }

    /// The file, or nil for none. It is read-only, as Swift allows no settable wrapper in a `nonisolated` struct: set
    /// ``url`` of the projected value.
    public var wrappedValue: URL? { url }

    /// The asset itself, to read or change the file.
    public var projectedValue: Self {
        get { self }
        set { self = newValue }
    }

    /// Reads what the file holds, or returns nil when there is no file.
    ///
    /// It takes the time the file does, so read a large one off the main actor. `Data` is mapped into memory, so only what is used is loaded.
    /// - Throws: An error reading the file, such as one that is missing, or not one of `Content`.
    public func read() throws -> Content? where Content: Decodable { try content() }

    /// Writes `content` to a new temporary file, which the save copies.
    ///
    ///     try note.$photo.write(data, withExtension: "jpeg")
    ///
    /// - Parameters:
    ///   - content: What the file is to hold.
    ///   - withExtension: The kind of file, of letters and digits. When nil, it is that of the file this one takes the place of. The first
    ///     has `txt` for text, `json` for JSON, and none for `Data`, whose kind only the app knows.
    /// - Throws: An error encoding `content` or writing the file, such as a full disk. The file is the one before then.
    public mutating func write(_ content: Content, withExtension: String? = nil) throws where Content: Encodable {
        try replace(with: content, withExtension: withExtension)
    }

    /// Marks the property in the schema of its type, as `"x-asset": true`, or `"x-asset": "mergeable"` for content that merges.
    public static var annotations: Set<JSONAnnotation> { [.keyword("asset", values: Content.self is any Mergeable.Type ? ["mergeable"] : [])] }
}

/// Reading and writing for a merge too, which knows `Content` only by what it conforms to when it runs.
private extension Asset {
    func content() throws -> Content? {
        guard let url else { return nil }
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let data: Data = try Data(contentsOf: url, options: .alwaysMapped)
        let content: Any? = if Content.self == Data.self {
            data
        } else if Content.self == String.self {
            String(data: data, encoding: .utf8)
        } else if let type: any RawRepresentable.Type = Content.self as? any RawRepresentable.Type, type.isStoredRaw {
            type.value(of: data)
        } else {
            try (Content.self as? any Decodable.Type).map { (type: any Decodable.Type) throws -> Any in try JSONDecoder().decode(type, from: data) }
        }
        guard let content: Content = content as? Content else { throw CocoaError(.fileReadCorruptFile) }
        return content
    }

    mutating func replace(with content: Content, withExtension: String? = nil) throws {
        let raw: Any = if let content: any RawRepresentable = content as? any RawRepresentable, type(of: content).isStoredRaw { content.rawValue } else { content }
        let (data, kind): (Data, String) = if let data: Data = raw as? Data {
            (data, "")
        } else if let text: String = raw as? String {
            (Data(text.utf8), "txt")
        } else if let value: any Encodable = content as? any Encodable {
            // In one order, so that the same content is the same file.
            (try { let encoder: JSONEncoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys; return try encoder.encode(value) }(), "json")
        } else {
            throw CocoaError(.fileWriteUnknown)
        }
        let file: URL = URL.temporaryDirectory.appending(path: data.assetName(extension: withExtension.map { URL(filePath: "file." + $0).assetExtension ?? "" } ?? url?.assetExtension ?? kind))
        if !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) { try data.write(to: file, options: .atomic) }
        url = file
    }
}

private extension RawRepresentable {
    /// Whether a file holds the raw value itself, and not JSON.
    static var isStoredRaw: Bool { RawValue.self == Data.self || RawValue.self == String.self }

    static func value(of data: Data) -> Any? {
        (data as? RawValue ?? String(data: data, encoding: .utf8) as? RawValue).flatMap(Self.init(rawValue:))
    }
}

/// Encoded as the file's URL, never its bytes. In the database's own JSON a file it keeps is a name in its folder: see ``Database/Assets``.
extension Asset: Codable {
    public init(from decoder: any Decoder) throws {
        let container: any SingleValueDecodingContainer = try decoder.singleValueContainer()
        // As a `URL`, which the schema tells.
        url = container.decodeNil() ? nil : try container.decode(URL.self)
        if let directory: URL = (decoder as? JSONBDecoding)?.assetsDirectory, let path: String = url?.relativeString, path.isAssetPath {
            url = directory.appending(path: path)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
        guard let url else { return try container.encodeNil() }
        if let path: String = ((encoder as? JSONBEncoding)?.assetsDirectory).flatMap({ (directory: URL) -> String? in url.assetPath(in: directory) }) {
            try container.encode(path)
        } else {
            try container.encode(url)
        }
    }
}

extension KeyedDecodingContainer {
    /// Reads an asset, nil when the JSON has none. Synthesized `Decodable` calls it.
    public func decode<Content>(_ type: Asset<Content>.Type, forKey key: Key) throws -> Asset<Content> {
        try decodeIfPresent(type, forKey: key) ?? Asset(file: nil)
    }
}

extension KeyedEncodingContainer {
    /// Leaves out an asset that is nil, as any optional. Synthesized `Encodable` calls it.
    public mutating func encode<Content>(_ value: Asset<Content>, forKey key: Key) throws {
        guard value.url != nil else { return }
        try encodeIfPresent(Optional(value), forKey: key)
    }
}

extension Asset: Mergeable {
    /// The side that changed the file, found by the names of the files alone when the database named them. When both did, their
    /// contents merge, if they are `Mergeable`.
    public func merging(with theirs: Asset, from base: Asset) throws(MergeConflict) -> Asset {
        if theirs.isSame(as: base) || isSame(as: theirs) { return self }
        if isSame(as: base) { return theirs }
        return try mergingContent(with: theirs, from: base)
    }

    /// This one when both hold the same bytes, and otherwise their contents merged, if they are `Mergeable`.
    public func merging(with theirs: Asset) throws(MergeConflict) -> Asset {
        isSame(as: theirs) ? self : try mergingContent(with: theirs, from: nil)
    }

    /// Whether both are the same file or hold the same bytes. Neither is read when both are named for their bytes, so one that
    /// has not arrived yet compares too.
    private func isSame(as other: Asset) -> Bool {
        if url == other.url { return true }
        guard let url, let otherURL: URL = other.url else { return false }
        if url.lastPathComponent.isAssetName, otherURL.lastPathComponent.isAssetName {
            return url.lastPathComponent.prefix(36) == otherURL.lastPathComponent.prefix(36)
        }
        guard url.isFileURL, otherURL.isFileURL, let data: Data = try? Data(contentsOf: url, options: .alwaysMapped) else { return false }
        return data == (try? Data(contentsOf: otherURL, options: .alwaysMapped))
    }

    private func mergingContent(with theirs: Asset, from base: Asset?) throws(MergeConflict) -> Asset {
        guard Content.self is any Mergeable.Type, let mine: any Mergeable = try? content() as? any Mergeable, let yours: Content = try? theirs.content() else { throw MergeConflict() }
        // Nothing before either is as if both were new.
        guard let merged: Content = try mine.merged(with: yours, from: try? base?.content()) as? Content else { throw MergeConflict() }
        var asset: Asset = self
        do { try asset.replace(with: merged) } catch { throw MergeConflict() }
        return asset
    }
}

private extension Mergeable {
    /// This value merged with `theirs`, from `base` if any, both of its own type.
    func merged(with theirs: Any, from base: Any?) throws(MergeConflict) -> Self {
        guard let theirs: Self = theirs as? Self else { throw MergeConflict() }
        guard let base: Self = base as? Self else { return try merging(with: theirs) }
        return try merging(with: theirs, from: base)
    }
}
