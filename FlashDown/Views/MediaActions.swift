import SwiftUI

/// What you can do with a video the page revealed: download it (any quality) or play it right away.
@MainActor
enum MediaActions {
    static func title(_ m: MediaItem) -> String {
        var t = m.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { t = URL(string: m.url).map { Net.nameFromURL($0) } ?? "video" }
        if t.count > 80 { t = String(t.prefix(80)) }
        return t
    }

    static func ext(_ m: MediaItem) -> String {
        let e = ((URL(string: m.url)?.pathExtension) ?? "").lowercased()
        if !e.isEmpty && e.count <= 5 { return e }
        return m.kind == .audio ? "mp3" : "mp4"
    }

    static func label(_ m: MediaItem) -> String {
        let host = URL(string: m.url)?.host ?? ""
        switch m.kind {
        case .hls: return "Stream · \(host)"
        case .audio: return "Audio · \(host)"
        case .video: return "\(ext(m).uppercased()) · \(host)"
        }
    }

    static func download(_ m: MediaItem, tab: BrowserTab, app: AppState,
                         choose: @escaping (VariantChoice) -> Void, started: @escaping () -> Void) {
        guard let u = URL(string: m.url) else { return }
        let name = title(m)
        if m.kind != .hls {
            tab.handOff(u, name: name + "." + ext(m))
            started()
            return
        }
        app.show("Reading the video stream…")
        tab.requestHeaders(for: u) { headers in
            Task { @MainActor in
                do {
                    let list = try await HLS.variants(url: u, headers: headers)
                    do {
                        let best = list.mostEfficient
                        DownloadManager.shared.addHLS(url: best?.url ?? u, headers: headers, name: name)
                        let note = (best != nil && list.count > 1) ? "Downloading best quality, smallest size (\(best!.label))" : "Downloading with FlashDown"
                        app.show(note, actionTitle: "View") { app.openDownloads() }
                        started()
                    }
                } catch {
                    app.show("Couldn't read that video stream.")
                }
            }
        }
    }

    static func startHLS(_ v: HLSVariant, _ c: VariantChoice, app: AppState) {
        DownloadManager.shared.addHLS(url: v.url, headers: c.headers, name: c.title)
        app.show("Downloading with FlashDown", actionTitle: "View") { app.openDownloads() }
    }

    /// Streams it in the built-in player without saving it first.
    static func play(_ m: MediaItem, tab: BrowserTab, app: AppState, before: (() -> Void)? = nil) {
        guard let u = URL(string: m.url) else { return }
        let name = title(m)
        tab.requestHeaders(for: u) { headers in
            Task { @MainActor in
                before?()
                if before != nil { try? await Task.sleep(nanoseconds: 500_000_000) }
                app.play(u, title: name, headers: headers)
            }
        }
    }
}
