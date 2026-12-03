import Foundation

public struct PushEntry: Codable, Sendable, Equatable {
    public var item: Item
    public var firstSeen: Date
    public var updatedAt: Date
}

/// Items received through the push API, grouped by source id.
public struct PushState: Codable, Sendable, Equatable {
    public private(set) var sources: [String: [String: PushEntry]] = [:]

    public init() {}

    public var sourceIDs: [String] { sources.keys.sorted() }

    /// Merges patches: new ids are created, existing ones updated field by field.
    public mutating func upsert(_ patches: [ItemPatch], into source: String, now: Date = Date()) {
        var entries = sources[source] ?? [:]
        for patch in patches {
            if var entry = entries[patch.id] {
                entry.item.apply(patch)
                entry.updatedAt = now
                entries[patch.id] = entry
            } else {
                entries[patch.id] = PushEntry(item: Item(patch), firstSeen: now, updatedAt: now)
            }
        }
        sources[source] = entries
    }

    /// Replaces the source's items with exactly these (a full snapshot).
    public mutating func replace(_ patches: [ItemPatch], in source: String, now: Date = Date()) {
        let old = sources[source] ?? [:]
        var entries: [String: PushEntry] = [:]
        for patch in patches {
            entries[patch.id] = PushEntry(item: Item(patch), firstSeen: old[patch.id]?.firstSeen ?? now, updatedAt: now)
        }
        sources[source] = entries
    }

    @discardableResult
    public mutating func remove(id: String, from source: String) -> Bool {
        guard sources[source]?.removeValue(forKey: id) != nil else { return false }
        if sources[source]?.isEmpty == true { sources[source] = nil }
        return true
    }

    @discardableResult
    public mutating func removeSource(_ source: String) -> Bool {
        sources.removeValue(forKey: source) != nil
    }

    /// Drops items whose ttl has elapsed since their last update. Returns the sources that changed.
    public mutating func expire(now: Date = Date()) -> Set<String> {
        var changed = Set<String>()
        for (source, entries) in sources {
            let kept = entries.filter { _, entry in
                guard let ttl = entry.item.ttl else { return true }
                return entry.updatedAt.addingTimeInterval(ttl) > now
            }
            if kept.count != entries.count {
                changed.insert(source)
                sources[source] = kept.isEmpty ? nil : kept
            }
        }
        return changed
    }

    /// Drops a source's items first seen before `cutoff`. Returns whether anything was removed.
    @discardableResult
    public mutating func removeItems(in source: String, firstSeenBefore cutoff: Date) -> Bool {
        guard let entries = sources[source] else { return false }
        let kept = entries.filter { $0.value.firstSeen >= cutoff }
        guard kept.count != entries.count else { return false }
        sources[source] = kept.isEmpty ? nil : kept
        return true
    }

    /// Newest first (by startedAt, falling back to when gch first saw the item).
    public func items(in source: String) -> [Item] {
        (sources[source] ?? [:]).values
            .sorted { a, b in
                let da = a.item.startedAt ?? a.firstSeen, db = b.item.startedAt ?? b.firstSeen
                return da != db ? da > db : a.item.id < b.item.id
            }
            .map(\.item)
    }

    // MARK: Persistence

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> PushState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PushState.self, from: data)
    }
}
