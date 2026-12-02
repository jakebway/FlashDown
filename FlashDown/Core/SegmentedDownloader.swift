import Foundation
import Darwin

struct Chunk: Codable, Equatable {
    var start: Int64
    var end: Int64
    var done: Int64 = 0
    var length: Int64 { return end - start + 1 }
}

/// The turbo engine. One file is cut into many small pieces and pulled over many separate connections at once
/// (each on its own URLSession, so they are real separate TCP connections even on HTTP/2). Tricks used:
///  - starts with several connections and keeps adding more while the total speed keeps climbing, backs off the
///    moment the server pushes back;
///  - small pieces, so the last ones finish together and there is no slow tail;
///  - a connection that crawls for a few seconds is dropped and its piece restarts on a fresh one;
///  - bytes go straight to disk with pwrite() from every connection at once (no shared lock while writing);
///  - the piece map can be saved, so a download resumes exactly where it stopped, even after a relaunch.
final class SegmentedDownloader {
    struct RangeUnsupported: Error {}

    private let url: URL
    private let headers: [String: String]
    private let total: Int64
    private let partial: URL
    private let startConnections: Int

    private let lock = NSLock()
    private var chunks: [Chunk] = []
    private var tries: [Int] = []
    private var queue: [Int] = []
    /// Pieces a connection is working on right now, so an idle connection can take over the back half of the slowest one.
    private var inflight: Set<Int> = []
    private var finishedChunks = 0
    private var received: Int64 = 0
    private var fd: Int32 = -1
    private var workers: [Worker] = []
    private var ended = false
    private var lastReport = Date.distantPast
    private var active = 0
    private var scaler: DispatchSourceTimer?
    private var scaleBytes: Int64 = 0
    private var scaleSpeed: Double = 0
    private var ceiling: Int

    var onProgress: ((Int64) -> Void)?
    /// Called once. nil error means the file is complete. The chunk map lets a failed download resume later.
    var onFinish: ((Error?, [Chunk]) -> Void)?

    init(url: URL, headers: [String: String], total: Int64, partial: URL, connections: Int, ceiling: Int, resume: [Chunk]?) {
        self.url = url
        self.headers = headers
        self.total = total
        self.partial = partial
        self.startConnections = max(1, connections)
        self.ceiling = max(connections, ceiling)
        if let resume = resume {
            chunks = resume
        } else {
            // Bigger pieces for bigger files (fewer requests), but never so big that the tail gets long.
            let size = max(Int64(1_000_000), min(Int64(4_000_000), total / Int64(max(8, connections * 3))))
            var offset: Int64 = 0
            while offset < total {
                let end = min(offset + size - 1, total - 1)
                chunks.append(Chunk(start: offset, end: end))
                offset = end + 1
            }
        }
        tries = Array(repeating: 0, count: chunks.count)
        for (i, c) in chunks.enumerated() {
            if c.done >= c.length { finishedChunks += 1 } else { queue.append(i) }
            received += min(c.done, c.length)
        }
    }

    func snapshot() -> [Chunk] {
        lock.lock(); defer { lock.unlock() }
        return chunks
    }

    func start() {
        try? FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existed = FileManager.default.fileExists(atPath: partial.path)
        fd = open(partial.path, O_WRONLY | O_CREAT, 0o644)
        if fd < 0 { finish(URLError(.cannotCreateFile)); return }
        if !existed { ftruncate(fd, off_t(total)) }
        if queue.isEmpty { finish(nil); return }
        for _ in 0..<min(startConnections, queue.count) { addWorker() }
        startScaling()
    }

    private func addWorker() {
        let w = Worker(owner: self)
        lock.lock()
        workers.append(w)
        active += 1
        lock.unlock()
        w.next()
    }

    /// Every few seconds: if the last batch of new connections raised the total speed, add more (up to a limit).
    private func startScaling() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 3, repeating: 3)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let done = self.ended || self.queue.isEmpty
            let now = self.received
            let current = self.active
            let cap = self.ceiling
            self.lock.unlock()
            if done { self.scaler?.cancel(); self.scaler = nil; return }
            let speed = Double(now - self.scaleBytes) / 3
            self.scaleBytes = now
            let gained = self.scaleSpeed == 0 || speed > self.scaleSpeed * 1.15
            self.scaleSpeed = speed
            if gained && current < cap {
                for _ in 0..<min(4, cap - current) { self.addWorker() }
            } else if !gained {
                self.scaler?.cancel(); self.scaler = nil     // more connections stopped helping
            }
        }
        scaler = timer
        timer.resume()
    }

    /// Stops without deleting anything, so it can be resumed later from the chunk map.
    func pause() -> [Chunk] {
        lock.lock()
        let wasEnded = ended
        ended = true
        let map = chunks
        lock.unlock()
        if wasEnded { return map }
        scaler?.cancel(); scaler = nil
        workers.forEach { $0.stop() }
        closeFile()
        return map
    }

    /// Stops and throws the partial file away.
    func cancel() {
        _ = pause()
        try? FileManager.default.removeItem(at: partial)
    }

    private func closeFile() {
        lock.lock()
        let f = fd
        fd = -1
        lock.unlock()
        if f >= 0 { close(f) }
    }

    // MARK: Shared state

    fileprivate func take() -> Int? {
        lock.lock(); defer { lock.unlock() }
        if ended { return nil }
        if !queue.isEmpty {
            let i = queue.removeFirst()
            inflight.insert(i)
            return i
        }
        // Endgame: nothing is waiting, but some piece is still being pulled slowly. Split the one with the most left
        // and take its back half, so every connection finishes at the same moment (no slow tail).
        var best = -1
        var most: Int64 = 0
        for i in inflight {
            let left = chunks[i].length - chunks[i].done
            if left > most { most = left; best = i }
        }
        guard best >= 0, most >= 400_000 else { return nil }
        let mid = chunks[best].start + chunks[best].done + (most / 2)
        let stolen = Chunk(start: mid, end: chunks[best].end)
        chunks[best].end = mid - 1
        chunks.append(stolen)
        tries.append(0)
        inflight.insert(chunks.count - 1)
        return chunks.count - 1
    }

    fileprivate func request(for index: Int) -> URLRequest {
        lock.lock()
        let c = chunks[index]
        lock.unlock()
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 30
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=\(c.start + c.done)-\(c.end)", forHTTPHeaderField: "Range")
        return req
    }

    private func writeAll(_ data: Data, at offset: Int64, fd: Int32) -> Bool {
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard var base = raw.baseAddress else { return true }
            var remaining = raw.count
            var off = off_t(offset)
            while remaining > 0 {
                let n = pwrite(fd, base, remaining, off)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                remaining -= n
                base += n
                off += off_t(n)
            }
            return true
        }
    }

    /// Returns false when this connection should stop: its piece is complete (or was shortened by a helper).
    @discardableResult
    fileprivate func write(_ data: Data, chunk index: Int) -> Bool {
        lock.lock()
        if ended || fd < 0 { lock.unlock(); return false }
        let allowed = chunks[index].length - chunks[index].done
        if allowed <= 0 { lock.unlock(); return false }
        let data = Int64(data.count) > allowed ? data.prefix(Int(allowed)) : data
        let at = chunks[index].start + chunks[index].done
        let f = fd
        lock.unlock()
        // A piece belongs to one connection at a time (its end can only shrink), so writing outside the lock is safe.
        if !writeAll(data, at: at, fd: f) {
            finish(URLError(.cannotWriteToFile))
            return false
        }
        lock.lock()
        chunks[index].done += Int64(data.count)
        tries[index] = 0
        received += Int64(data.count)
        let now = Date()
        let report = now.timeIntervalSince(lastReport) > 0.25
        if report { lastReport = now }
        let bytes = received
        let more = chunks[index].done < chunks[index].length
        lock.unlock()
        if report { onProgress?(bytes) }
        return more
    }

    /// A connection ended. Returns true if it should carry on with the next piece.
    fileprivate func chunkEnded(_ index: Int, error: Error?) -> Bool {
        lock.lock()
        if ended { lock.unlock(); return false }
        inflight.remove(index)
        if chunks[index].done >= chunks[index].length {
            finishedChunks += 1
            let all = finishedChunks == chunks.count
            lock.unlock()
            if all { finish(nil) }
            return !all
        }
        // A connection beyond the first few that gets refused is retired: the site has had enough of us.
        if active > 4, error != nil {
            active -= 1
            ceiling = max(4, active)
            queue.insert(index, at: 0)
            scaler?.cancel(); scaler = nil
            lock.unlock()
            return false
        }
        tries[index] += 1
        let t = tries[index]
        if t <= 8 { queue.insert(index, at: 0) }
        lock.unlock()
        if t > 8 {
            finish(error ?? URLError(.networkConnectionLost))
            return false
        }
        return true
    }

    fileprivate func finish(_ error: Error?) {
        lock.lock()
        if ended { lock.unlock(); return }
        ended = true
        let map = chunks
        lock.unlock()
        scaler?.cancel(); scaler = nil
        workers.forEach { $0.stop() }
        closeFile()
        if error == nil { onProgress?(total) }
        onFinish?(error, map)
    }

    // MARK: One connection

    private final class Worker: NSObject, URLSessionDataDelegate {
        private weak var owner: SegmentedDownloader?
        private var session: URLSession!
        private var chunk = -1
        private var stopped = false
        private var task: URLSessionDataTask?
        private var got: Int64 = 0
        private var lastGot: Int64 = 0
        private var slowTicks = 0
        /// Set when this piece is complete (or was shortened by a helper) and we cut the connection ourselves.
        private var finishedByUs = false
        private var stalls: [Int: Int] = [:]
        private var watchdog: DispatchSourceTimer?

        init(owner: SegmentedDownloader) {
            self.owner = owner
            super.init()
            let cfg = URLSessionConfiguration.default
            cfg.httpMaximumConnectionsPerHost = 1
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            cfg.urlCache = nil
            cfg.allowsExpensiveNetworkAccess = true
            cfg.allowsConstrainedNetworkAccess = true
            cfg.timeoutIntervalForRequest = 30
            session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
            let t = DispatchSource.makeTimerSource(queue: .global())
            t.schedule(deadline: .now() + 2, repeating: 2)
            t.setEventHandler { [weak self] in self?.checkSpeed() }
            t.resume()
            watchdog = t
        }

        private func checkSpeed() {
            guard !stopped, let task = task, chunk >= 0 else { return }
            let rate = got - lastGot
            lastGot = got
            if rate < 40_000 { slowTicks += 1 } else { slowTicks = 0 }
            if slowTicks >= 2, (stalls[chunk] ?? 0) < 4 {
                slowTicks = 0
                stalls[chunk, default: 0] += 1
                task.cancel()                      // the piece restarts on a fresh connection
            }
        }

        func next() {
            guard !stopped, let owner = owner, let index = owner.take() else {
                watchdog?.cancel()
                session.finishTasksAndInvalidate()
                return
            }
            chunk = index
            finishedByUs = false
            slowTicks = 0
            lastGot = got
            let t = session.dataTask(with: owner.request(for: index))
            task = t
            t.resume()
        }

        func stop() {
            stopped = true
            watchdog?.cancel()
            session.invalidateAndCancel()
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if (response as? HTTPURLResponse)?.statusCode == 206 {
                completionHandler(.allow)
            } else {
                completionHandler(.cancel)
                owner?.finish(RangeUnsupported())
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            got += Int64(data.count)
            if owner?.write(data, chunk: chunk) == false { finishedByUs = true; dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard !stopped, let owner = owner else { return }
            let error = finishedByUs ? nil : error
            if owner.chunkEnded(chunk, error: error) {
                if error != nil {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.next() }
                } else {
                    next()
                }
            }
        }
    }
}

/// The fallback for servers that can't send pieces: one ordinary connection, written straight to disk.
final class SingleDownloader: NSObject, URLSessionDataDelegate {
    private let url: URL
    private let headers: [String: String]
    private let partial: URL
    private var session: URLSession!
    private var handle: FileHandle?
    private var received: Int64 = 0
    private var total: Int64 = 0
    private var finished = false
    private var lastReport = Date.distantPast

    var onProgress: ((Int64, Int64) -> Void)?
    var onFinish: ((Error?) -> Void)?

    init(url: URL, headers: [String: String], partial: URL) {
        self.url = url
        self.headers = headers
        self.partial = partial
    }

    func start() {
        try? FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        handle = try? FileHandle(forWritingTo: partial)
        let cfg = URLSessionConfiguration.default
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.allowsExpensiveNetworkAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        cfg.timeoutIntervalForRequest = 60
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: q)
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        session.dataTask(with: req).resume()
    }

    func cancel() {
        finished = true
        session?.invalidateAndCancel()
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: partial)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            completionHandler(.cancel)
            end(URLError(.badServerResponse))
            return
        }
        if response.expectedContentLength > 0 { total = response.expectedContentLength }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do { try handle?.write(contentsOf: data) } catch { end(error); return }
        received += Int64(data.count)
        let now = Date()
        if now.timeIntervalSince(lastReport) > 0.25 {
            lastReport = now
            onProgress?(received, total)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        end(error)
    }

    private func end(_ error: Error?) {
        if finished { return }
        finished = true
        try? handle?.close()
        handle = nil
        session.finishTasksAndInvalidate()
        if error == nil { onProgress?(received, received) }
        onFinish?(error)
    }
}
