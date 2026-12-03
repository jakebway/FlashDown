import SwiftUI
import WebKit
import AVFoundation

/// A web view that ignores the system's safe areas, so the page really fills the whole screen (the iPhone Duo's
/// status strip included). Without this, WebKit lays the page out inside the safe area and leaves a blank band.
final class FullBleedWebView: WKWebView {
    override var safeAreaInsets: UIEdgeInsets { return .zero }
}

struct MediaItem: Identifiable, Hashable {
    enum Kind: String { case video, audio, hls }
    let id = UUID()
    var url: String
    var kind: Kind
    var title: String
}

/// Receives the video and audio addresses the page's own scripts reveal (see `PageScripts.sniffScript`).
@MainActor
final class MediaMessageHandler: NSObject, WKScriptMessageHandler {
    weak var tab: BrowserTab?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if (body["tap"] as? Bool) == true { tab?.videoTapAt = Date(); return }
        if let evt = body["evt"] as? String {
            Diagnostics.shared.note("page event \(evt), mode \(body["mode"] as? String ?? "")")
            if body["mode"] as? String == "picture-in-picture" {
                for delay in [0.2, 0.8] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak tab] in tab?.keepPictureInPicturePlaying() } }
            }
            return
        }
        if let fs = body["fs"] as? Bool {
            Diagnostics.shared.note("page says full screen = \(fs)")
            if fs { tab?.videoWentFullscreen() } else { DownloadOverlay.removeAll() }
            return
        }
        guard let u = body["url"] as? String else { return }
        if (body["press"] as? Bool) == true {
            tab?.videoPressed(url: u, sources: (body["sources"] as? [[String: Any]]) ?? [])
        } else {
            tab?.addMedia(url: u, contentType: (body["ct"] as? String) ?? "")
        }
    }
}

@MainActor
final class BrowserTab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, UIGestureRecognizerDelegate {
    let id = UUID()
    let isPrivate: Bool
    let webView: WKWebView
    weak var store: BrowserStore?

    @Published var title = "New Tab"
    @Published var url: URL?
    @Published var progress: Double = 0
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var snapshot: UIImage?
    @Published var desktopMode = false
    @Published var findFound = true
    @Published var media: [MediaItem] = []
    /// The colour at the top of the page, so the area around the address bubble and the pull-to-refresh gap blend into it.
    @Published var pageColor: UIColor = .black
    /// Set when a video is held down; the browser screen offers to download or play these.
    @Published var pressed: [MediaItem]?
    /// True while the address bar and toolbar are tucked away so the page can use the whole screen.
    @Published var chromeHidden = false
    /// True while a finger is dragging the page (published only when it changes).
    @Published var isScrolling = false
    private var fullscreenObserver: NSKeyValueObservation?
    /// When the person last touched a video (or an ad laid over one). Choosing a video must never leave the site.
    var videoTapAt = Date.distantPast
    /// True while the page's media is held paused for our player. Cleared whenever our player is not up.
    var mediaSuspended = false
    private var lastToggle = Date.distantPast
    private var seekingTop = false
    private var reachedTop: (() -> Void)?

    private var observers: [NSKeyValueObservation] = []
    private var lastTouch = Date.distantPast
    private var pendingMethod = "GET"
    private var userNavHost = ""                 // the site the person last chose to go to
    private var userNavAt = Date.distantPast     // when the person last chose to go somewhere
    private var nativeDownloads: [ObjectIdentifier: URL] = [:]


    private static let fileExtensions: Set<String> = [
        "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "iso", "dmg", "pkg", "ipa", "apk", "exe", "msi", "deb",
        "cbz", "cbr", "cb7", "epub", "mobi", "torrent", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv",
    ]
    private static let fileMIME: Set<String> = [
        "application/zip", "application/x-zip-compressed", "application/x-rar-compressed", "application/vnd.rar",
        "application/x-7z-compressed", "application/x-tar", "application/gzip", "application/x-gzip",
        "application/octet-stream", "binary/octet-stream", "application/x-iso9660-image", "application/x-apple-diskimage",
        "application/vnd.android.package-archive", "application/epub+zip", "application/x-cbz", "application/x-cbr",
    ]
    private static let authHosts = ["accounts.google.com", "appleid.apple.com", "login.microsoftonline.com", "facebook.com",
                                    "github.com", "login.live.com", "auth0.com", "okta.com"]
    private static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    init(isPrivate: Bool, store: BrowserStore) {
        self.isPrivate = isPrivate
        self.store = store
        let cfg = WKWebViewConfiguration()
        if isPrivate { cfg.websiteDataStore = WKWebsiteDataStore.nonPersistent() }
        for list in Shield.shared.lists { cfg.userContentController.add(list) }
        cfg.userContentController.addUserScript(WKUserScript(source: PageScripts.guardScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        cfg.userContentController.addUserScript(WKUserScript(source: PageScripts.sniffScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let mediaHandler = MediaMessageHandler()
        cfg.userContentController.add(mediaHandler, name: "fdMedia")
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false     // no pop-ups without a real tap
        cfg.allowsInlineMediaPlayback = true
        cfg.preferences.isElementFullscreenEnabled = true
        cfg.allowsPictureInPictureMediaPlayback = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        cfg.mediaTypesRequiringUserActionForPlayback = .all                // no autoplaying video ads
        cfg.applicationNameForUserAgent = "Version/18.0 Mobile/15E148 Safari/604.1"
        webView = FullBleedWebView(frame: .zero, configuration: cfg)
        super.init()
        mediaHandler.tab = self
        // When the page's own video goes full screen, add a Download button to that player.
        fullscreenObserver = webView.observe(\.fullscreenState, options: [.new]) { [weak self] wv, _ in
            let inFS = wv.fullscreenState == .inFullscreen
            Task { @MainActor in
                Diagnostics.shared.note("web view full screen state \(wv.fullscreenState.rawValue)")
                guard let self = self else { return }
                if inFS { self.videoWentFullscreen() } else { DownloadOverlay.removeAll() }
            }
        }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.automaticallyAdjustsScrollIndicatorInsets = false

        // A touch-down recogniser that never interferes: it only notes when the person last touched the page.
        let touch = UILongPressGestureRecognizer(target: self, action: #selector(touched(_:)))
        touch.minimumPressDuration = 0
        touch.cancelsTouchesInView = false
        touch.delaysTouchesBegan = false
        touch.delegate = self
        webView.addGestureRecognizer(touch)

        let refresh = UIRefreshControl()
        refresh.tintColor = .white
        refresh.addTarget(self, action: #selector(pulled(_:)), for: .valueChanged)
        webView.scrollView.refreshControl = refresh

        observers = [
            webView.observe(\.estimatedProgress) { [weak self] w, _ in DispatchQueue.main.async { self?.progress = w.estimatedProgress } },
            webView.observe(\.isLoading) { [weak self] w, _ in DispatchQueue.main.async { self?.isLoading = w.isLoading } },
            webView.observe(\.canGoBack) { [weak self] w, _ in DispatchQueue.main.async { self?.canGoBack = w.canGoBack } },
            webView.observe(\.canGoForward) { [weak self] w, _ in DispatchQueue.main.async { self?.canGoForward = w.canGoForward } },
            webView.observe(\.title) { [weak self] w, _ in DispatchQueue.main.async { if let t = w.title, !t.isEmpty { self?.title = t } } },
            webView.observe(\.url) { [weak self] w, _ in DispatchQueue.main.async { self?.url = w.url; self?.store?.persist() } },
            webView.scrollView.observe(\.contentOffset) { [weak self] sv, _ in DispatchQueue.main.async { self?.scrolled(sv) } },
        ]
    }

    /// The bars show only at the very top of the page: scrolling away tucks them, reaching the top brings them back.
    private func scrolled(_ sv: UIScrollView) {
        let y = sv.contentOffset.y
        if seekingTop, y <= 0 { arrivedAtTop(); return }
        if sv.isDragging != isScrolling { isScrolling = sv.isDragging }
        guard sv.isDragging || sv.isDecelerating else { return }
        if y <= 0 { setChrome(hidden: false); return }
        if y > sv.contentSize.height - sv.bounds.height { return }   // bouncing at the bottom
        if y > 40, !seekingTop, Date().timeIntervalSince(lastToggle) > 0.2 { setChrome(hidden: true) }   // not while the page re-lays out
    }

    func setChrome(hidden: Bool) {
        guard chromeHidden != hidden else { return }
        chromeHidden = hidden
        lastToggle = Date()
    }

    /// Scrolls to the top of the page. The bars come back once it has arrived, and then `done` runs.
    func scrollToTop(then done: (() -> Void)? = nil) {
        let sv = webView.scrollView
        reachedTop = done
        seekingTop = true
        if sv.contentOffset.y <= 0 { arrivedAtTop(); return }
        sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: -sv.adjustedContentInset.top), animated: true)
        // If the scroll gets interrupted, don't leave the bars waiting.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in if self?.seekingTop == true { self?.arrivedAtTop() } }
    }

    private func arrivedAtTop() {
        seekingTop = false
        setChrome(hidden: false)
        let done = reachedTop
        reachedTop = nil
        done?()
    }

    @objc private func touched(_ g: UIGestureRecognizer) {
        guard g.state == .began else { return }
        lastTouch = Date()
        // Any new touch means the person is back on the page: never leave its videos frozen.
        if mediaSuspended && !AppState.shared.hasActiveStream { setMediaSuspended(false) }
    }
    @objc private func pulled(_ r: UIRefreshControl) { webView.reload() }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    private var userActive: Bool { Date().timeIntervalSince(lastTouch) < 6 }
    private func touched(within seconds: TimeInterval) -> Bool { Date().timeIntervalSince(lastTouch) < seconds }

    // MARK: Going places

    /// Brings a tab back from the previous run, with its back/forward list; falls back to the plain address if WebKit can't.
    func restore(_ state: Data, fallbackURL: String?) {
        webView.interactionState = state
        if webView.url == nil, let u = fallbackURL { load(u) }
    }

    func load(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var target: URL?
        if text.contains("://"), let u = URL(string: text) {
            target = u
        } else if !text.contains(" "), text.contains("."), let u = URL(string: "https://" + text) {
            target = u
        }
        if target == nil {
            let q = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
            target = URL(string: AppSettings.shared.engine.prefix + q)
            if !isPrivate { store?.recordSearch(text) }
        }
        guard let url = target else { return }
        lastTouch = Date()        // typing an address counts as a deliberate move
        userNavAt = Date()
        userNavHost = Self.registrable(url.host)
        chromeHidden = false
        webView.load(URLRequest(url: url))
    }

    func goHome() { load(AppSettings.shared.homeURL) }
    func reloadOrStop() { if webView.isLoading { webView.stopLoading() } else if webView.url != nil { webView.reload() } else { goHome() } }
    func back() { webView.goBack() }
    func forward() { webView.goForward() }

    func setDesktop(_ on: Bool) {
        desktopMode = on
        webView.customUserAgent = on ? Self.desktopUA : nil
        webView.reload()
    }

    func takeSnapshot() {
        guard url != nil else { return }
        webView.takeSnapshot(with: nil) { [weak self] image, _ in
            DispatchQueue.main.async { if let image = image { self?.snapshot = image } }
        }
    }

    // MARK: Find in page

    func find(_ text: String, forward: Bool = true) {
        guard !text.isEmpty else { return }
        let cfg = WKFindConfiguration()
        cfg.backwards = !forward
        cfg.wraps = true
        cfg.caseSensitive = false
        webView.find(text, configuration: cfg) { [weak self] result in
            DispatchQueue.main.async { self?.findFound = result.matchFound }
        }
    }

    func endFind() {
        webView.evaluateJavaScript("window.getSelection().removeAllRanges()", completionHandler: nil)
    }

    // MARK: Handing a file to the download engine

    func videoPressed(url: String, sources: [[String: Any]] = []) {
        Diagnostics.shared.note("long-press on a video: \(url.prefix(120)), \(sources.count) sizes offered")
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        var url = url
        // The page often plays a low-quality copy by default. If the same video offers several sizes, take the biggest.
        let offered = sources.compactMap { d -> (String, Int)? in
            guard let u = d["url"] as? String, !u.isEmpty else { return nil }
            return (u, (d["q"] as? Int) ?? 0)
        }
        let qs = Array(Set(offered.map { $0.1 }.filter { $0 > 0 })).sorted(by: >)
        if offered.count > 1 { AppState.shared.show(qs.isEmpty ? "The page offers \(offered.count) copies but doesn't say their quality." : "Page offers: " + qs.map { "\($0)p" }.joined(separator: ", ")) }
        if let best = offered.max(by: { $0.1 < $1.1 }), best.1 > 0 {
            let current = offered.first(where: { $0.0 == url })?.1 ?? 0
            if best.1 > current { url = best.0 }
        }
        if !url.isEmpty { addMedia(url: url, contentType: "video/*") }
        // One clear choice: the video that was held, else the stream, else the newest file.
        var pick: MediaItem?
        if let m = media.first(where: { $0.url == url }) { pick = m }
        else if let h = media.first(where: { $0.kind == .hls }) { pick = h }
        else { pick = media.last(where: { $0.kind == .video }) ?? media.last }
        let list = pick.map { [$0] } ?? []
        if list.isEmpty {
            AppState.shared.show("No downloadable video found yet. Press play first, then hold the video again.")
        } else {
            pressed = list
        }
    }

    /// A page video went full screen: put FlashDown's Download button over whatever player appeared.
    func videoWentFullscreen() {
        // Our own player is already up: the page's player must not cover it.
        if AppState.shared.hasActiveStream {
            webView.closeAllMediaPresentations { }
            return
        }
        // Try every tenth of a second so the button is there the moment the player is; the last try goes on whatever is topmost.
        let probe: (@escaping (Bool) -> Void) -> Void = { [weak self] done in
            self?.webView.requestMediaPlaybackState { done($0 == .playing) }
        }
        for step in 1...20 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(step) * 0.1) { [weak self] in
                DownloadOverlay.attachTopmost(force: step == 20, probe: probe) { [weak self] in self?.downloadCurrentVideo() }
            }
        }
    }

    /// Moves the video that is playing in the page into Picture in Picture.
    func startPictureInPicture() {
        let js = """
        (function(){
          var vs = document.querySelectorAll('video');
          for (var i = 0; i < vs.length; i++) {
            var v = vs[i];
            if (!v.paused && !v.ended && v.readyState > 2 && (v.webkitPresentationMode || 'inline') === 'inline') {
              try {
                if (v.webkitSetPresentationMode) { v.webkitSetPresentationMode('picture-in-picture'); return 1; }
                if (v.requestPictureInPicture) { v.requestPictureInPicture(); return 1; }
              } catch (e) {}
            }
          }
          return 0;
        })()
        """
        webView.evaluateJavaScript(js) { result, error in
            Diagnostics.shared.note("Picture in Picture requested for the page video: \(result.map { "\($0)" } ?? "no result") \(error?.localizedDescription ?? "")")
        }
    }

    /// Picture in Picture can open with the video paused; keep it playing, like YouTube does.
    func keepPictureInPicturePlaying() {
        webView.setAllMediaPlaybackSuspended(false, completionHandler: nil)
        webView.evaluateJavaScript("""
        Array.prototype.forEach.call(document.querySelectorAll('video'), function(v) {
          if (v.paused && v.webkitPresentationMode === 'picture-in-picture') { var p = v.play(); if (p && p.catch) p.catch(function() {}); }
        })
        """, completionHandler: nil)
    }

    /// Saves the video the page is playing at the best quality it offers.
    func downloadCurrentVideo() {
        let pick = media.first(where: { $0.kind == .hls }) ?? media.last(where: { $0.kind == .video })
        guard let m = pick else {
            AppState.shared.show("No downloadable video found yet.")
            return
        }
        MediaActions.download(m, tab: self, app: AppState.shared, choose: { _ in }, started: { })
    }

    /// On: nothing in the page plays or goes full screen. Off: the page is back to normal.
    func setMediaSuspended(_ on: Bool) {
        Diagnostics.shared.note("page media suspended = \(on)")
        mediaSuspended = on
        if on { webView.pauseAllMediaPlayback { } }
        webView.setAllMediaPlaybackSuspended(on) { }
        webView.evaluateJavaScript("window.postMessage('\(on ? "__fdMedia:off" : "__fdMedia:on")','*')", completionHandler: nil)
    }

    func samplePageColor() {
        let js = #"""
        (function(){
          function bg(el){ while(el){ var c=getComputedStyle(el).backgroundColor; var m=c.match(/rgba?\(([^)]+)\)/);
            if(m){ var p=m[1].split(',').map(parseFloat); if(p.length<4||p[3]>0.05) return [p[0],p[1],p[2]]; } el=el.parentElement; } return null; }
          var el=document.elementFromPoint(Math.max(1,innerWidth/2),2)||document.body;
          var c=bg(el)||bg(document.body)||bg(document.documentElement);
          return c?c.join(','):'';
        })()
        """#
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self = self, let s = result as? String, !s.isEmpty else { return }
            let p = s.split(separator: ",").compactMap { Double($0) }
            guard p.count == 3 else { return }
            let color = UIColor(red: p[0] / 255, green: p[1] / 255, blue: p[2] / 255, alpha: 1)
            self.pageColor = color
            self.webView.scrollView.backgroundColor = color
            self.webView.underPageBackgroundColor = color
        }
    }

    func addMedia(url: String, contentType: String) {
        guard !media.contains(where: { $0.url == url }), media.count < 80 else { return }
        Diagnostics.shared.note("media found (\(contentType.isEmpty ? "no type" : contentType)): \(url.prefix(140))")
        let path = (url.lowercased().split(separator: "?").first.map(String.init) ?? url.lowercased())
        let ct = contentType.lowercased()
        // Only things iOS can actually play: no .ts pieces, WebM, MKV, FLV, Ogg and the like.
        let unplayable: Set<String> = ["webm", "mkv", "ts", "m2ts", "flv", "avi", "wmv", "ogg", "oga", "opus", "3gp", "m4s"]
        if unplayable.contains((path as NSString).pathExtension) { return }
        if ["webm", "matroska", "mp2t", "x-flv", "ogg", "x-msvideo"].contains(where: { ct.contains($0) }) { return }
        var kind: MediaItem.Kind = .video
        if path.hasSuffix(".m3u8") || ct.contains("mpegurl") {
            kind = .hls
        } else if ct.hasPrefix("audio") || ["mp3", "m4a", "aac", "ogg", "oga", "flac", "wav"].contains((path as NSString).pathExtension) {
            kind = .audio
        }
        media.append(MediaItem(url: url, kind: kind, title: title))
    }

    /// The cookies, referrer and browser identity this page would send, so a logged-in download works.
    func requestHeaders(for url: URL, _ done: @escaping ([String: String]) -> Void) {
        let page = self.url
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            DispatchQueue.main.async {
                let host = url.host ?? ""
                let mine = cookies.filter {
                    let d = $0.domain.hasPrefix(".") ? String($0.domain.dropFirst()) : $0.domain
                    return host == d || host.hasSuffix("." + d)
                }
                var headers = HTTPCookie.requestHeaderFields(with: mine)
                if let page = page {
                    headers["Referer"] = page.absoluteString
                    if let scheme = page.scheme, let h = page.host { headers["Origin"] = "\(scheme)://\(h)" }
                }
                done(headers)
            }
        }
    }

    func handOff(_ url: URL, name: String? = nil) {
        requestHeaders(for: url) { headers in
            if DownloadManager.shared.add(url: url, headers: headers, name: name) != nil {
                AppState.shared.show("Downloading with FlashDown", actionTitle: "View") { AppState.shared.openDownloads() }
            }
        }
    }

    private func blockedOne(_ text: String? = nil, open: URL? = nil) {
        store?.blockedTotal += 1
        Diagnostics.shared.note("blocked: \(text ?? "silently") \(open?.host ?? "")")
        if let text = text {
            AppState.shared.show(text, actionTitle: open == nil ? nil : "Open anyway") { [weak self] in
                if let open = open { self?.lastTouch = Date(); self?.webView.load(URLRequest(url: open)) }
            }
        }
    }

    private static func registrable(_ host: String?) -> String {
        let parts = (host ?? "").lowercased().split(separator: ".").map(String.init)
        if parts.count <= 2 { return parts.joined(separator: ".") }
        return parts.suffix(2).joined(separator: ".")
    }

    // MARK: Navigation decisions: the redirect and pop-up guard

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        preferences.preferredContentMode = desktopMode ? .desktop : .mobile
        guard let url = navigationAction.request.url else { decisionHandler(.cancel, preferences); return }
        let scheme = (url.scheme ?? "").lowercased()
        let mainFrame = navigationAction.targetFrame?.isMainFrame ?? true

        // App-store hops, intent:// links and other jumps out of the browser never happen on their own.
        guard ["http", "https", "about", "blob", "data"].contains(scheme) else {
            if ["tel", "mailto", "sms", "facetime"].contains(scheme), userActive {
                UIApplication.shared.open(url)
            } else {
                blockedOne()
            }
            decisionHandler(.cancel, preferences)
            return
        }
        if navigationAction.shouldPerformDownload { decisionHandler(.download, preferences); return }

        if mainFrame {
            pendingMethod = navigationAction.request.httpMethod ?? "GET"
            if navigationAction.navigationType != .other {                       // taps, back, reload, forms, server redirects of those
                userNavAt = Date()
                userNavHost = Self.registrable(url.host)
            }
        }

        // An ad sitting in an iframe can't send the whole tab somewhere else, tapped or not.
        if mainFrame, scheme != "about", let current = webView.url,
           !navigationAction.sourceFrame.isMainFrame,
           Self.registrable(navigationAction.sourceFrame.securityOrigin.host) != Self.registrable(current.host),
           Self.registrable(current.host) != Self.registrable(url.host) {
            blockedOne("Blocked an ad redirect.")
            decisionHandler(.cancel, preferences)
            return
        }

        // Choosing a video: nothing that follows may send the tab to another site.
        if mainFrame, scheme != "about", Date().timeIntervalSince(videoTapAt) < 4, let current = webView.url,
           Self.registrable(current.host) != Self.registrable(url.host),
           !Self.authHosts.contains(where: { (url.host ?? "").hasSuffix($0) }) {
            blockedOne("Blocked an ad redirect.")
            decisionHandler(.cancel, preferences)
            return
        }

        // Redirect guard: a page that was not just touched can't send the tab to another site.
        if mainFrame, navigationAction.navigationType == .other, scheme != "about", let current = webView.url,
           Self.registrable(current.host) != Self.registrable(url.host), !touched(within: 2.5) {
            blockedOne("Blocked a redirect to \(url.host ?? "another site").", open: url)
            decisionHandler(.cancel, preferences)
            return
        }

        // Plain file links go straight to the turbo engine.
        if mainFrame, ["http", "https"].contains(scheme), navigationAction.request.httpMethod == "GET" || navigationAction.request.httpMethod == nil,
           Self.fileExtensions.contains(url.pathExtension.lowercased()) {
            handOff(url)
            decisionHandler(.cancel, preferences)
            return
        }
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let response = navigationResponse.response
        let mime = (response.mimeType ?? "").lowercased()
        var attachment = false
        if let http = response as? HTTPURLResponse,
           let cd = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(), cd.contains("attachment") {
            attachment = true
        }
        if navigationResponse.isForMainFrame, attachment || !navigationResponse.canShowMIMEType || Self.fileMIME.contains(mime) {
            if pendingMethod == "GET", let u = response.url, ["http", "https"].contains(u.scheme ?? "") {
                handOff(u, name: response.suggestedFilename)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.download)        // form posts and the like can't be repeated, so WebKit fetches them
            }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        Diagnostics.shared.note("page committed: \(webView.url?.absoluteString.prefix(140) ?? "")")
        if mediaSuspended && !AppState.shared.hasActiveStream { setMediaSuspended(false) }
        setChrome(hidden: false)
        media.removeAll()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.scrollView.refreshControl?.endRefreshing()
        samplePageColor()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.samplePageColor() }
        if let url = webView.url, !isPrivate, url.scheme?.hasPrefix("http") == true {
            store?.recordVisit(title: webView.title ?? "", url: url)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Diagnostics.shared.note("navigation failed: \(error.localizedDescription)")
        webView.scrollView.refreshControl?.endRefreshing()
        showError(error, webView: webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Diagnostics.shared.note("page failed to load: \(error.localizedDescription)")
        webView.scrollView.refreshControl?.endRefreshing()
        showError(error, webView: webView)
    }

    private func showError(_ error: Error, webView: WKWebView) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
        // WebKit's own "this load was stopped" codes (100-104: not shown, interrupted by a download or policy,
        // blocked by the ad blocker...). Those are our shield doing its job, never a broken page.
        if ns.domain == "WebKitErrorDomain", (100...104).contains(ns.code) { return }
        // Pop-up-heavy sites fire off navigations nobody asked for. If one of those fails, keep the page that is
        // on screen; only a load the person started gets the "can't open" page.
        if webView.url != nil, Date().timeIntervalSince(userNavAt) > 30 { return }
        let failing = (ns.userInfo[NSURLErrorFailingURLStringErrorKey] as? String) ?? ""
        // A failure on some other site than the one the person asked for is an ad or tracker hop. Stay put.
        if webView.url != nil, let host = URL(string: failing)?.host, !userNavHost.isEmpty,
           Self.registrable(host) != userNavHost { return }
        let text = ns.localizedDescription.replacingOccurrences(of: "<", with: "&lt;")
        let safe = failing.replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "<", with: "&lt;")
        let html = """
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{background:#080d17;color:#e8eefc;font-family:-apple-system,sans-serif;text-align:center;padding:90px 28px}
        h1{font-size:22px}p{color:#8a97b4;line-height:1.5}a{display:inline-block;margin-top:22px;background:#2e7bff;color:#fff;
        padding:12px 26px;border-radius:24px;text-decoration:none;font-weight:600}</style></head>
        <body><h1>Can't open this page</h1><p>\(text)</p><a href="\(safe)">Try again</a></body></html>
        """
        webView.loadHTMLString(html, baseURL: URL(string: failing))
    }

    // MARK: Pop-ups and dialogs

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url, ["http", "https"].contains((url.scheme ?? "").lowercased()) else {
            blockedOne()
            return nil
        }
        let fromAdFrame = !navigationAction.sourceFrame.isMainFrame &&
            Self.registrable(navigationAction.sourceFrame.securityOrigin.host) != Self.registrable(webView.url?.host)
        if fromAdFrame {
            blockedOne("Blocked a pop-up from an ad.")
            return nil
        }
        if navigationAction.navigationType == .linkActivated, userActive {
            store?.newTab(url: url.absoluteString, privateMode: isPrivate)       // a real tap on a "new tab" link
            return nil
        }
        let host = url.host ?? ""
        if userActive, Self.authHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            webView.load(URLRequest(url: url))                                   // sign-in windows open right here
            return nil
        }
        blockedOne("Blocked a pop-up from \(host).", open: url)
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        guard userActive else { blockedOne(); completionHandler(); return }
        Presenter.alert(title: webView.url?.host ?? "", message: message, cancelable: false) { _, _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        guard userActive else { blockedOne(); completionHandler(false); return }
        Presenter.alert(title: webView.url?.host ?? "", message: message, cancelable: true) { ok, _ in completionHandler(ok) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        guard userActive else { blockedOne(); completionHandler(nil); return }
        Presenter.alert(title: webView.url?.host ?? "", message: prompt, input: defaultText ?? "", cancelable: true) { ok, text in
            completionHandler(ok ? text : nil)
        }
    }

    // MARK: Downloads WebKit insists on doing itself (form posts, blob: links)

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(Paths.sanitize(suggestedFilename))
        nativeDownloads[ObjectIdentifier(download)] = dest
        AppState.shared.show("Downloading \(dest.lastPathComponent)…")
        completionHandler(dest)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let dest = nativeDownloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        DownloadManager.shared.importFinished(file: dest, from: download.originalRequest?.url?.absoluteString ?? "")
        AppState.shared.show("Saved \(dest.lastPathComponent)", actionTitle: "View") { AppState.shared.openDownloads() }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        nativeDownloads[ObjectIdentifier(download)] = nil
        AppState.shared.show("That download failed.")
    }
}
