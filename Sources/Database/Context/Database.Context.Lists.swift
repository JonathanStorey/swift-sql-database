import Foundation
import Synchronization

// A list on screen follows each edit without running its query for each. The context keeps what every list shows, and an edit of a value
// puts it where the predicate and the sort have it, in Swift. The query runs again only where Swift alone cannot tell.

extension Database.Context {
    /// What a list, a count or the failures of a type ask, which tells it from every other: two views that ask the same follow one ``Followed``.
    ///
    /// `@unchecked`, as key paths are immutable, and only compared.
    struct Query: Hashable, @unchecked Sendable {
        /// The table of the type it asks for.
        let table: String
        /// Its predicate as SQL, empty without one, with the queries that finds related values by, and the constants they bind.
        let condition: [String]
        let arguments: [String]
        /// Its sort as SQL.
        let order: [String]
        /// Its sort when Swift does it, which its SQL then does not tell.
        let sort: [AnyHashable]
        let limit: Int?
        /// The relationships each value comes with.
        let properties: [AnyKeyPath]
        /// What follows it: a ``List``, a ``Count`` or ``Failures``.
        let kind: ObjectIdentifier
        let use: Use

        /// What a list's values are for.
        enum Use {
            /// Plain values, as a fetch returns them.
            case copies
            /// Live ones, as ``Database/Context/fetch(_:live:)`` returns one.
            case live
            /// To know which values there are, and in what order, as each row fetches its own.
            case rows
        }

        init(_ table: String, as kind: any Followed.Type, where predicate: PredicateSQL? = nil, sortedBy order: [String] = [], inSwiftBy sort: [AnyHashable] = [], limit: Int? = nil, including properties: [AnyKeyPath] = [], for use: Use = .copies) {
            self.use = use
            self.sort = sort
            self.table = table
            condition = predicate.map { (predicate: PredicateSQL) -> [String] in [predicate.condition] + predicate.found } ?? []
            // `Data` describes itself by its size alone.
            arguments = predicate?.arguments.map { (argument: any Sendable) -> String in (argument as? Data)?.base64EncodedString() ?? "\(argument)" } ?? []
            self.order = order
            self.limit = limit
            self.properties = properties
            self.kind = ObjectIdentifier(kind)
        }
    }

    /// What a view keeps of the lists it shows, for as long as it is there, so that the context goes on following each however long it is
    /// not read again. A view that shows another list instead lets go of the first.
    package final class Reader {
        /// By what each is for, an object that its ``List`` knows, and that all views of the same list keep.
        fileprivate var lists: [Query.Use: AnyObject] = [:]

        package init() {}
    }

    /// A list, a count or the failures of a type that were fetched, and follow the edits made since: a ``List``, a ``Count`` or ``Failures``. The drafts' connection keeps
    /// them, under its lock.
    protocol Followed: AnyObject {
        /// Whether its readers were told of a change, and none has read it since.
        var isTold: Bool { get set }
        /// How many edits it followed since it was last read.
        var edits: Int { get set }
        /// The tables of the other types it reads, through its predicate or for the values it comes with. A change there runs its query
        /// again, as does any value or relationship more or less.
        var related: Set<String> { get }
        /// Whether a view keeps it, by a ``Reader``.
        var isShown: Bool { get }
        /// Follows the edit of the value with `id`, of its own type, and returns whether what it shows changed, or may have.
        func follow(_ id: Database.Row.ID, in context: Database.Context, drafts: inout Database.Connection) throws -> Bool
        /// Forgets what it shows, so its query runs again.
        func forget()
        /// Whether a view's rows came, went or moved as it followed the last edit, or may have.
        var isMoved: Bool { get }
    }

    /// The most ``Followed`` a context keeps. One more, and it starts over: the next edit tells the readers of all it kept, and those on a
    /// screen are read and kept again.
    private static var followedLimit: Int { 256 }
    /// The most edits a ``Followed`` that no ``Reader`` keeps follows unread. Then its readers are told, changed or not, as only one on a screen is read again: a view
    /// runs its `body` once more for that, over what is kept, and what a view asked before, as a search does for each letter typed, costs
    /// edits no more. Still unread after as many again, it is let go of.
    private static var editsLimit: Int { 16 }

    /// Has whoever reads now told as an edit changes what `query` shows, and returns what follows it: `make()` the first time.
    func register<Kept: Followed>(_ query: Query, drafts: inout Database.Connection, _ make: () -> Kept) -> Kept {
        let kept: Kept? = drafts.followed[query] as? Kept
        if kept == nil, drafts.followed.count >= Self.followedLimit {
            // Those told and never read again are on no screen.
            drafts.followed = drafts.followed.filter { (_: Query, followed: any Followed) -> Bool in !followed.isTold }
            if drafts.followed.count >= Self.followedLimit {
                drafts.dropped.formUnion(drafts.followed.keys)
                drafts.followed.removeAll()
            }
        }
        register(query)
        let followed: Kept = kept ?? make()
        followed.isTold = false
        followed.edits = 0
        drafts.followed[query] = followed
        return followed
    }

    /// Those whose readers to tell of a change, and whether a view's rows came, went or moved in it.
    typealias Told = (queries: [Query], areMoved: Bool)

    /// Has all that is followed take the changes in, and returns those whose readers to tell, once the drafts are released: `values`
    /// changed, and with `isCounted` there are more or fewer values or relationships.
    func follow(_ values: [Database.Relationship.End], isCounted: Bool, drafts: inout Database.Connection) throws -> Told {
        guard isCounted || !values.isEmpty else { return (queries: [], areMoved: false) }
        var areMoved: Bool = false
        var told: [Query] = Array(drafts.dropped)
        drafts.dropped.removeAll()
        for (query, followed): (Query, any Followed) in drafts.followed {
            let isRelated: Bool = !followed.related.isEmpty && (isCounted || values.contains { (value: Database.Relationship.End) -> Bool in followed.related.contains(value.type) })
            let own: [Database.Relationship.End] = values.filter { (value: Database.Relationship.End) -> Bool in value.type == query.table }
            guard isRelated || !own.isEmpty else { continue }
            // Its readers know already. Off screen, nothing reads it again, so it costs no more.
            followed.edits += 1
            if followed.isTold {
                if followed.edits < 2 * Self.editsLimit { followed.forget() } else { drafts.followed[query] = nil }
                continue
            }
            // Many at once are quicker for its query to find.
            if isRelated || own.count > 16 {
                followed.forget()
                if followed.isMoved { areMoved = true }
            } else {
                var isChanged: Bool = false
                for value: Database.Relationship.End in own where try followed.follow(value.id, in: self, drafts: &drafts) {
                    isChanged = true
                    if followed.isMoved { areMoved = true }
                }
                guard isChanged || !followed.isShown && followed.edits >= Self.editsLimit else { continue }
            }
            followed.isTold = true
            told.append(query)
        }
        return (queries: told, areMoved: areMoved)
    }
}

extension Database.Context.Followed {
    var isShown: Bool { false }
    var isMoved: Bool { false }
}

extension Database.Connection {
    /// Runs the query of all that is followed again, as anything may have changed.
    mutating func forgetFollowed() {
        for followed: any Database.Context.Followed in followed.values {
            followed.forget()
            followed.isTold = true
        }
    }
}

// MARK: - Lists

extension Database.Context {
    /// What one list shows, which an edit changes in place where it can.
    final class List<T: Codable & Identifiable>: Followed where T.ID: Encodable {
        var isTold: Bool = false
        var edits: Int = 0
        let related: Set<String>
        /// Whether its predicate selects a value.
        private let matches: (T, inout Database.Connection) throws -> Bool
        private let sort: [(T, T) -> ComparisonResult]
        /// Whether its query leaves the sort to ``sorted(_:)``.
        private let isInSwift: Bool
        private let limit: Int?
        private let properties: [PartialKeyPath<T>]
        private let use: Query.Use
        /// Whether its values, or those they come with, hold objects: see ``Database/Schema/hasObjects``.
        private let hasObjects: Bool
        /// What it shows, nil when its query must run.
        private var values: [T]? = nil
        /// The container's `data_version` that `values` were read at.
        private var version: Int64 = 0
        /// ``Database/Relationship/Owner/copies`` as `values` were read: one copied since must be fetched again.
        private var copies: Int = 0
        /// Where it found the last value edited, which is most often the next one too.
        private var last: Int = 0
        /// What the views that show it keep.
        private weak var shown: AnyObject? = nil
        var isShown: Bool { shown != nil }
        /// Whether it was fetched before, or is a view's own. Only then are its values kept, so one fetched once, as most outside a view are,
        /// holds none.
        private var isFetched: Bool

        init(matches: @escaping (T, inout Database.Connection) throws -> Bool, sortedBy sort: [SortDescriptor<T>], isInSwift: Bool, limit: Int?, including properties: [PartialKeyPath<T>], for use: Query.Use, related: Set<String>, hasObjects: Bool) {
            self.matches = matches
            self.isInSwift = isInSwift
            self.sort = sort.map { (descriptor: SortDescriptor<T>) -> (T, T) -> ComparisonResult in descriptor.composed ?? descriptor.compare }
            self.limit = limit
            self.properties = properties
            self.use = use
            isFetched = use != .copies
            self.related = related
            self.hasObjects = hasObjects
        }

        /// What it shows while the container is at `version`, or nil when its query must run.
        func values(at version: Int64) -> [T]? { version == self.version && copies == Database.Relationship.Owner.copies.load(ordering: .relaxed) ? values : nil }

        /// Keeps `values`, what its query found while the container was at `version`. Those with objects are not kept, as the app can
        /// change one without inserting its value.
        func keep(_ values: [T], at version: Int64) {
            if isFetched, !hasObjects { (self.values, self.version, copies) = (values, version, Database.Relationship.Owner.copies.load(ordering: .relaxed)) }
            isFetched = true
        }

        func forget() { values = nil }

        /// Whether the last edit left each value where it was.
        private var isInPlace: Bool = false
        var isMoved: Bool { use != .copies && (values == nil || !isInPlace) }

        /// Has `reader` keep it, in place of what it kept for the same use.
        func show(to reader: Reader) {
            let shown: AnyObject = shown ?? NSObject()
            self.shown = shown
            reader.lists[use] = shown
        }

        private func order(_ value: T, _ other: T) -> ComparisonResult {
            for compare: (T, T) -> ComparisonResult in sort {
                let order: ComparisonResult = compare(value, other)
                if order != .orderedSame { return order }
            }
            return .orderedSame
        }

        private func compare(_ value: T, _ other: T) throws -> ComparisonResult {
            guard isInSwift else { return order(value, other) }
            return try PredicateSQL.ordering(T.self) { () -> ComparisonResult in order(value, other) }
        }

        /// The first of `values` as its sort has them, at most its limit. Those that sort the same stay in order.
        func sorted(_ values: [T]) throws -> [T] {
            let sorted: [T] = try PredicateSQL.ordering(T.self) { () -> [T] in values.sorted { (value: T, other: T) -> Bool in order(value, other) == .orderedAscending } }
            return limit.map { (limit: Int) -> [T] in Array(sorted.prefix(limit)) } ?? sorted
        }

        func follow(_ id: Database.Row.ID, in context: Database.Context, drafts: inout Database.Connection) throws -> Bool {
            isInPlace = false
            guard var values: [T] = values else { return true }
            // One owner, so a change in place copies nothing that no view holds.
            self.values = nil
            // Read back, as the query would find it.
            let read: T? = try Database.Relationship.Scope.$current.withValue(use == .live ? Database.Relationship.Scope(live: context) : nil) { () throws -> T? in
                try context.value(of: T.self, key: id, drafts: &drafts)
            }
            let value: T? = read.flatMap { (value: T) -> T? in Database.Row.matches(value, id: id) ? value : nil }
            let index: Int?
            if let value {
                let key: T.ID = value.id
                // Two rows can have ids that Swift holds equal, as an accent can be stored in two ways.
                func isShown(_ shown: T) -> Bool { shown.id == key && ((key as? String).map { (key: String) -> Bool in (shown.id as? String)?.utf8.elementsEqual(key.utf8) ?? false } ?? true) }
                index = values.indices.contains(last) && isShown(values[last]) ? last : values.firstIndex(where: isShown)
            } else {
                index = values.firstIndex { (shown: T) -> Bool in Database.Row.matches(shown, id: id) }
            }
            if let index { last = index }
            // Then there may be more that it does not show.
            let isFull: Bool = limit.map { (limit: Int) -> Bool in values.count >= limit } ?? false

            guard let value, try matches(value, &drafts) else {
                guard let index else { self.values = values; return false }
                // The next one takes its place.
                if isFull { return true }
                values.remove(at: index)
                self.values = values
                return true
            }
            if let index, try sort.isEmpty || compare(values[index], value) == .orderedSame {
                try context.include(properties, in: [value], drafts: &drafts)
                values[index] = value
                self.values = values
                isInPlace = true
                return use != .rows
            }
            // Without a sort, only the query places it.
            if sort.isEmpty {
                guard isFull else { return true }
                self.values = values
                return false
            }

            let old: T? = index.map { (index: Int) -> T in values.remove(at: index) }
            var place: Int = 0
            var end: Int = values.count
            while place < end {
                let middle: Int = (place + end) / 2
                switch try compare(values[middle], value) {
                case .orderedAscending: place = middle + 1
                case .orderedDescending: end = middle
                // Only the database knows how their ids sort.
                case .orderedSame: return true
                }
            }
            if isFull, place == values.count {
                guard let old else { self.values = values; return false }
                // Moved past the last, where one it does not show may come first.
                if try compare(old, value) == .orderedAscending { return true }
            }
            try context.include(properties, in: [value], drafts: &drafts)
            values.insert(value, at: place)
            last = place
            if let limit, values.count > limit { values.removeLast() }
            self.values = values
            isInPlace = place == index
            return use != .rows || place != index
        }
    }

    /// The count of the values a predicate selects, told as an edited one starts or stops being one of them.
    final class Count<T: Codable & Identifiable>: Followed where T.ID: Encodable {
        var isTold: Bool = false
        var edits: Int = 0
        let related: Set<String>
        private let matches: (T, inout Database.Connection) throws -> Bool
        /// Whether each value edited since is counted, nil for one that is not there or that the type does not read, as the query counts one
        /// that only the type's own `init(from:)` refuses. The first edit of one tells, as nothing knows what it was before.
        private var isCounted: [Database.Row.ID: Bool?] = [:]

        init(matches: @escaping (T, inout Database.Connection) throws -> Bool, related: Set<String>) {
            self.matches = matches
            self.related = related
        }

        func forget() { isCounted.removeAll() }

        func follow(_ id: Database.Row.ID, in context: Database.Context, drafts: inout Database.Connection) throws -> Bool {
            let isNow: Bool? = try context.value(of: T.self, key: id, drafts: &drafts).map { (value: T) throws -> Bool in try matches(value, &drafts) }
            let was: Bool?? = isCounted.updateValue(isNow, forKey: id)
            return isNow == nil || was != .some(isNow)
        }
    }

    /// Why each stuck value of a type is stuck, told as an edited one becomes stuck, or no longer is.
    final class Failures<T: Codable & Identifiable>: Followed where T.ID: Encodable {
        var isTold: Bool = false
        var edits: Int = 0
        let related: Set<String> = []
        /// What was fetched, nil when it must be again.
        var failures: [Database.Row.ID: Database.Failure]? = nil

        func forget() { failures = nil }

        func follow(_ id: Database.Row.ID, in context: Database.Context, drafts: inout Database.Connection) throws -> Bool {
            guard failures != nil else { return true }
            let isNow: Database.Failure? = try context.failure(of: T.self, key: id, drafts: &drafts)
            guard isNow != failures?[id] else { return false }
            failures?[id] = isNow
            return true
        }
    }
}
