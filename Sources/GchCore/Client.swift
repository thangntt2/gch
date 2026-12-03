import Foundation

/// Talks to a running gch app over its local push API. Used by the `gch` CLI.
public struct GchClient: Sendable {
    public enum Failure: Error, CustomStringConvertible {
        case notRunning(String)
        case api(status: Int, message: String)

        public var description: String {
            switch self {
            case .notRunning(let address):
                return "gch app isn't reachable at \(address). Start it with `open -a gch` (and check push.enabled in the config)."
            case .api(let status, let message):
                return "gch API error \(status): \(message)"
            }
        }
    }

    public var host: String
    public var port: Int
    public var token: String?

    public init(host: String = "127.0.0.1", port: Int = 47800, token: String? = nil) {
        // A wildcard bind address isn't connectable as-is.
        self.host = (host == "0.0.0.0" || host == "::") ? "127.0.0.1" : host
        self.port = port
        self.token = token
    }

    /// Reads host/port/token from ~/.config/gch/config.yaml (defaults if missing or invalid).
    /// GCH_URL / GCH_TOKEN override, for remote shells or tests.
    public static func fromConfig(environment: [String: String] = ProcessInfo.processInfo.environment) -> GchClient {
        let push = (try? Data(contentsOf: ConfigLoader.file)).flatMap { try? ConfigLoader.parse($0) }?.push ?? PushConfig()
        var client = GchClient(host: push.host, port: push.port, token: push.token)
        if let raw = environment["GCH_URL"], let url = URL(string: raw), let host = url.host {
            client.host = host
            client.port = url.port ?? client.port
        }
        if let token = environment["GCH_TOKEN"], !token.isEmpty { client.token = token }
        return client
    }

    public var address: String { "\(host):\(port)" }

    /// Synchronous request; returns the response body on 2xx.
    @discardableResult
    public func send(_ method: String, _ path: String, query: [String: String] = [:], json: Any? = nil,
                     timeout: TimeInterval = 3) throws -> Data {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        components.path = path
        if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var request = URLRequest(url: components.url!, timeoutInterval: timeout)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json, options: [.fragmentsAllowed])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        final class Box: @unchecked Sendable { var result: Result<(Int, Data), Error>? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                box.result = .failure(error)
            } else {
                box.result = .success(((response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data()))
            }
            done.signal()
        }.resume()
        done.wait()

        switch box.result! {
        case .failure:
            throw Failure.notRunning(address)
        case .success(let (status, data)):
            guard (200..<300).contains(status) else {
                let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                throw Failure.api(status: status, message: message ?? Snapshot.preview(data))
            }
            return data
        }
    }

    public func isRunning() -> Bool {
        (try? send("GET", "/v1/health", timeout: 1)) != nil
    }

    /// Starts the app in the background if needed and waits until the API answers.
    /// Prefers the .app bundle containing this binary (works through symlinks), else the bundle id.
    public func ensureRunning(bundleID: String = "dev.gch.app", wait: TimeInterval = 15) throws {
        if isRunning() { return }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let app = Self.enclosingAppBundle() {
            open.arguments = ["-g", app.path]
        } else {
            open.arguments = ["-g", "-b", bundleID]
        }
        open.standardOutput = FileHandle.nullDevice
        open.standardError = FileHandle.nullDevice
        try? open.run()
        open.waitUntilExit()
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if isRunning() { return }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw Failure.notRunning(address)
    }

    static func enclosingAppBundle() -> URL? {
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let macOS = exe.deletingLastPathComponent()
        let app = macOS.deletingLastPathComponent().deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS", app.pathExtension == "app" else { return nil }
        return app
    }
}

/// Parsing helpers for CLI flag values.
public enum CLIValue {
    /// "40%", "0.4", "3/10" → 0...1. "none"/"null" → nil (clears).
    public static func progress(_ raw: String) throws -> Double? {
        let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if s == "none" || s == "null" || s == "-" { return nil }
        if s.hasSuffix("%"), let n = Double(s.dropLast()) { return clamp(n / 100) }
        let parts = s.split(separator: "/")
        if parts.count == 2, let a = Double(parts[0]), let b = Double(parts[1]), b > 0 { return clamp(a / b) }
        if let n = Double(s) { return clamp(n > 1 ? n / 100 : n) }
        throw GchError("invalid progress \"\(raw)\" (use 0.4, 40%, 3/10 or none)")
    }

    /// "now", ISO 8601, or epoch → Date.
    public static func date(_ raw: String, now: Date = Date()) throws -> Date {
        if raw.lowercased() == "now" { return now }
        if let d = FlexibleDate.parse(raw) { return d }
        throw GchError("invalid time \"\(raw)\" (use now, ISO 8601 or epoch seconds)")
    }

    /// A duration from now ("5m") or an absolute time → Date.
    /// Durations need a unit ("90s", "5m"); anything else is read as an absolute time.
    public static func eta(_ raw: String, now: Date = Date()) throws -> Date {
        let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if let last = s.last, "smhd".contains(last), let seconds = Seconds.parse(s) {
            return now.addingTimeInterval(seconds)
        }
        return try date(raw, now: now)
    }

    public static func duration(_ raw: String) throws -> Double {
        guard let seconds = Seconds.parse(raw), seconds >= 0 else {
            throw GchError("invalid duration \"\(raw)\" (use e.g. 30s, 5m, 1h)")
        }
        return seconds
    }

    public static func state(_ raw: String) throws -> ItemState {
        let state = ItemState(lenient: raw)
        if state == .unknown && raw.lowercased() != "unknown" {
            throw GchError("unknown state \"\(raw)\" (use queued, running, waiting, succeeded, failed, stopped)")
        }
        return state
    }

    public static func iso(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private static func clamp(_ v: Double) -> Double { min(max(v, 0), 1) }
}
