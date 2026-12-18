import AppKit
import GchCore
import UserNotifications

/// Posts macOS notifications for state transitions. No-op when not running from an .app bundle
/// (UNUserNotificationCenter requires one).
final class Notifier: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private var isAvailable: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    func setUp() {
        guard isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func notify(item: Item, sourceName: String) {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        let verb: String = switch item.state {
        case .succeeded: "succeeded"
        case .failed: "failed"
        case .stopped: "stopped"
        case .waiting: "is waiting"
        case .running: "is running"
        case .queued: "is queued"
        case .unknown: "changed state"
        }
        content.title = "\(item.title) \(verb)"
        content.subtitle = sourceName
        content.body = item.detail ?? item.subtitle ?? ""
        content.sound = item.state == .failed ? .defaultCritical : .default
        if let url = item.url { content.userInfo = ["url": url] }
        content.threadIdentifier = sourceName
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// One notification per sync: the item itself when there's one, a count with the first titles otherwise.
    func notify(newEntries entries: [InboxEntry], sourceName: String) {
        guard isAvailable, let first = entries.first else { return }
        let content = UNMutableNotificationContent()
        if entries.count == 1 {
            content.title = first.item.title
            content.subtitle = sourceName
            content.body = [first.item.author, first.item.subtitle].compactMap { $0 }.joined(separator: " · ")
            if let url = first.item.url { content.userInfo = ["url": url] }
        } else {
            content.title = "\(entries.count) new in \(sourceName)"
            let titles = entries.prefix(3).map { "• " + $0.item.title }
            content.body = (titles + (entries.count > 3 ? ["and \(entries.count - 3) more"] : [])).joined(separator: "\n")
        }
        content.sound = .default
        content.threadIdentifier = "inbox." + sourceName
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // Show banners even though gch counts as the active app while its popover is open.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        guard let raw = response.notification.request.content.userInfo["url"] as? String,
              let url = URL(string: raw) else { return }
        await MainActor.run { _ = NSWorkspace.shared.open(url) }
    }
}

/// Calls `onChange` when a file or directory is written, renamed or deleted.
final class FileWatcher {
    private let source: DispatchSourceFileSystemObject

    init?(url: URL, onChange: @escaping @Sendable () -> Void) {
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete, .attrib], queue: .main)
        source.setEventHandler(handler: onChange)
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    deinit { source.cancel() }
}
