import AppKit

// One binary, two roles:
//   launched by macOS (Finder / `open` / login item; no args, stdin not a terminal) → menu bar app
//   called with arguments, or from a terminal                                       → CLI
let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty && isatty(STDIN_FILENO) == 0 {
    MainActor.assumeIsolated { runMenuBarApp() }
} else {
    GchCLI.main(arguments)
}

@MainActor
func runMenuBarApp() -> Never {
    // Commands and transforms are fed through pipes; a child that exits early must not kill us.
    signal(SIGPIPE, SIG_IGN)
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
    exit(0)
}
