import Foundation
import CommonCrypto

struct HLSVariant: Identifiable {
    let id = UUID()
    var url: URL
    var label: String
    var bandwidth: Int
    var height: Int = 0
    var codecs: String = ""
}

extension Array where Element == HLSVariant {
    /// Best picture for the least storage: tallest resolution, then the smallest bitrate at that height.
    /// H.264 is preferred so the result is always playable and convertible.
    var mostEfficient: HLSVariant? {
        let playable = filter { v in
            let c = v.codecs.lowercased()
            return c.isEmpty || c.contains("avc1") || c.contains("mp4a") && !c.contains("hvc1") && !c.contains("hev1") && !c.contains("av01")
        }
        let pool = playable.isEmpty ? self : playable
        // Without RESOLUTION tags, fall back to the highest bitrate (never the lowest).
        if pool.allSatisfy({ $0.height == 0 }) { return pool.max { $0.bandwidth < $1.bandwidth } }
        guard let top = pool.map({ $0.height }).max() else { return nil }
        return pool.filter { $0.height == top }.min { ($0.bandwidth == 0 ? Int.max : $0.bandwidth) < ($1.bandwidth == 0 ? Int.max : $1.bandwidth) }
    }
}

enum HLSError: Error, LocalizedError {
    case encrypted, empty
    var errorDescription: String? {
        switch self {
        case .encrypted: return "This stream is copy-protected (DRM), so it can't be saved."
        case .empty: return "That stream has nothing to download."
        }
    }
}

enum HLS {
    static func request(_ url: URL, headers: [String: String]) -> URLRequest {
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return req
    }

    static func fetchText(_ url: URL, headers: [String: String]) async throws -> String {
        let (data, resp) = try await URLSession.shared.data(for: request(url, headers: headers))
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw URLError(.badServerResponse) }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw URLError(.cannotDecodeContentData)
        }
        return text
    }

    static func resolve(_ ref: String, against base: URL) -> URL? {
        return URL(string: ref.trimmingCharacters(in: .whitespaces), relativeTo: base)?.absoluteURL
    }

    /// Parses `KEY=value,KEY2="quoted, value"` into a dictionary.
    static func attributes(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        var key = "", val = ""
        var inKey = true, quoted = false
        for ch in s {
            if inKey {
                if ch == "=" { inKey = false } else { key.append(ch) }
            } else if ch == "\"" {
                quoted.toggle()
            } else if ch == "," && !quoted {
                out[key.trimmingCharacters(in: .whitespaces)] = val
                key = ""; val = ""; inKey = true
            } else {
                val.append(ch)
            }
        }
        if !key.isEmpty { out[key.trimmingCharacters(in: .whitespaces)] = val }
        return out
    }

    /// For a master playlist: the qualities on offer, best first. For an ordinary playlist: empty.
    static func variants(url: URL, headers: [String: String]) async throws -> [HLSVariant] {
        let text = try await fetchText(url, headers: headers)
        guard text.contains("#EXT-X-STREAM-INF") else { return [] }
        var found: [HLSVariant] = []
        var seen = Set<String>()
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                var j = i + 1
                while j < lines.count, lines[j].isEmpty || lines[j].hasPrefix("#") { j += 1 }
                if j < lines.count, let u = resolve(lines[j], against: url), !seen.contains(u.absoluteString) {
                    seen.insert(u.absoluteString)
                    let bw = Int(attrs["BANDWIDTH"] ?? "") ?? 0
                    var parts: [String] = []
                    var height = 0
                    if let res = attrs["RESOLUTION"], let h = res.split(separator: "x").last { parts.append("\(h)p"); height = Int(h) ?? 0 }
                    if bw > 0 { parts.append(String(format: "%.1f Mbps", Double(bw) / 1_000_000)) }
                    found.append(HLSVariant(url: u, label: parts.isEmpty ? "Stream" : parts.joined(separator: " · "), bandwidth: bw, height: height, codecs: attrs["CODECS"] ?? ""))
                }
                i = j
            }
            i += 1
        }
        return found.sorted { $0.bandwidth > $1.bandwidth }
    }

    static func decrypt(_ data: Data, key: Data, iv: Data) -> Data? {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var outLen = 0
        let outCap = out.count
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, key.count, ivPtr.baseAddress,
                                inPtr.baseAddress, data.count, outPtr.baseAddress, outCap, &outLen)
                    }
                }
            }
        }
        guard status == CCCryptorStatus(kCCSuccess) else { return nil }
        out.removeSubrange(outLen..<out.count)
        return out
    }
}

/// Saves an HLS (.m3u8) stream: downloads every piece over many connections at once, decrypts AES-128 pieces, and
/// joins them into one file (.mp4 for fragmented-MP4 streams, .ts otherwise).
final class HLSDownloader: @unchecked Sendable {
    private struct Key { var url: URL; var iv: Data? }
    private struct Segment {
        var url: URL
        var seq: Int
        var key: Key?
        var range: (Int64, Int64?)?        // length, offset
        var isInit = false
    }

    private let url: URL
    private let headers: [String: String]
    private let workDir: URL
    private let concurrency: Int
    private let session: URLSession

    private let lock = NSLock()
    private var cancelled = false
    private var finished = false
    private var bytes: Int64 = 0
    private var done = 0
    private var cursor = 0
    private var segments: [Segment] = []
    private var keyCache: [String: Data] = [:]
    private var task: Task<Void, Never>?

    /// error, the finished file, its extension
    var onFinish: ((Error?, URL?, String) -> Void)?

    init(url: URL, headers: [String: String], workDir: URL, concurrency: Int) {
        self.url = url
        self.headers = headers
        self.workDir = workDir
        self.concurrency = max(2, concurrency)
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = max(2, concurrency)
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 30
        cfg.allowsExpensiveNetworkAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        session = URLSession(configuration: cfg)
    }

    func start() { task = Task { await self.run() } }

    func cancel() {
        lock.lock(); cancelled = true; finished = true; lock.unlock()
        task?.cancel()
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: workDir)
    }

    func stats() -> (bytes: Int64, done: Int, total: Int) {
        lock.lock(); defer { lock.unlock() }
        return (bytes, done, segments.count)
    }

    // MARK: Running

    private func run() async {
        do {
            try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            var playlist = url
            var text = try await HLS.fetchText(playlist, headers: headers)
            if text.contains("#EXT-X-STREAM-INF") {                 // a master playlist: take the best quality
                guard let best = try await HLS.variants(url: playlist, headers: headers).first else { throw HLSError.empty }
                playlist = best.url
                text = try await HLS.fetchText(playlist, headers: headers)
            }
            let hasMap = try parse(text, base: playlist)
            if segments.isEmpty { throw HLSError.empty }

            let width = min(concurrency, segments.count)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<width {
                    group.addTask {
                        while let i = self.nextIndex() { try await self.fetch(i) }
                    }
                }
                try await group.waitForAll()
            }

            let first = segments.first?.url.pathExtension.lowercased() ?? ""
            let fragmented = hasMap || ["m4s", "mp4", "cmfv", "m4v"].contains(first)
            let ext = fragmented ? "mp4" : "ts"
            let out = workDir.appendingPathComponent("stream." + ext)
            FileManager.default.createFile(atPath: out.path, contents: nil)
            let handle = try FileHandle(forWritingTo: out)
            for i in 0..<segments.count {
                let p = segPath(i)
                let d = try Data(contentsOf: p, options: .mappedIfSafe)
                try handle.write(contentsOf: d)
                try? FileManager.default.removeItem(at: p)
            }
            try handle.close()
            finish(nil, out, ext)
        } catch {
            finish(error, nil, "")
        }
    }

    private func finish(_ error: Error?, _ file: URL?, _ ext: String) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        lock.unlock()
        session.finishTasksAndInvalidate()
        onFinish?(error, file, ext)
    }

    private func nextIndex() -> Int? {
        lock.lock(); defer { lock.unlock() }
        if cancelled || cursor >= segments.count { return nil }
        cursor += 1
        return cursor - 1
    }

    private func segPath(_ i: Int) -> URL { workDir.appendingPathComponent(String(format: "seg-%06d", i)) }

    // MARK: Playlist

    /// Returns true when the stream has an initialisation segment (fragmented MP4).
    private func parse(_ text: String, base: URL) throws -> Bool {
        var seqBase = 0
        var count = 0
        var key: Key? = nil
        var hasMap = false
        var pendingRange: (Int64, Int64?)? = nil
        var lastEnd: Int64 = 0
        var list: [Segment] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                seqBase = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let a = HLS.attributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = (a["METHOD"] ?? "NONE").uppercased()
                if method == "NONE" {
                    key = nil
                } else if method == "AES-128", let uri = a["URI"], let u = HLS.resolve(uri, against: base) {
                    var iv: Data? = nil
                    if let hex = a["IV"] {
                        var h = hex.lowercased()
                        if h.hasPrefix("0x") { h.removeFirst(2) }
                        while h.count < 32 { h = "0" + h }
                        var d = Data()
                        var idx = h.startIndex
                        while idx < h.endIndex {
                            let next = h.index(idx, offsetBy: 2)
                            if let b = UInt8(h[idx..<next], radix: 16) { d.append(b) }
                            idx = next
                        }
                        iv = d
                    }
                    key = Key(url: u, iv: iv)
                } else {
                    throw HLSError.encrypted
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let a = HLS.attributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let uri = a["URI"], let u = HLS.resolve(uri, against: base) {
                    var r: (Int64, Int64?)? = nil
                    if let br = a["BYTERANGE"] {
                        let p = br.split(separator: "@")
                        if let len = Int64(p[0]) { r = (len, p.count > 1 ? Int64(p[1]) : 0) }
                    }
                    list.append(Segment(url: u, seq: 0, key: nil, range: r, isInit: true))
                    hasMap = true
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let p = line.dropFirst("#EXT-X-BYTERANGE:".count).split(separator: "@")
                if let len = Int64(p[0]) {
                    let off = p.count > 1 ? Int64(p[1]) : lastEnd
                    pendingRange = (len, off)
                    lastEnd = (off ?? 0) + len
                }
            } else if !line.hasPrefix("#") {
                guard let u = HLS.resolve(line, against: base) else { continue }
                list.append(Segment(url: u, seq: seqBase + count, key: key, range: pendingRange))
                pendingRange = nil
                count += 1
            }
        }
        lock.lock(); segments = list; lock.unlock()
        return hasMap
    }

    // MARK: Pieces

    private func keyData(_ k: Key) async throws -> Data {
        lock.lock()
        if let d = keyCache[k.url.absoluteString] { lock.unlock(); return d }
        lock.unlock()
        let (d, _) = try await session.data(for: HLS.request(k.url, headers: headers))
        lock.lock(); keyCache[k.url.absoluteString] = d; lock.unlock()
        return d
    }

    private func fetch(_ i: Int) async throws {
        let seg = segments[i]
        var attempt = 0
        while true {
            if Task.isCancelled { throw CancellationError() }
            do {
                var req = HLS.request(seg.url, headers: headers)
                if let r = seg.range, let off = r.1 { req.setValue("bytes=\(off)-\(off + r.0 - 1)", forHTTPHeaderField: "Range") }
                let (data, resp) = try await session.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw URLError(.badServerResponse) }
                var out = data
                if let k = seg.key {
                    let keyBytes = try await keyData(k)
                    var iv = k.iv ?? Data()
                    if k.iv == nil {
                        iv = Data(count: 16)
                        let s = UInt32(truncatingIfNeeded: seg.seq).bigEndian
                        withUnsafeBytes(of: s) { iv.replaceSubrange(12..<16, with: $0) }
                    }
                    guard let plain = HLS.decrypt(data, key: keyBytes, iv: iv) else { throw URLError(.cannotDecodeContentData) }
                    out = plain
                }
                try out.write(to: segPath(i), options: .atomic)
                lock.lock(); bytes += Int64(out.count); done += 1; lock.unlock()
                return
            } catch {
                if Task.isCancelled || (error as? CancellationError) != nil { throw error }
                attempt += 1
                if attempt >= 4 { throw error }
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
            }
        }
    }
}
