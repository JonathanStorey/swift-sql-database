import Database
import Testing

/// Which version of a value stays when the app changes its copy between inserts: the last, as `insert(_:into:)` inserts the value
/// as `insert(_:)` does, and relates it.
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

    /// The last version stays, before the save and after it, and the note has the tag once, in its first place.
    @Test(arguments: [true, false]) func aTagChangedBetweenInsertsStaysAsItWasLast(isSavedBetween: Bool) throws {
        var tag: Tag = Tag(name: "first")
        try context.insert(tag, into: note.tags)
        try context.insert(Tag(id: 2, name: "other"), into: note.tags)
        for name: String in ["second", "third"] {
            if isSavedBetween { try context.save() }
            tag.name = name
            try context.insert(tag, into: note.tags)
            #expect(try context.fetch(note.tags).map(\.name) == [name, "other"])
        }
        try context.save()
        #expect(try context.fetch(note.tags).map(\.name) == ["third", "other"])
        #expect(try saved() == ["third", "other"])
    }

    /// The same through a `@Reference`, and into another note.
    @Test func aChangedTagStaysAsItWasLastEverywhere() throws {
        let other: Note = Note(id: 2)
        context.insert(other)
        try context.insert(Tag(name: "first"), into: note.topic)
        try context.insert(Tag(name: "second"), into: note.topic)
        try context.insert(Tag(name: "third"), into: other.tags)
        try context.save()
        #expect(try context.fetch(note.topic)?.name == "third")
        #expect(try context.fetch(other.tags).map(\.name) == ["third"])
        #expect(try saved() == ["third"])
    }

    /// A tag given as it already is makes no draft, whether a save or a draft keeps it.
    @Test func anUnchangedTagIsNoChange() throws {
        let tag: Tag = Tag(name: "first")
        try context.insert(tag, into: note.tags)
        try context.insert(tag, into: note.topic)
        try context.save()
        try context.insert([tag, tag], into: note.tags)
        try context.insert(tag, into: note.topic)
        #expect(!context.hasChanges)
    }

    /// Only the id says which tag to take out, so a changed copy does not edit it.
    @Test func removingAChangedTagDoesNotEditIt() throws {
        try context.insert(Tag(name: "first"), into: note.tags)
        try context.save()
        try context.remove(Tag(name: "second"), from: note.tags)
        try context.save()
        #expect(try context.fetch(note.tags).isEmpty)
        #expect(try saved() == ["first"])
    }

    /// Inserted by itself too, before or after, each version replaces the one before.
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

    /// Of several versions given together, the first gives the place and the last the value, as inserting each in turn does.
    @Test func ofSeveralVersionsTogetherTheLastStays() throws {
        try context.insert([Tag(name: "first"), Tag(id: 2, name: "other"), Tag(name: "second"), Tag(name: "third")], into: note.tags)
        #expect(try context.fetch(note.tags).map(\.name) == ["third", "other"])
        try context.save()
        #expect(try context.fetch(note.tags).map(\.name) == ["third", "other"])
        #expect(try saved() == ["third", "other"])
    }

    /// Taken out and put back changed, the tag is as it was put back.
    @Test(arguments: [true, false]) func aChangedTagPutBackIsAsGiven(isSavedBetween: Bool) throws {
        try context.insert(Tag(name: "first"), into: note.tags)
        try context.save()
        try context.remove(Tag(name: "second"), from: note.tags)
        if isSavedBetween { try context.save() }
        try context.insert(Tag(name: "third"), into: note.tags)
        try context.save()
        #expect(try context.fetch(note.tags).map(\.name) == ["third"])
        #expect(try saved() == ["third"])
    }

    /// The same of an orphan, which the save deletes when it comes between.
    @Test(arguments: [true, false]) func aChangedOrphanPutBackIsAsGiven(isSavedBetween: Bool) throws {
        try context.insert(Tag(name: "first"), into: note.drafts)
        try context.save()
        try context.removeAll(from: note.drafts)
        if isSavedBetween { try context.save() }
        try context.insert(Tag(name: "second"), into: note.drafts)
        try context.save()
        #expect(try context.fetch(note.drafts).map(\.name) == ["second"])
        #expect(try saved() == ["second"])
    }

    /// The same of a tag deleted here, or never saved before a rollback.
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
        #expect(try context.fetch(note.tags).map(\.name) == ["third"])
        #expect(try saved() == ["third"])
    }

    /// Another context renames the tag. A copy from before undoes that when related after the save, as `insert(_:)` does, but not when
    /// related before it, as it was no edit then.
    @Test(arguments: [true, false]) func anOlderCopyUndoesOnlyAnEditItCameAfter(isRenamedFirst: Bool) throws {
        let tag: Tag = Tag(name: "first")
        context.insert(tag)
        try context.save()
        let other: Database.Context = Database.Context(database)
        other.insert(Tag(name: "renamed"))
        if isRenamedFirst { try other.save() }
        try context.insert(tag, into: note.tags)
        if !isRenamedFirst { try other.save() }
        try context.save()
        #expect(try context.fetch(note.tags).map(\.name) == [isRenamedFirst ? "first" : "renamed"])
        #expect(try saved() == [isRenamedFirst ? "first" : "renamed"])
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
