import AppKit
import Darwin
import SQLite3

/// Native Firefox tab switcher + instant off-main-thread UTF-8 fuzzy history/bookmark search.
/// Hosted inside Tinycast's own 8ms PalettePanel.
@MainActor
final class FirefoxBrowserExtension: NativeExtension {
    struct Page: Codable, Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let url: String
    }

    struct HistoryEntry: Identifiable, Equatable, Sendable {
        var id: String { url }
        let title: String
        let url: String
        let normalizedURL: String
        let searchTitle: String
        let searchURL: String
        let frecency: Int
        let visitCount: Int
        let isBookmark: Bool
    }

    enum Item: Sendable {
        case tab(Page)
        case history(HistoryEntry)
        case openNew(String)

        var row: NativeExtensionRow {
            switch self {
            case .tab(let page):
                return NativeExtensionRow(
                    id: "tab:\(page.id)",
                    title: page.title.isEmpty ? page.url : page.title,
                    subtitle: FirefoxBrowserExtension.normalizeURL(page.url),
                    symbolName: "globe",
                    iconHost: FirefoxBrowserExtension.host(of: page.url))
            case .history(let item):
                return NativeExtensionRow(
                    id: "hist:\(item.url)",
                    title: item.title.isEmpty ? item.normalizedURL : item.title,
                    subtitle: item.normalizedURL,
                    symbolName: item.isBookmark ? "bookmark" : "clock.arrow.circlepath",
                    iconHost: FirefoxBrowserExtension.host(of: item.url))
            case .openNew(let query):
                return NativeExtensionRow(
                    id: "new:\(query)",
                    title: "Open “\(query)”",
                    subtitle: "New Firefox tab",
                    symbolName: "plus.circle")
            }
        }
    }

    let id = "browser"
    let title = "Firefox Browser"
    let subtitle = "Switch tabs or search history & URLs"
    let systemImage = "globe"
    let placeholder = "Switch tabs, search history, or enter URL…"
    let emptyMessage = "Type a URL or search query to open a tab"

    var onRowsChanged: (() -> Void)?

    private var pages: [Page] = []
    private var history: [HistoryEntry] = []
    private var displayedItems: [Item] = []
    private(set) var rows: [NativeExtensionRow] = []
    private var currentQuery = ""

    private var backgroundPollTask: Task<Void, Never>?
    private var activePollTask: Task<Void, Never>?
    private var historyLoadTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var lastHistoryLoad: Date = .distantPast
    private var lastFaviconLoad: Date = .distantPast

    private static let socketPath =
        ProcessInfo.processInfo.environment["TINYCAST_FIREFOX_SOCK"] ?? "/tmp/tinycast-firefox.sock"
    private static let firefoxBinary =
        "/Applications/Firefox Developer Edition.app/Contents/MacOS/firefox"
    nonisolated private static let profilePath =
        NSString(string: "~/Library/Application Support/TinycastFirefox").expandingTildeInPath

    init() {
        startBackgroundWarmup()
    }

    private func startBackgroundWarmup() {
        reloadHistoryInBackground()
        backgroundPollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshTabs()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func onOpen() {
        currentQuery = ""
        searchTask?.cancel()
        setDisplayedItems(pages.map(Item.tab))

        activePollTask?.cancel()
        activePollTask = Task { [weak self] in
            await self?.refreshTabs()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                await self?.refreshTabs()
            }
        }
        reloadHistoryInBackground()
    }

    func onClose() {
        activePollTask?.cancel()
        activePollTask = nil
        searchTask?.cancel()
        searchTask = nil
    }

    func onQueryChange(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        currentQuery = trimmed
        recomputeResults(for: trimmed)
    }

    func hasActions(at index: Int) -> Bool {
        guard displayedItems.indices.contains(index) else { return false }
        if case .tab = displayedItems[index] { return true }
        return false
    }

    func actions(at index: Int, query: String, core: AppCore) -> PopoverMenuContent? {
        guard displayedItems.indices.contains(index),
            case .tab(let page) = displayedItems[index]
        else { return nil }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var items: [PopoverMenuItem] = [
            PopoverMenuItem(title: "Switch to Tab", systemImage: "arrow.right") {
                self.perform(
                    command: "activate", args: [page.id], closeOnSuccess: true,
                    paletteCoordinator: core.paletteCoordinator)
            }
        ]
        if !trimmed.isEmpty {
            items.append(
                PopoverMenuItem(title: "Navigate This Tab", systemImage: "globe") {
                    self.perform(
                        command: "navigate", args: [page.id, trimmed], closeOnSuccess: true,
                        paletteCoordinator: core.paletteCoordinator)
                })
        }
        items.append(contentsOf: [
            PopoverMenuItem(title: "Reload", systemImage: "arrow.clockwise") {
                self.perform(
                    command: "reload", args: [page.id], closeOnSuccess: false,
                    paletteCoordinator: core.paletteCoordinator)
            },
            PopoverMenuItem(title: "Back", systemImage: "arrow.left") {
                self.perform(
                    command: "back", args: [page.id], closeOnSuccess: false,
                    paletteCoordinator: core.paletteCoordinator)
            },
            PopoverMenuItem(title: "Forward", systemImage: "arrow.right") {
                self.perform(
                    command: "forward", args: [page.id], closeOnSuccess: false,
                    paletteCoordinator: core.paletteCoordinator)
            },
            PopoverMenuItem(
                title: "Close Tab", systemImage: "xmark.circle", startsSection: true,
                isDestructive: true
            ) {
                self.perform(
                    command: "close", args: [page.id], closeOnSuccess: false,
                    paletteCoordinator: core.paletteCoordinator)
            }
        ])
        return PopoverMenuContent(header: page.title, items: items)
    }

    func activate(at index: Int, query: String, core: AppCore) {
        guard displayedItems.indices.contains(index) else { return }
        switch displayedItems[index] {
        case .tab(let page):
            perform(
                command: "activate", args: [page.id], closeOnSuccess: true,
                paletteCoordinator: core.paletteCoordinator)
        case .history(let item):
            perform(
                command: "open", args: [item.url], closeOnSuccess: true,
                paletteCoordinator: core.paletteCoordinator)
        case .openNew(let q):
            perform(
                command: "open", args: [q], closeOnSuccess: true,
                paletteCoordinator: core.paletteCoordinator)
        }
    }

    func secondary(at index: Int, query: String, core: AppCore) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard displayedItems.indices.contains(index),
            case .tab(let page) = displayedItems[index], !trimmed.isEmpty
        else { return false }
        perform(
            command: "navigate", args: [page.id, trimmed], closeOnSuccess: true,
            paletteCoordinator: core.paletteCoordinator)
        return true
    }

    private func setDisplayedItems(_ items: [Item]) {
        displayedItems = items
        rows = items.map(\.row)
        onRowsChanged?()
    }

    private func refreshTabs() async {
        do {
            let result = try await Self.sendSocket(command: "list", args: [])
            if result != pages {
                pages = result
                recomputeResults(for: currentQuery)
            }
        } catch FirefoxSocketError.notRunning {
            if !pages.isEmpty {
                pages = []
                recomputeResults(for: currentQuery)
            }
        } catch {
            // Keep existing cached tabs on transient error.
        }
    }

    private func reloadHistoryInBackground() {
        guard historyLoadTask == nil else { return }
        let now = Date()
        let shouldLoadHistory = history.isEmpty || now.timeIntervalSince(lastHistoryLoad) >= 30
        let shouldLoadFavicons = now.timeIntervalSince(lastFaviconLoad) >= 300
        guard shouldLoadHistory || shouldLoadFavicons else { return }

        if shouldLoadHistory { lastHistoryLoad = now }
        if shouldLoadFavicons { lastFaviconLoad = now }

        historyLoadTask = Task { [weak self] in
            defer { self?.historyLoadTask = nil }
            let (entries, favicons) = await Task.detached(priority: .utility) {
                let hist = shouldLoadHistory ? Self.loadPlacesHistory() : []
                let favs = shouldLoadFavicons ? Self.loadFavicons() : [:]
                return (hist, favs)
            }.value
            guard let self else { return }
            if !favicons.isEmpty {
                FaviconCache.shared.update(with: favicons)
                self.onRowsChanged?()
            }
            if !entries.isEmpty {
                self.history = entries
                if !self.currentQuery.isEmpty {
                    self.recomputeResults(for: self.currentQuery)
                }
            }
        }
    }

    private func recomputeResults(for trimmed: String) {
        searchTask?.cancel()
        guard !trimmed.isEmpty else {
            setDisplayedItems(pages.map(Item.tab))
            return
        }

        let pagesSnapshot = pages
        let historySnapshot = history
        searchTask = Task { [weak self] in
            let items = await Task.detached(priority: .userInitiated) {
                Self.rankResults(query: trimmed, pages: pagesSnapshot, history: historySnapshot)
            }.value
            guard !Task.isCancelled, let self, self.currentQuery == trimmed else { return }
            self.setDisplayedItems(items)
        }
    }

    private func perform(
        command: String, args: [String], closeOnSuccess: Bool,
        paletteCoordinator: PaletteCoordinator
    ) {
        if closeOnSuccess {
            paletteCoordinator.hidePalette(restoreFocus: false)
        }
        Task { [weak self] in
            do {
                let updated: [Page]
                if command == "open", let raw = args.first {
                    let url = Self.resolveDestination(raw)
                    do {
                        updated = try await Self.sendSocket(command: "open", args: [url])
                    } catch {
                        updated = try await Self.launchFirefox(initialURL: url)
                    }
                } else if command == "navigate", args.count >= 2 {
                    let url = Self.resolveDestination(args[1])
                    updated = try await Self.sendSocket(command: "navigate", args: [args[0], url])
                } else {
                    updated = try await Self.sendSocket(command: command, args: args)
                }
                guard let self else { return }
                self.pages = updated
                self.recomputeResults(for: self.currentQuery)
            } catch {
                // Ignore transient errors after action
            }
        }
    }

    // MARK: - Fast Off-Main-Thread UTF-8 Fuzzy Search

    private nonisolated static func rankResults(
        query: String, pages: [Page], history: [HistoryEntry]
    ) -> [Item] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map { Array($0.utf8) }
        guard !terms.isEmpty else { return pages.map(Item.tab) }

        var rankedTabs: [(page: Page, score: Int)] = []
        rankedTabs.reserveCapacity(pages.count)
        for page in pages {
            let normURL = normalizeURL(page.url)
            if let score = scoreCandidate(terms: terms, title: page.title.lowercased(), url: normURL)
            {
                rankedTabs.append((page, score))
            }
        }
        rankedTabs.sort { $0.score > $1.score }

        var result = rankedTabs.map { Item.tab($0.page) }
        let openTabURLs = Set(rankedTabs.map { $0.page.url })

        var topHistory: [(entry: HistoryEntry, score: Int)] = []
        topHistory.reserveCapacity(32)
        for entry in history {
            if openTabURLs.contains(entry.url) { continue }
            guard
                let matchScore = scoreCandidate(
                    terms: terms, title: entry.searchTitle, url: entry.searchURL)
            else { continue }
            let frecencyBonus = min(15_000, max(0, entry.frecency) / 2)
            let bookmarkBonus = entry.isBookmark ? 3_000 : 0
            topHistory.append((entry, matchScore + frecencyBonus + bookmarkBonus))
        }
        topHistory.sort { $0.score > $1.score }
        result.append(contentsOf: topHistory.prefix(12).map { Item.history($0.entry) })

        result.append(.openNew(query))
        return result
    }

    private nonisolated static func scoreCandidate(
        terms: [[UInt8]], title: String, url: String
    ) -> Int? {
        var total = 0
        for term in terms {
            let tScore = title.isEmpty ? nil : fastFuzzyScore(query: term, candidate: title)
            let uScore = fastFuzzyScore(query: term, candidate: url)
            switch (tScore, uScore) {
            case (let a?, let b?): total += max(a, b)
            case (let a?, nil): total += a
            case (nil, let b?): total += b
            case (nil, nil): return nil
            }
        }
        return total
    }

    private nonisolated static func fastFuzzyScore(query: [UInt8], candidate: String) -> Int? {
        guard !query.isEmpty else { return 0 }
        return candidate.utf8.withContiguousStorageIfAvailable { buf -> Int? in
            scoreBytes(query: query, cand: buf)
        } ?? scoreBytes(query: query, cand: Array(candidate.utf8))
    }

    private nonisolated static func scoreBytes<C: RandomAccessCollection>(
        query: [UInt8], cand: C
    ) -> Int? where C.Element == UInt8, C.Index == Int {
        let qLen = query.count
        let cLen = cand.count
        guard qLen <= cLen else { return nil }

        let firstByte = query[0]
        var bestSubstringScore: Int?
        var i = 0
        let limit = cLen - qLen
        while i <= limit {
            if cand[i] == firstByte {
                var matched = true
                var j = 1
                while j < qLen {
                    if cand[i + j] != query[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched {
                    if i == 0 {
                        return cLen == qLen ? 100_000 : 90_000 - min(cLen, 500)
                    }
                    let prev = cand[i - 1]
                    let isBoundary =
                        prev == 0x20 || prev == 0x2F || prev == 0x2E || prev == 0x2D
                        || prev == 0x5F || prev == 0x3F || prev == 0x26 || prev == 0x3D
                    let s = (isBoundary ? 80_000 : 70_000) - min(i, 200) - min(cLen, 500)
                    if bestSubstringScore == nil || s > bestSubstringScore! {
                        bestSubstringScore = s
                        if isBoundary { return s }
                    }
                }
            }
            i += 1
        }
        if let bestSubstringScore { return bestSubstringScore }

        guard qLen >= 2 else { return nil }
        var qi = 0
        var bonus = 0
        var prevMatch = -2
        for ci in 0..<cLen {
            if cand[ci] == query[qi] {
                if ci == prevMatch + 1 { bonus += 40 }
                if ci == 0 {
                    bonus += 60
                } else {
                    let prev = cand[ci - 1]
                    if prev == 0x20 || prev == 0x2F || prev == 0x2E || prev == 0x2D || prev == 0x5F
                    {
                        bonus += 50
                    }
                }
                prevMatch = ci
                qi += 1
                if qi == qLen {
                    return 40_000 + bonus - min(cLen, 500)
                }
            }
        }
        return nil
    }

    // MARK: - URL normalization & resolution

    nonisolated static func host(of url: String) -> String? {
        let norm = normalizeURL(url)
        guard let end = norm.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" || $0 == ":" })
        else { return norm.isEmpty ? nil : norm }
        let h = String(norm[..<end])
        return h.isEmpty ? nil : h
    }

    nonisolated static func normalizeURL(_ url: String) -> String {
        var s = url.lowercased()
        if s.hasPrefix("https://") {
            s.removeFirst("https://".count)
        } else if s.hasPrefix("http://") {
            s.removeFirst("http://".count)
        }
        if s.hasPrefix("www.") {
            s.removeFirst("www.".count)
        }
        return s
    }

    static func resolveDestination(_ text: String) -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value == "about:blank" { return "about:blank" }
        if value.hasPrefix("http://") || value.hasPrefix("https://") {
            return value
        }
        if !value.contains(where: \.isWhitespace) {
            if value.hasPrefix("localhost") {
                return "http://\(value)"
            }
            if value.contains(".") {
                return "https://\(value)"
            }
        }
        let encoded =
            value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
        return "https://duckduckgo.com/?q=\(encoded)"
    }

    // MARK: - Native SQLite3 Firefox History & Bookmarks Loader

    private nonisolated static func loadPlacesHistory() -> [HistoryEntry] {
        var dbPaths: [String] = []
        let primary = (profilePath as NSString).appendingPathComponent("places.sqlite")
        if FileManager.default.fileExists(atPath: primary) {
            dbPaths.append(primary)
        }

        let firefoxProfilesDir = NSString(
            string: "~/Library/Application Support/Firefox/Profiles"
        ).expandingTildeInPath
        if let children = try? FileManager.default.contentsOfDirectory(atPath: firefoxProfilesDir) {
            for child in children {
                let candidate = ((firefoxProfilesDir as NSString).appendingPathComponent(child)
                    as NSString).appendingPathComponent("places.sqlite")
                if FileManager.default.fileExists(atPath: candidate) {
                    dbPaths.append(candidate)
                }
            }
        }

        var merged: [String: HistoryEntry] = [:]
        for path in dbPaths {
            for entry in readPlacesDB(at: path) {
                if let existing = merged[entry.url] {
                    if entry.frecency > existing.frecency || (entry.isBookmark && !existing.isBookmark)
                    {
                        let title = entry.title.isEmpty ? existing.title : entry.title
                        merged[entry.url] = HistoryEntry(
                            title: title,
                            url: entry.url,
                            normalizedURL: entry.normalizedURL,
                            searchTitle: title.lowercased(),
                            searchURL: entry.searchURL,
                            frecency: max(entry.frecency, existing.frecency),
                            visitCount: max(entry.visitCount, existing.visitCount),
                            isBookmark: entry.isBookmark || existing.isBookmark
                        )
                    }
                } else {
                    merged[entry.url] = entry
                }
            }
        }

        return merged.values.sorted {
            if $0.isBookmark != $1.isBookmark, $0.frecency == $1.frecency {
                return $0.isBookmark
            }
            return $0.frecency > $1.frecency
        }
    }

    private nonisolated static func readPlacesDB(at path: String) -> [HistoryEntry] {
        if let rows = queryPlacesDB(uri: "file:\(encodeURIPath(path))?mode=ro") {
            return rows
        }
        return queryPlacesDB(uri: "file:\(encodeURIPath(path))?mode=ro&immutable=1") ?? []
    }

    private nonisolated static func encodeURIPath(_ path: String) -> String {
        path.replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3F")
            .replacingOccurrences(of: "#", with: "%23")
    }

    private nonisolated static func queryPlacesDB(uri: String) -> [HistoryEntry]? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 80)

        let sql = """
            SELECT
                p.url,
                COALESCE(NULLIF(b.title, ''), NULLIF(p.title, ''), '') AS title,
                COALESCE(p.frecency, 0) AS frecency,
                COALESCE(p.visit_count, 0) AS visit_count,
                CASE WHEN b.id IS NOT NULL THEN 1 ELSE 0 END AS is_bookmark
            FROM moz_places p
            LEFT JOIN moz_bookmarks b ON b.fk = p.id AND b.type = 1
            WHERE (p.url LIKE 'http://%' OR p.url LIKE 'https://%')
              AND p.hidden = 0
              AND (p.visit_count > 0 OR b.id IS NOT NULL)
            ORDER BY p.frecency DESC
            LIMIT 4000
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var results: [HistoryEntry] = []
        results.reserveCapacity(1024)
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let urlCStr = sqlite3_column_text(stmt, 0) else { continue }
            let url = String(cString: urlCStr)
            let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let frecency = Int(sqlite3_column_int64(stmt, 2))
            let visitCount = Int(sqlite3_column_int64(stmt, 3))
            let isBookmark = sqlite3_column_int(stmt, 4) != 0
            let norm = normalizeURL(url)
            results.append(
                HistoryEntry(
                    title: title,
                    url: url,
                    normalizedURL: norm,
                    searchTitle: title.lowercased(),
                    searchURL: norm,
                    frecency: frecency,
                    visitCount: visitCount,
                    isBookmark: isBookmark
                ))
        }
        return results
    }

    // MARK: - Native SQLite3 Firefox Favicons Loader

    private nonisolated static func loadFavicons() -> [String: Data] {
        var dbPaths: [String] = []
        let primary = (profilePath as NSString).appendingPathComponent("favicons.sqlite")
        if FileManager.default.fileExists(atPath: primary) {
            dbPaths.append(primary)
        }
        let firefoxProfilesDir = NSString(
            string: "~/Library/Application Support/Firefox/Profiles"
        ).expandingTildeInPath
        if let children = try? FileManager.default.contentsOfDirectory(atPath: firefoxProfilesDir) {
            for child in children {
                let candidate = ((firefoxProfilesDir as NSString).appendingPathComponent(child)
                    as NSString).appendingPathComponent("favicons.sqlite")
                if FileManager.default.fileExists(atPath: candidate) {
                    dbPaths.append(candidate)
                }
            }
        }

        var byHost: [String: (width: Int, data: Data)] = [:]
        for path in dbPaths {
            let rows =
                queryFaviconsDB(uri: "file:\(encodeURIPath(path))?mode=ro")
                ?? queryFaviconsDB(uri: "file:\(encodeURIPath(path))?mode=ro&immutable=1")
                ?? []
            for (host, width, data) in rows {
                if let existing = byHost[host] {
                    // Prefer crisp 32-64px icons over tiny 16px ones.
                    let existingGood = existing.width >= 32
                    let newGood = width >= 32
                    if (!existingGood && newGood) || (existingGood == newGood && width > existing.width && width <= 128) {
                        byHost[host] = (width, data)
                    }
                } else {
                    byHost[host] = (width, data)
                }
            }
        }
        return byHost.mapValues(\.data)
    }

    private nonisolated static func queryFaviconsDB(uri: String) -> [(String, Int, Data)]? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 80)

        let sql = """
            SELECT p.page_url, i.width, i.data
            FROM moz_pages_w_icons p
            JOIN moz_icons_to_pages m ON m.page_id = p.id
            JOIN moz_icons i ON i.id = m.icon_id
            WHERE i.data IS NOT NULL AND length(i.data) > 0 AND length(i.data) < 65536
            ORDER BY i.width DESC
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var results: [(String, Int, Data)] = []
        var seenHosts = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let urlCStr = sqlite3_column_text(stmt, 0),
                let blob = sqlite3_column_blob(stmt, 2)
            else { continue }
            let url = String(cString: urlCStr)
            guard let h = host(of: url), !seenHosts.contains(h) else { continue }
            let width = Int(sqlite3_column_int(stmt, 1))
            let size = Int(sqlite3_column_bytes(stmt, 2))
            guard size > 0 else { continue }
            seenHosts.insert(h)
            results.append((h, width, Data(bytes: blob, count: size)))
        }
        return results
    }

    // MARK: - Direct POSIX Unix Socket Client (<1ms)

    private enum FirefoxSocketError: LocalizedError {
        case notRunning
        case protocolError(String)

        var errorDescription: String? {
            switch self {
            case .notRunning: return "Firefox is not running."
            case .protocolError(let msg): return msg
            }
        }
    }

    private struct SocketRequest: Encodable {
        let command: String
        let args: [String]
    }

    private struct SocketResponse: Decodable {
        struct ResultPayload: Decodable {
            let pages: [Page]?
        }
        let ok: Bool
        let result: ResultPayload?
        let error: String?
    }

    private static func sendSocket(command: String, args: [String]) async throws -> [Page] {
        let path = socketPath
        return try await Task.detached(priority: .userInitiated) {
            try sendSocketSync(path: path, command: command, args: args)
        }.value
    }

    private nonisolated static func sendSocketSync(path: String, command: String, args: [String])
        throws -> [Page]
    {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FirefoxSocketError.protocolError("Failed to create socket") }
        defer { Darwin.close(fd) }

        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        _ = setsockopt(
            fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(
            fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < maxLen else {
            throw FirefoxSocketError.protocolError("Socket path too long")
        }
        _ = withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            path.withCString { cstr in
                strncpy(ptr, cstr, maxLen - 1)
            }
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connectResult != 0 {
            if errno == ENOENT || errno == ECONNREFUSED {
                throw FirefoxSocketError.notRunning
            }
            throw FirefoxSocketError.protocolError("Socket connect failed (\(errno))")
        }

        var payload = try JSONEncoder().encode(SocketRequest(command: command, args: args))
        payload.append(0x0A)

        try payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < payload.count {
                let n = Darwin.write(fd, base.advanced(by: sent), payload.count - sent)
                if n <= 0 { throw FirefoxSocketError.protocolError("Socket write failed") }
                sent += n
            }
        }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            if chunk[..<n].contains(0x0A) { break }
        }

        if let nl = buffer.firstIndex(of: 0x0A) {
            buffer = buffer[..<nl]
        }
        guard !buffer.isEmpty else {
            throw FirefoxSocketError.protocolError("Empty response from Firefox host")
        }
        let response = try JSONDecoder().decode(SocketResponse.self, from: buffer)
        guard response.ok else {
            throw FirefoxSocketError.protocolError(response.error ?? "Firefox extension error")
        }
        return response.result?.pages ?? []
    }

    private static func launchFirefox(initialURL: String) async throws -> [Page] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: firefoxBinary)
        process.arguments = ["--profile", profilePath, initialURL]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()

        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(200))
            if let pages = try? await sendSocket(command: "list", args: []) {
                return pages
            }
        }
        return []
    }
}
