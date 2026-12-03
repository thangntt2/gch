import Foundation

/// Maps Claude Code hook events (JSON on stdin) to gch push operations.
///
///   SessionStart      → waiting  (session open, idle)
///   UserPromptSubmit  → running  (timer restarts per turn; detail = prompt)
///   PreToolUse        → running  (detail = tool name)
///   Notification      → waiting  (permission / input needed)
///   Stop              → waiting  (turn finished)
///   SessionEnd        → removed
public enum ClaudeHook {
    public enum Action: Equatable {
        case upsert(id: String, fields: [String: String])
        case remove(id: String)
        case ignore
    }

    /// Sessions that crash without SessionEnd disappear after this long without events.
    public static let ttl = 12 * 3600

    public static func action(for input: Data, now: Date = Date(), home: String = NSHomeDirectory()) -> Action {
        guard let event = try? JSONSerialization.jsonObject(with: input) as? [String: Any],
              let session = event["session_id"] as? String, !session.isEmpty,
              let name = event["hook_event_name"] as? String
        else { return .ignore }

        if name == "SessionEnd" { return .remove(id: session) }

        let cwd = event["cwd"] as? String ?? ""
        let project = cwd.split(separator: "/").last.map(String.init) ?? "claude"
        var fields: [String: String] = [
            "title": "\(project) · \(session.prefix(6))",
            "subtitle": cwd.hasPrefix(home) ? "~" + cwd.dropFirst(home.count) : cwd,
        ]
        let now = CLIValue.iso(now)

        switch name {
        case "SessionStart":
            fields["state"] = "waiting"
            fields["detail"] = "Session started"
            fields["startedAt"] = now
        case "UserPromptSubmit":
            fields["state"] = "running"
            fields["startedAt"] = now
            fields["detail"] = clip(event["prompt"] as? String ?? "")
        case "PreToolUse":
            fields["state"] = "running"
            fields["detail"] = "Using " + (event["tool_name"] as? String ?? "tool")
        case "Notification":
            fields["state"] = "waiting"
            fields["detail"] = clip(event["message"] as? String ?? "Needs attention")
        case "Stop":
            fields["state"] = "waiting"
            fields["detail"] = "Waiting for input"
        default:
            return .ignore
        }
        return .upsert(id: session, fields: fields)
    }

    static func clip(_ text: String, limit: Int = 120) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }
}
