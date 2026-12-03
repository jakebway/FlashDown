import UIKit
import WebKit
import AVFoundation
import AVKit

/// Gathers what is needed to debug the full-screen player and Picture in Picture, so Settings › Copy diagnostics
/// can put it all on the clipboard in one go. Other code only calls `note` and `snapshot`.
@MainActor
final class Diagnostics {
    static let shared = Diagnostics()

    private var events: [String] = []
    private var snapshots: [String] = []
    private let started = Date()

    /// One line in the timeline, stamped with seconds since the app opened.
    func note(_ text: String) {
        events.append(String(format: "%7.2f  ", Date().timeIntervalSince(started)) + text)
        if events.count > 400 { events.removeFirst(events.count - 400) }
    }

    /// The view tree under `root` (class, frame, opacity), to see how a system player is built.
    func snapshot(_ title: String, of root: UIView) {
        var lines = ["\(title) (t=" + String(format: "%.2f", Date().timeIntervalSince(started)) + ")"]
        func walk(_ v: UIView, _ depth: Int) {
            guard depth < 14, lines.count < 160 else { return }
            let r = v.convert(v.bounds, to: root)
            let a = v.layer.presentation()?.opacity ?? Float(v.alpha)
            lines.append(String(repeating: " ", count: depth) + "\(type(of: v)) x\(Int(r.minX)) y\(Int(r.minY)) w\(Int(r.width)) h\(Int(r.height)) a\(String(format: "%.2f", a))\(v.isHidden ? " hidden" : "")")
            v.subviews.forEach { walk($0, depth + 1) }
        }
        walk(root, 0)
        snapshots.append(lines.joined(separator: "\n"))
        if snapshots.count > 6 { snapshots.removeFirst() }
    }

    /// Everything in one block of text.
    func report() async -> String {
        var out = ["FlashDown diagnostics", "Device: \(UIDevice.current.model), iOS \(UIDevice.current.systemVersion), screen \(Int(UIScreen.main.bounds.width))x\(Int(UIScreen.main.bounds.height))"]
        out.append("Picture in Picture supported: \(AVPictureInPictureController.isPictureInPictureSupported())")

        let session = AVAudioSession.sharedInstance()
        out.append("Audio: \(session.category.rawValue)/\(session.mode.rawValue), other audio playing: \(session.isOtherAudioPlaying)")

        out.append("\nWindows")
        for w in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap({ $0.windows }) {
            var chain = [String](), vc = w.rootViewController
            while let c = vc { chain.append(String(describing: type(of: c))); vc = c.presentedViewController }
            out.append("\(type(of: w)) level \(Int(w.windowLevel.rawValue)) key \(w.isKeyWindow) hidden \(w.isHidden) alpha \(w.alpha): \(chain.joined(separator: " > "))")
        }

        if let tab = BrowserStore.shared.current {
            out.append("\nPage: \(tab.url?.absoluteString ?? "none")")
            out.append("Full screen state \(tab.webView.fullscreenState.rawValue), media suspended \(tab.mediaSuspended), our player open \(AppState.shared.hasActiveStream), downloadable media found \(tab.media.count)")
            out.append("Videos on the page: " + (await pageVideos(in: tab.webView)))
        }

        out.append("\nTimeline\n" + events.joined(separator: "\n"))
        out.append("\nView trees\n" + snapshots.joined(separator: "\n\n"))
        return out.joined(separator: "\n")
    }

    private func pageVideos(in webView: WKWebView) async -> String {
        let js = """
        JSON.stringify({pipEnabled: document.pictureInPictureEnabled, pipElement: !!document.pictureInPictureElement,
          videos: Array.prototype.map.call(document.querySelectorAll('video'), function(v) {
            return {paused: v.paused, ready: v.readyState, mode: v.webkitPresentationMode, size: v.videoWidth + 'x' + v.videoHeight,
                    noPip: v.disablePictureInPicture, host: (v.currentSrc || '').split('/')[2] || ''};
          })})
        """
        return await withCheckedContinuation { cont in
            webView.evaluateJavaScript(js) { result, error in
                cont.resume(returning: (result as? String) ?? "unreadable (\(error?.localizedDescription ?? "no result"))")
            }
        }
    }
}
