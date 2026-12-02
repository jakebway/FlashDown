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
        // Leaving the app while a page video plays: float it in Picture in Picture.
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            try? AVAudioSession.sharedInstance().setActive(true)
            Task { @MainActor in self?.current?.startPictureInPicture() }
        }
    }

    /// Compiles the ad blocker, then opens the tabs from last time (or a fresh Google tab).
    func start() async {
        if started { return }
        started = true
        await Shield.shared.prepare()
        let saved = UserDefaults.standard.stringArray(forKey: "fd.tabs") ?? []
        if saved.isEmpty {
            newTab(url: AppSettings.shared.homeURL)
        } else {
            for u in saved { newTab(url: u, select: false) }
            currentID = tabs.first?.id
        }
        ready = true
    }

    @discardableResult
    func newTab(url: String? = nil, privateMode: Bool = false, select: Bool = true) -> BrowserTab {
        current?.takeSnapshot()
        let tab = BrowserTab(isPrivate: privateMode, store: self)
        tabs.append(tab)
        if select || currentID == nil { currentID = tab.id }
        tab.load(url ?? AppSettings.shared.homeURL)
        persist()
        return tab
    }

    func select(_ tab: BrowserTab) {
        current?.takeSnapshot()
        currentID = tab.id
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

    func persist() {
        let urls = tabs.filter { !$0.isPrivate }.compactMap { $0.url?.absoluteString }
        UserDefaults.standard.set(urls, forKey: "fd.tabs")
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

/// Receives the video and audio addresses the page's own scripts reveal (see `BrowserTab.sniffScript`).
@MainActor
final class MediaMessageHandler: NSObject, WKScriptMessageHandler {
    weak var tab: BrowserTab?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if (body["tap"] as? Bool) == true { tab?.videoTapAt = Date(); return }
        if let l = body["log"] as? String { VideoLog.shared.add(l); return }
        if (body["open"] as? Bool) == true {
            tab?.openInPlayer(src: (body["src"] as? String) ?? "", time: (body["t"] as? Double) ?? 0,
                              sources: (body["sources"] as? [[String: Any]]) ?? [])
            return
        }
        if let fs = body["fs"] as? Bool { if fs { tab?.videoWentFullscreen(time: (body["t"] as? Double) ?? 0) } else { DownloadOverlay.removeAll() }; return }
        guard let u = body["url"] as? String else { return }
        if (body["press"] as? Bool) == true {
            tab?.videoPressed(url: u, sources: (body["sources"] as? [[String: Any]]) ?? [])
        } else {
            tab?.addMedia(url: u, contentType: (body["ct"] as? String) ?? "")
        }
    }
}

struct PageFile: Identifiable, Hashable {
    let id = UUID()
    var url: String
    var title: String
    var kind: String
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
    @Published var fileCount = 0
    @Published var desktopMode = false
    @Published var findFound = true
    @Published var media: [MediaItem] = []
    /// The colour at the top of the page, so the area around the address bubble and the pull-to-refresh gap blend into it.
    @Published var pageColor: UIColor = .black
    /// Set when a video is held down; the browser screen offers to download or play these.
    @Published var pressed: [MediaItem]?
    /// True while the address bar and toolbar are tucked away so the page can use the whole screen.
    @Published var chromeHidden = false
    private var fullscreenObserver: NSKeyValueObservation?
    /// When the person last touched a video (or an ad laid over one). Choosing a video must never leave the site.
    var videoTapAt = Date.distantPast
    /// True while the page's media is held paused for our player. Cleared whenever our player is not up.
    var mediaSuspended = false
    private var travel: CGFloat = 0
    private var lastOffset: CGFloat = 0
    private var lastToggle = Date.distantPast

    private var observers: [NSKeyValueObservation] = []
    private var lastTouch = Date.distantPast
    private var pendingMethod = "GET"
    private var userNavHost = ""                 // the site the person last chose to go to
    private var userNavAt = Date.distantPast     // when the person last chose to go somewhere
    private var nativeDownloads: [ObjectIdentifier: URL] = [:]

    private static let guardScript = """
    (function(){
      function foreign(a) {
        try { return new URL(a.href, location.href).origin !== location.origin; } catch (e) { return false; }
      }
      var ac = HTMLAnchorElement.prototype.click;
      HTMLAnchorElement.prototype.click = function() {
        if (this.target === '_blank' && !this.hasAttribute('download') && foreign(this)) { return; }
        return ac.apply(this, arguments);
      };
      document.addEventListener('click', function(e) {
        if (e.isTrusted) return;
        var a = e.target && e.target.closest && e.target.closest('a');
        if (a && a.target === '_blank' && !a.hasAttribute('download') && foreign(a)) { e.preventDefault(); e.stopImmediatePropagation(); }
      }, true);
      var open = window.open;
      window.open = function(){
        if (navigator.userActivation && !navigator.userActivation.isActive) { return null; }
        return open.apply(window, arguments);
      };
    })();
    """

    /// Runs in every frame before the page does. It watches fetch(), XMLHttpRequest and <video>/<audio> elements and
    /// reports any video or audio address it sees (streaming pieces like .ts and .m4s are skipped).
    private static let sniffScript = #"""
    (function(){
      if (window.__fdHook) return; window.__fdHook = true;
      var seen = {};
      var seg = /\.(ts|m4s|cmfv|cmfa|vtt|srt)(\?|#|$)/i;
      var media = /\.(mp4|m4v|webm|mov|mkv|m3u8|mp3|m4a|aac|ogg|oga|flac|wav)(\?|#|$)/i;
      function post(u, ct) {
        try { u = new URL(u, location.href).href; } catch (e) { return; }
        if (!/^https?:/i.test(u) || seen[u]) return;
        ct = ct || '';
        if (seg.test(u) || /mp2t|iso\.segment/i.test(ct)) return;
        if (!(media.test(u) || /^(video|audio)\//i.test(ct) || /mpegurl/i.test(ct))) return;
        seen[u] = 1;
        try { window.webkit.messageHandlers.fdMedia.postMessage({url: u, ct: ct}); } catch (e) {}
      }
      var f = window.fetch;
      if (f) window.fetch = function() {
        var a = arguments[0], u = (a && a.url) ? a.url : String(a);
        post(u, '');
        var p = f.apply(this, arguments);
        try { p.then(function(r) { try { post(r.url || u, r.headers.get('content-type')); } catch (e) {} }).catch(function() {}); } catch (e) {}
        return p;
      };
      var o = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(m, u) {
        var x = this; x.__fdu = u;
        try { post(u, ''); } catch (e) {}
        x.addEventListener('readystatechange', function() {
          if (x.readyState === 2) { try { post(x.responseURL || x.__fdu, x.getResponseHeader('content-type')); } catch (e) {} }
        });
        return o.apply(this, arguments);
      };
      function el(e) {
        if (!e || !e.currentSrc || /^blob:/.test(e.currentSrc)) return;
        post(e.currentSrc, 'video/*');
      }
      function qnum(t) { var m = String(t || '').match(/(2160|1440|1080|720|576|540|480|360|240)/); return m ? parseInt(m[1], 10) : 0; }
      function sourcesOf(v) {
        var out = [];
        try {
          var list = v.querySelectorAll('source');
          for (var i = 0; i < list.length; i++) {
            var s = list[i], u = s.src || s.getAttribute('src');
            if (!u) continue;
            var q = qnum(s.getAttribute('size')) || qnum(s.getAttribute('res')) || qnum(s.getAttribute('data-res')) ||
                    qnum(s.getAttribute('label')) || qnum(s.getAttribute('title')) || qnum(u);
            out.push({url: u, q: q});
          }
        } catch (e) {}
        return out;
      }
      // Every page video plays in FlashDown's own player: pressing play, or any full-screen request, opens it there.
      window.__fdNoFS = false;
      // Automatic hand-over of playing videos to our player is off: pages play their own videos. (Flip to true to bring it back.)
      window.__fdAuto = false;
      // Our player opens only when the person presses play: a tap just before the video starts. A video that carries on
      // playing in the page (after our player is closed) never reopens it.
      window.__fdTapAt = 0; window.__fdResumeUntil = 0;
      ['pointerdown', 'touchstart', 'click', 'keydown'].forEach(function(t) { document.addEventListener(t, function() { window.__fdTapAt = Date.now(); }, true); });
      function recentTap(ms) { return Date.now() - window.__fdTapAt < ms && Date.now() > window.__fdResumeUntil; }
      function dbg(s) { try { window.webkit.messageHandlers.fdMedia.postMessage({log: location.host + ' · ' + s}); } catch (e) {} }
      function desc(v) {
        try {
          var r = v.getBoundingClientRect(), cs = v.currentSrc || v.src || '';
          return 'src=' + (cs ? (/^blob:/.test(cs) ? 'blob' : cs.slice(0, 70)) : 'none') + ' size=' + Math.round(r.width) + 'x' + Math.round(r.height) +
                 ' muted=' + v.muted + ' loop=' + v.loop + ' dur=' + Math.round(v.duration || 0) + ' sources=' + v.querySelectorAll('source').length;
        } catch (e) { return '?'; }
      }
      function openIn(v, why) {
        try {
          if (!window.__fdAuto) return false;
          if (window.__fdNoFS) { dbg(why + ': skipped (off)'); return false; }
          if (!v) return false;
          if (v.__fdBusy) { dbg(why + ': skipped (busy)'); return false; }
          var r = v.getBoundingClientRect();
          if (r.width < 120 || r.height < 68) {
            // Some players hide the <video> itself (0x0) and draw it inside a big player box: that box counts.
            var box = v.closest ? v.closest('[class*=player i],[class*=plyr],[class*=jw-],[class*=vjs-]') : null;
            var br = box ? box.getBoundingClientRect() : null;
            var hiddenMain = r.width === 0 && r.height === 0 && !(v.muted && v.loop) && recentTap(8000) && ((v.duration || 0) >= 30 || v.querySelectorAll('source').length > 0);
            if (!hiddenMain && (!br || br.width < 280 || br.height < 150)) { dbg(why + ': skipped (small) ' + desc(v)); return false; }
          }
          dbg(why + ': opening ' + desc(v));
          v.__fdBusy = true; setTimeout(function() { v.__fdBusy = false; }, 4000);
          var t = v.currentTime || 0;
          // Keep it playing, silently, so the page goes on requesting its stream (a paused video may never ask).
          if (v.__fdWasMuted === undefined) v.__fdWasMuted = v.muted;
          try { v.muted = true; } catch (e) {}
          var src = v.currentSrc || v.src || '';
          if (!/^https?:/i.test(src)) { var pn = 0, pt = setInterval(function() { var u = v.currentSrc || v.src || ''; if (/^https?:/i.test(u)) { clearInterval(pt); post(u, 'video/*'); } else if (++pn > 60) clearInterval(pt); }, 150); }
          window.webkit.messageHandlers.fdMedia.postMessage({open: true, src: /^https?:/i.test(src) ? src : '', t: t, why: why, sources: sourcesOf(v)});
          return true;
        } catch (e) { return false; }
      }
      ['webkitEnterFullscreen', 'webkitEnterFullScreen', 'requestFullscreen', 'webkitRequestFullscreen'].forEach(function(n) {
        [window.HTMLVideoElement && HTMLVideoElement.prototype, window.Element && Element.prototype].forEach(function(P) {
          if (!P || !P[n]) return;
          var orig = P[n];
          P[n] = function() {
            if (window.__fdNoFS) return Promise.resolve();
            var v = (this.tagName === 'VIDEO') ? this : (this.querySelector ? this.querySelector('video') : null);
            if (v && openIn(v, 'fs')) return Promise.resolve();
            return orig.apply(this, arguments);
          };
        });
      });
      document.addEventListener('play', function(ev) {
        var v = ev.target;
        if (!v || v.tagName !== 'VIDEO') return;
        dbg('play event ' + desc(v));
        if (v.muted && v.loop) return;                       // silent looping backgrounds stay on the page
        if (!recentTap(8000)) { dbg('play event ignored (no recent tap)'); return; }
        openIn(v, 'play');
      }, true);
      // Pressing play: a tap on a video (or on a play button laid over it) that is not playing yet means the person wants
      // to watch it. Let the page start it so its stream address shows up, then hand it to our player.
      function videoAt(x, y) {
        var found = null;
        allVideos(document, []).forEach(function(v) {
          try { var r = v.getBoundingClientRect(); if (r.width >= 120 && r.height >= 68 && x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) found = v; } catch (e) {}
        });
        return found;
      }
      // Invisible ad layers: a see-through box laid over the page that swallows taps and opens an ad. When a tap lands on
      // one, remove it and pass the tap to whatever is really underneath.
      function isGhost(e) {
        try {
          if (!e || e === document.body || e === document.documentElement || e.tagName === 'VIDEO') return false;
          // The player's own click layer (play/pause catcher) is not an ad.
          if (e.closest && e.closest('[class*=player i],[class*=plyr],[class*=jw-],[class*=vjs-]')) return false;
          var cs = getComputedStyle(e), r = e.getBoundingClientRect();
          var area = r.width * r.height, vp = window.innerWidth * window.innerHeight;
          if (area < 1500 || cs.visibility === 'hidden') return false;
          if (e.querySelector && e.querySelector('video')) return false;
          var pos = cs.position === 'fixed' || cs.position === 'absolute';
          var seeThrough = parseFloat(cs.opacity) <= 0.03 ||
            ((cs.backgroundColor === 'rgba(0, 0, 0, 0)' || cs.backgroundColor === 'transparent') && cs.backgroundImage === 'none' &&
             !(e.innerText || '').trim() && !(e.querySelector && e.querySelector('img,svg,canvas,picture,video,input,button')) && e.tagName !== 'IFRAME');
          if (e.tagName === 'IFRAME' && parseFloat(cs.opacity) > 0.03) return false;
          var z = parseInt(cs.zIndex, 10) || 0;
          var overlay = pos && (area > vp * 0.2 || z >= 1000);
          var adLink = e.tagName === 'A' && (e.target === '_blank' || /^https?:/.test(e.href || ''));
          return seeThrough && (overlay || (adLink && pos));
        } catch (x) { return false; }
      }
      function clearGhosts(ev) {
        try {
          if (window !== window.top) return;
          var guard = 0, e = document.elementFromPoint(ev.clientX, ev.clientY);
          while (e && guard++ < 4) {
            var g = e; while (g && g !== document.body && !isGhost(g)) g = g.parentElement;
            if (!g || g === document.body) return;
            dbg('removed invisible overlay ' + g.tagName + '.' + String(g.className).slice(0, 40));
            g.style.setProperty('display', 'none', 'important');
            ev.preventDefault(); ev.stopPropagation(); if (ev.stopImmediatePropagation) ev.stopImmediatePropagation();
            e = document.elementFromPoint(ev.clientX, ev.clientY);
            window.__fdGhostRetap = e;
          }
        } catch (x) {}
      }
      ['pointerdown', 'touchstart', 'click'].forEach(function(t) { document.addEventListener(t, clearGhosts, {capture: true, passive: false}); });
      document.addEventListener('pointerup', function(ev) {
        if (window.__fdNoFS) return;
        var v = videoAt(ev.clientX, ev.clientY);
        if (!v) {
          // Many players only create their <video> after the first tap. A tap on a player (or anywhere in an embedded
          // player frame) while nothing plays is a play press: open our player now and mute whatever the page starts.
          var playing = allVideos(document, []).some(function(m) { return !m.paused && !m.ended && !(m.muted && m.loop); });
          var tg = ev.target, ok = false;
          try {
            var isLink = tg && tg.closest && tg.closest('a[href],button[type=submit],input,select,textarea,[role=link]');
            if (!isLink) {
              if (window !== window.top) {
                // An embedded player frame: big, widescreen, and the tap is on the picture itself (not a banner or ad box).
                var w = window.innerWidth, h = window.innerHeight, ar = w / Math.max(h, 1);
                ok = w >= 300 && h >= 170 && ar > 1.4 && ar < 2.3;
              } else if (tg && tg.closest) {
                var pb = tg.closest('[class*=play i],[class*=vjs-big],[class*=jw-display],[class*=plyr__control--overlaid]');
                if (pb) { var br = (pb.closest('[class*=player i],[class*=video i]') || pb).getBoundingClientRect(); ok = br.width >= 280 && br.height >= 150; }
                // A tap on a big player box whose video is hidden (0x0, fed by a source list) is a play press too.
                if (!ok) {
                  var pbox = tg.closest('[class*=player i],[class*=plyr],[class*=jw-],[class*=vjs-]');
                  if (pbox && pbox.querySelector('video')) { var pr = pbox.getBoundingClientRect(); ok = pr.width >= 280 && pr.height >= 150; }
                }
              }
            }
          } catch (e) {}
          if (window.__fdAuto && !playing && ok && !window.__fdLazy) {
            dbg('tap: no video yet, opening anyway (' + (window !== window.top ? 'frame' : 'player') + ')');
            window.__fdLazy = true; setTimeout(function() { window.__fdLazy = false; }, 5000);
            var n = 0, mt = setInterval(function() {
              allVideos(document, []).forEach(function(m) { if (m.__fdWasMuted === undefined) m.__fdWasMuted = m.muted; try { m.muted = true; } catch (e) {} });
              if (++n > 60) clearInterval(mt);
            }, 100);
            var ln = 0, lt = setInterval(function() {
              var found = ''; allVideos(document, []).forEach(function(m) { var u = m.currentSrc || m.src || ''; if (/^https?:/i.test(u)) found = u; });
              if (found) { clearInterval(lt); post(found, 'video/*'); } else if (++ln > 80) clearInterval(lt);
            }, 150);
            window.webkit.messageHandlers.fdMedia.postMessage({open: true, src: '', t: 0, why: 'tap-lazy', sources: []});
          } else if (allVideos(document, []).length) dbg('tap: no video under the finger');
          return;
        }
        if (!v.paused || (v.muted && v.loop)) return;
        dbg('tap on paused video ' + desc(v));
        // Open our player on the tap itself, without waiting for the page to start playing.
        if (openIn(v, 'tap-now')) { v.__fdSeen = true; try { v.play(); } catch (e) {} return; }
        var tries = 0;
        var t = setInterval(function() {
          tries++;
          if (!v.paused && v.readyState >= 2) { clearInterval(t); v.__fdSeen = true; openIn(v, 'tap'); }
          else if (tries > 24) clearInterval(t);
        }, 250);
      }, true);
      // Safety net for players whose play event never reaches the page (video inside a shadow root, players that start
      // before the page is listening): any video that is actually playing gets handed to our player too.
      function allVideos(root, out) {
        try {
          var vs = root.querySelectorAll('video');
          for (var i = 0; i < vs.length; i++) out.push(vs[i]);
          var all = root.querySelectorAll('*');
          for (var j = 0; j < all.length; j++) if (all[j].shadowRoot) allVideos(all[j].shadowRoot, out);
        } catch (e) {}
        return out;
      }
      var __fdRes = 0;
      setInterval(function() {
        try {
          var es = performance.getEntriesByType('resource');
          for (; __fdRes < es.length; __fdRes++) { var n = es[__fdRes].name; if (/\.(m3u8|mp4|webm|mov|m4v)(\?|$)/i.test(n)) post(n, ''); }
        } catch (e) {}
        if (window.__fdNoFS) return;
        allVideos(document, []).forEach(function(v) {
          if (v.paused || v.ended) { v.__fdSeen = false; return; }
          if (v.__fdSeen || (v.muted && v.loop) || v.readyState < 2) return;
          v.__fdSeen = true;
          if (!recentTap(8000)) return;
          openIn(v, 'poll');
        });
      }, 400);
      window.addEventListener('message', function(ev) {
        var d = ev.data;
        if (typeof d === 'string' && d.indexOf('__fdResume:') === 0) {
          // Our player was closed: carry on in the page's own window from where it got to.
          var p = d.split(':'), rt = parseFloat(p[1]), rp = p[2] === '1';
          window.__fdResumeUntil = Date.now() + 4000; window.__fdTapAt = 0;
          allVideos(document, []).forEach(function(m) {
            try {
              var r = m.getBoundingClientRect();
              if (r.width < 120 || r.height < 68 || (m.muted && m.loop && m.__fdWasMuted === undefined)) return;
              if (m.__fdWasMuted !== undefined) { m.muted = m.__fdWasMuted; m.__fdWasMuted = undefined; }
              m.__fdBusy = true; m.__fdSeen = true; setTimeout(function() { m.__fdBusy = false; }, 4000);
              if (isFinite(rt) && rt > 0 && m.duration > 0) m.currentTime = rt;
              if (rp) m.play();
            } catch (e) {}
          });
          for (var k = 0; k < window.frames.length; k++) { try { window.frames[k].postMessage(d, '*'); } catch (e) {} }
          return;
        }
        if (d !== '__fdMedia:off' && d !== '__fdMedia:on') return;
        window.__fdNoFS = (d === '__fdMedia:off');
        if (!window.__fdNoFS) {
          try { allVideos(document, []).forEach(function(m) { if (m.__fdWasMuted !== undefined) { m.muted = m.__fdWasMuted; m.__fdWasMuted = undefined; } }); } catch (e) {}
        }
        if (window.__fdNoFS) {
          try { document.querySelectorAll('video,audio').forEach(function(m) { try { m.pause(); } catch (e) {} }); } catch (e) {}
          try { if (document.fullscreenElement) document.exitFullscreen(); } catch (e) {}
        }
        for (var i = 0; i < window.frames.length; i++) { try { window.frames[i].postMessage(d, '*'); } catch (e) {} }
      });
      ['webkitbeginfullscreen', 'webkitpresentationmodechanged', 'fullscreenchange', 'webkitfullscreenchange'].forEach(function(t) {
        document.addEventListener(t, function(ev) {
          try {
            var v = ev.target, m = (v && v.webkitPresentationMode) || '';
            if (t === 'webkitbeginfullscreen' || m === 'fullscreen' || document.fullscreenElement || document.webkitFullscreenElement) {
              var vv = (v && v.tagName === 'VIDEO') ? v : document.querySelector('video');
              window.webkit.messageHandlers.fdMedia.postMessage({fs: true, t: vv ? (vv.currentTime || 0) : 0});
            }
          } catch (e) {}
        }, true);
      });
      ['webkitendfullscreen', 'webkitpresentationmodechanged', 'fullscreenchange', 'webkitfullscreenchange'].forEach(function(t) {
        document.addEventListener(t, function(ev) {
          try {
            var v = ev.target, m = (v && v.webkitPresentationMode) || '';
            if (t === 'webkitendfullscreen' || (t !== 'fullscreenchange' && t !== 'webkitfullscreenchange' && m !== 'fullscreen') ||
                ((t === 'fullscreenchange' || t === 'webkitfullscreenchange') && !document.fullscreenElement && !document.webkitFullscreenElement)) {
              window.webkit.messageHandlers.fdMedia.postMessage({fs: false});
            }
          } catch (e) {}
        }, true);
      });
      var pressTimer = null, px = 0, py = 0;
      function videoAt(x, y) {
        try {
          var els = document.elementsFromPoint(x, y);
          for (var i = 0; i < els.length; i++) { if (els[i].tagName === 'VIDEO') return els[i]; }
        } catch (e) {}
        return null;
      }
      document.addEventListener('touchstart', function(ev) {
        clearTimeout(pressTimer);
        if (ev.touches.length !== 1) return;
        px = ev.touches[0].clientX; py = ev.touches[0].clientY;
        if (videoAt(px, py)) { try { window.webkit.messageHandlers.fdMedia.postMessage({tap: true}); } catch (e) {} }
        pressTimer = setTimeout(function() {
          var v = videoAt(px, py);
          if (!v) return;
          var u = v.currentSrc || v.src || '';
          try { window.webkit.messageHandlers.fdMedia.postMessage({url: /^https?:/i.test(u) ? u : '', ct: 'video/*', press: true, sources: sourcesOf(v), h: v.videoHeight || 0}); } catch (e) {}
        }, 550);
      }, {capture: true, passive: true});
      document.addEventListener('touchmove', function(ev) {
        var t = ev.touches[0];
        if (t && Math.abs(t.clientX - px) < 12 && Math.abs(t.clientY - py) < 12) return;
        clearTimeout(pressTimer);
      }, {capture: true, passive: true});
      ['touchend', 'touchcancel'].forEach(function(n) {
        document.addEventListener(n, function() { clearTimeout(pressTimer); }, {capture: true, passive: true});
      });
      ['loadstart', 'loadedmetadata', 'play'].forEach(function(t) {
        document.addEventListener(t, function(ev) { el(ev.target); }, true);
      });
    })();
    """#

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
        cfg.userContentController.addUserScript(WKUserScript(source: Self.guardScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        cfg.userContentController.addUserScript(WKUserScript(source: Self.sniffScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let mediaHandler = MediaMessageHandler()
        cfg.userContentController.add(mediaHandler, name: "fdMedia")
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false     // no pop-ups without a real tap
        cfg.allowsInlineMediaPlayback = true
        cfg.preferences.isElementFullscreenEnabled = false              // full screen is FlashDown's own player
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
                guard let self = self, inFS else { return }
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard let host = Presenter.top(), !(host is FDPlayerViewController) else { return }
                DownloadOverlay.attach(to: host.view) { [weak self] in self?.downloadCurrentVideo() }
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

    /// Scrolling down tucks the bars away, scrolling up (or reaching the top) brings them back.
    private func scrolled(_ sv: UIScrollView) {
        let y = sv.contentOffset.y
        let delta = y - lastOffset
        lastOffset = y
        guard sv.isDragging || sv.isDecelerating else { return }
        let maxY = sv.contentSize.height - sv.bounds.height
        if y <= 0 { setChrome(hidden: false); return }
        if y > maxY { return }                                  // bouncing at the bottom
        if Date().timeIntervalSince(lastToggle) < 0.2 { return }   // the page is still re-laying out
        if delta * travel < 0 { travel = 0 }
        travel += delta
        if travel > 10 && y > 40 { setChrome(hidden: true) }
        else if travel < -24 { setChrome(hidden: false) }
    }

    func setChrome(hidden: Bool) {
        travel = 0
        guard chromeHidden != hidden else { return }
        chromeHidden = hidden
        lastToggle = Date()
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

    // MARK: Files on the page (the sniffer)

    func scanFiles(_ done: @escaping ([PageFile]) -> Void) {
        let js = """
        (function(){
          var ext=/\\.(zip|rar|7z|tar|gz|tgz|bz2|xz|iso|dmg|pkg|ipa|apk|exe|msi|deb|pdf|epub|mobi|cbz|cbr|cb7|mp3|m4a|flac|wav|aac|ogg|mp4|m4v|mov|mkv|avi|webm|wmv|flv|torrent|doc|docx|xls|xlsx|ppt|pptx|csv|json|jpg|jpeg|png|gif|webp|heic)(\\?|#|$)/i;
          var seen={},out=[];
          function add(u,t,k){try{u=new URL(u,location.href).href;}catch(e){return;}
            if(!/^https?:/i.test(u)||seen[u])return; seen[u]=1; out.push({url:u,title:(t||'').trim().slice(0,120),kind:k});}
          document.querySelectorAll('a[href]').forEach(function(a){
            if(ext.test(a.getAttribute('href')||'')||a.hasAttribute('download')) add(a.href,a.textContent||a.getAttribute('download'),'link');});
          document.querySelectorAll('video,audio').forEach(function(v){
            if(v.currentSrc&&!/^blob:/.test(v.currentSrc)) add(v.currentSrc,document.title,'media');
            v.querySelectorAll('source[src]').forEach(function(s){add(s.src,document.title,'media');});});
          var m=document.querySelector('meta[property="og:video"],meta[property="og:video:url"]'); if(m) add(m.content,document.title,'media');
          return JSON.stringify(out.slice(0,300));
        })()
        """
        webView.evaluateJavaScript(js) { result, _ in
            var files: [PageFile] = []
            if let s = result as? String, let data = s.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for o in arr {
                    guard let u = o["url"] as? String else { continue }
                    let t = (o["title"] as? String) ?? ""
                    files.append(PageFile(url: u, title: t.isEmpty ? Net.nameFromURL(URL(string: u) ?? URL(fileURLWithPath: u)) : t, kind: (o["kind"] as? String) ?? "link"))
                }
            }
            DispatchQueue.main.async { done(files) }
        }
    }

    // MARK: Handing a file to the download engine

    func videoPressed(url: String, sources: [[String: Any]] = []) {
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

    /// A page video was started or sent full screen: play it in FlashDown's own player instead.
    func openInPlayer(src: String, time: Double, sources: [[String: Any]]) {
        // Our player is already up and still looking for the address: this request may carry it (the page often sets
        // the video's address a moment after the tap).
        if let s = AppState.shared.activeStream, s.isWaiting, s.sourceTab === self {
            if !src.isEmpty || !sources.isEmpty { lateOffer = (src, sources) }
            return
        }
        if AppState.shared.hasActiveStream { return }
        lateOffer = nil
        // Open our player this instant, on a spinner; the stream address is filled in as soon as it is known.
        let name = self.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let vc = AppState.shared.beginStream(title: name.isEmpty ? (url?.host ?? "Video") : name, start: time)
        vc?.sourceTab = self
        // Failsafe: if our player never comes up, the page must not stay frozen.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            if let self, self.mediaSuspended, !AppState.shared.hasActiveStream { self.setMediaSuspended(false) }
        }
        Task { @MainActor in
            let offered = sources.compactMap { d -> (String, Int)? in
                guard let u = d["url"] as? String, !u.isEmpty else { return nil }
                return (u, (d["q"] as? Int) ?? 0)
            }
            @MainActor func pick() -> URL? {
                if let l = self.lateOffer {
                    let ls = l.1.compactMap { d -> (String, Int)? in
                        guard let u = d["url"] as? String, !u.isEmpty else { return nil }
                        return (u, (d["q"] as? Int) ?? 0)
                    }
                    if let best = ls.max(by: { $0.1 < $1.1 }), best.1 > 0, let u = URL(string: best.0) { return u }
                    if let u = URL(string: l.0), ["http", "https"].contains(u.scheme ?? "") { return u }
                }
                if let best = offered.max(by: { $0.1 < $1.1 }), best.1 > 0, let u = URL(string: best.0) { return u }
                if let u = URL(string: src), ["http", "https"].contains(u.scheme ?? "") { return u }
                // The newest stream the page asked for is the one it is playing now (older ones are earlier videos or ads).
                if let m = media.last(where: { $0.kind == .hls }) ?? media.last(where: { $0.kind == .video }) { return URL(string: m.url) }
                return nil
            }
            // Give the page's stream request a moment to show up, and keep looking for a few seconds if it has not yet.
            var chosen = pick()          // usually known already: open at once, no waiting
            VideoLog.shared.add("app: open requested, src=\(src.isEmpty ? "none" : String(src.prefix(60))) offered=\(offered.count) sniffed=\(media.count) (\(media.suffix(3).map { "\($0.kind.rawValue):\(String($0.url.suffix(40)))" }.joined(separator: ", ")))")
            var waited = 0
            while chosen == nil && waited < 22 {
                try? await Task.sleep(nanoseconds: 350_000_000)
                chosen = pick()
                waited += 1
            }
            VideoLog.shared.add(chosen == nil ? "app: no stream address found" : "app: playing \(String(chosen!.absoluteString.suffix(70)))")
            guard let first = chosen else {
                vc?.abortWaiting()
                setMediaSuspended(false)
                // No address to hand our player (a site that streams through the page itself): play it, and still
                // go full screen with the system player.
                webView.evaluateJavaScript("""
                    (function(){var done=false;document.querySelectorAll('video').forEach(function(v){try{
                      v.__fdBusy=true;setTimeout(function(){v.__fdBusy=false},3000);v.play();
                      if(!done){var f=v.webkitEnterFullscreen||v.webkitEnterFullScreen;if(f){f.call(v);done=true;}}
                    }catch(e){}})})()
                    """, completionHandler: nil)
                AppState.shared.show("No stream address found for this video, so the page is playing it.")
                return
            }
            requestHeaders(for: first) { headers in
                Task { @MainActor in
                    var target = first
                    // A stream's master list lets the player pick the best quality itself.
                    for item in self.media where item.kind == .hls {
                        guard let iu = URL(string: item.url) else { continue }
                        let list = (try? await HLS.variants(url: iu, headers: headers)) ?? []
                        if !list.isEmpty { target = iu; break }
                    }
                    self.pauseMedia()          // the page's own copy stops now that ours is about to play
                    if let vc = vc, vc.isAlive { vc.provide(url: target, headers: headers) }
                    else { AppState.shared.play(target, title: name.isEmpty ? (target.host ?? "Video") : name, headers: headers, start: time) }
                }
            }
        }
    }

    /// The page's video just went full screen: put a Download button on whatever player appeared.
    func videoWentFullscreen(time: Double = 0) {
        // Our player is already up: the page's own full-screen player must not cover it.
        if AppState.shared.hasActiveStream {
            webView.closeAllMediaPresentations { }
            return
        }
        // Use FlashDown's own player (it has the Download button in its controls) whenever we know the video's address.
        if let m = media.first(where: { $0.kind == .hls }) ?? media.last(where: { $0.kind == .video }),
           let u = URL(string: m.url) {
            pauseMedia()
            webView.closeAllMediaPresentations { [weak self] in
                Task { @MainActor in
                    guard let self = self else { return }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    self.requestHeaders(for: u) { headers in
                        Task { @MainActor in
                            AppState.shared.play(u, title: MediaActions.title(m), headers: headers, start: time)
                            // WebKit can finish opening its own player a moment late; keep closing it so ours stays on top.
                            for d in [0.4, 0.9, 1.6, 2.5] {
                                try? await Task.sleep(nanoseconds: UInt64(d * 1_000_000_000) / 2)
                                self.webView.closeAllMediaPresentations { }
                            }
                        }
                    }
                }
            }
            return
        }
        for delay in [0.4, 1.0, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                DownloadOverlay.attachTopmost { [weak self] in self?.downloadCurrentVideo() }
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
        webView.evaluateJavaScript(js, completionHandler: nil)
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

    /// Stops any video playing inside the page (it would otherwise pop back up full screen when the phone turns).
    func pauseMedia() { setMediaSuspended(true) }
    var lateOffer: (String, [[String: Any]])?

    /// Our player was closed: the page's own video carries on from where ours got to.
    func resumeInPage(time: Double, play: Bool) {
        guard time.isFinite else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.webView.evaluateJavaScript("window.postMessage('__fdResume:\(time):\(play ? 1 : 0)','*')", completionHandler: nil)
        }
    }

    /// On: nothing in the page plays or goes full screen. Off: the page is back to normal.
    func setMediaSuspended(_ on: Bool) {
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.scanFiles { files in self?.fileCount = files.count }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        webView.scrollView.refreshControl?.endRefreshing()
        showError(error, webView: webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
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
