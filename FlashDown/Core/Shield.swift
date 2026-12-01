import Foundation
import WebKit

/// The ad blocker. Filter lists (EasyList-based, bundled as WebKit content-blocker JSON) are compiled once on the
/// device and cached by WebKit, so later launches are instant. Every list compiles on its own: if one ever fails,
/// the rest still protect the page. A small extra list also blocks third-party pop-up windows outright.
@MainActor
final class Shield: ObservableObject {
    static let shared = Shield()

    @Published private(set) var isReady = false
    @Published private(set) var status = ""
    private(set) var lists: [WKContentRuleList] = []
    private var running: Task<Void, Never>?

    private static let popupRules = """
    [{"trigger":{"url-filter":".*","resource-type":["popup"],"load-type":["third-party"]},"action":{"type":"block"}}]
    """

    func prepare() async {
        if isReady { return }
        if let running = running { await running.value; return }
        let task = Task { await self.compileAll() }
        running = task
        await task.value
    }

    private func names() -> [String] {
        var out: [String] = []
        var n = 1
        while Bundle.main.url(forResource: "shield-net-\(n)", withExtension: "json") != nil {
            out.append("shield-net-\(n)")
            n += 1
        }
        if Bundle.main.url(forResource: "shield-hide", withExtension: "json") != nil { out.append("shield-hide") }
        return out
    }

    private func compileAll() async {
        let store: WKContentRuleListStore? = WKContentRuleListStore.default()
        guard let store = store else { isReady = true; return }
        var wanted: [(id: String, json: String)] = []
        for name in names() {
            guard let url = Bundle.main.url(forResource: name, withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let json = String(data: data, encoding: .utf8) else { continue }
            wanted.append(("flashdown.shield.\(name).\(data.count)", json))
        }
        wanted.append(("flashdown.shield.popups.1", Self.popupRules))
        for (i, w) in wanted.enumerated() {
            status = "Setting up the ad blocker (\(i + 1) of \(wanted.count))…"
            if let cached = await lookUp(store, w.id) {
                lists.append(cached)
            } else if let fresh = await compile(store, w.id, w.json) {
                lists.append(fresh)
            }
        }
        isReady = true
        // Forget compiled lists from older versions so they don't pile up.
        let keep = Set(wanted.map { $0.id })
        let all: [String] = await withCheckedContinuation { cont in
            store.getAvailableContentRuleListIdentifiers { cont.resume(returning: $0 ?? []) }
        }
        for id in all where id.hasPrefix("flashdown.shield.") && !keep.contains(id) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                store.removeContentRuleList(forIdentifier: id) { _ in cont.resume() }
            }
        }
    }

    private func lookUp(_ store: WKContentRuleListStore, _ id: String) async -> WKContentRuleList? {
        await withCheckedContinuation { cont in
            store.lookUpContentRuleList(forIdentifier: id) { list, _ in cont.resume(returning: list) }
        }
    }

    private func compile(_ store: WKContentRuleListStore, _ id: String, _ json: String) async -> WKContentRuleList? {
        await withCheckedContinuation { cont in
            store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json) { list, _ in
                cont.resume(returning: list)
            }
        }
    }
}
