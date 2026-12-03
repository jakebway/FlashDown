import SwiftUI
import WebKit
import AVFoundation

struct Bookmark: Identifiable, Codable, Hashable {
    var id = UUID()
    var title: String
    var url: String
}

struct HistoryItem: Identifiable, Codable, Hashable {
    var id = UUID()
    var title: String
    var url: String
    var date: Date
}

@MainActor
final class BrowserStore: ObservableObject {
    static let shared = BrowserStore()

    @Published var tabs: [BrowserTab] = []
    @Published var currentID: UUID?
    /// What the address bar holds while it is being edited, so suggestions can follow along.
    @Published var addressText = ""
    /// Live search-engine completions for `addressText`, like Safari and Chrome show while typing.
    @Published var remoteSuggestions: [String] = []
    @Published var addressFocused = false
    @Published var searches: [String] = UserDefaults.standard.stringArray(forKey: "fd.searches") ?? []
    @Published var ready = false
    @Published var blockedTotal: Int { didSet { UserDefaults.standard.set(blockedTotal, forKey: "fd.blocked") } }
    @Published var bookmarks: [Bookmark] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(bookmarks), forKey: "fd.bookmarks") }
    }
    @Published var history: [HistoryItem] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(history), forKey: "fd.history") }
    }

    var current: BrowserTab? { tabs.first { $0.id == currentID } }
    private var started = false

    private init() {
        let d = UserDefaults.standard
        blockedTotal = d.integer(forKey: "fd.blocked")
        if let data = d.data(forKey: "fd.bookmarks"), let list = try? JSONDecoder().decode([Bookmark].self, from: data) {
            bookmarks = list
        } else {
            bookmarks = [
                Bookmark(title: "Google", url: "https://www.google.com"),
                Bookmark(title: "YouTube", url: "https://www.youtube.com"),
                Bookmark(title: "Wikipedia", url: "https://www.wikipedia.org"),
                Bookmark(title: "GitHub", url: "https://github.com"),
            ]
        }
        if let data = d.data(forKey: "fd.history"), let list = try? JSONDecoder().decode([HistoryItem].self, from: data) {
            history = list
        } else {
            history = []
        }
        for (name, label) in [(UIApplication.didBecomeActiveNotification, "app active"), (UIApplication.didEnterBackgroundNotification, "app in background"),
                              (UIApplication.didReceiveMemoryWarningNotification, "MEMORY WARNING")] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in Task { @MainActor in Diagnostics.shared.note(label) } }
        }
        // Leaving the app while a page video plays: float it in Picture in Picture.
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            try? AVAudioSession.sharedInstance().setActive(true)
            Task { @MainActor in
                Diagnostics.shared.note("app leaving the foreground")
                self?.saveSession()
                self?.current?.startPictureInPicture()
            }
        }
    }

    /// Compiles the ad blocker, then opens the tabs from last time (or a fresh Google tab).
    func start() async {
        if started { return }
        started = true
        await Shield.shared.prepare()
        if let data = try? Data(contentsOf: sessionURL), let session = try? JSONDecoder().decode(Session.self, from: data), !session.tabs.isEmpty {
            for saved in session.tabs { newTab(url: saved.url, select: false, restoring: saved.state) }
            currentID = tabs[min(session.selected, tabs.count - 1)].id
        } else {
            newTab(url: AppSettings.shared.homeURL)
        }
        ready = true
    }

    @discardableResult
    func newTab(url: String? = nil, privateMode: Bool = false, select: Bool = true, restoring state: Data? = nil) -> BrowserTab {
        current?.takeSnapshot()
        let tab = BrowserTab(isPrivate: privateMode, store: self)
        tabs.append(tab)
        if select || currentID == nil { currentID = tab.id }
        if let state = state { tab.restore(state, fallbackURL: url) } else { tab.load(url ?? AppSettings.shared.homeURL) }
        persist()
        return tab
    }

    func select(_ tab: BrowserTab) {
        current?.takeSnapshot()
        currentID = tab.id
        persist()
    }

    func close(_ tab: BrowserTab) {
        guard let i = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tabs.remove(at: i)
        if tabs.isEmpty {
            newTab()
        } else if currentID == tab.id {
            currentID = tabs[min(i, tabs.count - 1)].id
        }
        persist()
    }

    func closeAll() {
        tabs.removeAll()
        newTab()
    }

    // MARK: Remembering the open tabs (like Safari and Chrome do)

    /// A tab as saved: its address and WebKit's own record of it, which holds the whole back/forward list and scroll position.
    private struct SavedTab: Codable { var url: String; var state: Data? }
    private struct Session: Codable { var tabs: [SavedTab]; var selected: Int }
    private var sessionURL: URL { Paths.support.appendingPathComponent("tabs.json") }
    private var pendingSave: Task<Void, Never>?

    /// Saves the open tabs a moment from now (page loads fire this often); private tabs are never saved.
    func persist() {
        pendingSave?.cancel()
        pendingSave = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if !Task.isCancelled { saveSession() }
        }
    }

    /// Saves the open tabs right now (the app is leaving the foreground and may be closed for good).
    func saveSession() {
        pendingSave?.cancel()
        guard ready else { return }
        let normal = tabs.filter { !$0.isPrivate }
        let saved = normal.compactMap { tab -> SavedTab? in
            guard let url = (tab.url ?? tab.webView.url)?.absoluteString else { return nil }
            return SavedTab(url: url, state: tab.webView.interactionState as? Data)
        }
        guard !saved.isEmpty else { return }
        let selected = normal.firstIndex { $0.id == currentID } ?? 0
        if let data = try? JSONEncoder().encode(Session(tabs: saved, selected: min(selected, max(0, saved.count - 1)))) {
            try? data.write(to: sessionURL, options: .atomic)
        }
    }

    func recordVisit(title: String, url: URL) {
        let s = url.absoluteString
        if let first = history.first, first.url == s { return }
        history.insert(HistoryItem(title: title.isEmpty ? (url.host ?? s) : title, url: s, date: Date()), at: 0)
        if history.count > 300 { history.removeLast(history.count - 300) }
    }

    func clearHistory() { history = []; searches = []; UserDefaults.standard.removeObject(forKey: "fd.searches") }

    func recordSearch(_ q: String) {
        var list = searches.filter { $0.caseInsensitiveCompare(q) != .orderedSame }
        list.insert(q, at: 0)
        searches = Array(list.prefix(100))
        UserDefaults.standard.set(searches, forKey: "fd.searches")
    }

    struct Suggestion: Identifiable {
        enum Kind { case typed, search, remote, history, bookmark }
        let id = UUID()
        let kind: Kind
        let title: String
        let detail: String
        let go: String
    }

    /// Asks the search engine what people type after this. Quiet on failure; results only apply if the text is unchanged.
    func fetchRemoteSuggestions(for text: String) async {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Looks like an address (has a scheme, or a dot and no spaces): no search completions needed.
        if q.isEmpty || q.contains("://") || (q.contains(".") && !q.contains(" ")) {
            remoteSuggestions = []; return
        }
        guard let enc = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: AppSettings.shared.engine.suggestPrefix + enc) else { return }
        var req = URLRequest(url: url, timeoutInterval: 4)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: req), !Task.isCancelled,
              let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
              json.count > 1, let list = json[1] as? [String] else { return }
        if q == addressText.trimmingCharacters(in: .whitespacesAndNewlines) { remoteSuggestions = list }
    }

    /// Matches for what is being typed: the typed text itself, past searches, bookmarks and visited pages.
    func suggestions(for text: String) -> [Suggestion] {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        if t.isEmpty { return searches.prefix(6).map { Suggestion(kind: .search, title: $0, detail: "", go: $0) } }
        var out = [Suggestion(kind: .typed, title: text.trimmingCharacters(in: .whitespaces), detail: "Search or go", go: text)]
        let past = searches.filter { $0.lowercased().contains(t) && $0.lowercased() != t }
            .sorted { ($0.lowercased().hasPrefix(t) ? 0 : 1) < ($1.lowercased().hasPrefix(t) ? 0 : 1) }
        out += past.prefix(2).map { Suggestion(kind: .search, title: $0, detail: "", go: $0) }
        let have = Set(out.map { $0.title.lowercased() })
        out += remoteSuggestions.filter { !have.contains($0.lowercased()) }.prefix(6)
            .map { Suggestion(kind: .remote, title: $0, detail: "", go: $0) }
        out += bookmarks.filter { $0.title.lowercased().contains(t) || $0.url.lowercased().contains(t) }.prefix(2)
            .map { Suggestion(kind: .bookmark, title: $0.title, detail: $0.url, go: $0.url) }
        var seen = Set(out.map { $0.go })
        for h in history where h.title.lowercased().contains(t) || h.url.lowercased().contains(t) {
            if seen.contains(h.url) { continue }
            seen.insert(h.url)
            out.append(Suggestion(kind: .history, title: h.title, detail: h.url, go: h.url))
            if out.count >= 10 { break }
        }
        return out
    }

    /// Wipes cookies, caches and site data.
    func clearBrowsingData() {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: Date(timeIntervalSince1970: 0)) {}
        clearHistory()
    }

    func isBookmarked(_ url: URL?) -> Bool {
        guard let s = url?.absoluteString else { return false }
        return bookmarks.contains { $0.url == s }
    }

    func toggleBookmark(for tab: BrowserTab) {
        guard let url = tab.url, url.scheme?.hasPrefix("http") == true else { return }
        if let i = bookmarks.firstIndex(where: { $0.url == url.absoluteString }) {
            bookmarks.remove(at: i)
        } else {
            let t = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
            bookmarks.insert(Bookmark(title: t.isEmpty ? (url.host ?? url.absoluteString) : t, url: url.absoluteString), at: 0)
        }
    }
}
