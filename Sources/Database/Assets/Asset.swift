public import Foundation
public import Versioning

/// A file kept beside a value instead of in its JSON, such as a photo: read as `Data`, or as a type of your own that holds
/// `Data`, and found by its URL.
///
///     struct Page: Codable, Identifiable {
///         var id: UUID = UUID()
///         @Asset var scan: Data? = nil
///         @Asset var drawing: Drawing? = nil
///     }
///
///     page.scan = data        // the bytes
///     page.$scan = photoURL   // or a file you already have
///     context.insert(page)
///     try await context.save()
///
/// The property is the content, read from its file each time, mapped into memory so that only what is used is loaded. It is
/// nil when there is no file to read. The projected value, `$scan`, is the file's URL, as `Image` or `AVPlayer` takes it.
///
/// Setting the property writes the bytes to a temporary file. Saving copies either kind of file into a folder beside the
/// database and names it for the checksum of its bytes, so the same name always means the same content. The app's own file is
/// left alone, and must stay where it is until the save. When it is gone by then, the value is saved with the file it had
/// before and a ``Database/Failure/missingFile``. A file read from a saved value belongs to the database: set the property to change it.
///
/// Two devices that change the file merge as any property does. A type that conforms to `Mergeable` merges the content of all
/// three files, and between two different files of any other type, this device's stays:
///
///     struct Drawing: RawRepresentable, Mergeable {
///         var rawValue: Data
///         func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing { … }
///     }
///
/// It belongs on the stored value itself, not on a struct nested in one. For many files, make a type of one file and hold them
/// with ``References``.
@propertyWrapper
public struct Asset<Value>: Hashable, Sendable, JSONAnnotatable {
    /// The file that holds the content.
    public var projectedValue: URL?

    /// The content as it is.
    public init(wrappedValue: Data? = nil) where Value == Data {
        projectedValue = wrappedValue.map { (data: Data) -> URL in data.writtenToTemporaryFile() }
    }

    /// The content as a type of your own, whose raw value is the bytes.
    public init(wrappedValue: Value? = nil) where Value: RawRepresentable, Value.RawValue == Data {
        projectedValue = wrappedValue.map { (value: Value) -> URL in value.rawValue.writtenToTemporaryFile() }
    }

    init(file: URL?) { projectedValue = file }

    /// The content of the file, or nil when there is none to read.
    public var wrappedValue: Value? {
        get { content.flatMap(Self.value(of:)) }
        set { projectedValue = newValue.flatMap(Self.data(of:))?.writtenToTemporaryFile() }
    }

    /// Marks the property in the schema of its type, as `"x-asset": true`, or `"x-asset": "mergeable"` for content that merges.
    public static var annotations: Set<JSONAnnotation> { [.keyword("asset", values: Value.self is any Mergeable.Type ? ["mergeable"] : [])] }
}

extension Asset {
    /// The bytes of the file, mapped into memory.
    private var content: Data? {
        guard let projectedValue, projectedValue.isFileURL else { return nil }
        return try? Data(contentsOf: projectedValue, options: .alwaysMapped)
    }

    /// `data` as the value. A decoded asset does not know which initializer its property has, so the type is asked here.
    private static func value(of data: Data) -> Value? {
        if let value: Value = data as? Value { return value }
        return (Value.self as? any RawRepresentable.Type)?.value(rawValue: data) as? Value
    }

    private static func data(of value: Value) -> Data? {
        value as? Data ?? (value as? any RawRepresentable)?.rawValue as? Data
    }
}

private extension RawRepresentable {
    static func value(rawValue: Any) -> Self? { (rawValue as? RawValue).flatMap(Self.init(rawValue:)) }
}

/// Encoded as the file's URL, never its bytes. In the database's own JSON a file it keeps is a name in its folder: see ``Database/Assets``.
extension Asset: Codable {
    public init(from decoder: any Decoder) throws {
        let container: any SingleValueDecodingContainer = try decoder.singleValueContainer()
        // As a `URL`, which the schema tells.
        projectedValue = container.decodeNil() ? nil : try container.decode(URL.self)
        if let directory: URL = (decoder as? JSONBDecoding)?.assetsDirectory, let path: String = projectedValue?.relativeString, path.isAssetPath {
            projectedValue = directory.appending(path: path)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
        guard let projectedValue else { return try container.encodeNil() }
        if let path: String = ((encoder as? JSONBEncoding)?.assetsDirectory).flatMap({ (directory: URL) -> String? in projectedValue.assetPath(in: directory) }) {
            try container.encode(path)
        } else {
            try container.encode(projectedValue)
        }
    }
}

extension KeyedDecodingContainer {
    /// Reads an asset, nil when the JSON has none. Synthesized `Decodable` calls it.
    public func decode<Value>(_ type: Asset<Value>.Type, forKey key: Key) throws -> Asset<Value> {
        try decodeIfPresent(type, forKey: key) ?? Asset(file: nil)
    }
}

extension KeyedEncodingContainer {
    /// Leaves out an asset that is nil, as any optional. Synthesized `Encodable` calls it.
    public mutating func encode<Value>(_ value: Asset<Value>, forKey key: Key) throws {
        guard value.projectedValue != nil else { return }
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
        if projectedValue == other.projectedValue { return true }
        guard let file: URL = projectedValue, let otherFile: URL = other.projectedValue else { return false }
        if file.lastPathComponent.isAssetName, otherFile.lastPathComponent.isAssetName { return file.lastPathComponent == otherFile.lastPathComponent }
        guard let content else { return false }
        return content == other.content
    }

    private func mergingContent(with theirs: Asset, from base: Asset?) throws(MergeConflict) -> Asset {
        guard let mine: any Mergeable = wrappedValue as? any Mergeable, let yours: Value = theirs.wrappedValue else { throw MergeConflict() }
        // Nothing before either is as if both were new.
        guard let merged: Value = try mine.merged(with: yours, from: base?.wrappedValue) as? Value, let data: Data = Self.data(of: merged) else { throw MergeConflict() }
        return Asset(file: data.writtenToTemporaryFile())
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

private extension Data {
    /// A temporary file with these bytes, named for them. When it cannot be written, as on a full disk, it does not exist, which the save tells
    /// the app.
    func writtenToTemporaryFile() -> URL {
        let file: URL = URL.temporaryDirectory.appending(path: assetName)
        if !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) { try? write(to: file, options: .atomic) }
        return file
    }
}
