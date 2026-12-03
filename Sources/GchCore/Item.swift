import Foundation

/// Lifecycle state of a tracked item.
public enum ItemState: String, Codable, Sendable, CaseIterable {
    case queued, running, waiting, succeeded, failed, stopped, unknown

    public var isTerminal: Bool { self == .succeeded || self == .failed || self == .stopped }
    public var isActive: Bool { self == .queued || self == .running }

    /// Common upstream spellings, so transforms can pass states through (e.g. Glue's STARTING / TIMEOUT).
    static let aliases: [String: ItemState] = [
        "pending": .queued, "starting": .queued, "submitted": .queued, "scheduled": .queued,
        "in_progress": .running, "in-progress": .running, "active": .running, "busy": .running, "stopping": .running,
        "idle": .waiting, "blocked": .waiting, "paused": .waiting, "needs_input": .waiting,
        "success": .succeeded, "successful": .succeeded, "done": .succeeded, "complete": .succeeded,
        "completed": .succeeded, "passed": .succeeded, "ok": .succeeded,
        "error": .failed, "errored": .failed, "failure": .failed, "timeout": .failed, "timed_out": .failed,
        "cancelled": .stopped, "canceled": .stopped, "aborted": .stopped, "killed": .stopped,
    ]

    public init(lenient raw: String) {
        let key = raw.trimmingCharacters(in: .whitespaces).lowercased()
        self = ItemState(rawValue: key) ?? Self.aliases[key] ?? .unknown
    }

    public init(from decoder: Decoder) throws {
        self.init(lenient: try decoder.singleValueContainer().decode(String.self))
    }
}

/// One tracked unit of work: a job run, a session, a build...
public struct Item: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var state: ItemState
    public var subtitle: String?
    public var detail: String?
    public var url: String?
    /// 0...1, nil = indeterminate.
    public var progress: Double?
    public var startedAt: Date?
    public var finishedAt: Date?
    public var eta: Date?
    /// Push items only: seconds after the last update before the item expires.
    public var ttl: Double?
    /// Inbox: when the thing happened (created, assigned, published). Sorts the inbox.
    public var date: Date?
    /// Inbox: who it's from.
    public var author: String?

    enum CodingKeys: String, CodingKey {
        case id, title, state, subtitle, detail, url, progress, startedAt, finishedAt, eta, ttl, date, author
    }

    public init(id: String, title: String? = nil, state: ItemState = .unknown) {
        self.id = id
        self.title = title ?? id
        self.state = state
    }

    public init(_ patch: ItemPatch) {
        self.init(id: patch.id, title: patch.title, state: patch.state ?? .unknown)
        apply(patch)
    }

    public init(from decoder: Decoder) throws {
        self.init(try ItemPatch(from: decoder))
    }

    public mutating func apply(_ patch: ItemPatch) {
        if let title = patch.title { self.title = title }
        if let state = patch.state { self.state = state }
        subtitle = patch.subtitle.applied(to: subtitle)
        detail = patch.detail.applied(to: detail)
        url = patch.url.applied(to: url)
        progress = patch.progress.applied(to: progress).flatMap(Self.normalizeProgress)
        startedAt = patch.startedAt.applied(to: startedAt)
        finishedAt = patch.finishedAt.applied(to: finishedAt)
        eta = patch.eta.applied(to: eta)
        ttl = patch.ttl.applied(to: ttl)
        date = patch.date.applied(to: date)
        author = patch.author.applied(to: author)
    }

    /// Accepts 0...1; values above 1 are read as percent.
    static func normalizeProgress(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        let fraction = value > 1 ? value / 100 : value
        return min(max(fraction, 0), 1)
    }
}

/// A field in a partial update: missing keys keep the old value, explicit `null` clears it.
public enum Patch<Value: Sendable & Equatable>: Sendable, Equatable {
    case absent, clear, set(Value)

    public func applied(to current: Value?) -> Value? {
        switch self {
        case .absent: return current
        case .clear: return nil
        case .set(let value): return value
        }
    }

    public var value: Value? {
        if case .set(let value) = self { return value }
        return nil
    }
}

/// Decoded form of an item where every field except `id` may be missing.
/// Snapshots turn patches into fresh items; the push API merges them into existing ones.
public struct ItemPatch: Decodable, Sendable, Equatable {
    public var id: String
    public var title: String?
    public var state: ItemState?
    public var subtitle: Patch<String> = .absent
    public var detail: Patch<String> = .absent
    public var url: Patch<String> = .absent
    public var progress: Patch<Double> = .absent
    public var startedAt: Patch<Date> = .absent
    public var finishedAt: Patch<Date> = .absent
    public var eta: Patch<Date> = .absent
    public var ttl: Patch<Double> = .absent
    public var date: Patch<Date> = .absent
    public var author: Patch<String> = .absent

    public init(id: String, title: String? = nil, state: ItemState? = nil) {
        self.id = id
        self.title = title
        self.state = state
    }

    private typealias Container = KeyedDecodingContainer<Item.CodingKeys>

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Item.CodingKeys.self)
        if let s = try? c.decode(String.self, forKey: .id), !s.isEmpty {
            id = s
        } else if let n = try? c.decode(Int.self, forKey: .id) {
            id = String(n)
        } else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: c.codingPath, debugDescription: "every item needs a non-empty \"id\""))
        }
        title = Self.string(c, .title).value
        state = Self.string(c, .state).value.map(ItemState.init(lenient:))
        subtitle = Self.string(c, .subtitle)
        detail = Self.string(c, .detail)
        url = Self.string(c, .url)
        progress = Self.number(c, .progress)
        startedAt = Self.date(c, .startedAt)
        finishedAt = Self.date(c, .finishedAt)
        eta = Self.date(c, .eta)
        ttl = Self.number(c, .ttl)
        date = Self.date(c, .date)
        author = Self.string(c, .author)
    }

    private static func string(_ c: Container, _ key: Item.CodingKeys) -> Patch<String> {
        guard c.contains(key) else { return .absent }
        if (try? c.decodeNil(forKey: key)) == true { return .clear }
        if let s = try? c.decode(String.self, forKey: key) { return .set(s) }
        if let n = try? c.decode(Int.self, forKey: key) { return .set(String(n)) }
        if let n = try? c.decode(Double.self, forKey: key) { return .set(String(n)) }
        return .absent
    }

    private static func number(_ c: Container, _ key: Item.CodingKeys) -> Patch<Double> {
        guard c.contains(key) else { return .absent }
        if (try? c.decodeNil(forKey: key)) == true { return .clear }
        if let n = try? c.decode(Double.self, forKey: key) { return .set(n) }
        if let s = try? c.decode(String.self, forKey: key), let n = Double(s) { return .set(n) }
        return .absent
    }

    private static func date(_ c: Container, _ key: Item.CodingKeys) -> Patch<Date> {
        guard c.contains(key) else { return .absent }
        if (try? c.decodeNil(forKey: key)) == true { return .clear }
        if let n = try? c.decode(Double.self, forKey: key) { return .set(FlexibleDate.fromEpoch(n)) }
        if let s = try? c.decode(String.self, forKey: key), let d = FlexibleDate.parse(s) { return .set(d) }
        return .absent
    }
}

/// Date parsing that tolerates what CLIs actually print.
public enum FlexibleDate {
    public static func fromEpoch(_ value: Double) -> Date {
        // Values this large are milliseconds (seconds would be past year 5000).
        Date(timeIntervalSince1970: value > 100_000_000_000 ? value / 1000 : value)
    }

    public static func parse(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        if let n = Double(s) { return fromEpoch(n) }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = formatter.date(from: s) { return d }
        formatter.formatOptions = [.withInternetDateTime]
        if let d = formatter.date(from: s) { return d }

        // Microsecond fractions (AWS CLI, Python) trip the formatter: parse without, add back.
        var text = s
        var fraction = 0.0
        if let r = text.range(of: #"\.\d+"#, options: .regularExpression) {
            fraction = Double("0" + text[r]) ?? 0
            text.removeSubrange(r)
        }
        if let d = formatter.date(from: text) { return d + fraction }
        // No timezone: assume UTC.
        if let d = formatter.date(from: text + "Z") { return d + fraction }
        return nil
    }
}
