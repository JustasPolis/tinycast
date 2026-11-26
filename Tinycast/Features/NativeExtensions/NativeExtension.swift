import AppKit
import SwiftUI

/// Lightweight row model shared by all native Swift extensions inside Tinycast's own PalettePanel.
struct NativeExtensionRow: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    let symbolName: String
    var iconHost: String? = nil
}

/// Lazy on-demand host -> NSImage cache: stores only compressed bytes and decodes visible cells.
@MainActor
final class FaviconCache {
    static let shared = FaviconCache()
    private var rawData: [String: Data] = [:]
    private var decoded: [String: NSImage] = [:]
    private var order: [String] = []
    private let maxDecoded = 150

    func image(forHost host: String) -> NSImage? {
        if let cached = decoded[host] {
            return cached
        }
        guard let data = rawData[host], let img = NSImage(data: data) else {
            return nil
        }
        decoded[host] = img
        order.append(host)
        if order.count > maxDecoded {
            let evicted = order.removeFirst()
            decoded.removeValue(forKey: evicted)
        }
        return img
    }

    func update(with dataByHost: [String: Data]) {
        for (host, data) in dataByHost {
            rawData[host] = data
        }
    }
}

/// Simple native Swift extension protocol — renders directly inside Tinycast's 8ms PalettePanel.
@MainActor
protocol NativeExtension: AnyObject {
    var id: String { get }
    var title: String { get }
    var subtitle: String { get }
    var systemImage: String { get }
    var placeholder: String { get }
    var emptyMessage: String { get }

    var rows: [NativeExtensionRow] { get }

    func onOpen()
    func onClose()
    func onQueryChange(_ query: String)
    func hasActions(at index: Int) -> Bool
    func actions(at index: Int, query: String, core: AppCore) -> PopoverMenuContent?
    func activate(at index: Int, query: String, core: AppCore)
    func secondary(at index: Int, query: String, core: AppCore) -> Bool
}

extension NativeExtension {
    var emptyMessage: String { "No results" }
    func onOpen() {}
    func onClose() {}
    func onQueryChange(_ query: String) {}
    func hasActions(at index: Int) -> Bool { false }
    func actions(at index: Int, query: String, core: AppCore) -> PopoverMenuContent? { nil }
    func secondary(at index: Int, query: String, core: AppCore) -> Bool { false }
}

/// Owns the built-in native Swift extensions and the active one hosted in Tinycast's PalettePanel.
@MainActor
@Observable
final class NativeExtensionManager {
    private(set) var extensions: [any NativeExtension] = []
    private(set) var active: (any NativeExtension)?
    /// Bumped whenever the active extension's rows change off-main-thread.
    private(set) var revision = 0

    init() {
        let apps = AppsExtension()
        let browser = FirefoxBrowserExtension()
        extensions = [apps, browser]
        browser.onRowsChanged = { [weak self] in
            self?.revision &+= 1
        }
        apps.onRowsChanged = { [weak self] in
            self?.revision &+= 1
        }
    }

    func start(appIndex: AppIndex) {
        let entries = extensions.map { ext in
            AppEntry(
                id: Self.entryID(for: ext.id),
                name: ext.title,
                url: URL(fileURLWithPath: "/"),
                bundleID: nil,
                kind: .extensionCommand,
                subtitle: ext.subtitle,
                iconOverride: .symbol(ext.systemImage),
                ownerName: "Native"
            )
        }
        appIndex.setExtensionCommands(entries)
    }

    static func entryID(for id: String) -> String {
        "native:\(id)"
    }

    func extensionNamed(_ id: String) -> (any NativeExtension)? {
        extensions.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
    }

    func open(id: String, paletteCoordinator: PaletteCoordinator, palette: PaletteState) {
        guard let ext = extensionNamed(id) else { return }
        if active !== ext {
            active?.onClose()
            active = ext
        }
        ext.onOpen()
        revision &+= 1
        palette.prepare(mode: .extensionCommand)
        paletteCoordinator.showPalette(mode: .extensionCommand)
    }

    func open(entryID: String, paletteCoordinator: PaletteCoordinator, palette: PaletteState) {
        let id = entryID.hasPrefix("native:") ? String(entryID.dropFirst("native:".count)) : entryID
        open(id: id, paletteCoordinator: paletteCoordinator, palette: palette)
    }

    @discardableResult
    func handleDeepLink(_ url: URL, paletteCoordinator: PaletteCoordinator, palette: PaletteState)
        -> Bool
    {
        guard let scheme = url.scheme?.lowercased(), scheme == "tinycast" || scheme == "raycast"
        else { return false }
        let segments = ([url.host].compactMap { $0 } + url.pathComponents.filter { $0 != "/" })
        guard let last = segments.last, extensionNamed(last) != nil else { return false }
        open(id: last, paletteCoordinator: paletteCoordinator, palette: palette)
        return true
    }

    func close() {
        active?.onClose()
        active = nil
    }
}

/// Shared `PaletteScreen` rendering any `NativeExtension` with Tinycast's exact native design system.
struct NativeExtensionScreen: PaletteScreen {
    let ext: (any NativeExtension)?
    let revision: Int
    let core: AppCore
    let vm: PaletteState

    var rows: [NativeExtensionRow] {
        _ = revision
        return ext?.rows ?? []
    }

    var primaryActionTitle: String { "Open" }

    func hasPrimaryAction(at selection: Int) -> Bool {
        rows.indices.contains(selection)
    }

    func hasActions(at selection: Int) -> Bool {
        ext?.hasActions(at: selection) ?? false
    }

    func actions(at selection: Int) -> PopoverMenuContent? {
        ext?.actions(at: selection, query: vm.query, core: core)
    }

    func activate(at selection: Int) {
        guard rows.indices.contains(selection) else { return }
        ext?.activate(at: selection, query: vm.query, core: core)
    }

    func secondary(at selection: Int) -> Bool {
        guard rows.indices.contains(selection) else { return false }
        return ext?.secondary(at: selection, query: vm.query, core: core) ?? false
    }

    func body(selection: Int, scroll: ScrollIntent) -> AnyView {
        let currentRows = rows
        return AnyView(
            NativeExtensionListView(
                rows: currentRows,
                emptyMessage: ext?.emptyMessage ?? "No results",
                selectedID: currentRows.indices.contains(selection) ? currentRows[selection].id : nil,
                scroll: scroll,
                onActivate: { row in
                    if let idx = currentRows.firstIndex(where: { $0.id == row.id }) {
                        ext?.activate(at: idx, query: vm.query, core: core)
                    }
                }
            ))
    }
}

private struct NativeExtensionListView: View {
    @Environment(\.metrics) private var metrics
    let rows: [NativeExtensionRow]
    let emptyMessage: String
    let selectedID: String?
    let scroll: ScrollIntent
    let onActivate: (NativeExtensionRow) -> Void

    private var firstRowSelected: Bool {
        selectedID != nil && selectedID == rows.first?.id
    }

    var body: some View {
        if rows.isEmpty {
            EmptyResults(text: emptyMessage)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            NativeExtensionRowView(row: row, selected: row.id == selectedID)
                                .selectionFrame(row.id == selectedID)
                                .contentShape(Rectangle())
                                .onTapGesture { onActivate(row) }
                        }
                    }
                    .padding(.horizontal, metrics.spacing.md)
                    .padding(.vertical, metrics.spacing.md)
                    .hideNativeScrollers()
                    .scrollOriginAnchor()
                }
                .edgeDissolve()
                .thinScrollbar()
                .scrollFollowsSelection(
                    scroll, row: selectedID, atOrigin: firstRowSelected, proxy: proxy)
            }
        }
    }
}

private struct NativeExtensionRowView: View {
    @Environment(\.metrics) private var metrics
    let row: NativeExtensionRow
    let selected: Bool
    @State private var hovered = false

    private var fill: Color {
        if selected { return Theme.Colors.selection }
        if hovered { return Theme.Colors.rowHover }
        return .clear
    }

    var body: some View {
        HStack(spacing: metrics.spacing.lg) {
            Group {
                if let host = row.iconHost, let favicon = FaviconCache.shared.image(forHost: host) {
                    Image(nsImage: favicon)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                } else {
                    EntryIconView(source: .symbol(row.symbolName))
                }
            }
            .frame(width: metrics.size.rowIcon, height: metrics.size.rowIcon)
            Text(row.title)
                .font(metrics.typography.rowTitle)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: metrics.spacing.md)
            Text(row.subtitle)
                .font(metrics.typography.rowTrailing)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, metrics.spacing.md)
        .padding(.vertical, metrics.spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: metrics.radius.row, style: .continuous)
                .fill(fill)
        )
        .armedHover($hovered)
    }
}
