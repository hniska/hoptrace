import Foundation

/// A note that the user put on the timeline of one target.
public struct TimelineComment: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var target: UUID
    /// The time on the timeline that the comment points at.
    public var time: Date
    public var text: String
    public var created: Date
    /// Who wrote the comment. Nil when not known (older files decode with nil).
    public var author: String?

    public init(id: UUID = UUID(), target: UUID, time: Date, text: String, created: Date = Date(), author: String? = nil) {
        self.author = author
        self.id = id
        self.target = target
        self.time = time
        self.text = text
        self.created = created
    }
}

/// Timeline comments in a JSON file (separate from the history database).
/// Every change is written at once, atomically. A missing or corrupt file gives an empty store.
public final class CommentStore: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private var items: [TimelineComment] = []

    public init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url) {
            let d = JSONDecoder()
            d.dateDecodingStrategy = .secondsSince1970
            items = (try? d.decode([TimelineComment].self, from: data)) ?? []
        }
    }

    public var all: [TimelineComment] { locked { items } }

    @discardableResult
    public func add(target: UUID, time: Date, text: String, author: String? = nil) -> TimelineComment {
        let c = TimelineComment(target: target, time: time, text: text, author: author)
        locked { items.append(c); save() }
        return c
    }

    /// Changes the text (and the time, when given) of a comment.
    public func edit(_ id: UUID, text: String, time: Date? = nil) {
        locked {
            guard let i = items.firstIndex(where: { $0.id == id }) else { return }
            items[i].text = text
            if let time { items[i].time = time }
            save()
        }
    }

    public func delete(_ id: UUID) {
        locked { items.removeAll { $0.id == id }; save() }
    }

    public func delete(target: UUID) {
        locked {
            let n = items.count
            items.removeAll { $0.target == target }
            if items.count != n { save() }
        }
    }

    /// Comments of one target, sorted by time. `from` and `to` are inclusive; nil = no limit.
    public func comments(target: UUID, from: Date? = nil, to: Date? = nil) -> [TimelineComment] {
        locked { items.filter { $0.target == target } }
        .filter { c in (from.map { c.time >= $0 } ?? true) && (to.map { c.time <= $0 } ?? true) }
        .sorted { $0.time < $1.time }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    /// Call with the lock held.
    private func save() {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? e.encode(items) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
