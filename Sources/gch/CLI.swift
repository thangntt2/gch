import ArgumentParser
import Foundation
import GchCore

/// `gch <command>`: drive the running menu bar app from scripts, hooks and terminals.
struct GchCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "gch",
        abstract: "Show progress of anything in the gch menu bar app.",
        discussion: """
        Items live in sources (groups in the menu). Examples:

          gch start backup nightly --title "Nightly backup"
          gch set backup nightly --progress 6/10 --detail "6 of 10 volumes"
          gch done backup nightly
          gch run -- make deploy
          gch ls

        The app is started in the background if it isn't running.
        """,
        subcommands: [
            SetItem.self, Start.self, Done.self, Fail.self, Remove.self,
            RunCommand.self, List.self, Inbox.self, Refresh.self, Hook.self, Status.self, AppCommand.self,
        ])
}

// MARK: - Shared options

struct ItemOptions: ParsableArguments {
    @Option(help: "Display title (defaults to the id).") var title: String?
    @Option(help: "Second line, e.g. where the work runs.") var subtitle: String?
    @Option(help: "Status line, e.g. \"step 3/7\".") var detail: String?
    @Option(help: "queued, running, waiting, succeeded, failed, stopped.") var state: String?
    @Option(help: "0.4, 40%, 3/10, or none for indeterminate.") var progress: String?
    @Option(help: "Link opened when the item is clicked.") var url: String?
    @Option(help: "When the work started: now, ISO 8601, or epoch.") var started: String?
    @Option(help: "Estimated finish: a duration from now (10m) or a time.") var eta: String?
    @Option(help: "Remove the item this long after its last update (30m, 1h).") var ttl: String?

    /// Builds the JSON patch; `extra` fields win over flags.
    func fields(id: String, extra: [String: Any] = [:]) throws -> [String: Any] {
        var json: [String: Any] = ["id": id]
        if let title { json["title"] = title }
        if let subtitle { json["subtitle"] = subtitle }
        if let detail { json["detail"] = detail }
        if let url { json["url"] = url }
        if let state { json["state"] = try CLIValue.state(state).rawValue }
        if let progress { json["progress"] = try CLIValue.progress(progress) ?? NSNull() }
        if let started { json["startedAt"] = CLIValue.iso(try CLIValue.date(started)) }
        if let eta { json["eta"] = CLIValue.iso(try CLIValue.eta(eta)) }
        if let ttl { json["ttl"] = try CLIValue.duration(ttl) }
        json.merge(extra) { _, new in new }
        return json
    }
}

struct Target: ParsableArguments {
    @Argument(help: "Source (menu group), e.g. backup. Letters, digits, . _ -")
    var source: String

    @Argument(help: "Item id, unique within the source.")
    var id: String

    func validate() throws {
        guard SourceID.isValid(source) else {
            throw ValidationError("source may only contain letters, digits, '.', '_' and '-'")
        }
    }
}

extension ParsableCommand {
    func client(launch: Bool = true) throws -> GchClient {
        let client = GchClient.fromConfig()
        if launch { try client.ensureRunning() }
        return client
    }

    func upsert(_ source: String, _ fields: [String: Any], client: GchClient) throws {
        try client.send("POST", "/v1/sources/\(source)/items", json: fields)
    }
}

// MARK: - Item commands

struct SetItem: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Create or update an item. Only the given fields change.",
        discussion: """
          gch set ci build-42 --state running --progress 30%
          echo '{"id":"a","state":"running"}' | gch set ci --stdin
        """)

    @Argument(help: "Source (menu group).") var source: String
    @Argument(help: "Item id (omit with --stdin).") var id: String?
    @OptionGroup var item: ItemOptions
    @Flag(help: "Read items as JSON from stdin (an item, an array, or {\"items\": [...]}).") var stdin = false
    @Flag(help: "Replace all items of the source with the stdin snapshot (with --stdin).") var replace = false

    func validate() throws {
        guard SourceID.isValid(source) else { throw ValidationError("invalid source \"\(source)\"") }
        if stdin == (id != nil) { throw ValidationError("give an item id, or --stdin (not both)") }
        if replace && !stdin { throw ValidationError("--replace needs --stdin") }
    }

    func run() throws {
        let client = try client()
        if stdin {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            let json = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            try client.send(replace ? "PUT" : "POST", "/v1/sources/\(source)/items", json: json)
        } else {
            try upsert(source, try item.fields(id: id!), client: client)
        }
    }
}

struct Start: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Mark an item running, starting its timer now.")

    @OptionGroup var target: Target
    @OptionGroup var item: ItemOptions

    func run() throws {
        var extra: [String: Any] = ["state": "running", "finishedAt": NSNull()]
        if item.started == nil { extra["startedAt"] = CLIValue.iso(Date()) }
        try upsert(target.source, try item.fields(id: target.id, extra: extra), client: client())
    }
}

struct Done: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Mark an item succeeded.")

    @OptionGroup var target: Target
    @OptionGroup var item: ItemOptions

    func run() throws {
        let extra: [String: Any] = ["state": "succeeded", "finishedAt": CLIValue.iso(Date())]
        try upsert(target.source, try item.fields(id: target.id, extra: extra), client: client())
    }
}

struct Fail: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Mark an item failed.")

    @OptionGroup var target: Target
    @OptionGroup var item: ItemOptions

    func run() throws {
        let extra: [String: Any] = ["state": "failed", "finishedAt": CLIValue.iso(Date())]
        try upsert(target.source, try item.fields(id: target.id, extra: extra), client: client())
    }
}

struct Remove: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rm", abstract: "Remove an item, or every item of a source.")

    @Argument(help: "Source.") var source: String
    @Argument(help: "Item id; omit to clear the whole source.") var id: String?

    func run() throws {
        let path = id.map { "/v1/sources/\(source)/items/\($0)" } ?? "/v1/sources/\(source)"
        try client(launch: false).send("DELETE", path)
    }
}

// MARK: - gch run

/// Swallows SIGINT/SIGTERM in gch itself while the child handles them; a handled (not ignored)
/// disposition resets to default in the child on exec, so Ctrl-C still stops the command.
private let forwardOnly: @convention(c) (Int32) -> Void = { _ in }

struct RunCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run a command and track it: running, then succeeded/failed by exit code.",
        discussion: """
        Output and exit code pass through unchanged; tracking never makes the command fail.
          gch run -- make deploy
          gch run --source ci --id deploy --title "Deploy prod" -- ./deploy.sh prod
        """)

    @Option(help: "Source to put the item in.") var source = "run"
    @Option(help: "Item id (default: unique per run).") var id: String?
    @Option(help: "Display title (default: the command line).") var title: String?
    @Option(help: "Status line while running.") var detail: String?
    @Option(help: "Link opened when the item is clicked.") var url: String?
    @Option(help: "Remove the item this long after it finishes.") var keep = "1h"
    @Argument(parsing: .captureForPassthrough, help: "The command to run.") var command: [String] = []

    func validate() throws {
        guard !command.drop(while: { $0 == "--" }).isEmpty else { throw ValidationError("give a command to run, e.g. gch run -- make build") }
        guard SourceID.isValid(source) else { throw ValidationError("invalid source \"\(source)\"") }
        _ = try CLIValue.duration(keep)
    }

    func run() throws {
        var command = command
        if command.first == "--" { command.removeFirst() }
        let id = id ?? "\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(6).lowercased())"
        let commandLine = command.joined(separator: " ")
        let client = GchClient.fromConfig()

        var reachable = (try? client.ensureRunning()) != nil
        func track(_ fields: [String: Any]) {
            guard reachable else { return }
            do {
                try client.send("POST", "/v1/sources/\(source)/items", json: fields.merging(["id": id]) { a, _ in a })
            } catch {
                reachable = false
                FileHandle.standardError.write(Data("gch: tracking disabled: \(error)\n".utf8))
            }
        }

        var start: [String: Any] = [
            "title": title ?? commandLine, "state": "running", "startedAt": CLIValue.iso(Date()),
            "subtitle": FileManager.default.currentDirectoryPath.replacingOccurrences(of: NSHomeDirectory(), with: "~"),
        ]
        if let detail { start["detail"] = detail }
        if let url { start["url"] = url }
        track(start)
        if !reachable {
            FileHandle.standardError.write(Data("gch: app not reachable, running without tracking\n".utf8))
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        signal(SIGINT, forwardOnly)
        signal(SIGTERM, forwardOnly)
        do {
            try process.run()
        } catch {
            track(["state": "failed", "finishedAt": CLIValue.iso(Date()), "detail": "could not start: \(error.localizedDescription)"])
            throw ExitCode(127)
        }
        process.waitUntilExit()

        let status = process.terminationStatus
        let killed = process.terminationReason == .uncaughtSignal
        track([
            "state": killed ? "stopped" : status == 0 ? "succeeded" : "failed",
            "finishedAt": CLIValue.iso(Date()),
            "detail": killed ? "killed by signal \(status)" : status == 0 ? (detail ?? "done") : "exit \(status)",
            "ttl": (try? CLIValue.duration(keep)) ?? 3600,
        ])
        throw ExitCode(killed ? 128 + status : status)
    }
}

// MARK: - Inspection

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ls", abstract: "List what the app shows.")

    @Argument(help: "Only this source.") var source: String?
    @Flag(help: "Print raw JSON.") var json = false

    func run() throws {
        let data = try client(launch: false).send("GET", "/v1/items")
        guard !json else {
            print(String(decoding: data, as: UTF8.self), terminator: "")
            return
        }
        struct Section: Decodable { let id: String; let name: String; let error: String?; let items: [Item] }
        struct Response: Decodable { let sources: [Section] }
        let sections = try JSONDecoder().decode(Response.self, from: data).sources
            .filter { source == nil || $0.id == source }
        for section in sections {
            print("\(section.name) [\(section.id)]")
            if let error = section.error { print("  ! \(error)") }
            if section.items.isEmpty && section.error == nil { print("  (no items)") }
            for item in section.items {
                let progress = item.progress.map { String(format: "%3.0f%%", $0 * 100) } ?? "    "
                let state = item.state.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)
                let detail = item.detail.map { "  — \($0)" } ?? ""
                print("  \(state) \(progress)  \(item.title)  (\(item.id))\(detail)")
            }
        }
    }
}

// MARK: - Inbox

struct Inbox: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Read and triage the inbox (sources with `view: inbox`).",
        discussion: """
        Add items to an inbox push source like any other: gch set crawler post-1 --title "..." --url ...
          gch inbox                     unread entries
          gch inbox ls --all            everything not archived
          gch inbox read jira PROJ-12   mark one read (also: unread, archive)
          gch inbox read jira           mark a source read; `gch inbox read` marks everything read
        """,
        subcommands: [InboxList.self, InboxRead.self, InboxUnread.self, InboxArchive.self],
        defaultSubcommand: InboxList.self)
}

struct InboxList: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ls", abstract: "List inbox entries (unread by default).")

    @Argument(help: "Only this source.") var source: String?
    @Flag(help: "Include read entries.") var all = false
    @Flag(help: "Print raw JSON.") var json = false

    func run() throws {
        var query: [String: String] = [:]
        if let source { query["source"] = source }
        if all { query["all"] = "1" }
        let data = try client(launch: false).send("GET", "/v1/inbox", query: query)
        guard !json else {
            print(String(decoding: data, as: UTF8.self), terminator: "")
            return
        }
        struct Entry: Decodable { let source: String; let unread: Bool; let gone: Bool; let item: Item }
        struct Response: Decodable { let entries: [Entry] }
        let entries = try JSONDecoder().decode(Response.self, from: data).entries
        if entries.isEmpty { print(all ? "(inbox empty)" : "(no unread entries)") }
        for entry in entries {
            let mark = entry.unread ? "●" : entry.gone ? "-" : " "
            let meta = [entry.item.subtitle, entry.item.author].compactMap { $0 }.joined(separator: " · ")
            print("\(mark) [\(entry.source)] \(entry.item.title)  (\(entry.item.id))" + (meta.isEmpty ? "" : "  — \(meta)"))
            if let url = entry.item.url { print("    \(url)") }
        }
    }
}

struct InboxRead: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "read", abstract: "Mark an entry read; without an id a whole source; without arguments everything.")

    @Argument(help: "Source.") var source: String?
    @Argument(help: "Item id.") var id: String?

    func run() throws {
        let path = ["/v1/inbox", source, id, "read"].compactMap { $0 }.joined(separator: "/")
        try client(launch: false).send("POST", path)
    }
}

struct InboxUnread: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "unread", abstract: "Mark an entry unread.")

    @OptionGroup var target: Target

    func run() throws {
        try client(launch: false).send("POST", "/v1/inbox/\(target.source)/\(target.id)/unread")
    }
}

struct InboxArchive: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "archive", abstract: "Hide an entry; it won't come back as new.")

    @OptionGroup var target: Target

    func run() throws {
        try client(launch: false).send("POST", "/v1/inbox/\(target.source)/\(target.id)/archive")
    }
}

struct Refresh: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Poll command/http sources now.")

    @Argument(help: "Only this source.") var source: String?

    func run() throws {
        try client(launch: false).send("POST", source.map { "/v1/sources/\($0)/refresh" } ?? "/v1/refresh")
    }
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check whether the app is running.")

    func run() throws {
        let client = GchClient.fromConfig()
        if client.isRunning() {
            print("gch is running (push API on \(client.address))")
        } else {
            print("gch is not running (expected at \(client.address)); start it with `open -a gch`")
            throw ExitCode(1)
        }
    }
}

// MARK: - Hooks

struct Hook: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Integrations that read hook events on stdin.",
        subcommands: [ClaudeHookCommand.self])
}

struct ClaudeHookCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "claude",
        abstract: "Claude Code hook: track sessions (use for SessionStart, UserPromptSubmit, PreToolUse, Notification, Stop, SessionEnd).",
        discussion: "Never blocks or fails Claude: 1s timeout, always exits 0, does nothing if the app isn't running.")

    @Option(help: "Source to put sessions in.") var source = "claude"

    func run() {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let client = GchClient.fromConfig()
        switch ClaudeHook.action(for: input) {
        case .upsert(let id, let fields):
            var json: [String: Any] = fields
            json["id"] = id
            json["ttl"] = ClaudeHook.ttl
            _ = try? client.send("POST", "/v1/sources/\(source)/items", json: json, timeout: 1)
        case .remove(let id):
            _ = try? client.send("DELETE", "/v1/sources/\(source)/items/\(id)", timeout: 1)
        case .ignore:
            break
        }
    }
}

// MARK: - App

struct AppCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "app", abstract: "Run the menu bar app in the foreground (logs to this terminal).")

    func run() {
        MainActor.assumeIsolated { runMenuBarApp() }
    }
}
