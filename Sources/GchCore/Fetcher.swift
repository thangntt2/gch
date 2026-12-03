import Foundation

/// Pulls one snapshot from a command or HTTP source, runs the transform, parses items.
public enum Fetcher {
    public static func fetch(_ source: SourceConfig, runtime: Runtime) async throws -> [Item] {
        let extraEnv = source.env ?? [:]
        let raw: Data
        switch source.type {
        case .command:
            let result = await Shell.run(source.command ?? "", runtime: runtime, extraEnvironment: extraEnv,
                                         timeout: source.timeout.value)
            raw = try check(result, step: "command", timeout: source.timeout.value)
        case .http:
            var env = runtime.environment
            env.merge(extraEnv) { _, new in new }
            raw = try await http(source, environment: env)
        case .push:
            return []
        }

        var output = raw
        if let transform = source.transform, !transform.isEmpty {
            let result = await Shell.run(transform, runtime: runtime, extraEnvironment: extraEnv, stdin: raw,
                                         timeout: source.timeout.value)
            output = try check(result, step: "transform", timeout: source.timeout.value)
        }
        return try Snapshot.items(from: output)
    }

    static func check(_ result: ShellResult, step: String, timeout: TimeInterval) throws -> Data {
        if let launchError = result.launchError { throw GchError(launchError) }
        if result.timedOut { throw GchError("\(step) timed out after \(Int(timeout))s") }
        guard result.status == 0 else {
            let stderr = Snapshot.preview(result.stderr, limit: 500)
            let detail = stderr.isEmpty ? Snapshot.preview(result.stdout, limit: 500) : stderr
            throw GchError("\(step) exited with status \(result.status)" + (detail.isEmpty ? "" : ": \(detail)"))
        }
        return result.stdout
    }

    static func http(_ source: SourceConfig, environment: [String: String]) async throws -> Data {
        let urlString = expand(source.url ?? "", environment)
        guard let url = URL(string: urlString), url.scheme != nil else { throw GchError("invalid url \"\(urlString)\"") }
        var request = URLRequest(url: url, timeoutInterval: source.timeout.value)
        request.httpMethod = source.method?.uppercased() ?? "GET"
        for (name, value) in source.headers ?? [:] {
            request.setValue(expand(value, environment), forHTTPHeaderField: name)
        }
        if let body = source.body { request.httpBody = Data(expand(body, environment).utf8) }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw GchError("request failed: \(error.localizedDescription)")
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw GchError("HTTP \(http.statusCode): \(Snapshot.preview(data))")
        }
        return data
    }

    /// Replaces `${env:NAME}` with the variable's value (empty if unset).
    public static func expand(_ text: String, _ environment: [String: String]) -> String {
        guard text.contains("${env:") else { return text }
        var result = ""
        var rest = Substring(text)
        while let start = rest.range(of: "${env:") {
            result += rest[..<start.lowerBound]
            guard let end = rest[start.upperBound...].firstIndex(of: "}") else {
                rest = rest[start.lowerBound...]
                break
            }
            result += environment[String(rest[start.upperBound..<end])] ?? ""
            rest = rest[rest.index(after: end)...]
        }
        return result + rest
    }
}
