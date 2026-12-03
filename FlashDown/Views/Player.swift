import SwiftUI
import AVKit

struct PlayerItem: Identifiable {
    let id = UUID()
    var url: URL
    var title: String
    var headers: [String: String] = [:]
}

enum Media {
    static let video: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm", "avi", "ts", "m2ts", "flv", "wmv", "3gp"]
    static let audio: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "ogg", "oga", "opus", "aiff"]

    static func isAV(_ url: URL) -> Bool {
        let e = url.pathExtension.lowercased()
        return video.contains(e) || audio.contains(e)
    }
    static func isAudio(_ url: URL) -> Bool { audio.contains(url.pathExtension.lowercased()) }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let s = Int(seconds)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    private static func key(_ url: URL) -> String { "fd.pos." + url.lastPathComponent }
    static func position(_ url: URL) -> Double { UserDefaults.standard.double(forKey: key(url)) }
    static func setPosition(_ url: URL, _ t: Double) {
        if t > 0 { UserDefaults.standard.set(t, forKey: key(url)) } else { UserDefaults.standard.removeObject(forKey: key(url)) }
    }
}

extension AppState {
    /// Plays video and audio files in the built-in player; anything else (or a format iOS can't play) goes to `fallback`.
    func openFile(_ url: URL, fallback: @escaping (URL) -> Void) {
        guard Media.isAV(url) else { fallback(url); return }
        BrowserStore.shared.tabs.forEach { $0.setMediaSuspended(true) }
        Task {
            var url = url
            if url.pathExtension.lowercased() == "ts" {
                show("Converting to MP4…")
                if let mp4 = await DownloadManager.convertTS(url) {
                    DownloadManager.shared.renameFinished(from: url.lastPathComponent, to: mp4.lastPathComponent)
                    url = mp4
                }
            }
            let ok = (try? await AVURLAsset(url: url).load(.isPlayable)) ?? false
            if ok {
                play(url, title: url.deletingPathExtension().lastPathComponent)
            } else {
                show("iOS can't play .\(url.pathExtension.lowercased()) files. Use Share to open it in VLC or Infuse.")
                fallback(url)
            }
        }
    }
}

// MARK: - Player (the system's own player screen, so there are no duplicate buttons)

@MainActor
final class PlayerSession: NSObject, AVPlayerViewControllerDelegate {
    let item: PlayerItem
    private(set) var player: AVPlayer?
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var resumed = false
    var pip = false
    var restoring = false
    weak var controller: AVPlayerViewController?

    init(item: PlayerItem) {
        self.item = item
        super.init()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let asset: AVURLAsset
        if item.url.isFileURL {
            asset = AVURLAsset(url: item.url)
        } else {
            asset = AVURLAsset(url: item.url, options: ["AVURLAssetHTTPHeaderFieldsKey": item.headers])
        }
        let playerItem = AVPlayerItem(asset: asset)
        let p = AVPlayer(playerItem: playerItem)
        player = p
        statusObserver = playerItem.observe(\.status, options: [.new]) { [weak self] it, _ in
            let status = it.status
            let message = it.error?.localizedDescription
            Task { @MainActor in
                guard let self = self else { return }
                Diagnostics.shared.note("player item status \(status.rawValue) \(message ?? "")")
                if status == .failed {
                    self.finish()
                    AppState.shared.show(message ?? "iOS can't play this video.")
                } else if status == .readyToPlay, !self.resumed {
                    self.resumed = true
                    if self.item.url.isFileURL {
                        let saved = Media.position(self.item.url)
                        if saved > 5 { self.player?.seek(to: CMTime(seconds: saved - 2, preferredTimescale: 600)) }
                    }
                    self.player?.play()
                }
            }
        }
        timeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 2, preferredTimescale: 600), queue: .main) { [weak self] t in
            let seconds = t.seconds
            Task { @MainActor in self?.remember(seconds) }
        }
    }

    private func remember(_ t: Double) {
        guard item.url.isFileURL, t.isFinite, resumed else { return }
        let dur = player?.currentItem?.duration.seconds ?? 0
        if dur.isFinite, dur > 0, t > dur - 8 { Media.setPosition(item.url, 0) } else { Media.setPosition(item.url, t) }
    }

    /// Saves the video being streamed (best quality) into Downloads.
    func download() { AppState.shared.downloadStream(url: item.url, headers: item.headers, name: item.title) }

    func save() { if let t = player?.currentTime().seconds { remember(t) } }

    /// Stops playback and lets everything go.
    func finish() {
        save()
        player?.pause()
        if let o = timeObserver { player?.removeTimeObserver(o) }
        timeObserver = nil
        statusObserver = nil
        player = nil
        BrowserStore.shared.tabs.forEach { $0.setMediaSuspended(false) }
        if controller?.presentingViewController != nil { controller?.dismiss(animated: true) }
    }

    // Picture in Picture
    func playerViewControllerWillStartPictureInPicture(_ vc: AVPlayerViewController) { pip = true }
    func playerViewControllerDidStopPictureInPicture(_ vc: AVPlayerViewController) {
        pip = false
        if !restoring && vc.presentingViewController == nil { finish() }
        restoring = false
    }
    func playerViewController(_ vc: AVPlayerViewController,
                              restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void) {
        restoring = true
        if vc.presentingViewController == nil, let top = Presenter.top() {
            top.present(vc, animated: true) { completion(true) }
        } else {
            completion(true)
        }
    }
}

@MainActor
final class FDPlayerViewController: AVPlayerViewController {
    var session: PlayerSession?
    var downloadAction: (() -> Void)?

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }

    override func viewDidLoad() {
        super.viewDidLoad()
        if let action = downloadAction { DownloadOverlay.attach(to: view, action: action) }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        session?.save()
        if session?.pip != true { session?.finish() }
    }
}

extension AppState {
    /// Saves a streamed video (best quality) into Downloads.
    func downloadStream(url: URL, headers: [String: String], name: String) {
        guard !url.isFileURL else { return }
        Task { @MainActor in
            // Some sites serve a stream playlist from an address that does not end in .m3u8: look at the start of the
            // file so it is not saved as a tiny "video".
            var isPlaylist = url.absoluteString.lowercased().contains(".m3u8")
            if !isPlaylist {
                var req = URLRequest(url: url)
                req.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
                req.timeoutInterval = 8
                headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
                if let (data, resp) = try? await URLSession.shared.data(for: req) {
                    let ct = ((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                    let head = String(decoding: data.prefix(16), as: UTF8.self)
                    isPlaylist = head.contains("#EXTM3U") || ct.contains("mpegurl")
                }
            }
            if isPlaylist {
                let list = (try? await HLS.variants(url: url, headers: headers)) ?? []
                let best = list.mostEfficient
                _ = DownloadManager.shared.addHLS(url: best?.url ?? url, headers: headers, name: name)
                show(best.map { "Downloading \($0.label)" } ?? "Downloading with FlashDown", actionTitle: "View") { self.openDownloads() }
            } else {
                _ = DownloadManager.shared.add(url: url, headers: headers, name: name + "." + (url.pathExtension.isEmpty ? "mp4" : url.pathExtension))
                show("Downloading with FlashDown", actionTitle: "View") { self.openDownloads() }
            }
        }
    }

    func play(_ url: URL, title: String, headers: [String: String] = [:], start: Double = 0) {
        Diagnostics.shared.note("our player requested: \(url.isFileURL ? "file" : url.absoluteString.prefix(140)) start \(start)")
        guard let top = Presenter.top() else { return }
        if hasActiveStream { return }
        BrowserStore.shared.tabs.forEach { $0.setMediaSuspended(true) }
        let vc = StreamPlayerViewController(url: url, headers: headers, title: title, start: start)
        activeStream = vc
        top.present(vc, animated: true)
        return
    }
}

// MARK: - Video library

enum VideoSort: String, CaseIterable, Identifiable {
    case newest = "Newest", name = "Name", size = "Largest"
    var id: String { rawValue }
}

struct VideoEntry: Identifiable, Hashable {
    var id: URL { url }
    let url: URL
    let size: Int64
    let date: Date
}

private final class MetaBox { let image: UIImage?; let duration: Double; let size: CGSize
    init(image: UIImage?, duration: Double, size: CGSize = .zero) { self.image = image; self.duration = duration; self.size = size } }
private let metaCache = NSCache<NSString, MetaBox>()

private struct VideoThumb: View {
    let url: URL
    @State private var meta: MetaBox?

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.card2
            if let img = meta?.image {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Image(systemName: Media.isAudio(url) ? "music.note" : "play.fill").font(.system(size: 20)).foregroundStyle(Theme.secondary)
            }
            if let d = meta?.duration, d > 0 {
                let frac = min(1, Media.position(url) / d)
                VStack(spacing: 0) {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(Media.clock(d)).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                    }
                    .padding(4)
                    if frac > 0.01 {
                        GeometryReader { g in
                            Rectangle().fill(Theme.bolt).frame(width: g.size.width * frac, height: 3)
                        }
                        .frame(height: 3)
                    }
                }
            }
        }
        .overlay(alignment: .topLeading) {
            if let m = meta, m.size.height > 0 {
                Text("\(Int(min(m.size.width, m.size.height)))p").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Theme.blue.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))
                    .padding(4)
            }
        }
        .frame(width: 104, height: 62)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task(id: url) { await load() }
    }

    private func load() async {
        let key = url.path as NSString
        if let m = metaCache.object(forKey: key) { meta = m; return }
        let asset = AVURLAsset(url: url)
        let dur = (try? await asset.load(.duration).seconds) ?? 0
        var image: UIImage?
        var pixels = CGSize.zero
        if !Media.isAudio(url), let track = try? await asset.loadTracks(withMediaType: .video).first,
           let n = try? await track.load(.naturalSize), let t = try? await track.load(.preferredTransform) {
            let r = n.applying(t)
            pixels = CGSize(width: abs(r.width), height: abs(r.height))
        }
        if !Media.isAudio(url) {
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 320, height: 320)
            let at = CMTime(seconds: dur.isFinite && dur > 2 ? 1 : 0, preferredTimescale: 600)
            if let cg = try? await gen.image(at: at).image { image = UIImage(cgImage: cg) }
        }
        let box = MetaBox(image: image, duration: dur.isFinite ? dur : 0, size: pixels)
        metaCache.setObject(box, forKey: key)
        meta = box
    }
}

struct VideosView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var dm: DownloadManager
    @State private var entries: [VideoEntry] = []
    @State private var query = ""
    @State private var sort: VideoSort = .newest
    @State private var share: ShareItem?
    @State private var renaming: VideoEntry?
    @State private var renameText = ""

    private var doneCount: Int { dm.items.filter { $0.state == .done }.count }
    private var shown: [VideoEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let base = q.isEmpty ? entries : entries.filter { $0.url.lastPathComponent.lowercased().contains(q) }
        switch sort {
        case .newest: return base.sorted { $0.date > $1.date }
        case .name: return base.sorted { $0.url.lastPathComponent.localizedCaseInsensitiveCompare($1.url.lastPathComponent) == .orderedAscending }
        case .size: return base.sorted { $0.size > $1.size }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            TopZone {
                ScreenHeader(title: "Videos", onBack: { app.showManager = false }) { EmptyView() }
                GlassSearchField(text: $query, prompt: "Search videos").coverDrop()
                HStack {
                    Text("\(entries.count) \(entries.count == 1 ? "video" : "videos") · \(Fmt.bytes(entries.reduce(0) { $0 + $1.size }))")
                        .font(.footnote).foregroundStyle(Theme.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.bottom, 6)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(VideoSort.allCases) { o in FilterChip(title: o.rawValue, selected: sort == o) { sort = o } }
                    }
                    .padding(.horizontal, 14)
                }
                .padding(.bottom, 8)
            }
            Group {
                if entries.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "play.rectangle.on.rectangle").font(.system(size: 44)).foregroundStyle(Theme.secondary)
                        Text("No videos yet").font(.headline).foregroundStyle(.white)
                        Text("Videos and music you download show up here. Press and hold any video in the browser to save it.")
                            .font(.footnote).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).padding(.horizontal, 36)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(shown) { e in
                            row(e).listRowBackground(Theme.card)
                        }
                        .onDelete { offsets in
                            let list = shown
                            for i in offsets { delete(list[i]) }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .contentMargins(.bottom, 300, for: .scrollContent)
                }
            }
        }
        .background(Theme.bg)
        .onAppear { reload() }
        .onChange(of: doneCount) { reload() }
        .sheet(item: $share) { item in ShareSheet(items: item.items) }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { rename() }
        }
    }

    private func row(_ e: VideoEntry) -> some View {
        Button { open(e) } label: {
            HStack(spacing: 12) {
                VideoThumb(url: e.url)
                VStack(alignment: .leading, spacing: 3) {
                    Text(e.url.deletingPathExtension().lastPathComponent).font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white).lineLimit(2)
                    Text("\(Fmt.bytes(e.size)) · \(e.url.pathExtension.uppercased())")
                        .font(.caption).foregroundStyle(Theme.secondary)
                }
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button { open(e) } label: { Label("Play", systemImage: "play.fill") }
            Button { share = ShareItem(items: [e.url]) } label: { Label("Share / Open in…", systemImage: "square.and.arrow.up") }
            Button { renameText = e.url.deletingPathExtension().lastPathComponent; renaming = e } label: { Label("Rename", systemImage: "pencil") }
            Button { Paths.showInFiles() } label: { Label("Show in Files", systemImage: "folder") }
            Button(role: .destructive) { delete(e) } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private func open(_ e: VideoEntry) {
        app.openFile(e.url) { share = ShareItem(items: [$0]) }
    }

    private func delete(_ e: VideoEntry) {
        // Delete it everywhere: the matching entry in Downloads goes too.
        let path = e.url.resolvingSymlinksInPath().path
        for item in dm.items where item.fileURL?.resolvingSymlinksInPath().path == path {
            dm.remove(item.id, deleteFile: true)
        }
        try? FileManager.default.removeItem(at: e.url)
        Media.setPosition(e.url, 0)
        reload()
    }

    private func rename() {
        guard let e = renaming else { return }
        let base = Paths.sanitize(renameText)
        guard !base.isEmpty else { return }
        let dest = e.url.deletingLastPathComponent().appendingPathComponent(base + "." + e.url.pathExtension)
        if dest != e.url { try? FileManager.default.moveItem(at: e.url, to: dest) }
        renaming = nil
        reload()
    }

    private func reload() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]
        var found: [VideoEntry] = []
        if let en = FileManager.default.enumerator(at: Paths.downloads, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) {
            for case let url as URL in en where Media.isAV(url) {
                let v = try? url.resourceValues(forKeys: Set(keys))
                if v?.isDirectory == true { continue }
                found.append(VideoEntry(url: url, size: Int64(v?.fileSize ?? 0), date: v?.contentModificationDate ?? .distantPast))
            }
        }
        entries = found.sorted { $0.date > $1.date }
    }
}


/// A Download button laid over a full-screen video player (ours or the web page's). It stays put while the video is
/// full screen and confirms when the download has started.
@MainActor
enum DownloadOverlay {
    private static let tag = 7788

    /// Finds the window that is showing a full-screen video (WebKit may use its own window) and attaches the button there.
    /// `force` is for the last attempt after the page reported full screen: if the player can't be recognised by name,
    /// the button goes on whatever is topmost anyway.
    static func attachTopmost(force: Bool = false, probe: @escaping (@escaping (Bool) -> Void) -> Void = { $0(false) },
                              action: @escaping () -> Void) {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .filter { !$0.isHidden && $0.alpha > 0 && !String(describing: type(of: $0)).contains("TextEffects") }
        Diagnostics.shared.note("windows: " + windows.map { "\(type(of: $0)) level \(Int($0.windowLevel.rawValue))" }.joined(separator: ", "))
        let main = windows.first(where: { $0.isKeyWindow }) ?? windows.first
        if let top = windows.max(by: { $0.windowLevel.rawValue < $1.windowLevel.rawValue }), top !== main,
           top.windowLevel.rawValue > (main?.windowLevel.rawValue ?? 0) {
            var vc = top.rootViewController
            while let next = vc?.presentedViewController { vc = next }
            if let v = vc?.view ?? Optional(top), force || isPlayerHost(v) || vc == nil { attach(to: v, action: action, forced: force, probe: probe) }
        } else if let host = Presenter.top(), !(host is FDPlayerViewController), force || isPlayerHost(host.view) {
            attach(to: host.view, action: action, forced: force, probe: probe)
        }
    }

    /// True only for full-screen video players (ours, AVKit's or WebKit's), never for the app's own screens.
    static func isPlayerHost(_ view: UIView) -> Bool {
        var r: UIResponder? = view
        while let next = r?.next {
            if let vc = next as? UIViewController {
                if vc is AVPlayerViewController { return true }
                let n = String(describing: type(of: vc))
                return ["AVPlayer", "AVFull", "WebAV", "Fullscreen", "FullScreen", "VideoFull"].contains { n.contains($0) }
            }
            r = next
        }
        return false
    }

    /// Takes the button away from every window (the page's video left full screen).
    static func removeAll() {
        for w in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap({ $0.windows }) {
            w.viewWithTag(tag)?.removeFromSuperview()
            w.rootViewController?.presentedViewController?.view.viewWithTag(tag)?.removeFromSuperview()
        }
    }

    private static func style(_ b: UIButton, done: Bool) {
        var cfg: UIButton.Configuration
        if #available(iOS 26.0, *) { cfg = UIButton.Configuration.glass() } else { cfg = UIButton.Configuration.filled(); cfg.baseBackgroundColor = UIColor.black.withAlphaComponent(0.55) }
        cfg.image = UIImage(systemName: done ? "checkmark.circle.fill" : "arrow.down.circle.fill")
        cfg.cornerStyle = .capsule
        cfg.baseForegroundColor = done ? UIColor(red: 0.66, green: 0.56, blue: 0.97, alpha: 1) : .white
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 14, leading: 14, bottom: 14, trailing: 14)
        cfg.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        b.configuration = cfg
    }

    static func attach(to view: UIView, action: @escaping () -> Void, forced: Bool = false,
                       probe: @escaping (@escaping (Bool) -> Void) -> Void = { $0(false) }) {
        if let old = view.viewWithTag(tag) { view.bringSubviewToFront(old); return }
        let b = UIButton(type: .system)
        b.tag = tag
        style(b, done: false)
        b.addAction(UIAction { [weak b] _ in
            action()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            guard let b = b else { return }
            style(b, done: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { style(b, done: false) }
        }, for: .touchUpInside)
        b.alpha = 0
        view.addSubview(b)
        Diagnostics.shared.note("download button attached to \(type(of: view)), forced \(forced)")
        Sync(button: b, host: view, forced: forced, probe: probe).start()
    }

    /// Keeps the button in the player's top row, right after its own buttons, and fading in and out with its controls.
    /// The player's controls can't always be read, so when they can't, the button follows the same rules the player
    /// does: a tap shows or hides the controls, and they hide by themselves a few seconds into playback.
    @MainActor
    final class Sync: NSObject, UIGestureRecognizerDelegate {
        private weak var button: UIButton?
        private weak var host: UIView?
        private let forced: Bool
        private let probe: (@escaping (Bool) -> Void) -> Void
        private var timer: Timer?
        private var tap: UITapGestureRecognizer?
        private var visible = true
        private var shownAt = Date()
        private var playing = false
        private var ticks = 0
        private var lastNote = ""

        init(button: UIButton, host: UIView, forced: Bool, probe: @escaping (@escaping (Bool) -> Void) -> Void) {
            self.button = button; self.host = host; self.forced = forced; self.probe = probe
        }

        func start() {
            if let window = (host as? UIWindow) ?? host?.window {
                let t = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
                t.cancelsTouchesInView = false
                t.delegate = self
                window.addGestureRecognizer(t)
                tap = t
            }
            tick()
            // The timer keeps this object alive; `stop()` ends the timer and so releases it.
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in Task { @MainActor in self.tick() } }
        }

        @objc private func tapped(_ g: UITapGestureRecognizer) {
            guard let b = button, !b.frame.contains(g.location(in: b.superview)) else { return }
            visible.toggle()
            shownAt = Date()
        }

        nonisolated func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        /// Logs only when the text changes, so the timeline shows each change in the button's behaviour once.
        private func note(_ text: String) {
            guard text != lastNote else { return }
            lastNote = text
            Diagnostics.shared.note("download button: " + text)
        }

        private func stop() {
            Diagnostics.shared.note("download button: stopped")
            timer?.invalidate()
            if let t = tap { t.view?.removeGestureRecognizer(t) }
            button?.removeFromSuperview()
        }

        private func effectiveAlpha(_ v: UIView, upTo host: UIView) -> CGFloat {
            var a: CGFloat = 1
            var cur: UIView? = v
            while let c = cur, c !== host {
                if c.isHidden { return 0 }
                a *= CGFloat(c.layer.presentation()?.opacity ?? Float(c.alpha))
                cur = c.superview
            }
            return a
        }

        /// Every visible button-like control under `root`, with its frame in the host's coordinates.
        private func controls(under root: UIView, in host: UIView, excluding b: UIView) -> [(UIView, CGRect)] {
            var out = [(UIView, CGRect)]()
            func walk(_ v: UIView) {
                for s in v.subviews where s !== b {
                    let r = s.convert(s.bounds, to: host)
                    let name = String(describing: type(of: s))
                    if (s is UIControl || name.contains("Button")), !s.isHidden,
                       r.width >= 28, r.width <= 90, r.height >= 28, r.height <= 90 { out.append((s, r)) }
                    walk(s)
                }
            }
            walk(root)
            return out
        }

        private func tick() {
            guard let b = button, let host = host, b.superview != nil, host.window != nil || host is UIWindow else { stop(); return }
            if !forced && !DownloadOverlay.isPlayerHost(host) && !(host is UIWindow) { stop(); return }
            host.bringSubviewToFront(b)
            ticks += 1
            if ticks % 5 == 1 {
                probe { [weak self] now in
                    guard let self = self else { return }
                    if now && !self.playing { self.shownAt = Date() }
                    self.playing = now
                }
            }

            let root: UIView = (host as? UIWindow) ?? host.window ?? host
            if [10, 30, 60, 100].contains(ticks) { Diagnostics.shared.snapshot("player after \(ticks * 100) ms", of: root) }
            let topRow = controls(under: root, in: host, excluding: b)
                .filter { $0.1.minY < host.bounds.height * 0.3 && $0.1.midX < host.bounds.width * 0.5 }
                .sorted { $0.1.minX < $1.1.minX }
            if let first = topRow.first {
                // The player's own buttons were found: sit right after them and fade exactly with them.
                var edge = first.1.maxX
                for next in topRow.dropFirst() where abs(next.1.minY - first.1.minY) < 14 && next.1.minX - edge < 24 { edge = next.1.maxX }
                b.frame = CGRect(x: edge + 12, y: first.1.minY, width: first.1.height, height: first.1.height)
                let a = effectiveAlpha(first.0, upTo: root)
                b.alpha = a
                note("follows \(type(of: first.0)), its opacity \(String(format: "%.1f", a))")
            } else {
                // Not readable: use the player's usual layout (close and more on the left, 44 pt round) and its show/hide rules.
                let inset = host.safeAreaInsets
                b.frame = CGRect(x: inset.left + 136, y: inset.top > 10 ? inset.top : 26, width: 44, height: 44)
                if playing && visible && Date().timeIntervalSince(shownAt) > 4 { visible = false }
                let target: CGFloat = visible ? 1 : 0
                b.alpha += (target - b.alpha) * 0.5
                note("no controls found; visible \(visible), playing \(playing)")
            }
            b.isUserInteractionEnabled = b.alpha > 0.4
        }
    }
}
