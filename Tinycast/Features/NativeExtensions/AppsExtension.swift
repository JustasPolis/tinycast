import AppKit

/// Native quick app switcher (Caps+A) hosted in Tinycast's own PalettePanel.
@MainActor
final class AppsExtension: NativeExtension {
    private struct Item {
        enum Action {
            case browser
            case app(String)
        }
        let id: String
        let title: String
        let subtitle: String
        let symbol: String
        let action: Action
    }

    let id = "apps"
    let title = "Apps"
    let subtitle = "Quick app switcher"
    let systemImage = "square.grid.2x2"
    let placeholder = "Apps — press Enter or type to filter…"
    let emptyMessage = "No matching apps"

    var onRowsChanged: (() -> Void)?

    private static let allItems: [Item] = [
        Item(
            id: "browser", title: "Firefox Browser", subtitle: "Tabs & URLs · Caps+A+B",
            symbol: "globe", action: .browser),
        Item(
            id: "kitty", title: "Kitty", subtitle: "Terminal · Caps+A+K",
            symbol: "terminal", action: .app("kitty")),
        Item(
            id: "Slack", title: "Slack", subtitle: "Chat · Caps+A+S",
            symbol: "message", action: .app("Slack")),
        Item(
            id: "Finder", title: "Finder", subtitle: "Files · Caps+A+F",
            symbol: "folder", action: .app("Finder"))
    ]

    private var filteredItems: [Item] = allItems

    var rows: [NativeExtensionRow] {
        filteredItems.map {
            NativeExtensionRow(id: $0.id, title: $0.title, subtitle: $0.subtitle, symbolName: $0.symbol)
        }
    }

    func onOpen() {
        filteredItems = Self.allItems
    }

    func onQueryChange(_ query: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            filteredItems = Self.allItems
        } else {
            filteredItems = Self.allItems.filter {
                $0.title.lowercased().contains(q) || $0.subtitle.lowercased().contains(q)
            }
        }
        onRowsChanged?()
    }

    func activate(at index: Int, query: String, core: AppCore) {
        guard filteredItems.indices.contains(index) else { return }
        switch filteredItems[index].action {
        case .browser:
            core.nativeExtensions.open(
                id: "browser", paletteCoordinator: core.paletteCoordinator, palette: core.palette)
        case .app(let name):
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            Self.openApplication(named: name)
        }
    }

    static func openApplication(named name: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", name]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }
}
