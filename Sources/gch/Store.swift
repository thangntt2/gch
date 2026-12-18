import AppKit
import GchCore
import Observation
import ServiceManagement

/// One group of items in the menu: a configured source or an ad-hoc push source.
struct SourceSection: Identifiable {
    let id: String
    let name: String
    let kind: SourceConfig.Kind
    let items: [Item]
    let hiddenCount: Int
    let error: String?
    let lastUpdated: Date?
    let isFetching: Bool
}

/// An inbox source's fetch status, for the inbox tab's source filter and error lines.
struct InboxSource: Identifiable {
    let id: String
    let name: String
    let unread: Int
    let error: String?
    let isFetching: Bool
    let isPolled: Bool
}

struct Summary: Equatable {
    var running = 0
    var queued = 0
    var waiting = 0
    var unseenFailures = 0
    /// Mean progress of active items that report one.
    var progress: Double?
    var sourceErrors = 0
    var unread = 0

    var active: Int { running + queued }

    var tooltip: String {
        var parts: [String] = []
        if running > 0 { parts.append("\(running) running") }
        if queued > 0 { parts.append("\(queued) queued") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        if unseenFailures > 0 { parts.append("\(unseenFailures) failed") }
        if unread > 0 { parts.append("\(unread) unread") }
        if sourceErrors > 0 { parts.append("\(sourceErrors) source error\(sourceErrors == 1 ? "" : "s")") }
        return parts.isEmpty ? "gch — idle" : "gch — " + parts.joined(separator: ", ")
    }
}

enum ServerStatus: Equatable {
    case disabled
    case starting
    case listening(String)
    case failed(String)
}

@MainActor
@Observable
final class Store {
    static let shared = Store()

    private struct PolledStatus {
        var items: [Item] = []
        var error: String?
        var lastUpdated: Date?
        var isFetching = false
    }

    private(set) var config = AppConfig()
    private(set) var configError: String?
    private(set) var serverStatus: ServerStatus = .disabled
    private var polled: [String: PolledStatus] = [:]
    private var push = PushState()
    private(set) var inbox = InboxState()
    /// Advanced periodically so time-based filtering (hideFinishedAfter) re-evaluates.
    private var clock = Date()
    /// Failures that finished after this point light up the menu bar badge.
    private var seenAt = Date()

    @ObservationIgnored private var runtime = Runtime(config: AppConfig())
    @ObservationIgnored private var pollTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastStates: [String: ItemState] = [:]
    @ObservationIgnored private var finishedSince: [String: Date] = [:]
    @ObservationIgnored private var server: PushServer?
    @ObservationIgnored private var watchers: [FileWatcher] = []
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var loadedConfigData: Data?
    @ObservationIgnored private let notifier = Notifier()

    private init() {}

    // MARK: Lifecycle

    func start() {
        notifier.setUp()
        restorePush()
        restoreInbox()
        do { try ConfigLoader.ensureExists() } catch { configError = "could not create config: \(error.localizedDescription)" }
        if let guide = Bundle.main.url(forResource: "AGENTS", withExtension: "md") {
            try? ConfigLoader.syncAgentGuide(from: guide)  // best effort: never blocks startup
        }
        reloadConfig()
        ticker = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
            Task { @MainActor in Store.shared.tick() }
        }
    }

    func stop() {
        pollTasks.values.forEach { $0.cancel() }
        server?.stop()
        savePush()
        saveInbox()
    }

    private func tick() {
        let now = Date()
        var pushChangedSources = push.expire(now: now)
        let cutoff = now.addingTimeInterval(-config.inbox.keepFor.value)
        for source in config.inboxSources where !source.isPolled {
            if push.removeItems(in: source.id, firstSeenBefore: cutoff) { pushChangedSources.insert(source.id) }
        }
        for source in pushChangedSources {
            pushChanged(source)
        }
        if inbox.prune(keepFor: config.inbox.keepFor.value, now: now) { saveInbox() }
        clock = now
    }

    // MARK: Config

    private func watchConfig() {
        let onChange: @Sendable () -> Void = {
            Task { @MainActor in Store.shared.scheduleReload() }
        }
        watchers = [ConfigLoader.directory, ConfigLoader.file].compactMap { FileWatcher(url: $0, onChange: onChange) }
    }

    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            reloadConfig()
        }
    }

    func reloadConfig(force: Bool = false) {
        // Editors replace the file on save, which drops the watcher; re-arm every time.
        watchConfig()
        let data: Data
        do {
            data = try Data(contentsOf: ConfigLoader.file)
        } catch {
            configError = "could not read \(ConfigLoader.file.path): \(error.localizedDescription)"
            return
        }
        guard force || data != loadedConfigData else { return }
        loadedConfigData = data
        do {
            apply(try ConfigLoader.parse(data))
            configError = nil
        } catch {
            // Keep running with the last good config.
            configError = error.localizedDescription
        }
    }

    private func apply(_ newConfig: AppConfig) {
        let old = config
        config = newConfig
        runtime = Runtime(config: newConfig)

        pollTasks.values.forEach { $0.cancel() }
        pollTasks = [:]
        let polledIDs = Set(newConfig.sources.filter { $0.isPolled && $0.enabled }.map(\.id))
        for id in polled.keys where !polledIDs.contains(id) {
            polled[id] = nil
            track(source: id, items: [])
        }
        for source in newConfig.sources where source.isPolled && source.enabled {
            startPolling(source)
        }

        // Inbox data follows the config: forget sources that are gone or no longer inbox sources.
        let inboxIDs = Set(newConfig.inboxSources.map(\.id))
        var inboxChanged = false
        for id in Set(inbox.sources.keys).union(inbox.synced) where !inboxIDs.contains(id) {
            inbox.removeSource(id)
            inboxChanged = true
        }
        if inboxChanged { saveInbox() }
        for source in newConfig.inboxSources where !source.isPolled {
            syncInbox(source.id, items: push.items(in: source.id))
        }

        if old.push != newConfig.push || server == nil {
            restartServer()
        }
    }

    // MARK: Polling

    private func startPolling(_ source: SourceConfig) {
        pollTasks[source.id] = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh(source)
                try? await Task.sleep(for: .seconds(source.interval.value))
            }
        }
    }

    private func refresh(_ source: SourceConfig) async {
        guard polled[source.id]?.isFetching != true else { return }
        polled[source.id, default: PolledStatus()].isFetching = true
        let result: Result<[Item], Error>
        do {
            result = .success(try await Fetcher.fetch(source, runtime: runtime))
        } catch {
            result = .failure(error)
        }
        // The source may have been removed or changed while the command ran.
        guard config.source(source.id) == source else {
            polled[source.id]?.isFetching = false
            return
        }
        var status = polled[source.id] ?? PolledStatus()
        switch result {
        case .success(let items):
            status.items = items
            status.error = nil
            if source.isInbox {
                syncInbox(source.id, items: items)
            } else {
                track(source: source.id, items: items)
            }
        case .failure(let error):
            status.error = error.localizedDescription  // keep the last good items
        }
        status.lastUpdated = Date()
        status.isFetching = false
        polled[source.id] = status
    }

    func refresh(sourceID: String) {
        guard let source = config.source(sourceID), source.isPolled else { return }
        Task { await refresh(source) }
    }

    func refreshAll() {
        for source in config.sources where source.isPolled && source.enabled {
            Task { await refresh(source) }
        }
    }

    // MARK: Transitions & notifications

    private func key(_ source: String, _ id: String) -> String { source + "\u{1F}" + id }

    /// Records states, fires notifications for transitions, tracks when items finished.
    private func track(source: String, items: [Item]) {
        let now = Date()
        let prefix = source + "\u{1F}"
        var seen = Set<String>()
        for item in items {
            let k = key(source, item.id)
            seen.insert(k)
            let previous = lastStates[k]
            if let previous, previous != item.state, !previous.isTerminal,
               config.notifications.enabled, config.notifications.states.contains(item.state) {
                notifier.notify(item: item, sourceName: displayName(for: source))
            }
            lastStates[k] = item.state
            if item.state.isTerminal {
                if finishedSince[k] == nil || previous.map({ !$0.isTerminal }) == true {
                    finishedSince[k] = item.finishedAt ?? now
                }
            } else {
                finishedSince[k] = nil
            }
        }
        for k in lastStates.keys where k.hasPrefix(prefix) && !seen.contains(k) {
            lastStates[k] = nil
            finishedSince[k] = nil
        }
    }

    func markSeen() {
        seenAt = Date()
    }

    // MARK: View model

    private func displayName(for source: String) -> String {
        config.source(source)?.displayName ?? source
    }

    private func visible(_ items: [Item], source: String) -> (shown: [Item], hidden: Int) {
        guard let hideAfter = config.hideFinishedAfter?.value else { return (items, 0) }
        let cutoff = clock.addingTimeInterval(-hideAfter)
        let shown = items.filter { item in
            guard item.state.isTerminal else { return true }
            return (finishedSince[key(source, item.id)] ?? item.finishedAt ?? clock) > cutoff
        }
        return (shown, items.count - shown.count)
    }

    var sections: [SourceSection] {
        var result: [SourceSection] = []
        var listed = Set<String>()
        for source in config.sources where source.enabled {
            listed.insert(source.id)
            guard !source.isInbox else { continue }
            if source.isPolled {
                let status = polled[source.id] ?? PolledStatus()
                let (shown, hidden) = visible(status.items, source: source.id)
                result.append(SourceSection(
                    id: source.id, name: source.displayName, kind: source.type, items: shown, hiddenCount: hidden,
                    error: status.error, lastUpdated: status.lastUpdated, isFetching: status.isFetching))
            } else {
                result.append(pushSection(source.id, name: source.displayName))
            }
        }
        let inboxIDs = Set(config.sources.filter(\.isInbox).map(\.id))
        for id in push.sourceIDs where !listed.contains(id) && !inboxIDs.contains(id) {
            result.append(pushSection(id, name: id))
        }
        return result
    }

    private func pushSection(_ id: String, name: String) -> SourceSection {
        let (shown, hidden) = visible(push.items(in: id), source: id)
        let updated = push.sources[id]?.values.map(\.updatedAt).max()
        return SourceSection(id: id, name: name, kind: .push, items: shown, hiddenCount: hidden,
                             error: nil, lastUpdated: updated, isFetching: false)
    }

    var summary: Summary {
        var summary = Summary()
        var progress: [Double] = []
        for section in sections {
            if section.error != nil { summary.sourceErrors += 1 }
            for item in section.items {
                switch item.state {
                case .running: summary.running += 1
                case .queued: summary.queued += 1
                case .waiting: summary.waiting += 1
                case .failed:
                    if let since = finishedSince[key(section.id, item.id)], since > seenAt { summary.unseenFailures += 1 }
                default: break
                }
                if item.state.isActive, let p = item.progress { progress.append(p) }
            }
        }
        summary.progress = progress.isEmpty ? nil : progress.reduce(0, +) / Double(progress.count)
        for source in inboxSources {
            summary.unread += source.unread
            if source.error != nil { summary.sourceErrors += 1 }
        }
        return summary
    }

    var configPath: String { ConfigLoader.file.path }

    func openConfig() {
        NSWorkspace.shared.open(ConfigLoader.file)
    }

    // MARK: Launch at login

    var launchAtLoginAvailable: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    var launchAtLogin: Bool {
        get {
            access(keyPath: \.clock)
            return SMAppService.mainApp.status == .enabled
        }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                configError = "launch at login: \(error.localizedDescription)"
            }
            clock = Date()
        }
    }

    // MARK: Push API

    private func restartServer() {
        server?.stop()
        server = nil
        guard config.push.enabled else {
            serverStatus = .disabled
            return
        }
        let host = config.push.host, port = config.push.port
        serverStatus = .starting
        do {
            let server = try PushServer(host: host, port: UInt16(port)) { request in
                await Store.shared.handle(request)
            }
            server.start { state in
                Task { @MainActor in Store.shared.serverStatus = state }
            }
            self.server = server
        } catch {
            serverStatus = .failed(error.localizedDescription)
        }
    }

    private struct SourceDTO: Encodable {
        let id: String
        let name: String
        let type: String
        let error: String?
        let lastUpdated: Date?
        let items: [Item]
    }

    func handle(_ request: HTTPRequest) -> HTTPResponse {
        if let token = config.push.token, request.headers["authorization"] != "Bearer \(token)" {
            return .error(401, "missing or invalid bearer token")
        }
        let s = request.segments
        guard s.first == "v1" else { return .error(404, "not found; API lives under /v1") }

        switch (request.method, s.count) {
        case ("GET", 2) where s[1] == "health":
            return .ok()

        case ("GET", 2) where s[1] == "items":
            let sources = sections.map { section in
                SourceDTO(id: section.id, name: section.name, type: section.kind.rawValue, error: section.error,
                          lastUpdated: section.lastUpdated, items: section.items)
            }
            return .json(200, ["sources": sources])

        case ("GET", 2) where s[1] == "inbox":
            let all = request.query["all"] == "1" || request.query["all"] == "true"
            let names = Dictionary(uniqueKeysWithValues: config.inboxSources.map { ($0.id, $0.displayName) })
            let entries = inboxEntries(source: request.query["source"], unreadOnly: !all).map {
                InboxEntryDTO(source: $0.source, sourceName: names[$0.source] ?? $0.source, unread: $0.isUnread,
                              gone: $0.isGone, firstSeen: $0.firstSeen, item: $0.item)
            }
            return .json(200, ["entries": entries])

        case ("POST", _) where s.count >= 3 && s[1] == "inbox":
            return inboxAction(s)

        case ("POST", 2) where s[1] == "items":
            return pushItems(request, source: request.query["source"] ?? "push", replace: false)

        case ("POST", 2) where s[1] == "refresh":
            refreshAll()
            return .ok()

        case ("POST", 4) where s[1] == "sources" && s[3] == "items",
             ("PUT", 4) where s[1] == "sources" && s[3] == "items":
            return pushItems(request, source: s[2], replace: request.method == "PUT")

        case ("POST", 4) where s[1] == "sources" && s[3] == "refresh":
            guard config.source(s[2])?.isPolled == true else { return .error(404, "no polled source \"\(s[2])\"") }
            refresh(sourceID: s[2])
            return .ok()

        case ("DELETE", 5) where s[1] == "sources" && s[3] == "items":
            guard push.remove(id: s[4], from: s[2]) else { return .error(404, "no item \"\(s[4])\" in \"\(s[2])\"") }
            pushChanged(s[2])
            return .ok()

        case ("DELETE", 3) where s[1] == "sources":
            guard push.removeSource(s[2]) else { return .error(404, "no push source \"\(s[2])\"") }
            pushChanged(s[2])
            return .ok()

        default:
            return .error(404, "no route for \(request.method) \(request.path)")
        }
    }

    private func pushItems(_ request: HTTPRequest, source: String, replace: Bool) -> HTTPResponse {
        guard SourceID.isValid(source) else {
            return .error(400, "source id may only contain letters, digits, '.', '_' and '-'")
        }
        if config.source(source)?.isPolled == true {
            return .error(409, "\"\(source)\" is a polled source; push to a different id")
        }
        let patches: [ItemPatch]
        do {
            patches = try Snapshot.patches(from: request.body)
        } catch {
            return .error(400, error.localizedDescription)
        }
        if replace {
            push.replace(patches, in: source)
        } else {
            push.upsert(patches, into: source)
        }
        pushChanged(source)
        return .json(200, PushResult(ok: true, source: source, count: patches.count))
    }

    func dismiss(itemID: String, source: String) {
        if push.remove(id: itemID, from: source) { pushChanged(source) }
    }

    func clearPushSource(_ source: String) {
        if push.removeSource(source) { pushChanged(source) }
    }

    private func pushChanged(_ source: String) {
        if config.source(source)?.isInbox == true {
            syncInbox(source, items: push.items(in: source))
        } else {
            track(source: source, items: push.items(in: source))
        }
        savePush()
    }

    // MARK: Inbox

    var hasInbox: Bool { !config.inboxSources.isEmpty }

    var inboxSources: [InboxSource] {
        config.inboxSources.map { source in
            let status = polled[source.id]
            return InboxSource(id: source.id, name: source.displayName, unread: inbox.unreadCount(sources: [source.id]),
                               error: status?.error, isFetching: status?.isFetching ?? false, isPolled: source.isPolled)
        }
    }

    func inboxEntries(source: String?, unreadOnly: Bool) -> [InboxEntry] {
        let ids = source.map { Set([$0]) } ?? Set(config.inboxSources.map(\.id))
        return inbox.entries(sources: ids, unreadOnly: unreadOnly)
    }

    private func syncInbox(_ sourceID: String, items: [Item]) {
        guard let source = config.source(sourceID), source.isInbox else { return }
        let before = inbox
        let result = inbox.sync(source: sourceID, items: items, backfill: source.backfill, onGone: source.onGone)
        if inbox != before { saveInbox() }
        if !result.isBackfill, !result.added.isEmpty, source.notify, config.notifications.enabled {
            notifier.notify(newEntries: result.added, sourceName: source.displayName)
        }
    }

    func setRead(_ entry: InboxEntry, _ read: Bool = true) {
        if inbox.markRead(entry.item.id, in: entry.source, read: read) { saveInbox() }
    }

    func archive(_ entry: InboxEntry) {
        if inbox.archive(entry.item.id, in: entry.source) { saveInbox() }
    }

    func markAllRead(source: String?) {
        if inbox.markAllRead(source: source) > 0 { saveInbox() }
    }

    /// Opens the entry's link and marks it read.
    func open(_ entry: InboxEntry) {
        setRead(entry)
        guard let raw = entry.item.url, let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }

    func refreshInbox(source: String?) {
        for s in config.inboxSources where s.isPolled && (source == nil || s.id == source) {
            refresh(sourceID: s.id)
        }
    }

    private var inboxFile: URL {
        URL.applicationSupportDirectory.appending(path: "gch/inbox.json")
    }

    private func restoreInbox() {
        guard let data = try? Data(contentsOf: inboxFile), let state = try? InboxState.decode(data) else { return }
        inbox = state
    }

    private func saveInbox() {
        do {
            try FileManager.default.createDirectory(at: inboxFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try inbox.encoded().write(to: inboxFile, options: .atomic)
        } catch {
            NSLog("gch: could not save inbox: \(error)")
        }
    }

    private struct InboxEntryDTO: Encodable {
        let source: String
        let sourceName: String
        let unread: Bool
        let gone: Bool
        let firstSeen: Date
        let item: Item
    }

    private func inboxAction(_ s: [String]) -> HTTPResponse {
        // /v1/inbox/read                     all read
        // /v1/inbox/{source}/read            source read
        // /v1/inbox/{source}/{id}/{action}   read | unread | archive
        let action = s.last ?? ""
        if s.count == 3 || s.count == 4 {
            guard action == "read" else { return .error(404, "unknown inbox action \"\(action)\"") }
            let source = s.count == 4 ? s[2] : nil
            if let source, config.source(source)?.isInbox != true { return .error(404, "no inbox source \"\(source)\"") }
            markAllRead(source: source)
            return .ok()
        }
        guard s.count == 5 else { return .error(404, "not found") }
        guard let entry = inbox.sources[s[2]]?[s[3]] else { return .error(404, "no inbox entry \"\(s[3])\" in \"\(s[2])\"") }
        switch action {
        case "read": setRead(entry)
        case "unread": setRead(entry, false)
        case "archive": archive(entry)
        default: return .error(404, "unknown inbox action \"\(action)\" (read, unread, archive)")
        }
        return .ok()
    }

    // MARK: Push persistence (survives restarts)

    private var pushFile: URL {
        URL.applicationSupportDirectory.appending(path: "gch/push.json")
    }

    private func restorePush() {
        guard let data = try? Data(contentsOf: pushFile), let state = try? PushState.decode(data) else { return }
        push = state
        _ = push.expire()
        for source in push.sourceIDs {
            // Seed states silently so restored items don't notify.
            for item in push.items(in: source) { lastStates[key(source, item.id)] = item.state }
            track(source: source, items: push.items(in: source))
        }
    }

    private func savePush() {
        do {
            try FileManager.default.createDirectory(at: pushFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try push.encoded().write(to: pushFile, options: .atomic)
        } catch {
            NSLog("gch: could not save push state: \(error)")
        }
    }
}

private struct PushResult: Encodable {
    let ok: Bool
    let source: String
    let count: Int
}
