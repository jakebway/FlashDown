import SwiftUI
import AVKit

struct Toast: Identifiable {
    let id = UUID()
    var text: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
}

/// App-wide state: which screen is up, little banners, and links handed over from Safari.
@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var showManager = false
    @Published var managerTab = 0           // 0 Downloads, 1 Files, 2 Settings, 3 Videos
    @Published var toast: Toast?
    /// The video player currently on screen (or in Picture in Picture), kept alive here.
    var activePlayer: AVPlayerViewController?
    var activeStream: StreamPlayerViewController?
    /// Is our player really up? A player that was dismissed some way that skipped its cleanup must not block every
    /// later video, so a stale one is cleared here.
    var hasActiveStream: Bool {
        guard let s = activeStream else { return false }
        if s.isAlive { return true }
        s.forceTeardown()
        activeStream = nil
        return false
    }
    @Published var clipboardOffer = false
    private var lastPasteboardChange = UIPasteboard.general.changeCount

    func show(_ text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        let t = Toast(text: text, actionTitle: actionTitle, action: action)
        toast = t
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if toast?.id == t.id { toast = nil }
        }
    }

    func openDownloads() {
        managerTab = 0
        showManager = true
    }

    /// flashdown://get?url=<link>   (what the Safari bookmarklet sends), or flashdown://https://example.com/file.zip
    func handle(url: URL) {
        // A web link handed over by another app (when FlashDown is the default browser): open it in a new tab.
        if let s = url.scheme?.lowercased(), s == "http" || s == "https" {
            showManager = false
            _ = BrowserStore.shared.newTab(url: url.absoluteString)
            return
        }
        guard url.scheme?.lowercased() == "flashdown" else { return }
        var target: URL?
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let q = comps.queryItems?.first(where: { $0.name == "url" })?.value {
            target = URL(string: q)
        } else {
            var raw = url.absoluteString
            raw = String(raw.dropFirst("flashdown://".count))
            if raw.hasPrefix("get/") { raw = String(raw.dropFirst(4)) }
            target = URL(string: raw)
        }
        guard let link = target, DownloadManager.shared.add(url: link) != nil else {
            show("That link can't be downloaded.")
            return
        }
        openDownloads()
        show("Sent to FlashDown. Downloading at full speed.")
    }

    /// Looks (without reading it, so no paste prompt) for a link on the clipboard and offers to download it.
    func checkClipboard() {
        let pb = UIPasteboard.general
        guard pb.changeCount != lastPasteboardChange else { return }
        lastPasteboardChange = pb.changeCount
        clipboardOffer = pb.hasURLs
    }

    /// Reads the clipboard link (only when you tap the banner) and starts the download.
    func downloadClipboard() {
        clipboardOffer = false
        guard let u = UIPasteboard.general.url ?? UIPasteboard.general.string.flatMap({ URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else {
            show("No link found on the clipboard.")
            return
        }
        if DownloadManager.shared.add(url: u) != nil {
            openDownloads()
            show("Download started.")
        } else {
            show("That isn't a web link.")
        }
    }

    func noteOwnCopy() { lastPasteboardChange = UIPasteboard.general.changeCount }

    static let bookmarklet = "javascript:location.href='flashdown://get?url='+encodeURIComponent(location.href)"
}
