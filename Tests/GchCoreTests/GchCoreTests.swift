import Foundation
import Testing
@testable import GchCore

@Suite struct SnapshotTests {
    @Test func parsesEnvelope() throws {
        let json = #"{"items":[{"id":"a","title":"A","state":"RUNNING","progress":0.5}]}"#
        let items = try Snapshot.items(from: Data(json.utf8))
        var expected = Item(id: "a", title: "A", state: .running)
        expected.progress = 0.5
        #expect(items == [expected])
    }

    @Test func parsesBareArrayAndSingleItem() throws {
        #expect(try Snapshot.items(from: Data(#"[{"id":"a"},{"id":2}]"#.utf8)).map(\.id) == ["a", "2"])
        #expect(try Snapshot.items(from: Data(#"{"id":"x","state":"done"}"#.utf8)).first?.state == .succeeded)
    }

    @Test func emptyOutputMeansNoItems() throws {
        #expect(try Snapshot.items(from: Data(" \n".utf8)).isEmpty)
    }

    @Test func titleDefaultsToID() throws {
        #expect(try Snapshot.items(from: Data(#"{"id":"job-1"}"#.utf8)).first?.title == "job-1")
    }

    @Test func rejectsMissingIDWithPath() throws {
        let error = #expect(throws: GchError.self) {
            try Snapshot.items(from: Data(#"{"items":[{"id":"a"},{"title":"x"}]}"#.utf8))
        }
        #expect(error?.message.contains("[1]") == true)
    }

    @Test func rejectsInvalidJSON() {
        #expect(throws: GchError.self) { try Snapshot.items(from: Data("nope".utf8)) }
    }

    @Test func progressNormalization() throws {
        let items = try Snapshot.items(from: Data(#"[{"id":"a","progress":42},{"id":"b","progress":"0.25"},{"id":"c","progress":-1}]"#.utf8))
        #expect(items.map(\.progress) == [0.42, 0.25, 0])
    }

    @Test func stateAliases() {
        #expect(ItemState(lenient: "STARTING") == .queued)
        #expect(ItemState(lenient: "TIMEOUT") == .failed)
        #expect(ItemState(lenient: "Succeeded") == .succeeded)
        #expect(ItemState(lenient: "weird") == .unknown)
    }
}

@Suite struct DateTests {
    @Test func awsStyleMicrosecondsWithOffset() throws {
        let d = try #require(FlexibleDate.parse("2026-12-01T16:12:00.250000+07:00"))
        #expect(abs(d.timeIntervalSince1970 - (1_796_116_320 + 0.25)) < 0.001)
    }

    @Test func isoVariantsAndEpochs() throws {
        let base = 1_796_116_320.0
        #expect(FlexibleDate.parse("2026-12-01T09:12:00Z")?.timeIntervalSince1970 == base)
        #expect(FlexibleDate.parse("2026-12-01T09:12:00")?.timeIntervalSince1970 == base)
        #expect(FlexibleDate.parse("1796116320")?.timeIntervalSince1970 == base)
        let ms = try Snapshot.items(from: Data(#"{"id":"a","startedAt":1796116320000}"#.utf8))
        #expect(ms.first?.startedAt?.timeIntervalSince1970 == base)
    }
}

@Suite struct PushStateTests {
    func patch(_ json: String) throws -> [ItemPatch] { try Snapshot.patches(from: Data(json.utf8)) }

    @Test func upsertMergesFieldsAndNullClears() throws {
        var state = PushState()
        state.upsert(try patch(#"{"id":"s1","title":"proj","state":"running","detail":"thinking","progress":0.3}"#), into: "claude")
        state.upsert(try patch(#"{"id":"s1","state":"waiting","progress":null}"#), into: "claude")
        let item = try #require(state.items(in: "claude").first)
        #expect(item.title == "proj")
        #expect(item.state == .waiting)
        #expect(item.detail == "thinking")
        #expect(item.progress == nil)
    }

    @Test func replaceKeepsFirstSeenAndDropsOthers() throws {
        var state = PushState()
        let t0 = Date(timeIntervalSince1970: 0), t1 = Date(timeIntervalSince1970: 100)
        state.upsert(try patch(#"[{"id":"a"},{"id":"b"}]"#), into: "x", now: t0)
        state.replace(try patch(#"[{"id":"a","state":"running"}]"#), in: "x", now: t1)
        #expect(state.sources["x"]?.count == 1)
        #expect(state.sources["x"]?["a"]?.firstSeen == t0)
    }

    @Test func removeDropsEmptySources() throws {
        var state = PushState()
        state.upsert(try patch(#"{"id":"a"}"#), into: "x")
        let first = state.remove(id: "a", from: "x")
        let second = state.remove(id: "a", from: "x")
        #expect(first)
        #expect(!second)
        #expect(state.sourceIDs.isEmpty)
    }

    @Test func ttlExpiry() throws {
        var state = PushState()
        let t0 = Date(timeIntervalSince1970: 0)
        state.upsert(try patch(#"[{"id":"a","ttl":60},{"id":"b"}]"#), into: "x", now: t0)
        #expect(state.expire(now: t0.addingTimeInterval(30)).isEmpty)
        #expect(state.expire(now: t0.addingTimeInterval(61)) == ["x"])
        #expect(state.items(in: "x").map(\.id) == ["b"])
    }

    @Test func persistenceRoundTrip() throws {
        var state = PushState()
        state.upsert(try patch(#"{"id":"a","state":"running","startedAt":"2026-12-01T09:12:00Z","url":"https://x"}"#),
                     into: "x", now: Date(timeIntervalSince1970: 1000))
        #expect(try PushState.decode(state.encoded()) == state)
    }
}

@Suite struct HTTPParserTests {
    @Test func incompleteUntilBodyArrives() throws {
        let head = "POST /v1/sources/my%20src/items?x=1 HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\n"
        #expect(try HTTPParser.parse(Data(head.utf8)) == nil)
        let req = try #require(try HTTPParser.parse(Data((head + "hello").utf8)))
        #expect(req.method == "POST")
        #expect(req.segments == ["v1", "sources", "my src", "items"])
        #expect(req.query == ["x": "1"])
        #expect(req.headers["content-length"] == "5")
        #expect(String(decoding: req.body, as: UTF8.self) == "hello")
    }

    @Test func noBody() throws {
        let req = try #require(try HTTPParser.parse(Data("GET /v1/items HTTP/1.1\r\n\r\n".utf8)))
        #expect(req.segments == ["v1", "items"])
        #expect(req.body.isEmpty)
    }

    @Test func rejectsHugeBody() {
        #expect(throws: GchError.self) {
            try HTTPParser.parse(Data("POST / HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n".utf8))
        }
    }
}

@Suite struct ConfigTests {
    @Test func parsesDurationsAndInfersTypes() throws {
        let yaml = """
        hideFinishedAfter: 30m
        sources:
          - id: a
            command: echo '{}'
            interval: 1500ms
          - id: b
            url: http://localhost/x
            interval: 2m
            timeout: 5
          - id: c
        push:
          port: 9999
        notifications:
          states: [failed]
        """
        let config = try ConfigLoader.parse(Data(yaml.utf8))
        #expect(config.hideFinishedAfter == Seconds(1800))
        #expect(config.sources.map(\.type) == [.command, .http, .push])
        #expect(config.sources[0].interval.value == 1.5)
        #expect(config.sources[1].interval.value == 120)
        #expect(config.sources[1].timeout.value == 5)
        #expect(config.push.port == 9999)
        #expect(config.notifications.states == [.failed])
    }

    @Test func emptyAndCommentOnlyConfig() throws {
        #expect(try ConfigLoader.parse(Data("# nothing\n".utf8)) == AppConfig())
    }

    @Test func defaultTemplateIsValid() throws {
        let config = try ConfigLoader.parse(Data(ConfigLoader.defaultTemplate.utf8))
        #expect(config.sources.map(\.id) == ["claude"])
        #expect(config.push.port == 47800)
    }

    @Test func rejectsDuplicatesAndBadIDs() {
        #expect(throws: GchError.self) {
            try ConfigLoader.parse(Data("sources:\n  - {id: a, command: x}\n  - {id: a, command: y}\n".utf8))
        }
        #expect(throws: GchError.self) {
            try ConfigLoader.parse(Data("sources:\n  - {id: 'a b', command: x}\n".utf8))
        }
    }

    @Test func runtimePathAugmentation() {
        var config = AppConfig()
        config.path = "~/bin:/custom"
        let rt = Runtime(config: config, base: ["HOME": "/Users/me", "PATH": "/usr/bin:/bin"])
        #expect(rt.environment["PATH"] == "/Users/me/bin:/custom:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/Users/me/.local/bin:/usr/bin:/bin")
    }

    @Test func envExpansion() {
        #expect(Fetcher.expand("Bearer ${env:TOK}/${env:NOPE}", ["TOK": "t"]) == "Bearer t/")
        #expect(Fetcher.expand("broken ${env:X", ["X": "1"]) == "broken ${env:X")
    }
}

@Suite struct FetcherTests {
    let runtime = Runtime(shell: "/bin/sh", environment: ProcessInfo.processInfo.environment)

    @Test func commandWithJQTransform() async throws {
        let source = SourceConfig(id: "t", type: .command,
                                  command: #"echo '{"runs":[{"Id":"r1","State":"RUNNING"}]}'"#,
                                  transform: "jq '{items: [.runs[] | {id: .Id, state: .State}]}'")
        let items = try await Fetcher.fetch(source, runtime: Runtime(config: AppConfig()))
        #expect(items.map(\.id) == ["r1"])
        #expect(items.first?.state == .running)
    }

    @Test func nonZeroExitReportsStderr() async {
        let source = SourceConfig(id: "t", type: .command, command: "echo boom >&2; exit 3")
        let error = await #expect(throws: GchError.self) { try await Fetcher.fetch(source, runtime: runtime) }
        #expect(error?.message == "command exited with status 3: boom")
    }

    @Test func timeoutKillsCommand() async {
        let source = SourceConfig(id: "t", type: .command, command: "sleep 10", timeout: 0.5)
        let start = Date()
        let error = await #expect(throws: GchError.self) { try await Fetcher.fetch(source, runtime: runtime) }
        #expect(error?.message.contains("timed out") == true)
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func largeOutputDoesNotDeadlock() async throws {
        // > 64 KB pipe buffer on both streams.
        let source = SourceConfig(id: "t", type: .command,
                                  command: #"head -c 200000 /dev/zero | tr '\0' x >&2; printf '[{"id":"a"}]'"#)
        #expect(try await Fetcher.fetch(source, runtime: runtime).count == 1)
    }
}

@Suite struct CLIValueTests {
    @Test func progressForms() throws {
        #expect(try CLIValue.progress("40%") == 0.4)
        #expect(try CLIValue.progress("3/10") == 0.3)
        #expect(try CLIValue.progress("0.25") == 0.25)
        #expect(try CLIValue.progress("75") == 0.75)
        #expect(try CLIValue.progress("none") == nil)
        #expect(throws: GchError.self) { try CLIValue.progress("lots") }
    }

    @Test func etaDurationOrTime() throws {
        let now = Date(timeIntervalSince1970: 1000)
        #expect(try CLIValue.eta("5m", now: now).timeIntervalSince1970 == 1300)
        #expect(try CLIValue.eta("2026-12-01T09:12:00Z", now: now).timeIntervalSince1970 == 1_796_116_320)
        #expect(try CLIValue.eta("1796116320", now: now).timeIntervalSince1970 == 1_796_116_320)
    }

    @Test func strictStates() throws {
        #expect(try CLIValue.state("RUNNING") == .running)
        #expect(try CLIValue.state("done") == .succeeded)
        #expect(throws: GchError.self) { try CLIValue.state("runing") }
    }
}

@Suite struct ClaudeHookTests {
    func action(_ json: String) -> ClaudeHook.Action {
        ClaudeHook.action(for: Data(json.utf8), now: Date(timeIntervalSince1970: 0), home: "/Users/me")
    }

    @Test func promptSubmitRuns() {
        let a = action(#"{"hook_event_name":"UserPromptSubmit","session_id":"abcdef123","cwd":"/Users/me/proj","prompt":"fix\n  the   bug"}"#)
        #expect(a == .upsert(id: "abcdef123", fields: [
            "title": "proj · abcdef", "subtitle": "~/proj", "state": "running",
            "startedAt": "1970-01-01T00:00:00Z", "detail": "fix the bug",
        ]))
    }

    @Test func stopWaitsAndEndRemoves() {
        guard case .upsert(_, let fields) = action(#"{"hook_event_name":"Stop","session_id":"s","cwd":"/x"}"#) else {
            Issue.record("expected upsert"); return
        }
        #expect(fields["state"] == "waiting")
        #expect(action(#"{"hook_event_name":"SessionEnd","session_id":"s"}"#) == .remove(id: "s"))
    }

    @Test func ignoresJunk() {
        #expect(action("nope") == .ignore)
        #expect(action(#"{"hook_event_name":"Stop"}"#) == .ignore)
        #expect(action(#"{"hook_event_name":"PostCompact","session_id":"s"}"#) == .ignore)
    }
}

@Suite struct InboxTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func item(_ id: String, daysAgo: Double? = nil) -> Item {
        var item = Item(id: id)
        item.date = daysAgo.map { t0.addingTimeInterval(-$0 * 86400) }
        return item
    }

    @Test func firstSyncBackfillsNewestUpToLimit() {
        var inbox = InboxState()
        let items = [item("old", daysAgo: 9), item("new", daysAgo: 1), item("mid", daysAgo: 5), item("undated")]
        let result = inbox.sync(source: "jira", items: items, backfill: 2, onGone: .auto, now: t0)
        #expect(result.isBackfill)
        #expect(result.added.map(\.item.id) == ["new", "mid"])
        #expect(inbox.entries().map(\.item.id) == ["new", "mid"])
        #expect(inbox.unreadCount() == 2)
    }

    @Test func laterSyncsAddOnlyNewIDs() {
        var inbox = InboxState()
        inbox.sync(source: "jira", items: [item("a"), item("b"), item("c")], backfill: 1, onGone: .auto, now: t0)
        let result = inbox.sync(source: "jira", items: [item("a"), item("b"), item("c"), item("d")],
                                backfill: 1, onGone: .auto, now: t0 + 60)
        #expect(!result.isBackfill)
        #expect(result.added.map(\.item.id) == ["d"])
        #expect(Set(inbox.entries(unreadOnly: true).map(\.item.id)) == ["a", "d"])
    }

    @Test func goneAutoKeepsUnreadDropsRead() {
        var inbox = InboxState()
        inbox.sync(source: "s", items: [item("a"), item("b")], backfill: 10, onGone: .auto, now: t0)
        inbox.markRead("b", in: "s")
        inbox.sync(source: "s", items: [], backfill: 10, onGone: .auto, now: t0 + 60)
        let entries = inbox.entries()
        #expect(entries.map(\.item.id) == ["a"])
        #expect(entries.first?.goneAt == t0 + 60)
        // Coming back clears the gone mark and doesn't count as new.
        let result = inbox.sync(source: "s", items: [item("a")], backfill: 10, onGone: .auto, now: t0 + 120)
        #expect(result.added.isEmpty)
        #expect(inbox.entries().first?.isGone == false)
    }

    @Test func goneKeepAndDrop() {
        var keep = InboxState(), drop = InboxState()
        for policy in [SourceConfig.GonePolicy.keep, .drop] {
            var inbox = InboxState()
            inbox.sync(source: "s", items: [item("a")], backfill: 10, onGone: policy, now: t0)
            inbox.markRead("a", in: "s")
            inbox.sync(source: "s", items: [], backfill: 10, onGone: policy, now: t0 + 1)
            if policy == .keep { keep = inbox } else { drop = inbox }
        }
        #expect(keep.entries().map(\.isGone) == [true])
        #expect(drop.entries().isEmpty)
    }

    @Test func archivedStaysKnown() {
        var inbox = InboxState()
        inbox.sync(source: "s", items: [item("a")], backfill: 10, onGone: .auto, now: t0)
        let archived = inbox.archive("a", in: "s")
        #expect(archived)
        let result = inbox.sync(source: "s", items: [item("a")], backfill: 10, onGone: .auto, now: t0 + 1)
        #expect(result.added.isEmpty)
        #expect(inbox.entries().isEmpty)
    }

    @Test func pruneArchivesListedAndDeletesGone() {
        var inbox = InboxState()
        inbox.sync(source: "s", items: [item("listed"), item("gone")], backfill: 10, onGone: .keep, now: t0)
        inbox.sync(source: "s", items: [item("listed")], backfill: 10, onGone: .keep, now: t0 + 1)
        let early = inbox.prune(keepFor: 30 * 86400, now: t0 + 29 * 86400)
        let late = inbox.prune(keepFor: 30 * 86400, now: t0 + 31 * 86400)
        #expect(!early && late)
        #expect(inbox.entries().isEmpty)
        #expect(inbox.sources["s"]?.keys.sorted() == ["listed"])
        // Still listed, so it doesn't come back as new.
        let again = inbox.sync(source: "s", items: [item("listed")], backfill: 10, onGone: .keep, now: t0 + 32 * 86400)
        #expect(again.added.isEmpty)
    }

    @Test func markAllReadPerSource() {
        var inbox = InboxState()
        inbox.sync(source: "a", items: [item("1"), item("2")], backfill: 10, onGone: .auto, now: t0)
        inbox.sync(source: "b", items: [item("3")], backfill: 10, onGone: .auto, now: t0)
        let marked = inbox.markAllRead(source: "a")
        #expect(marked == 2)
        #expect(inbox.unreadCount() == 1)
        #expect(inbox.unreadCount(sources: ["a"]) == 0)
    }

    @Test func roundTrips() throws {
        var inbox = InboxState()
        inbox.sync(source: "s", items: [item("a", daysAgo: 1)], backfill: 10, onGone: .auto, now: t0)
        #expect(try InboxState.decode(inbox.encoded()) == inbox)
    }

    @Test func parsesDateAndAuthor() throws {
        let items = try Snapshot.items(from: Data(#"[{"id":"a","date":"2026-12-01T10:00:00Z","author":"sam"}]"#.utf8))
        #expect(items.first?.author == "sam")
        #expect(items.first?.date == FlexibleDate.parse("2026-12-01T10:00:00Z"))
    }

    @Test func parsesInboxConfig() throws {
        let yaml = """
        inbox: {keepFor: 7d}
        sources:
          - {id: jira, command: "true", view: inbox, backfill: 20, onGone: drop, notify: false}
          - {id: glue, command: "true"}
        """
        let config = try ConfigLoader.parse(Data(yaml.utf8))
        #expect(config.inbox.keepFor.value == 7 * 86400)
        let jira = try #require(config.source("jira"))
        #expect(jira.isInbox && jira.backfill == 20 && jira.onGone == .drop && !jira.notify)
        let glue = try #require(config.source("glue"))
        #expect(glue.view == .jobs && glue.backfill == 100 && glue.onGone == .auto && glue.notify)
        #expect(config.inboxSources.map(\.id) == ["jira"])
    }
}

@Suite struct AgentGuideTests {
    @Test func copiesThenRewritesOnlyWhenChanged() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "gch-guide-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bundled = dir.appending(path: "bundled.md")
        let target = dir.appending(path: "config/AGENTS.md")

        try Data("v1".utf8).write(to: bundled)
        #expect(try ConfigLoader.syncAgentGuide(from: bundled, to: target))
        #expect(try String(contentsOf: target, encoding: .utf8) == "v1")
        #expect(try !ConfigLoader.syncAgentGuide(from: bundled, to: target))

        try Data("v2".utf8).write(to: bundled)
        #expect(try ConfigLoader.syncAgentGuide(from: bundled, to: target))
        #expect(try String(contentsOf: target, encoding: .utf8) == "v2")
    }
}
