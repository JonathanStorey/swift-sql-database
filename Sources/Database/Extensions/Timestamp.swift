// An app needs only `import Database` for this one. `Timestamp` makes an id that no other device makes, and that sorts in the order
// values were made:
//
//     struct Note: Codable, Identifiable {
//         var id: Timestamp = Timestamp()
//         var title: String
//     }
//
//     let newest: [Note] = context.fetch(Note.self, sortedBy: [SortDescriptor(\.id, order: .reverse)], limit: 20)
//     let made: Date? = newest.first?.id.date
@_exported public import struct Versioning.Timestamp
