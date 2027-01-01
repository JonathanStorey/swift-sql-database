import Foundation
@testable import Database
import Testing
import Versioning

/// Bytes that merge by appending what each side added since the base, and put `theirs` last when both are new.
struct Drawing: RawRepresentable, Codable, Hashable, Mergeable {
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
        struct Prose: RawRepresentable, Codable, Hashable { var rawValue: String }
        struct Step: Codable, Hashable { var text: String; var minutes: Int }
        enum Kind: String, Codable { case draft, final }

        @Asset<Data> var attachment: URL?
        @Asset<Drawing> var drawing: URL?
        @Asset<String> var text: URL?
        @Asset<Prose> var prose: URL?
        @Asset<[Step]> var steps: URL?
        @Asset<Kind> var kind: URL?
    }

    private let bytes: Data = Data("hello".utf8)

    // MARK: Reading and writing

    @Test func contentIsWrittenToAFileOfItsKind() throws {
        var note: Attached = Attached()
        #expect(try note.attachment == nil && note.$attachment.read() == nil)
        try note.$attachment.write(bytes)
        try note.$drawing.write(Drawing(4))
        try note.$text.write("Héllo\n")
        try note.$prose.write(Attached.Prose(rawValue: "Once"))
        try note.$steps.write([Attached.Step(text: "Mix", minutes: 5)])
        try note.$kind.write(.final)
        for (url, content, ending): (URL?, String, String) in [(note.attachment, "hello", "asset"), (note.drawing, "\u{4}", "asset"), (note.text, "Héllo\n", "txt"), (note.prose, "Once", "txt"),
                                                               (note.steps, #"[{"minutes":5,"text":"Mix"}]"#, "json"), (note.kind, "final", "txt")] {
            let url: URL = try #require(url)
            #expect(try String(contentsOf: url, encoding: .utf8) == content)
            #expect(url.pathExtension == ending)
        }
        #expect(try note.$attachment.read() == bytes)
        #expect(try note.$drawing.read() == Drawing(4))
        #expect(try note.$text.read() == "Héllo\n")
        #expect(try note.$prose.read()?.rawValue == "Once")
        #expect(try note.$steps.read() == [Attached.Step(text: "Mix", minutes: 5)])
        #expect(try note.$kind.read() == .final)
        note.$attachment.url = nil
        #expect(note.attachment == nil)
    }

    /// What is written has the extension of the file it takes the place of.
    @Test func writingKeepsTheExtension() throws {
        var note: Attached = Attached()
        let url: URL = try file(bytes).appendingPathExtension("MD")
        note.$text.url = url
        try note.$text.write("# New")
        #expect(note.text?.pathExtension == "md")
        #expect(note.text != url, "The app's own file is left alone.")
        #expect(try note.$text.read() == "# New")
    }

    /// `Data` does not tell what kind of file it is, so the app may.
    @Test func writingTakesAnExtension() throws {
        var note: Attached = Attached()
        for (given, kept): (String?, String) in [("jpeg", "jpeg"), (nil, "jpeg"), ("PNG", "png"), ("", "asset"), ("mp4", "mp4"), ("my type", "asset"), ("a/b", "asset")] {
            try note.$attachment.write(bytes, withExtension: given)
            #expect(note.attachment?.pathExtension == kept, "\(given ?? "nil")")
            #expect(try note.$attachment.read() == bytes)
        }
        try note.$text.write("# New", withExtension: "md")
        #expect(note.text?.pathExtension == "md")
    }

    @Test func aFileIsReadEachTime() throws {
        let url: URL = try file(bytes)
        var note: Attached = Attached()
        note.$attachment.url = url
        #expect(note.attachment == url)
        #expect(try note.$attachment.read() == bytes)
        try Data("changed".utf8).write(to: url)
        #expect(try note.$attachment.read() == Data("changed".utf8))
        try FileManager.default.removeItem(at: url)
        #expect(throws: (any Error).self) { try note.$attachment.read() }
        #expect(note.attachment == url)
        note.$attachment.url = URL(string: "https://example.com/photo.jpg")
        #expect(throws: CocoaError.self, "Nothing is loaded from elsewhere.") { try note.$attachment.read() }
    }

    @Test func aFileOfAnotherKindThrows() throws {
        var note: Attached = Attached()
        let url: URL = try file(Data([0xFF, 0xFE, 0xFD]))
        note.$text.url = url
        note.$prose.url = url
        note.$kind.url = try file(bytes)
        note.$steps.url = url
        #expect(throws: CocoaError.self) { try note.$text.read() }
        #expect(throws: CocoaError.self) { try note.$prose.read() }
        #expect(throws: CocoaError.self) { try note.$kind.read() }
        #expect(throws: DecodingError.self) { try note.$steps.read() }
    }

    /// Content that cannot be written leaves the file as it was.
    @Test func aFailedWriteChangesNothing() throws {
        struct Reading: Codable { @Asset<[Double]> var values: URL? }
        var reading: Reading = Reading()
        try reading.$values.write([1.5])
        let url: URL? = reading.values
        #expect(throws: EncodingError.self) { try reading.$values.write([.infinity]) }
        #expect(reading.values == url)
        #expect(try reading.$values.read() == [1.5])
    }

    // MARK: Coding

    @Test func encodesTheURL() throws {
        var note: Attached = Attached()
        #expect(try JSONRepresentation(note) == [:])
        note.$attachment.url = try file(bytes)
        #expect(try JSONRepresentation(note) == ["attachment": .string(#require(note.attachment).absoluteString)])
        let decoded: Attached = try JSONDecoder().decode(Attached.self, from: JSONEncoder().encode(note))
        #expect(decoded == note)
        #expect(try decoded.$attachment.read() == bytes)
        for text: String in ["{}", #"{"attachment":null}"#] {
            #expect(try JSONDecoder().decode(Attached.self, from: Data(text.utf8)).attachment == nil)
        }
    }

    /// The database's own JSON holds the path of a file it keeps, wherever the database is, and the URL of any other.
    @Test func theDatabasesFilesAreEncodedByPath() throws {
        let directory: URL = URL.temporaryDirectory.appending(path: "A b.sqlite.assets", directoryHint: .isDirectory)
        let paths: [String] = ["", "jpg"].map { (kind: String) -> String in "\(UUID().uuidString)/\(bytes.assetName(extension: kind))" }
        for (url, text): (URL, String) in try paths.map({ (directory.appending(path: $0), $0) }) + [(directory.appending(path: "x"), nil), (file(bytes), nil)].map({ ($0.0, $0.1 ?? $0.0.absoluteString) }) {
            var note: Attached = Attached()
            note.$attachment.url = url
            let encoded: Data = try JSONBEncoder(assetsDirectory: directory).encode(note)
            #expect(try JSONBDecoder().decode(JSONRepresentation.self, from: encoded) == ["attachment": .string(text)])
            #expect(try JSONBDecoder(assetsDirectory: directory).decode(Attached.self, from: encoded).attachment?.absoluteString == url.absoluteString)
        }
    }

    @Test func theSchemaMarksAnOptionalAsset() throws {
        let text: String = try JSONSchema(for: Attached.self).description
        #expect(text.contains(#""attachment":{"type":"string","format":"uri-reference","x-asset":true}"#), "\(text)")
        #expect(!text.contains(#""required""#))
        #expect(try Database.Schema(for: Attached.self).assets == ["attachment": false, "drawing": true, "text": false, "prose": false, "steps": false, "kind": false])
        #expect(try Database.Schema(for: Person.self).assets.isEmpty)
    }

    @Test func anAssetInANestedValueIsRefused() throws {
        struct Folder: Codable {
            var notes: [Attached]
        }
        #expect(throws: DecodingError.self) { try Database.Schema(for: Folder.self) }
    }

    @Test func onlyAChecksumIsAName() {
        let name: String = bytes.assetName()
        #expect(name.isAssetName)
        #expect((UUID().uuidString + ".asset").isAssetName)
        #expect(bytes.assetName(extension: "mp4").isAssetName)
        for other: String in [name + ".", name + ".JPG", name + ".a/b", name + ".a.b", name + "." + String(repeating: "a", count: 17), name + "jpg", name.lowercased(), "." + name, name.replacingOccurrences(of: "-", with: "0"), String(name.dropLast()), "notes.txt", ""] { #expect(!other.isAssetName) }
        let path: String = "\(UUID().uuidString)/\(name)"
        #expect(path.isAssetPath && (path + ".jpg").isAssetPath)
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
        func asset(_ bytes: UInt8) -> Asset<Data> { Asset(file: URL.temporaryDirectory.appending(path: "\(UUID().uuidString)/\(Data([bytes, 7, 9]).assetName())")) }
        let (one, two): (Asset<Data>, Asset<Data>) = (asset(1), asset(2))
        #expect(try one.merging(with: two, from: asset(1)) == two)
        #expect(try two.merging(with: one, from: asset(1)) == two)
        #expect(try two.merging(with: asset(2), from: asset(1)) == two)
        #expect(throws: MergeConflict()) { try two.merging(with: asset(3), from: asset(1)) }
    }

    @Test func contentThatMergesIsReadFromAllThreeFiles() throws {
        func asset(_ drawing: Drawing) throws -> Asset<Drawing> {
            var asset: Asset<Drawing> = Asset()
            try asset.write(drawing)
            return asset
        }
        let (ours, theirs): (Asset<Drawing>, Asset<Drawing>) = (try asset(Drawing(1, 2)), try asset(Drawing(1, 3)))
        #expect(try ours.merging(with: theirs, from: asset(Drawing(1))).read() == Drawing(1, 2, 3))
        #expect(try ours.merging(with: theirs, from: Asset()).read() == Drawing(1, 2, 1, 3), "Nothing before either is two new ones.")
        #expect(try ours.merging(with: theirs).read() == Drawing(1, 2, 1, 3))
        #expect(throws: MergeConflict()) { try ours.merging(with: Asset(file: URL(filePath: "/missing")), from: asset(Drawing(1))) }
    }

    /// The same bytes are the same file, whatever kind it is called.
    @Test func anExtensionIsNoChange() throws {
        func asset(_ name: String) -> Asset<Data> { Asset(file: URL.temporaryDirectory.appending(path: UUID().uuidString + "/" + name)) }
        let (plain, jpg, other): (Asset<Data>, Asset<Data>, Asset<Data>) = (asset(bytes.assetName()), asset(bytes.assetName(extension: "jpg")), asset(Data([1]).assetName(extension: "jpg")))
        #expect(try jpg.merging(with: other, from: plain) == other)
        #expect(try other.merging(with: jpg, from: plain) == other)
    }

    /// `x-asset` content is found by its type when it runs, so one that belongs to the main actor merges there.
    @MainActor @Test func contentOfTheMainActorIsReadAndMergedThere() throws {
        struct Strokes: @MainActor RawRepresentable, @MainActor Codable, @MainActor Mergeable {
            var rawValue: Data
            func merging(with theirs: Strokes, from base: Strokes) throws(MergeConflict) -> Strokes { try merging(with: theirs) }
            func merging(with theirs: Strokes) throws(MergeConflict) -> Strokes { Strokes(rawValue: rawValue + theirs.rawValue) }
        }
        var (ours, theirs): (Asset<Strokes>, Asset<Strokes>) = (Asset(), Asset())
        try ours.write(Strokes(rawValue: Data([1])))
        try theirs.write(Strokes(rawValue: Data([2])))
        #expect(try Data(contentsOf: #require(ours.url)) == Data([1]))
        #expect(try ours.merging(with: theirs).read()?.rawValue == Data([1, 2]))
    }
}
