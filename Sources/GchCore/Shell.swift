import Foundation

/// How commands are launched: which shell, and with what environment.
public struct Runtime: Sendable, Equatable {
    public var shell: String
    public var login: Bool
    public var environment: [String: String]

    public init(shell: String = "/bin/zsh", login: Bool = false, environment: [String: String]) {
        self.shell = shell
        self.login = login
        self.environment = environment
    }

    /// GUI apps start with a minimal PATH, so tools like `aws` and `jq` aren't found.
    /// Prepend the config's `path`, then the usual install locations.
    public init(config: AppConfig, base: [String: String] = ProcessInfo.processInfo.environment) {
        var env = base
        let home = env["HOME"] ?? NSHomeDirectory()
        let configured = config.path?.split(separator: ":").map(String.init) ?? []
        let common = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "\(home)/.local/bin"]
        let existing = env["PATH"]?.split(separator: ":").map(String.init) ?? ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        let path = (configured + common + existing)
            .map { $0.hasPrefix("~/") ? home + $0.dropFirst() : $0 }
            .filter { seen.insert($0).inserted }
        env["PATH"] = path.joined(separator: ":")
        env.merge(config.env) { _, new in new }
        self.init(shell: config.shell, login: config.loginShell, environment: env)
    }
}

public struct ShellResult: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool
    public var launchError: String?
}

public enum Shell {
    /// Runs `command` through the runtime's shell. Never throws: failures are in the result.
    public static func run(
        _ command: String,
        runtime: Runtime,
        extraEnvironment: [String: String] = [:],
        stdin: Data? = nil,
        timeout: TimeInterval
    ) async -> ShellResult {
        var env = runtime.environment
        env.merge(extraEnvironment) { _, new in new }
        let arguments = (runtime.login ? ["-l"] : []) + ["-c", command]
        let shell = runtime.shell
        let environment = env
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runBlocking(
                    shell: shell, arguments: arguments, environment: environment, stdin: stdin, timeout: timeout))
            }
        }
    }

    private final class Box: @unchecked Sendable {
        var data = Data()
        var flag = false
    }

    private static func runBlocking(
        shell: String, arguments: [String], environment: [String: String], stdin: Data?, timeout: TimeInterval
    ) -> ShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = arguments
        process.environment = environment
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let input = stdin == nil ? nil : Pipe()
        process.standardInput = input ?? FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return ShellResult(status: -1, stdout: Data(), stderr: Data(), timedOut: false,
                               launchError: "could not launch \(shell): \(error.localizedDescription)")
        }

        let pid = process.processIdentifier
        let timedOut = Box()
        let killer = DispatchWorkItem {
            timedOut.flag = true
            terminate(pid: pid)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)

        if let stdin, let writer = input?.fileHandleForWriting {
            DispatchQueue.global().async {
                try? writer.write(contentsOf: stdin)  // SIGPIPE is ignored by the app; errors are fine here.
                try? writer.close()
            }
        }

        // Drain both pipes concurrently so a chatty stderr can't deadlock stdout.
        let outBox = Box(), errBox = Box()
        let outReader = out.fileHandleForReading, errReader = err.fileHandleForReading
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { outBox.data = outReader.readDataToEndOfFile() }
        DispatchQueue.global().async(group: group) { errBox.data = errReader.readDataToEndOfFile() }
        group.wait()
        process.waitUntilExit()
        killer.cancel()

        return ShellResult(status: process.terminationStatus, stdout: outBox.data, stderr: errBox.data,
                           timedOut: timedOut.flag, launchError: nil)
    }

    /// SIGTERM the shell and its direct children (pipelines), SIGKILL after 2s.
    private static func terminate(pid: pid_t) {
        @Sendable func signalTree(_ signal: Int32, _ name: String) {
            let pkill = Process()
            pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            pkill.arguments = ["-\(name)", "-P", String(pid)]
            try? pkill.run()
            pkill.waitUntilExit()
            kill(pid, signal)
        }
        signalTree(SIGTERM, "TERM")
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if kill(pid, 0) == 0 { signalTree(SIGKILL, "KILL") }
        }
    }
}
