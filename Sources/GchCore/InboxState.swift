import Foundation

/// One thing in the inbox. Sources only report what exists now; read/archived/gone are gch's own.
public struct InboxEntry: Codable, Sendable, Equatable {
    public var source: String
    public var item: Item
    /// When gch first saw the id. Retention counts from here.
    public var firstSeen: Date
    public var readAt: Date?
    public var archivedAt: Date?
    /// When the source stopped listing the item (nil = still listed).
    public var goneAt: Date?

    public var isUnread: Bool { readAt == nil && archivedAt == nil }
    public var isArchived: Bool { archivedAt != nil }
    public var isGone: Bool { goneAt != nil }
    /// Newest first in the list: the item's own date, else when gch saw it.
    public var sortDate: Date { item.date ?? firstSeen }
}

/// What a sync found: entries that just arrived unread. Backfill syncs never notify.
public struct InboxSyncResult: Sendable, Equatable {
    public var added: [InboxEntry] = []
    public var isBackfill = false
}

/// The notification inbox, keyed by source then item id. Turns snapshots into "what's new".
public struct InboxState: Codable, Sendable, Equatable {
    public private(set) var sources: [String: [String: InboxEntry]] = [:]
    /// Sources that completed their first sync; later syncs only add new ids as unread.
    public private(set) var synced: Set<String> = []

    public init() {}

    // MARK: Sync

    /// Applies a source's current snapshot. New ids become unread entries; on the very first sync only
    /// the newest `backfill` of them are unread and the rest are archived, so they never show up as new later.
    @discardableResult
    public mutating func sync(source: String, items: [Item], backfill: Int, onGone: SourceConfig.GonePolicy,
                              now: Date = Date()) -> InboxSyncResult {
        var entries = sources[source] ?? [:]
        var result = InboxSyncResult(isBackfill: !synced.contains(source))
        var listed = Set<String>()

        // Newest first, so the backfill keeps the most recent. Undated items keep the source's order, after dated ones.
        let ordered = items.enumerated().sorted { a, b in
            switch (a.element.date, b.element.date) {
            case let (da?, db?) where da != db: return da > db
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)

        var backfilled = 0
        for item in ordered where listed.insert(item.id).inserted {
            if var entry = entries[item.id] {
                entry.item = item
                entry.goneAt = nil
                entries[item.id] = entry
                continue
            }
            var entry = InboxEntry(source: source, item: item, firstSeen: now)
            if result.isBackfill {
                if backfilled < backfill {
                    backfilled += 1
                } else {
                    entry.archivedAt = now
                }
            }
            entries[item.id] = entry
            if entry.isUnread { result.added.append(entry) }
        }

        for (id, entry) in entries where !listed.contains(id) {
            let remove = switch onGone {
            case .drop: true
            case .keep: false
            case .auto: !entry.isUnread
            }
            if remove {
                entries[id] = nil
            } else if entry.goneAt == nil {
                entries[id]?.goneAt = now
            }
        }

        sources[source] = entries.isEmpty ? nil : entries
        synced.insert(source)
        return result
    }

    /// Forgets a source entirely (it was removed from the config or stopped being an inbox source).
    public mutating func removeSource(_ source: String) {
        sources[source] = nil
        synced.remove(source)
    }

    /// Entries first seen before `now - keepFor` leave the inbox: still-listed ones are archived (so they
    /// don't come back as new), gone ones are deleted. Returns whether anything changed.
    @discardableResult
    public mutating func prune(keepFor: TimeInterval, now: Date = Date()) -> Bool {
        let cutoff = now.addingTimeInterval(-keepFor)
        var changed = false
        for (source, entries) in sources {
            var kept = entries
            for (id, entry) in entries where entry.firstSeen < cutoff {
                if entry.isGone {
                    kept[id] = nil
                    changed = true
                } else if !entry.isArchived {
                    kept[id]?.archivedAt = now
                    changed = true
                }
            }
            sources[source] = kept.isEmpty ? nil : kept
        }
        return changed
    }

    // MARK: Actions

    @discardableResult
    public mutating func markRead(_ id: String, in source: String, read: Bool = true, now: Date = Date()) -> Bool {
        guard let entry = sources[source]?[id], (entry.readAt != nil) != read else { return false }
        sources[source]?[id]?.readAt = read ? now : nil
        return true
    }

    /// Marks every unread entry read, optionally only in one source. Returns how many changed.
    @discardableResult
    public mutating func markAllRead(source: String? = nil, now: Date = Date()) -> Int {
        var count = 0
        for (sourceID, entries) in sources where source == nil || source == sourceID {
            for (id, entry) in entries where entry.isUnread {
                sources[sourceID]?[id]?.readAt = now
                count += 1
            }
        }
        return count
    }

    /// Hides an entry. It stays known (unless already gone from its source), so it never comes back as new.
    @discardableResult
    public mutating func archive(_ id: String, in source: String, now: Date = Date()) -> Bool {
        guard let entry = sources[source]?[id], !entry.isArchived else { return false }
        if entry.isGone {
            sources[source]?[id] = nil
            if sources[source]?.isEmpty == true { sources[source] = nil }
        } else {
            sources[source]?[id]?.archivedAt = now
            if entry.readAt == nil { sources[source]?[id]?.readAt = now }
        }
        return true
    }

    // MARK: Queries

    /// Visible (not archived) entries, newest first.
    public func entries(sources filter: Set<String>? = nil, unreadOnly: Bool = false) -> [InboxEntry] {
        var result: [InboxEntry] = []
        for (source, entries) in sources where filter?.contains(source) ?? true {
            result += entries.values.filter { !$0.isArchived && (!unreadOnly || $0.isUnread) }
        }
        return result.sorted { a, b in
            if a.sortDate != b.sortDate { return a.sortDate > b.sortDate }
            if a.source != b.source { return a.source < b.source }
            return a.item.id < b.item.id
        }
    }

    public func unreadCount(sources filter: Set<String>? = nil) -> Int {
        var count = 0
        for (source, entries) in sources where filter?.contains(source) ?? true {
            count += entries.values.filter(\.isUnread).count
        }
        return count
    }

    // MARK: Persistence

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> InboxState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(InboxState.self, from: data)
    }
}
