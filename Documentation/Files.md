# Storing files

Keep photos, recordings and documents beside your values.

Mark a property with `@Asset` to store a file separately from the rest of the value. The property is the file's URL, and
the type in angle brackets is what the file contains:

```swift
struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String = ""
    @Asset<Data> var photo: URL?
    @Asset<String> var transcript: URL?
    @Asset<[Step]> var steps: URL?
}
```

Read the file's URL from the property itself, and use `$` to change it. An `@Asset` property starts out empty and isn't
part of the memberwise initializer.

## Add a photo

Write the photo's data, or provide the URL of a file you already have:

```swift
try note.$photo.write(data, withExtension: "jpeg")
note.$photo.url = photoURL

context.insert(note)
try await context.save()
```

Saving copies the file into the database's own folder. Your original isn't changed, and needs to stay where it is until
the save completes.

Include the file extension when you write `Data`. Quick Look, `ShareLink` and `AVPlayer` use it to recognize the file. A
photo picker provides it:

```swift
// item: PhotosPickerItem
let data: Data? = try await item.loadTransferable(type: Data.self)
let fileExtension: String? = item.supportedContentTypes.first?.preferredFilenameExtension
if let data { try note.$photo.write(data, withExtension: fileExtension) }
```

If you leave the extension out, the file keeps the extension of the file it replaces. A first file gets `txt` for text,
`json` for JSON and no extension for `Data`.

## Show a photo

Pass the URL to any API that accepts one:

```swift
if let url: URL = note.photo { ShareLink(item: url) }
```

For an image in a list, make a thumbnail away from the main thread:

```swift
import ImageIO

struct Thumbnail: View {
    let url: URL?
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
        }
        .task(id: url) { image = await Self.image(at: url, pixels: 300) }
    }

    @concurrent private nonisolated static func image(at url: URL?, pixels: Int) async -> CGImage? {
        guard let url, let source: CGImageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary)
    }
}

Thumbnail(url: note.photo)
```

After a save, a view that uses [`@Record` or `@Records`](SwiftUI.md) shows the new file automatically.

## Read a file

`read()` returns the contents, or nil if there's no file:

```swift
let data: Data? = try note.$photo.read()
```

It throws if the file is missing or contains something else. To read a large file, work away from the main actor:

```swift
let photo: Asset<Data> = note.$photo
let data: Data? = try await Task.detached { try photo.read() }.value
```

`read()` and `write(_:withExtension:)` convert the contents for you:

- **`Data`** is stored as its bytes.
- **`String`** is stored as UTF-8 text.
- **A `RawRepresentable` type** with a `Data` or `String` raw value is stored as that raw value.
- **Any other `Codable` type** is stored as JSON.

## Replace or remove a photo

```swift
try note.$photo.write(newData, withExtension: "jpeg")       // Replace it.
note.$photo.url = nil                                       // Remove it.
context.insert(note)
```

The file of a saved value belongs to the database. Don't edit or move it in place. The database deletes files it no
longer needs.

## Find notes without a photo

```swift
let notes: [Note] = context.fetch(Note.self, where: #Predicate { $0.photo == nil })
```

## Add several photos to a note

Define a type with one photo, and relate any number of them to the note with [`@References`](Relationships.md):

```swift
struct Photo: Codable, Identifiable {
    var id: UUID = UUID()
    @Asset<Data> var file: URL?
}

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    @References var photos: [Photo]
}
```

Use `@Asset` on the stored type itself, not on a type nested inside it.

## Handle a missing file

If a file is gone by the time you save, the rest of the value is saved and the property keeps the file it had before.
The value then has the failure `missingFile`:

```swift
for (id, failure): (Note.ID, Database.Failure) in context.failures(of: Note.self) where failure == .missingFile {
    // Ask for the photo again.
}
```

To resolve it, insert the value again, with another file or as it is. The same failure appears when a server lists a file
that it hasn't delivered, and clears when the file arrives.

## Move or back up a database

Files are stored in a folder beside the database, named for it: `Notes.database` keeps its files in
`Notes.database.assets`. To find them, read `database.url`. Move or copy the two together.

## Merge two versions of a file

When two devices change the same file, one version is kept: the later save, or this device's version when it syncs. To
combine the contents instead, see [Merge a drawing](Merging.md#merge-a-drawing).
