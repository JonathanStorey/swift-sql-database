import Foundation
@testable import Database
import Testing
import Versioning

/// Bytes that merge by appending what each side added since the base, and put `theirs` last when both are new.
struct Drawing: RawRepresentable, Hashable, Mergeable {
    var rawValue: Data

    init(rawValue: Data) { self.rawValue = rawValue }
    init(_ bytes: UInt8...) { rawValue = Data(bytes) }

    func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing {
        Drawing(rawValue: rawValue + theirs.rawValue.dropFirst(base.rawValue.count))
    }

    func merging(with theirs: Drawing) throws(MergeConflict) -> Drawing { Drawing(rawValue: rawValue + theirs.rawValue) }
}

/// A new temporary file that holds `bytes`, as an app has one of its own.
func file(_ bytes: Data) throws -> URL {
    let url: URL = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try bytes.write(to: url)
    return url
}

@Suite struct AssetTests {
    private struct Attached: Codable, Hashable {
        @Asset var attachment: Data? = nil
        @Asset var drawing: Drawing? = nil
    }

    private let bytes: Data = Data("hello".utf8)

    // MARK: Reading and writing

    @Test func settingTheContentWritesAFile() throws {
        var note: Attached = Attached()
        note.attachment = bytes
        note.drawing = Drawing(4)
        #expect(try Data(contentsOf: #require(note.$attachment)) == bytes)
        #expect(try Data(contentsOf: #require(note.$drawing)) == Data([4]))
        #expect(note.attachment == bytes)
        #expect(note.drawing == Drawing(4))
        #expect(Attached(attachment: bytes).attachment == bytes, "Also when it is made with one.")
        note.attachment = nil
        #expect(note.$attachment == nil)
    }

    @Test func settingTheURLReadsThatFile() throws {
        let url: URL = try file(bytes)
        var note: Attached = Attached()
        note.$attachment = url
        #expect(note.attachment == bytes)
        try Data("changed".utf8).write(to: url)
        #expect(note.attachment == Data("changed".utf8), "It is read each time.")
        try FileManager.default.removeItem(at: url)
        #expect(note.attachment == nil)
        #expect(note.$attachment == url)
    }

    // MARK: Coding

    @Test func encodesTheURL() throws {
        var note: Attached = Attached()
        #expect(try JSONRepresentation(note) == [:])
        note.$attachment = try file(bytes)
        #expect(try JSONRepresentation(note) == ["attachment": .string(#require(note.$attachment).absoluteString)])
        let decoded: Attached = try JSONDecoder().decode(Attached.self, from: JSONEncoder().encode(note))
        #expect(decoded == note)
        #expect(decoded.attachment == bytes)
        for text: String in ["{}", #"{"attachment":null}"#] {
            #expect(try JSONDecoder().decode(Attached.self, from: Data(text.utf8)).$attachment == nil)
        }
    }

    /// The database's own JSON holds the path of a file it keeps, wherever the database is, and the URL of any other.
    @Test func theDatabasesFilesAreEncodedByPath() throws {
        let directory: URL = URL.temporaryDirectory.appending(path: "A b.sqlite.assets", directoryHint: .isDirectory)
        let path: String = "\(UUID().uuidString)/\(bytes.assetName)"
        for (url, text): (URL, String) in try [(directory.appending(path: path), path), (directory.appending(path: "x"), nil), (file(bytes), nil)].map({ ($0.0, $0.1 ?? $0.0.absoluteString) }) {
            var note: Attached = Attached()
            note.$attachment = url
            let encoded: Data = try JSONBEncoder(assets: Database.Assets(directory: directory, properties: [:])).encode(note)
            #expect(try JSONBDecoder().decode(JSONRepresentation.self, from: encoded) == ["attachment": .string(text)])
            #expect(try JSONBDecoder(assets: Database.Assets(directory: directory, properties: [:])).decode(Attached.self, from: encoded).$attachment?.absoluteString == url.absoluteString)
        }
    }

    @Test func theSchemaMarksAnOptionalAsset() throws {
        let text: String = try JSONSchema(for: Attached.self).description
        #expect(text.contains(#""attachment":{"type":"string","format":"uri-reference","x-asset":true}"#), "\(text)")
        #expect(!text.contains(#""required""#))
        let directory: URL = URL.temporaryDirectory
        var types: [String: Database.Schema] = [:]
        #expect(try Database.schema(for: Attached.self, assetsDirectory: directory, in: &types).assets?.properties == ["attachment": false, "drawing": true])
        #expect(try Database.schema(for: Person.self, assetsDirectory: directory, in: &types).assets == nil)
    }

    @Test func anAssetInANestedValueIsRefused() throws {
        struct Folder: Codable {
            var notes: [Attached]
        }
        #expect(throws: DecodingError.self) { try Database.schema(for: Folder.self) }
    }

    @Test func onlyAChecksumIsAName() {
        let name: String = bytes.assetName
        #expect(name.isAssetName)
        #expect((UUID().uuidString + ".asset").isAssetName)
        for other: String in [name.lowercased(), "." + name, name.replacingOccurrences(of: "-", with: "0"), String(name.dropLast()), "notes.txt", ""] { #expect(!other.isAssetName) }
        let path: String = "\(UUID().uuidString)/\(name)"
        #expect(path.isAssetPath)
        for other: String in [name, path.lowercased(), "/" + path, path.replacingOccurrences(of: "/", with: "-"), "../" + path.dropFirst(3)] { #expect(!other.isAssetPath) }
    }

    // MARK: Merging

    @Test func theSideThatChangedTheFileStays() throws {
        let base: Asset<Data> = Asset(file: try file(Data([0])))
        let copy: Asset<Data> = Asset(file: try file(Data([0])))
        let theirs: Asset<Data> = Asset(file: try file(Data([1])))
        #expect(try copy.merging(with: theirs, from: base) == theirs, "A copy with the same bytes is no change.")
        #expect(try theirs.merging(with: copy, from: base) == theirs)
        let ours: Asset<Data> = Asset(file: try file(Data([1])))
        #expect(try ours.merging(with: theirs, from: base) == ours, "Both made the same change.")
        #expect(try ours.merging(with: theirs) == ours)
        let other: Asset<Data> = Asset(file: try file(Data([2])))
        #expect(throws: MergeConflict()) { try other.merging(with: theirs, from: base) }
        #expect(throws: MergeConflict()) { try other.merging(with: theirs) }
    }

    /// None of these files exists, as when a server's version arrives before its file.
    @Test func filesNamedForTheirBytesCompareUnread() throws {
        func asset(_ bytes: UInt8) -> Asset<Data> { Asset(file: URL.temporaryDirectory.appending(path: "\(UUID().uuidString)/\(Data([bytes, 7, 9]).assetName)")) }
        let (one, two): (Asset<Data>, Asset<Data>) = (asset(1), asset(2))
        #expect(try one.merging(with: two, from: asset(1)) == two)
        #expect(try two.merging(with: one, from: asset(1)) == two)
        #expect(try two.merging(with: asset(2), from: asset(1)) == two)
        #expect(throws: MergeConflict()) { try two.merging(with: asset(3), from: asset(1)) }
    }

    @Test func contentThatMergesIsReadFromAllThreeFiles() throws {
        let ours: Asset<Drawing> = Asset(wrappedValue: Drawing(1, 2))
        let theirs: Asset<Drawing> = Asset(wrappedValue: Drawing(1, 3))
        #expect(try ours.merging(with: theirs, from: Asset(wrappedValue: Drawing(1))).wrappedValue == Drawing(1, 2, 3))
        #expect(try ours.merging(with: theirs, from: Asset(file: nil)).wrappedValue == Drawing(1, 2, 1, 3), "Nothing before either is two new ones.")
        #expect(try ours.merging(with: theirs).wrappedValue == Drawing(1, 2, 1, 3))
    }
}
