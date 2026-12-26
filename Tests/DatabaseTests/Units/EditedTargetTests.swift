import Database
import Testing

/// Which version of a value stays when the app changes its copy between inserts. `insert(_:into:)` relates two values: it inserts
/// one the context does not show, and leaves one it does as it is. Only `insert(_:)` edits.
@Suite struct EditedTargetTests {
    struct Note: Codable, Equatable, Identifiable {
        var id: Int
        var title: String = ""
        @References var tags: [Tag]
        @Reference var topic: Tag?
        @References(deleteRule: .deleteOrphans) var drafts: [Tag]
    }

    struct Tag: Codable, Equatable, Identifiable {
        var id: Int = 1
        var name: String
        @References(from: \Note.tags) var notes: [Note]
    }

    let database: Database
    let context: Database.Context
    let note: Note = Note(id: 1)

    init() throws {
        database = try Database()
        context = Database.Context(database)
        context.insert(note)
    }

    /// The names of the tags a new context finds saved.
    func saved() throws -> [String] { try Database.Context(database).fetch(Tag.self).map(\.name) }

    /// The first version stays, before the save and after it, and the note has the tag once, in its place.
    @Test(arguments: [true, false]) func aTagChangedBetweenInsertsStaysAsItWasFirst(isSavedBetween: Bool) throws {
        var tag: Tag = Tag(name: "first")
        try context.insert(tag, into: note.tags)
        try context.insert(Tag(id: 2, name: "other"), into: note.tags)
        for name: String in ["second", "third"] {
            if isSavedBetween { try context.save() }
            tag.name = name
            try context.insert(tag, into: note.tags)
            #expect(try context.fetch(note.tags).map(\.name) == ["first", "other"])
        }
        #expect(context.hasChanges == !isSavedBetween)
        try context.save()
        #expect(try context.fetch(note.tags).map(\.name) == ["first", "other"])
        #expect(try saved() == ["first", "other"])
    }

    /// The same through a `@Reference`, and into another note.
    @Test func aChangedTagStaysAsItWasFirstEverywhere() throws {
        let other: Note = Note(id: 2)
        context.insert(other)
        try context.insert(Tag(name: "first"), into: note.topic)
        try context.insert(Tag(name: "second"), into: note.topic)
        try context.insert(Tag(name: "third"), into: other.tags)
        try context.save()
        #expect(try context.fetch(note.topic)?.name == "first")
        #expect(try context.fetch(other.tags).map(\.name) == ["first"])
        #expect(try saved() == ["first"])
    }

    /// Inserted by itself, each version replaces the one before, for every note that has the tag.
    @Test(arguments: [true, false]) func insertingTheTagItselfEditsIt(isBefore: Bool) throws {
        var tag: Tag = Tag(name: "first")
        try context.insert(tag, into: note.tags)
        for name: String in ["second", "third"] {
            tag.name = name
            if isBefore { context.insert(tag) }
            try context.insert(tag, into: note.tags)
            if !isBefore { context.insert(tag) }
            #expect(try context.fetch(note.tags).map(\.name) == [name])
        }
        try context.save()
        #expect(try saved() == ["third"])
        #expect(try context.fetchCount(note.tags) == 1)
    }

    /// Of several versions given together, the first is related, while the last is what inserting them by themselves leaves.
    @Test func ofSeveralVersionsTogetherTheFirstIsRelated() throws {
        let versions: [Tag] = ["first", "second", "third"].map { (name: String) -> Tag in Tag(name: name) }
        try context.insert(versions, into: note.tags)
        #expect(try context.fetch(note.tags).map(\.name) == ["first"])
        context.insert(versions)
        #expect(try context.fetch(note.tags).map(\.name) == ["third"])
        try context.save()
        #expect(try saved() == ["third"])
    }

    /// Taken out and put back, the tag was there all along, so it stays as it was.
    @Test(arguments: [true, false]) func aChangedTagPutBackStaysAsItWas(isSavedBetween: Bool) throws {
        try context.insert(Tag(name: "first"), into: note.tags)
        try context.save()
        try context.remove(Tag(name: "second"), from: note.tags)
        if isSavedBetween { try context.save() }
        try context.insert(Tag(name: "second"), into: note.tags)
        try context.save()
        #expect(try context.fetch(note.tags).map(\.name) == ["first"])
    }

    /// An orphan is deleted by the save, so only after one is the changed copy a new tag.
    @Test(arguments: [true, false]) func aChangedOrphanPutBackIsNewOnceSaved(isSavedBetween: Bool) throws {
        try context.insert(Tag(name: "first"), into: note.drafts)
        try context.save()
        try context.removeAll(from: note.drafts)
        if isSavedBetween { try context.save() }
        try context.insert(Tag(name: "second"), into: note.drafts)
        try context.save()
        #expect(try context.fetch(note.drafts).map(\.name) == [isSavedBetween ? "second" : "first"])
        #expect(try saved() == [isSavedBetween ? "second" : "first"])
    }

    /// Deleted, or never saved before a rollback, the tag is not shown, so the changed copy is inserted.
    @Test(arguments: [true, false]) func aChangedTagThatIsGoneIsInsertedAsGiven(isDeleted: Bool) throws {
        try context.save()
        try context.insert(Tag(name: "first"), into: note.tags)
        if isDeleted {
            try context.save()
            context.delete(Tag.self, id: 1)
        } else {
            context.rollback()
        }
        try context.insert(Tag(name: "second"), into: note.tags)
        try context.insert(Tag(name: "third"), into: note.tags)
        try context.save()
        #expect(try context.fetch(note.tags).map(\.name) == ["second"])
        #expect(try saved() == ["second"])
    }

    /// Another context renamed the tag meanwhile. A copy from before relates it, and does not undo the new name.
    @Test func anOlderCopyDoesNotUndoAnotherContextsEdit() throws {
        let tag: Tag = Tag(name: "first")
        context.insert(tag)
        try context.save()
        let other: Database.Context = Database.Context(database)
        other.insert(Tag(name: "renamed"))
        try other.save()
        try context.insert(tag, into: note.tags)
        try context.save()
        #expect(try context.fetch(note.tags).map(\.name) == ["renamed"])
        #expect(try saved() == ["renamed"])
    }

    /// Two contexts each make the tag, unseen by the other. The last to save names it, and both notes have it.
    @Test func twoContextsMakeTheSameTag() throws {
        let theirs: Note = Note(id: 2)
        let other: Database.Context = Database.Context(database)
        other.insert(theirs)
        try context.insert(Tag(name: "ours"), into: note.tags)
        try other.insert(Tag(name: "theirs"), into: theirs.tags)
        try context.save()
        try other.save()
        #expect(try saved() == ["theirs"])
        for (context, note): (Database.Context, Note) in [(context, note), (other, theirs)] {
            #expect(try context.fetch(note.tags).map(\.name) == ["theirs"])
            #expect(try context.failures(of: Tag.self).isEmpty)
        }
    }

    /// The copy of the note only says which note it is: its own changes wait for an `insert(_:)` too.
    @Test func aChangedNoteIsNotSavedByRelatingATag() throws {
        var copy: Note = note
        copy.title = "Changed"
        try context.insert(Tag(name: "first"), into: copy.tags)
        try context.save()
        #expect(try context.fetch(Note.self, id: 1)?.title == "")
        #expect(try context.fetch(note.tags).map(\.name) == ["first"])
        context.insert(copy)
        try context.save()
        #expect(try context.fetch(Note.self, id: 1)?.title == "Changed")
        #expect(try context.fetch(copy.tags).map(\.name) == ["first"])
    }
}
