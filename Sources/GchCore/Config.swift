import Foundation
import Yams

/// A duration written as a number of seconds or with a unit: 500ms, 30s, 5m, 1h, 1d.
public struct Seconds: Decodable, Sendable, Equatable, Hashable {
    public var value: Double

    public init(_ value: Double) { self.value = value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let n = try? c.decode(Double.self) {
            value = n
            return
        }
        let s = try c.decode(String.self)
        guard let n = Seconds.parse(s) else {
            throw DecodingError.dataCorruptedError(
                in: c, debugDescription: "invalid duration \"\(s)\" (use e.g. 500ms, 30s, 5m, 1h)")
        }
        value = n
    }

    public static func parse(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        let units: [(String, Double)] = [("ms", 0.001), ("s", 1), ("m", 60), ("h", 3600), ("d", 86400)]
        for (unit, factor) in units where s.hasSuffix(unit) {
            if let n = Double(s.dropLast(unit.count).trimmingCharacters(in: .whitespaces)) { return n * factor }
        }
        return Double(s)
    }
}

public struct SourceConfig: Decodable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Decodable, Sendable {
        /// Run a shell command, read JSON from stdout.
        case command
        /// Fetch a URL, read JSON from the response body.
        case http
        /// Items arrive through the push API; config only sets name and order.
        case push
    }

    public var id: String
    public var name: String?
    public var type: Kind
    public var command: String?
    public var url: String?
    public var method: String?
    public var headers: [String: String]?
    public var body: String?
    /// Shell command that receives the raw output on stdin and prints gch JSON.
    public var transform: String?
    public var interval: Seconds
    public var timeout: Seconds
    public var env: [String: String]?
    public var enabled: Bool
    /// Which tab shows the source: progress of jobs, or the notification inbox.
    public var view: View
    /// Inbox: how many items the first sync shows as unread (newest first); the rest are archived.
    public var backfill: Int
    /// Inbox: what happens to an entry when the source stops reporting it.
    public var onGone: GonePolicy
    /// Inbox: notify about new items.
    public var notify: Bool

    public enum View: String, Decodable, Sendable {
        case jobs, inbox
    }

    public enum GonePolicy: String, Decodable, Sendable {
        /// Unread entries stay (marked gone), read ones are removed.
        case auto
        /// Entries stay, marked gone, until retention removes them.
        case keep
        /// Entries are removed right away.
        case drop
    }

    public static let defaultBackfill = 100

    public var displayName: String { name ?? id }
    public var isPolled: Bool { type != .push }
    public var isInbox: Bool { view == .inbox }

    enum CodingKeys: String, CodingKey {
        case id, name, type, command, url, method, headers, body, transform, interval, timeout, env, enabled
        case view, backfill, onGone, notify
    }

    public init(id: String, type: Kind, command: String? = nil, url: String? = nil, transform: String? = nil,
                interval: Double = 30, timeout: Double = 30) {
        self.id = id
        self.type = type
        self.command = command
        self.url = url
        self.transform = transform
        self.interval = Seconds(interval)
        self.timeout = Seconds(timeout)
        self.enabled = true
        self.view = .jobs
        self.backfill = Self.defaultBackfill
        self.onGone = .auto
        self.notify = true
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        method = try c.decodeIfPresent(String.self, forKey: .method)
        headers = try c.decodeIfPresent([String: String].self, forKey: .headers)
        body = try c.decodeIfPresent(String.self, forKey: .body)
        transform = try c.decodeIfPresent(String.self, forKey: .transform)
        env = try c.decodeIfPresent([String: String].self, forKey: .env)
        interval = try c.decodeIfPresent(Seconds.self, forKey: .interval) ?? Seconds(30)
        timeout = try c.decodeIfPresent(Seconds.self, forKey: .timeout) ?? Seconds(30)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        view = try c.decodeIfPresent(View.self, forKey: .view) ?? .jobs
        backfill = try c.decodeIfPresent(Int.self, forKey: .backfill) ?? Self.defaultBackfill
        onGone = try c.decodeIfPresent(GonePolicy.self, forKey: .onGone) ?? .auto
        notify = try c.decodeIfPresent(Bool.self, forKey: .notify) ?? true
        if let explicit = try c.decodeIfPresent(Kind.self, forKey: .type) {
            type = explicit
        } else {
            type = command != nil ? .command : url != nil ? .http : .push
        }
    }
}

public struct PushConfig: Decodable, Sendable, Equatable {
    public var enabled = true
    public var host = "127.0.0.1"
    public var port = 47800
    /// When set, requests need "Authorization: Bearer <token>".
    public var token: String?

    public init() {}

    enum CodingKeys: String, CodingKey { case enabled, host, port, token }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? "127.0.0.1"
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 47800
        token = try c.decodeIfPresent(String.self, forKey: .token)
    }
}

public struct NotificationConfig: Decodable, Sendable, Equatable {
    public var enabled = true
    /// Notify when an item enters one of these states from a non-terminal one.
    public var states: [ItemState] = [.succeeded, .failed, .waiting]

    public init() {}

    enum CodingKeys: String, CodingKey { case enabled, states }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        states = try c.decodeIfPresent([ItemState].self, forKey: .states) ?? [.succeeded, .failed, .waiting]
    }
}

public struct InboxConfig: Decodable, Sendable, Equatable {
    /// Entries first seen longer ago than this leave the inbox.
    public var keepFor = Seconds(30 * 86400)

    public init() {}

    enum CodingKeys: String, CodingKey { case keepFor }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keepFor = try c.decodeIfPresent(Seconds.self, forKey: .keepFor) ?? Seconds(30 * 86400)
    }
}

public struct AppConfig: Decodable, Sendable, Equatable {
    public var sources: [SourceConfig] = []
    public var inbox = InboxConfig()
    public var push = PushConfig()
    public var notifications = NotificationConfig()
    /// Hide succeeded/failed/stopped items this long after they finish. nil = never.
    public var hideFinishedAfter: Seconds?
    /// Shell used for commands and transforms.
    public var shell = "/bin/zsh"
    /// Run the shell as a login shell (sources your profile; slower).
    public var loginShell = false
    /// Extra PATH entries, colon-separated, prepended for commands.
    public var path: String?
    /// Environment variables for every command.
    public var env: [String: String] = [:]

    public init() {}

    enum CodingKeys: String, CodingKey {
        case sources, inbox, push, notifications, hideFinishedAfter, shell, loginShell, path, env
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sources = try c.decodeIfPresent([SourceConfig].self, forKey: .sources) ?? []
        inbox = try c.decodeIfPresent(InboxConfig.self, forKey: .inbox) ?? InboxConfig()
        push = try c.decodeIfPresent(PushConfig.self, forKey: .push) ?? PushConfig()
        notifications = try c.decodeIfPresent(NotificationConfig.self, forKey: .notifications) ?? NotificationConfig()
        hideFinishedAfter = try c.decodeIfPresent(Seconds.self, forKey: .hideFinishedAfter)
        shell = try c.decodeIfPresent(String.self, forKey: .shell) ?? "/bin/zsh"
        loginShell = try c.decodeIfPresent(Bool.self, forKey: .loginShell) ?? false
        path = try c.decodeIfPresent(String.self, forKey: .path)
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
    }

    public func source(_ id: String) -> SourceConfig? { sources.first { $0.id == id } }

    /// Enabled sources shown in the inbox tab.
    public var inboxSources: [SourceConfig] { sources.filter { $0.enabled && $0.isInbox } }

    public func validate() throws {
        var seen = Set<String>()
        for source in sources {
            guard SourceID.isValid(source.id) else {
                throw GchError("source id \"\(source.id)\" may only contain letters, digits, '.', '_' and '-'")
            }
            guard seen.insert(source.id).inserted else { throw GchError("duplicate source id \"\(source.id)\"") }
            switch source.type {
            case .command where (source.command ?? "").isEmpty:
                throw GchError("source \"\(source.id)\": type command needs `command`")
            case .http where (source.url ?? "").isEmpty:
                throw GchError("source \"\(source.id)\": type http needs `url`")
            default: break
            }
            guard source.interval.value >= 1 else {
                throw GchError("source \"\(source.id)\": interval must be at least 1s")
            }
            guard source.backfill >= 0 else {
                throw GchError("source \"\(source.id)\": backfill must be 0 or more")
            }
        }
        guard inbox.keepFor.value >= 60 else { throw GchError("inbox.keepFor must be at least 1m") }
        guard (1...65535).contains(push.port) else { throw GchError("push.port must be 1-65535") }
    }
}

public enum SourceID {
    public static func isValid(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64
            && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0) }
    }
}

public enum ConfigLoader {
    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/gch", directoryHint: .isDirectory)
    }

    public static var file: URL { directory.appending(path: "config.yaml") }

    /// Writes the default config on first launch.
    public static func ensureExists() throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: file.path) else { return }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(defaultTemplate.utf8).write(to: file, options: .atomic)
    }

    public static var agentGuide: URL { directory.appending(path: "AGENTS.md") }

    /// Copies the guide for coding agents (shipped in the app bundle) next to the config, so an
    /// agent working in ~/.config/gch finds it. Rewrites only when the contents differ, which keeps
    /// it current across app updates. Returns whether it wrote the file.
    @discardableResult
    public static func syncAgentGuide(from bundled: URL, to target: URL = agentGuide) throws -> Bool {
        let data = try Data(contentsOf: bundled)
        if (try? Data(contentsOf: target)) == data { return false }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
        return true
    }

    public static func parse(_ data: Data) throws -> AppConfig {
        let text = String(decoding: data, as: UTF8.self)
        let config: AppConfig
        do {
            if try Yams.load(yaml: text) == nil { return AppConfig() }
            config = try YAMLDecoder().decode(AppConfig.self, from: text)
        } catch let error as DecodingError {
            throw GchError("config: " + Snapshot.describe(error).replacingOccurrences(of: "invalid item", with: "invalid value"))
        } catch let error as GchError {
            throw error
        } catch {
            throw GchError("config: \(error)")
        }
        try config.validate()
        return config
    }

    public static let defaultTemplate = """
    # gch configuration — saved changes reload automatically.
    #
    # Every source produces items in gch's JSON schema:
    #   {"items": [{"id": "run-1", "title": "etl", "state": "running", "progress": 0.4}]}
    # States: queued, running, waiting, succeeded, failed, stopped, unknown.

    # Hide succeeded/failed/stopped items this long after they finish.
    hideFinishedAfter: 1h

    # Inbox entries leave after this long.
    inbox:
      keepFor: 30d

    notifications:
      enabled: true
      states: [succeeded, failed, waiting]

    # Local HTTP API for scripts and hooks to push items. Bound to 127.0.0.1.
    push:
      enabled: true
      port: 47800
      # token: change-me        # then send "Authorization: Bearer change-me"

    # GUI apps don't inherit your shell PATH. Homebrew and ~/.local/bin are added
    # automatically; list anything else here (colon-separated).
    # path: /opt/custom/bin

    sources:
      # Push source: only sets the display name/order for items pushed to
      # the `claude` source by `gch hook claude` (see README).
      - id: claude
        name: Claude Code
        type: push

      # AWS Glue job runs: poll the AWS CLI, map output with jq.
      # - id: glue-etl
      #   name: Glue · etl-daily
      #   command: aws glue get-job-runs --job-name etl-daily --max-results 5 --output json
      #   transform: jq -s -f ~/.config/gch/transforms/glue.jq
      #   interval: 30s
      #   timeout: 20s
      #   env:
      #     AWS_PROFILE: default

      # Inbox: new things for you (tickets, PRs, articles) instead of job progress.
      # The app remembers what it has seen; new ids show up unread.
      # - id: reviews
      #   name: Review requests
      #   view: inbox
      #   command: gh search prs --review-requested=@me --state open --json number,title,url,updatedAt,repository
      #   transform: jq '[.[] | {id: .url, title, url, subtitle: .repository.nameWithOwner, date: .updatedAt}]'
      #   interval: 5m
      #   backfill: 100        # first sync: show up to this many existing items
      #   onGone: auto         # auto | keep | drop — when the source stops listing an item

      # HTTP endpoint (raw JSON reshaped with jq).
      # - id: builds
      #   url: http://localhost:8080/jobs
      #   headers:
      #     Authorization: Bearer ${env:BUILD_TOKEN}
      #   transform: jq '{items: [.jobs[] | {id, title: .name, state: .status, progress}]}'
      #   interval: 10s

    """
}
