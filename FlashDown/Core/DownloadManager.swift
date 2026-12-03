import SwiftUI
import UserNotifications

struct DownloadItem: Identifiable, Codable, Equatable {
    enum State: String, Codable { case queued, starting, downloading, paused, done, failed }
    var id = UUID()
    var url: String
    var name: String
    var headers: [String: String] = [:]
    var total: Int64 = 0
    var received: Int64 = 0
    var state: State = .queued
    var message: String = ""
    var turbo = false
    var chunks: [Chunk]? = nil
    var added = Date()
    var finishedName: String? = nil
    var isHLS: Bool? = nil
    // not saved
    var speed: Double = 0

    enum CodingKeys: String, CodingKey {
        case id, url, name, headers, total, received, state, message, turbo, chunks, added, finishedName, isHLS
    }

    var progress: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
    var hls: Bool { isHLS ?? false }
    var isActive: Bool { state == .starting || state == .downloading }
    var fileURL: URL? { finishedName.map { Paths.downloads.appendingPathComponent($0) } }
}

enum Net {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    static func filename(fromDisposition cd: String) -> String? {
        if let r = cd.range(of: "filename*=", options: .caseInsensitive) {
            var v = String(cd[r.upperBound...])
            if let semi = v.firstIndex(of: ";") { v = String(v[..<semi]) }
            v = v.trimmingCharacters(in: .whitespaces)
            if let q = v.range(of: "''") { v = String(v[q.upperBound...]) }
            if let d = v.removingPercentEncoding, !d.isEmpty { return d }
        }
        if let r = cd.range(of: "filename=", options: .caseInsensitive) {
            var v = String(cd[r.upperBound...])
            if let semi = v.firstIndex(of: ";") { v = String(v[..<semi]) }
            v = v.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            let d = v.removingPercentEncoding ?? v
            if !d.isEmpty { return d }
        }
        return nil
    }

    static func nameFromURL(_ url: URL) -> String {
        let last = url.lastPathComponent
        if last.isEmpty || last == "/" { return url.host ?? "download" }
        return last.removingPercentEncoding ?? last
    }
}

/// Runs every download: a queue, the turbo engine, pause/resume that survives relaunching, speed readouts.
@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    @Published var items: [DownloadItem] = []
    @Published var totalSpeed: Double = 0
    @Published var speedHistory: [Double] = Array(repeating: 0, count: 60)

    private var engines: [UUID: SegmentedDownloader] = [:]
    private var singles: [UUID: SingleDownloader] = [:]
    private var hlsEngines: [UUID: HLSDownloader] = [:]
    private var lastBytes: [UUID: Int64] = [:]
    private var triedSingle = Set<UUID>()
    private var timer: Timer?
    private var tickCount = 0
    private let settings = AppSettings.shared

    private var saveURL: URL { Paths.support.appendingPathComponent("downloads.json") }

    private init() {
        if let data = try? Data(contentsOf: saveURL), let saved = try? JSONDecoder().decode([DownloadItem].self, from: data) {
            items = saved
            for i in items.indices {
                switch items[i].state {
                case .starting, .downloading, .queued:
                    items[i].state = .paused
                    items[i].message = "Paused. Tap resume to continue."
                default: break
                }
            }
        }
        pruneMissing()
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.pruneMissing() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.tick() }
        }
    }

    // MARK: Adding

    @discardableResult
    func add(url: URL, headers: [String: String] = [:], name: String? = nil) -> UUID? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        var h = headers
        if h["User-Agent"] == nil { h["User-Agent"] = Net.userAgent }
        h["Accept-Encoding"] = "identity"
        let item = DownloadItem(url: url.absoluteString, name: Paths.sanitize(name ?? Net.nameFromURL(url)), headers: h)
        items.insert(item, at: 0)
        askForNotifications()
        save()
        pump()
        return item.id
    }

    /// A streaming video (.m3u8): every piece is fetched in parallel and joined into one video file.
    @discardableResult
    func addHLS(url: URL, headers: [String: String] = [:], name: String) -> UUID? {
        var h = headers
        if h["User-Agent"] == nil { h["User-Agent"] = Net.userAgent }
        var item = DownloadItem(url: url.absoluteString, name: Paths.sanitize(name.isEmpty ? "video" : name), headers: h)
        item.isHLS = true
        Diagnostics.shared.note("download added (stream): \(name) \(url.absoluteString.prefix(140))")
        items.insert(item, at: 0)
        askForNotifications()
        save()
        pump()
        return item.id
    }

    /// A file that is already finished (for example from the browser's own downloader): move it into Downloads.
    func importFinished(file: URL, from source: String) {
        let dest = Paths.unique(in: Paths.downloads, name: file.lastPathComponent)
        do { try FileManager.default.moveItem(at: file, to: dest) } catch { return }
        var item = DownloadItem(url: source, name: dest.lastPathComponent)
        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
        item.total = size
        item.received = size
        item.state = .done
        item.finishedName = dest.lastPathComponent
        items.insert(item, at: 0)
        save()
    }

    // MARK: Queue

    private func index(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    func pump() {
        let running = items.filter { $0.isActive }.count
        var room = max(1, settings.maxActive) - running
        if room <= 0 { return }
        for item in items.reversed() where item.state == .queued {     // oldest first
            if room <= 0 { break }
            start(item.id)
            room -= 1
        }
    }

    private func partialURL(_ id: UUID) -> URL { Paths.partial.appendingPathComponent(id.uuidString + ".part") }

    private func start(_ id: UUID) {
        guard let i = index(id) else { return }
        items[i].state = .starting
        items[i].message = "Connecting…"
        items[i].speed = 0
        lastBytes[id] = items[i].received
        let item = items[i]
        updateKeepAlive()
        Task { await self.begin(item) }
    }

    private struct Probe {
        var total: Int64
        var ranges: Bool
        var name: String?
        var finalURL: URL
    }

    private func probe(url: URL, headers: [String: String]) async throws -> Probe {
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.allowsExpensiveNetworkAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let (_, resp) = try await session.bytes(for: req)       // only the headers are read; the body is dropped
        guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var name: String? = nil
        if let cd = http.value(forHTTPHeaderField: "Content-Disposition") { name = Net.filename(fromDisposition: cd) }
        let finalURL = http.url ?? url
        if http.statusCode == 206, let cr = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = cr.lastIndex(of: "/"), let total = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)) {
            return Probe(total: total, ranges: true, name: name, finalURL: finalURL)
        }
        if (200..<300).contains(http.statusCode) {
            let len = http.expectedContentLength
            return Probe(total: len > 0 ? len : 0, ranges: false, name: name, finalURL: finalURL)
        }
        throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "The server answered \(http.statusCode)."])
    }

    private func begin(_ item: DownloadItem) async {
        guard let url = URL(string: item.url) else { fail(item.id, "That link isn't valid."); return }
        let id = item.id
        if item.hls { launchHLS(id: id, url: url, headers: item.headers); return }
        let part = partialURL(id)
        if let chunks = item.chunks, FileManager.default.fileExists(atPath: part.path) {
            launchTurbo(id: id, url: url, headers: item.headers, total: item.total, chunks: chunks)
            return
        }
        do {
            let p = try await probe(url: url, headers: item.headers)
            guard let i = index(id), items[i].state == .starting else { return }
            var name = items[i].name
            if let n = p.name { name = Paths.sanitize(n) }
            else if (name as NSString).pathExtension.isEmpty {
                let guess = Net.nameFromURL(p.finalURL)
                if !(guess as NSString).pathExtension.isEmpty { name = Paths.sanitize(guess) }
            }
            items[i].name = name
            items[i].total = p.total
            items[i].chunks = nil
            if p.ranges && p.total >= 1_000_000 && !triedSingle.contains(id) {
                launchTurbo(id: id, url: p.finalURL, headers: items[i].headers, total: p.total, chunks: nil)
            } else {
                launchSingle(id: id, url: p.finalURL, headers: items[i].headers)
            }
        } catch {
            fail(id, friendly(error))
        }
    }

    private func friendly(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet: return "No internet connection."
            case NSURLErrorTimedOut: return "The server took too long to answer."
            case NSURLErrorCannotFindHost: return "Can't find that server."
            default: break
            }
        }
        return error.localizedDescription
    }

    private func launchTurbo(id: UUID, url: URL, headers: [String: String], total: Int64, chunks: [Chunk]?) {
        guard let i = index(id) else { return }
        items[i].state = .downloading
        items[i].turbo = true
        items[i].message = ""
        let initial = total >= 200_000_000 ? 12 : 8
        let engine = SegmentedDownloader(url: url, headers: headers, total: total, partial: partialURL(id),
                                         connections: min(initial, settings.maxConnections), ceiling: settings.maxConnections, resume: chunks)
        engine.onProgress = { [weak self] bytes in
            DispatchQueue.main.async { self?.progress(id, bytes: bytes) }
        }
        engine.onFinish = { [weak self] error, map in
            DispatchQueue.main.async { self?.turboFinished(id, error: error, map: map, resumed: chunks != nil) }
        }
        engines[id] = engine
        engine.start()
    }

    private func hlsWorkDir(_ id: UUID) -> URL { Paths.partial.appendingPathComponent(id.uuidString + "-hls", isDirectory: true) }

    private func launchHLS(id: UUID, url: URL, headers: [String: String]) {
        guard let i = index(id) else { return }
        items[i].state = .downloading
        items[i].turbo = true
        items[i].message = ""
        items[i].received = 0
        let engine = HLSDownloader(url: url, headers: headers, workDir: hlsWorkDir(id), concurrency: min(16, max(4, settings.maxConnections)))
        engine.onFinish = { [weak self] error, file, ext in
            DispatchQueue.main.async { self?.hlsFinished(id, error: error, file: file, ext: ext) }
        }
        hlsEngines[id] = engine
        engine.start()
    }

    private func hlsFinished(_ id: UUID, error: Error?, file: URL?, ext: String) {
        hlsEngines[id] = nil
        guard let i = index(id), items[i].state == .downloading else { return }
        if error == nil, let file = file {
            complete(id, source: file, ext: ext)
            try? FileManager.default.removeItem(at: hlsWorkDir(id))
            return
        }
        try? FileManager.default.removeItem(at: hlsWorkDir(id))
        fail(id, friendly(error ?? URLError(.unknown)))
    }

    private func launchSingle(id: UUID, url: URL, headers: [String: String]) {
        guard let i = index(id) else { return }
        items[i].state = .downloading
        items[i].turbo = false
        items[i].message = "This server only allows one connection."
        let single = SingleDownloader(url: url, headers: headers, partial: partialURL(id))
        single.onProgress = { [weak self] bytes, total in
            DispatchQueue.main.async {
                guard let self = self, let j = self.index(id) else { return }
                if total > 0 { self.items[j].total = total }
                self.progress(id, bytes: bytes)
            }
        }
        single.onFinish = { [weak self] error in
            DispatchQueue.main.async { self?.singleFinished(id, error: error) }
        }
        singles[id] = single
        single.start()
    }

    private func progress(_ id: UUID, bytes: Int64) {
        guard let i = index(id), items[i].state == .downloading else { return }
        items[i].received = bytes
    }

    private func turboFinished(_ id: UUID, error: Error?, map: [Chunk], resumed: Bool) {
        engines[id] = nil
        guard let i = index(id), items[i].state == .downloading else { return }
        if error == nil { complete(id); return }
        if error is SegmentedDownloader.RangeUnsupported {
            // The server won't do pieces (any more): start over on one connection.
            try? FileManager.default.removeItem(at: partialURL(id))
            triedSingle.insert(id)
            items[i].chunks = nil
            items[i].received = 0
            start(id)
            return
        }
        items[i].chunks = map
        items[i].received = map.reduce(0) { $0 + min($1.done, $1.length) }
        fail(id, "Connection lost. Tap resume to continue where it stopped.", keepChunks: true)
    }

    private func singleFinished(_ id: UUID, error: Error?) {
        singles[id] = nil
        guard let i = index(id), items[i].state == .downloading else { return }
        if error == nil { complete(id) } else { fail(id, friendly(error!)) }
    }

    private func complete(_ id: UUID, source: URL? = nil, ext: String? = nil) {
        guard let i = index(id) else { return }
        var name = items[i].name
        if let ext = ext, !name.lowercased().hasSuffix("." + ext) { name += "." + ext }
        let dest = Paths.unique(in: Paths.downloads, name: name)
        do {
            try FileManager.default.moveItem(at: source ?? partialURL(id), to: dest)
        } catch {
            fail(id, "Couldn't save the file: \(error.localizedDescription)")
            return
        }
        if dest.pathExtension.lowercased() == "ts", let i = index(id) {
            items[i].message = "Converting to MP4…"
            Task.detached {
                let mp4 = await DownloadManager.convertTS(dest)
                await MainActor.run { DownloadManager.shared.finalize(id, mp4 ?? dest) }
            }
            return
        }
        finalize(id, dest)
    }

    /// Remuxes a .ts file into a playable .mp4 beside it and deletes the original. Returns nil if it can't be converted.
    nonisolated static func convertTS(_ ts: URL) async -> URL? {
        let name = ts.deletingPathExtension().lastPathComponent + ".mp4"
        let out = Paths.unique(in: ts.deletingLastPathComponent(), name: name)
        do {
            try TSRemuxer.remux(ts, to: out)
            try? FileManager.default.removeItem(at: ts)
            return out
        } catch {
            try? FileManager.default.removeItem(at: out)
            return nil
        }
    }

    /// Points a finished download at a renamed file (after a conversion).
    func renameFinished(from old: String, to new: String) {
        for i in items.indices where items[i].finishedName == old {
            items[i].finishedName = new
            items[i].name = new
        }
        save()
    }

    private func finalize(_ id: UUID, _ dest: URL) {
        guard let i = index(id) else { try? FileManager.default.removeItem(at: dest); return }
        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? items[i].total
        items[i].state = .done
        items[i].finishedName = dest.lastPathComponent
        items[i].name = dest.lastPathComponent
        items[i].total = size
        items[i].received = size
        items[i].chunks = nil
        items[i].message = ""
        items[i].speed = 0
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        notifyDone(items[i])
        save()
        updateKeepAlive()
        pump()
    }

    private func fail(_ id: UUID, _ text: String, keepChunks: Bool = false) {
        guard let i = index(id) else { return }
        items[i].state = .failed
        items[i].message = text
        Diagnostics.shared.note("download failed (\(items[i].name), \(items[i].hls ? "stream" : "file")): \(text)")
        items[i].speed = 0
        if !keepChunks { items[i].chunks = nil }
        save()
        updateKeepAlive()
        pump()
    }

    // MARK: Controls

    func pause(_ id: UUID) {
        guard let i = index(id) else { return }
        if let e = engines[id] {
            items[i].chunks = e.pause()
            items[i].received = (items[i].chunks ?? []).reduce(0) { $0 + min($1.done, $1.length) }
            engines[id] = nil
        }
        if let s = singles[id] { s.cancel(); singles[id] = nil; items[i].received = 0 }
        if let h = hlsEngines[id] { h.cancel(); hlsEngines[id] = nil; items[i].received = 0; items[i].total = 0 }
        items[i].state = .paused
        items[i].message = "Paused"
        items[i].speed = 0
        save()
        updateKeepAlive()
        pump()
    }

    func resume(_ id: UUID) {
        guard let i = index(id), items[i].state == .paused || items[i].state == .failed else { return }
        items[i].state = .queued
        items[i].message = "Waiting…"
        pump()
    }

    func retry(_ id: UUID) {
        guard let i = index(id) else { return }
        if items[i].chunks == nil { try? FileManager.default.removeItem(at: partialURL(id)); items[i].received = 0 }
        triedSingle.remove(id)
        items[i].state = .queued
        items[i].message = "Waiting…"
        pump()
    }

    func pauseAll() { for item in items where item.isActive || item.state == .queued { pause(item.id) } }
    func resumeAll() { for item in items where item.state == .paused || item.state == .failed { resume(item.id) } }

    /// Stops the download and forgets it. For a finished one, `deleteFile` also removes the file from Downloads.
    func remove(_ id: UUID, deleteFile: Bool = false) {
        guard let i = index(id) else { return }
        engines[id]?.cancel(); engines[id] = nil
        singles[id]?.cancel(); singles[id] = nil
        hlsEngines[id]?.cancel(); hlsEngines[id] = nil
        try? FileManager.default.removeItem(at: partialURL(id))
        if deleteFile, let f = items[i].fileURL { try? FileManager.default.removeItem(at: f) }
        items.remove(at: i)
        save()
        updateKeepAlive()
        pump()
    }

    /// Forgets finished downloads whose file has been deleted (in Files, say), so the lists never show ghosts.
    func pruneMissing() {
        let before = items.count
        items.removeAll { $0.state == .done && !($0.fileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false) }
        if items.count != before { save() }
    }

    func clearFinished() {
        items.removeAll { $0.state == .done }
        save()
    }

    // MARK: Speed, saving, staying alive

    private func tick() {
        // Nothing moving and nothing left on the graph: publish nothing, so no screen redraws for no reason.
        if totalSpeed == 0, !items.contains(where: { $0.isActive }), speedHistory.allSatisfy({ $0 == 0 }) { return }
        var total = 0.0
        for i in items.indices where items[i].isActive {
            let id = items[i].id
            if let h = hlsEngines[id] {
                let st = h.stats()
                items[i].received = st.bytes
                if st.done > 0 { items[i].total = Int64(Double(st.bytes) / Double(st.done) * Double(st.total)) }
            }
            let now = items[i].received
            let delta = Double(now - (lastBytes[id] ?? now))
            lastBytes[id] = now
            let s = items[i].speed == 0 ? delta : items[i].speed * 0.6 + delta * 0.4
            items[i].speed = s
            total += s
            if let e = engines[id] { items[i].chunks = e.snapshot() }
        }
        totalSpeed = total
        speedHistory.append(total)
        if speedHistory.count > 60 { speedHistory.removeFirst(speedHistory.count - 60) }
        tickCount += 1
        if tickCount % 3 == 0, items.contains(where: { $0.isActive }) { save() }
    }

    private func updateKeepAlive() {
        let busy = items.contains { $0.isActive || $0.state == .queued }
        UIApplication.shared.isIdleTimerDisabled = busy && settings.keepAwake
        if busy && settings.keepAlive { KeepAlive.shared.start() } else { KeepAlive.shared.stop() }
    }

    /// Called when the settings change.
    func settingsChanged() { updateKeepAlive() }

    func save() {
        let copy = items
        let url = saveURL
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(copy) { try? data.write(to: url, options: .atomic) }
        }
    }

    // MARK: Notifications

    private func askForNotifications() {
        guard settings.notify else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notifyDone(_ item: DownloadItem) {
        guard settings.notify, UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = "Download finished"
        content.body = item.name
        content.sound = .default
        let req = UNNotificationRequest(identifier: item.id.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}
