import AppKit
import GchCore
import SwiftUI

/// View-local state. Lives outside the views because `@State` is a macro in current SDKs and the
/// Command Line Tools don't ship the SwiftUI macro plugin, so the app must build without it.
@MainActor @Observable
final class UIState {
    var contentHeight: CGFloat = 0
    var hoveredRow: String?
}

struct MenuView: View {
    @Environment(Store.self) private var store
    @Environment(UIState.self) private var ui

    var body: some View {
        VStack(spacing: 0) {
            HeaderView()
            Divider()
            if let error = store.configError {
                Banner(text: error, systemImage: "exclamationmark.triangle.fill", color: .orange)
                Divider()
            }
            let sections = store.sections
            if sections.isEmpty {
                EmptyStateView()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(sections) { SectionView(section: $0) }
                    }
                    .padding(12)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { ui.contentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(max(ui.contentHeight, 60), 560))
            }
            Divider()
            FooterView()
        }
        .frame(width: 400)
    }
}

private struct HeaderView: View {
    @Environment(Store.self) private var store

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text("gch").font(.headline)
                Text(store.summary.tooltip.replacingOccurrences(of: "gch — ", with: ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            IconButton(systemImage: "arrow.clockwise", help: "Refresh all sources") { store.refreshAll() }
            IconButton(systemImage: "slider.horizontal.3", help: "Edit config (\(store.configPath))") { store.openConfig() }
            IconButton(systemImage: "power", help: "Quit gch") { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

private struct FooterView: View {
    @Environment(Store.self) private var store

    var body: some View {
        @Bindable var store = store
        HStack(spacing: 8) {
            serverLabel
            Spacer()
            if store.launchAtLoginAvailable {
                Toggle("Launch at login", isOn: $store.launchAtLogin)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
            }
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder private var serverLabel: some View {
        switch store.serverStatus {
        case .listening(let address):
            Label("Push API on \(address)", systemImage: "dot.radiowaves.left.and.right")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        case .starting:
            Label("Push API starting…", systemImage: "hourglass").foregroundStyle(.secondary)
        case .disabled:
            Label("Push API off", systemImage: "dot.radiowaves.left.and.right").foregroundStyle(.tertiary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .lineLimit(2)
                .help(message)
        }
    }
}

private struct EmptyStateView: View {
    @Environment(Store.self) private var store

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "circle.dashed").font(.title2).foregroundStyle(.tertiary)
            Text("Nothing tracked yet").font(.callout)
            Text("Add sources to the config, or push items to the API.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Edit config") { store.openConfig() }.controlSize(.small).padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }
}

private struct SectionView: View {
    @Environment(Store.self) private var store
    let section: SourceSection

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(section.name.uppercased())
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if section.isFetching {
                    ProgressView().controlSize(.mini)
                }
                Spacer()
                if let updated = section.lastUpdated {
                    TimelineView(.periodic(from: .now, by: 5)) { context in
                        Text(Format.ago(updated, now: context.date))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                }
                if section.kind == .push {
                    if !section.items.isEmpty {
                        IconButton(systemImage: "xmark.circle", help: "Clear all pushed items") {
                            store.clearPushSource(section.id)
                        }
                    }
                } else {
                    IconButton(systemImage: "arrow.clockwise", help: "Refresh") { store.refresh(sourceID: section.id) }
                }
            }
            .padding(.horizontal, 6)

            if let error = section.error {
                Text(error)
                    .font(.caption.monospaced())
                    .foregroundStyle(.red)
                    .lineLimit(5)
                    .textSelection(.enabled)
                    .padding(.horizontal, 6)
            }

            if section.items.isEmpty && section.error == nil {
                Text(section.hiddenCount > 0 ? "\(section.hiddenCount) finished, hidden" : "No items")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
            }

            ForEach(section.items) { item in
                ItemRow(item: item, sourceID: section.id, isPush: section.kind == .push)
            }

            if section.hiddenCount > 0 && !section.items.isEmpty {
                Text("+ \(section.hiddenCount) finished, hidden")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
            }
        }
    }
}

private struct ItemRow: View {
    @Environment(Store.self) private var store
    @Environment(UIState.self) private var ui
    let item: Item
    let sourceID: String
    let isPush: Bool

    private var rowKey: String { sourceID + "/" + item.id }
    private var isHovering: Bool { ui.hoveredRow == rowKey }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            StateIcon(state: item.state, hasProgress: item.progress != nil)
                .frame(width: 16, height: 16)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.title).font(.callout.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 4)
                    TimeLabel(item: item)
                }
                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if let progress = item.progress, !item.state.isTerminal {
                    HStack(spacing: 6) {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                            .tint(item.state.color)
                        Text(progress, format: .percent.precision(.fractionLength(0)))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                }
                if let detail = item.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(item.state == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .lineLimit(2)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovering && item.url != nil ? Color.primary.opacity(0.07) : .clear))
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering { ui.hoveredRow = rowKey } else if ui.hoveredRow == rowKey { ui.hoveredRow = nil }
        }
        .onTapGesture { openURL() }
        .help(item.url ?? item.id)
        .contextMenu {
            if item.url != nil { Button("Open Link") { openURL() } }
            Button("Copy ID") { copy(item.id) }
            if let url = item.url { Button("Copy Link") { copy(url) } }
            if isPush {
                Divider()
                Button("Dismiss") { store.dismiss(itemID: item.id, source: sourceID) }
            }
        }
    }

    private func openURL() {
        guard let raw = item.url, let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct StateIcon: View {
    let state: ItemState
    let hasProgress: Bool

    var body: some View {
        if state == .running && !hasProgress {
            ProgressView().controlSize(.small).scaleEffect(0.8)
        } else {
            Image(systemName: state.symbol)
                .foregroundStyle(state.color)
                .font(.system(size: 13))
        }
    }
}

/// Elapsed time for running items (ticking), duration or age for finished ones, ETA when known.
private struct TimeLabel: View {
    let item: Item

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let text = text(now: context.date) {
                Text(text)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func text(now: Date) -> String? {
        if item.state.isTerminal {
            if let start = item.startedAt, let end = item.finishedAt { return Format.duration(end.timeIntervalSince(start)) }
            if let end = item.finishedAt { return Format.ago(end, now: now) }
            return nil
        }
        var parts: [String] = []
        if let start = item.startedAt, item.state == .running || item.state == .waiting {
            parts.append(Format.duration(now.timeIntervalSince(start)))
        }
        if let eta = item.eta, eta > now {
            parts.append("~\(Format.duration(eta.timeIntervalSince(now))) left")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private struct IconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(help)
    }
}

private struct Banner: View {
    let text: String
    let systemImage: String
    let color: Color

    var body: some View {
        Label {
            Text(text).font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(color.opacity(0.1))
    }
}

extension ItemState {
    var symbol: String {
        switch self {
        case .queued: "clock"
        case .running: "circle.dashed"
        case .waiting: "hand.raised.circle.fill"
        case .succeeded: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .stopped: "stop.circle.fill"
        case .unknown: "questionmark.circle"
        }
    }

    var color: Color {
        switch self {
        case .queued: .secondary
        case .running: .accentColor
        case .waiting: .orange
        case .succeeded: .green
        case .failed: .red
        case .stopped, .unknown: .gray
        }
    }
}

enum Format {
    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return String(format: "%dm %02ds", s / 60, s % 60) }
        if s < 86400 { return String(format: "%dh %02dm", s / 3600, (s % 3600) / 60) }
        return "\(s / 86400)d \((s % 86400) / 3600)h"
    }

    static func ago(_ date: Date, now: Date) -> String {
        let s = now.timeIntervalSince(date)
        if s < 5 { return "now" }
        if s < 60 { return "\(Int(s))s ago" }
        if s < 3600 { return "\(Int(s / 60))m ago" }
        if s < 86400 { return "\(Int(s / 3600))h ago" }
        return "\(Int(s / 86400))d ago"
    }
}
