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
    func play(_ url: URL, title: String, headers: [String: String] = [:]) {
        playing = PlayerItem(url: url, title: title, headers: headers)
    }

    /// Plays video and audio files in the built-in player; anything else (or a format iOS can't play) goes to `fallback`.
    func openFile(_ url: URL, fallback: @escaping (URL) -> Void) {
        guard Media.isAV(url) else { fallback(url); return }
        Task {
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

// MARK: - Player

struct PlayerScreen: View {
    let item: PlayerItem
    @Environment(\.dismiss) private var dismiss
    @State private var failure: String?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            PlayerController(item: item) { failure = $0 }
                .ignoresSafeArea()
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 40, height: 40).background(.black.opacity(0.55), in: Circle())
            }
            .padding(.leading, 16).padding(.top, 54)
            if let failure {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 34)).foregroundStyle(Theme.bolt)
                    Text("Can't play this video").font(.headline).foregroundStyle(.white)
                    Text(failure).font(.footnote).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                    Button("Close") { dismiss() }.buttonStyle(.borderedProminent).tint(Theme.blue)
                }
                .padding(30)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.85))
            }
        }
        .background(Color.black.ignoresSafeArea())
    }
}

struct PlayerController: UIViewControllerRepresentable {
    let item: PlayerItem
    var onFail: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(item: item, onFail: onFail) }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let asset: AVURLAsset
        if item.url.isFileURL {
            asset = AVURLAsset(url: item.url)
        } else {
            asset = AVURLAsset(url: item.url, options: ["AVURLAssetHTTPHeaderFieldsKey": item.headers])
        }
        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)
        let vc = AVPlayerViewController()
        vc.player = player
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.updatesNowPlayingInfoCenter = true
        context.coordinator.attach(player, playerItem)
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ vc: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator: NSObject {
        let item: PlayerItem
        let onFail: (String) -> Void
        private var player: AVPlayer?
        private var timeObserver: Any?
        private var statusObserver: NSKeyValueObservation?
        private var resumed = false

        init(item: PlayerItem, onFail: @escaping (String) -> Void) {
            self.item = item
            self.onFail = onFail
        }

        func attach(_ p: AVPlayer, _ playerItem: AVPlayerItem) {
            player = p
            statusObserver = playerItem.observe(\.status, options: [.new]) { [weak self] it, _ in
                let status = it.status
                let message = it.error?.localizedDescription
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if status == .failed {
                        self.onFail(message ?? "iOS can't play this format.")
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
                self?.remember(t.seconds)
            }
        }

        private func remember(_ t: Double) {
            guard item.url.isFileURL, t.isFinite, resumed else { return }
            let dur = player?.currentItem?.duration.seconds ?? 0
            if dur.isFinite, dur > 0, t > dur - 8 { Media.setPosition(item.url, 0) } else { Media.setPosition(item.url, t) }
        }

        func stop() {
            if let t = player?.currentTime().seconds { remember(t) }
            player?.pause()
            if let o = timeObserver { player?.removeTimeObserver(o) }
            timeObserver = nil
            statusObserver = nil
            player = nil
        }
    }
}

// MARK: - Video library

struct VideoEntry: Identifiable, Hashable {
    var id: URL { url }
    let url: URL
    let size: Int64
    let date: Date
}

private final class MetaBox { let image: UIImage?; let duration: Double
    init(image: UIImage?, duration: Double) { self.image = image; self.duration = duration } }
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
        if !Media.isAudio(url) {
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 320, height: 320)
            let at = CMTime(seconds: dur.isFinite && dur > 2 ? 1 : 0, preferredTimescale: 600)
            if let cg = try? await gen.image(at: at).image { image = UIImage(cgImage: cg) }
        }
        let box = MetaBox(image: image, duration: dur.isFinite ? dur : 0)
        metaCache.setObject(box, forKey: key)
        meta = box
    }
}

struct VideosView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var dm: DownloadManager
    @State private var entries: [VideoEntry] = []
    @State private var query = ""
    @State private var share: ShareItem?
    @State private var renaming: VideoEntry?
    @State private var renameText = ""

    private var doneCount: Int { dm.items.filter { $0.state == .done }.count }
    private var shown: [VideoEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? entries : entries.filter { $0.url.lastPathComponent.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if entries.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "play.rectangle.on.rectangle").font(.system(size: 44)).foregroundStyle(Theme.secondary)
                        Text("No videos yet").font(.headline).foregroundStyle(.white)
                        Text("Videos and music you download show up here. Tap the bolt in the browser on any page with a video.")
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
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Videos")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { app.showManager = false } label: { Label("Browser", systemImage: "chevron.left") }
                }
            }
        }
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
