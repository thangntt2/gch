import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let store = Store.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        // No Dock icon even when run unbundled (`swift run`).
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover)
            button.imagePosition = .imageLeading
        }

        let hosting = NSHostingController(rootView: MenuView().environment(store).environment(UIState()))
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = false

        store.start()
        renderStatusItem()
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.stop()
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            store.markSeen()
        }
    }

    /// Re-renders the menu bar icon whenever the summary it reads changes.
    private func renderStatusItem() {
        withObservationTracking {
            let summary = store.summary
            statusItem.button?.image = StatusIcon.image(for: summary)
            statusItem.button?.toolTip = summary.tooltip
        } onChange: {
            Task { @MainActor in self.renderStatusItem() }
        }
    }
}
