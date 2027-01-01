public import Foundation
public import Versioning

/// A file kept beside a value, such as a photo.
///
///     struct Note: Codable, Identifiable {
///         var id: UUID = UUID()
///         @Asset<Data> var photo: URL?
///         @Asset<String> var transcript: URL?
///     }
///
/// The property is the file's URL. Use the projected value, `$photo`, to read and change the file:
///
///     try note.$photo.write(data, withExtension: "jpeg")      // Write the contents,
///     note.$photo.url = photoURL                              // or use a file you have.
///     context.insert(note)
///     try await context.save()
///
///     let url: URL? = note.photo
///     let data: Data? = try note.$photo.read()
///
/// `Content` is the type of the file's contents:
///
/// - `Data` is stored as its bytes.
/// - `String` is stored as UTF-8 text.
/// - A `RawRepresentable` type with a `Data` or `String` raw value is stored as that raw value.
/// - Any other `Codable` type is stored as JSON.
///
/// Saving copies the file into a folder beside the database, and keeps its extension. Your original isn't changed, and needs to
/// stay where it is until the save completes. If it's missing by then, the rest of the value is saved and has the failure
/// ``Database/Failure/missingFile``. The file of a saved value belongs to the database, so write or set another file instead of
/// editing it.
///
/// When two devices change the same file, one version is kept. To combine both, use a `Content` type that conforms to
/// `Mergeable`.
///
/// Declare the property on the stored type itself, not on a type nested inside it. To keep several files with a value, define a
/// type with one file and refer to it with ``References``.
@propertyWrapper
public struct Asset<Content>: Hashable, Sendable, JSONAnnotatable {
    /// The location of the file, or nil if there's no file.
    ///
    /// Set it to use a file you already have, or to nil to remove the file. The file is copied when the context saves.
    public var url: URL?

    /// Creates an asset with no file.
    public init() where Content: Codable { url = nil }

    init(file: URL?) { url = file }

    /// The location of the file, or nil if there's no file.
    ///
    /// To change the file, set ``url`` or call ``write(_:withExtension:)`` on the projected value.
    public var wrappedValue: URL? {
        // No setter, as Swift allows no settable wrapper in a `nonisolated` struct.
        url
    }

    /// The asset itself, which you use to read and change the file.
    public var projectedValue: Self {
        get { self }
        set { self = newValue }
    }

    /// Returns the contents of the file, or nil if there's no file.
    ///
    /// Read large files away from the main actor. `Data` is mapped into memory, so only the parts you use are loaded.
    ///
    /// - Throws: An error if the file is missing or can't be converted to `Content`.
    public func read() throws -> Content? where Content: Decodable { try content() }

    /// Replaces the file with new contents.
    ///
    ///     try note.$photo.write(data, withExtension: "jpeg")
    ///
    /// The contents are written to a temporary file, which is copied when the context saves.
    ///
    /// - Parameters:
    ///   - content: The new contents of the file.
    ///   - withExtension: The file extension, without a period. If nil, the file keeps the extension of the file it replaces. A first
    ///     file gets `txt` for text, `json` for JSON and no extension for `Data`.
    /// - Throws: An error if the contents can't be encoded or written. The asset then keeps its current file.
    public mutating func write(_ content: Content, withExtension: String? = nil) throws where Content: Encodable {
        try replace(with: content, withExtension: withExtension)
    }

    /// The annotation that marks the property as a file in the schema of its type.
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
    /// Decodes an asset, which has no file if the key is missing.
    public func decode<Content>(_ type: Asset<Content>.Type, forKey key: Key) throws -> Asset<Content> {
        try decodeIfPresent(type, forKey: key) ?? Asset(file: nil)
    }
}

extension KeyedEncodingContainer {
    /// Encodes an asset, and omits the key if there's no file.
    public mutating func encode<Content>(_ value: Asset<Content>, forKey key: Key) throws {
        guard value.url != nil else { return }
        try encodeIfPresent(Optional(value), forKey: key)
    }
}

extension Asset: Mergeable {
    /// Merges two changes to the same file.
    ///
    /// If only one side changed the file, that file is kept. If both did, their contents are merged if `Content` conforms to
    /// `Mergeable`.
    public func merging(with theirs: Asset, from base: Asset) throws(MergeConflict) -> Asset {
        if theirs.isSame(as: base) || isSame(as: theirs) { return self }
        if isSame(as: base) { return theirs }
        return try mergingContent(with: theirs, from: base)
    }

    /// Merges two files that have no earlier version in common.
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
