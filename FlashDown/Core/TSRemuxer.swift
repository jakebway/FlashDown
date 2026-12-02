import Foundation

/// Converts an MPEG-TS file (H.264 video + AAC audio) into a playable MP4 without re-encoding.
enum TSRemuxer {
    struct Failure: Error, LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    static func remux(_ src: URL, to dst: URL) throws {
        let data = try Data(contentsOf: src, options: .alwaysMapped)
        try? FileManager.default.removeItem(at: dst)
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let handle = try FileHandle(forWritingTo: dst)
        defer { try? handle.close() }
        do {
            let job = Job(data: data, handle: handle)
            try job.run()
        } catch {
            try? FileManager.default.removeItem(at: dst)
            throw error
        }
    }

    // MARK: byte helpers

    private static func u32(_ v: UInt32) -> Data { Data([UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }
    private static func u32(_ v: Int) -> Data { u32(UInt32(truncatingIfNeeded: v)) }
    private static func u16(_ v: Int) -> Data { Data([UInt8(v >> 8 & 255), UInt8(v & 255)]) }
    private static func u64(_ v: UInt64) -> Data { u32(UInt32(v >> 32)) + u32(UInt32(v & 0xFFFF_FFFF)) }
    private static func zeros(_ n: Int) -> Data { Data(count: n) }
    private static func box(_ type: String, _ parts: Data...) -> Data {
        let body = parts.reduce(Data()) { $0 + $1 }
        return u32(body.count + 8) + Data(type.utf8) + body
    }
    private static func fbox(_ type: String, _ version: UInt8, _ flags: Int, _ parts: Data...) -> Data {
        let head = Data([version, UInt8(flags >> 16 & 255), UInt8(flags >> 8 & 255), UInt8(flags & 255)])
        let body = parts.reduce(head) { $0 + $1 }
        return u32(body.count + 8) + Data(type.utf8) + body
    }

    private static let aacRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    // MARK: SPS

    private struct Bits {
        let d: [UInt8]
        var p = 0
        init(_ d: [UInt8]) { self.d = d }
        mutating func u(_ n: Int) -> Int {
            var v = 0
            for _ in 0..<n {
                let i = p >> 3
                let byte = i < d.count ? Int(d[i]) : 0
                v = (v << 1) | ((byte >> (7 - (p & 7))) & 1)
                p += 1
            }
            return v
        }
        mutating func ue() -> Int {
            var z = 0
            while u(1) == 0 && z < 32 { z += 1 }
            return z == 0 ? 0 : (1 << z) - 1 + u(z)
        }
        mutating func se() -> Int {
            let k = ue()
            return k & 1 == 1 ? (k + 1) / 2 : -(k / 2)
        }
    }

    private static func spsSize(_ nal: [UInt8]) -> (Int, Int) {
        var rb = [UInt8]()
        var z = 0
        var i = 1
        while i < nal.count {
            let b = nal[i]
            if z >= 2 && b == 3 { z = 0; i += 1; continue }
            rb.append(b)
            z = b == 0 ? z + 1 : 0
            i += 1
        }
        var r = Bits(rb)
        let prof = r.u(8); _ = r.u(8); _ = r.u(8); _ = r.ue()
        var chroma = 1
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(prof) {
            chroma = r.ue()
            if chroma == 3 { _ = r.u(1) }
            _ = r.ue(); _ = r.ue(); _ = r.u(1)
            if r.u(1) == 1 {
                for k in 0..<(chroma != 3 ? 8 : 12) {
                    if r.u(1) == 1 {
                        var last = 8, next = 8
                        for _ in 0..<(k < 6 ? 16 : 64) {
                            if next != 0 { next = (last + r.se() + 256) % 256 }
                            last = next == 0 ? last : next
                        }
                    }
                }
            }
        }
        _ = r.ue()
        let poc = r.ue()
        if poc == 0 { _ = r.ue() }
        else if poc == 1 {
            _ = r.u(1); _ = r.se(); _ = r.se()
            let n = r.ue()
            for _ in 0..<min(n, 255) { _ = r.se() }
        }
        _ = r.ue(); _ = r.u(1)
        let wm = r.ue(), hm = r.ue(), fmo = r.u(1)
        if fmo == 0 { _ = r.u(1) }
        _ = r.u(1)
        var cl = 0, cr = 0, ct = 0, cb = 0
        if r.u(1) == 1 { cl = r.ue(); cr = r.ue(); ct = r.ue(); cb = r.ue() }
        let w = (wm + 1) * 16
        let h = (2 - fmo) * (hm + 1) * 16
        let cux = (chroma == 0 || chroma == 3) ? 1 : 2
        let cuy = (2 - fmo) * (chroma == 1 ? 2 : 1)
        return (max(16, w - (cl + cr) * cux), max(16, h - (ct + cb) * cuy))
    }

    // MARK: job

    private final class Job {
        struct VSample { var off: UInt64; var size: Int; var dts: Int64; var pts: Int64; var key: Bool }

        let data: Data
        let handle: FileHandle
        var out = Data()
        var offset: UInt64 = 0
        var pmtPID = -1, vPID = -1, aPID = -1
        var pes = [Int: [UInt8]]()
        var V = [VSample]()
        var A = [(off: UInt64, size: Int)]()
        var sps = [[UInt8]](), pps = [[UInt8]]()
        var asc: [UInt8]?
        var aRate = 0, aChan = 0
        var aBuf = [UInt8]()
        var aFirst: Int64?
        var lastDTS: Int64?

        init(data: Data, handle: FileHandle) { self.data = data; self.handle = handle }

        func write(_ d: Data) throws {
            out.append(d)
            offset += UInt64(d.count)
            if out.count > 1 << 20 { try handle.write(contentsOf: out); out.removeAll(keepingCapacity: true) }
        }
        func flushOut() throws {
            if !out.isEmpty { try handle.write(contentsOf: out); out.removeAll(keepingCapacity: true) }
        }

        func run() throws {
            let n = data.count
            var pos = 0
            while pos + 376 < n && !(data[pos] == 0x47 && data[pos + 188] == 0x47 && data[pos + 376] == 0x47) { pos += 1 }
            guard pos + 376 < n else { throw Failure(text: "Not an MPEG-TS stream") }

            try write(TSRemuxer.box("ftyp", Data("isom".utf8), TSRemuxer.u32(512), Data("isomiso2avc1mp41".utf8)))
            let mdatPos = offset
            try write(TSRemuxer.u32(1) + Data("mdat".utf8) + TSRemuxer.u64(0))

            while pos + 188 <= n {
                let base = pos
                pos += 188
                if data[base] != 0x47 { continue }
                let pid = (Int(data[base + 1] & 0x1F) << 8) | Int(data[base + 2])
                let pusi = data[base + 1] & 0x40 != 0
                let afc = Int(data[base + 3] >> 4) & 3
                var o = 4
                if afc & 2 != 0 { o = 5 + Int(data[base + 4]) }
                if afc & 1 == 0 || o >= 188 { continue }
                let pl = [UInt8](data[(base + o)..<(base + 188)])

                if pid == 0 && pmtPID < 0 && pusi {
                    parsePAT(pl)
                } else if pmtPID >= 0 && pid == pmtPID && pusi && vPID < 0 && aPID < 0 {
                    try parsePMT(pl)
                } else if pid == vPID || pid == aPID {
                    if pusi { try flush(pid); pes[pid] = pl } else { pes[pid, default: []].append(contentsOf: pl) }
                }
            }
            if vPID >= 0 { try flush(vPID) }
            if aPID >= 0 { try flush(aPID) }
            guard !V.isEmpty, !sps.isEmpty, !pps.isEmpty else { throw Failure(text: "No H.264 video found") }

            try flushOut()
            let end = offset
            try handle.seek(toOffset: mdatPos + 8)
            try handle.write(contentsOf: TSRemuxer.u64(end - mdatPos))
            try handle.seek(toOffset: end)
            try handle.write(contentsOf: moov())
        }

        func parsePAT(_ pl: [UInt8]) {
            guard pl.count > 12 else { return }
            let s = Array(pl[(1 + Int(pl[0]))...])
            guard s.count > 12 else { return }
            let sl = (Int(s[1] & 0xF) << 8) | Int(s[2])
            var j = 8
            while j + 4 <= min(s.count, 3 + sl - 4) {
                let pn = (Int(s[j]) << 8) | Int(s[j + 1])
                if pn != 0 { pmtPID = (Int(s[j + 2] & 0x1F) << 8) | Int(s[j + 3]); return }
                j += 4
            }
        }

        func parsePMT(_ pl: [UInt8]) throws {
            guard pl.count > 13 else { return }
            let s = Array(pl[(1 + Int(pl[0]))...])
            guard s.count > 12 else { return }
            let sl = (Int(s[1] & 0xF) << 8) | Int(s[2])
            let pil = (Int(s[10] & 0xF) << 8) | Int(s[11])
            var j = 12 + pil
            let end = min(s.count, 3 + sl - 4)
            while j + 5 <= end {
                let st = s[j]
                let ep = (Int(s[j + 1] & 0x1F) << 8) | Int(s[j + 2])
                let il = (Int(s[j + 3] & 0xF) << 8) | Int(s[j + 4])
                if st == 0x1B && vPID < 0 { vPID = ep }
                else if st == 0x24 && vPID < 0 { throw Failure(text: "HEVC video can't be converted") }
                else if st == 0x0F && aPID < 0 { aPID = ep }
                j += 5 + il
            }
            if vPID < 0 { throw Failure(text: "No H.264 video found") }
        }

        func flush(_ pid: Int) throws {
            guard let buf = pes[pid], buf.count >= 9, buf[0] == 0, buf[1] == 0, buf[2] == 1 else { pes[pid] = []; return }
            let flags = buf[7] >> 6
            let hl = Int(buf[8])
            func ts(_ o: Int) -> Int64 {
                guard o + 4 < buf.count else { return 0 }
                return (Int64((buf[o] >> 1) & 7) << 30) | (Int64(buf[o + 1]) << 22) | (Int64(buf[o + 2] >> 1) << 15) | (Int64(buf[o + 3]) << 7) | Int64(buf[o + 4] >> 1)
            }
            let pts: Int64? = flags & 2 != 0 ? ts(9) : nil
            let dts: Int64? = flags == 3 ? ts(14) : nil
            let start = 9 + hl
            pes[pid] = []
            guard start <= buf.count else { return }
            let payload = Array(buf[start...])
            if pid == vPID { try video(payload, pts, dts) } else { try audio(payload, pts) }
        }

        func video(_ payload: [UInt8], _ ptsIn: Int64?, _ dtsIn: Int64?) throws {
            guard let ptsIn = ptsIn else { return }
            let dtsRaw = dtsIn ?? ptsIn
            var d = dtsRaw
            if let last = lastDTS { while d < last - (1 << 32) { d += 1 << 33 } }
            var p = ptsIn + (d - dtsRaw)
            while p < d - (1 << 32) { p += 1 << 33 }
            lastDTS = d

            var starts = [Int]()
            var i = 0
            let c = payload.count
            while i + 3 <= c {
                if payload[i] == 0 && payload[i + 1] == 0 && payload[i + 2] == 1 { starts.append(i + 3); i += 3 } else { i += 1 }
            }
            var key = false
            var blob = Data()
            for (k, s) in starts.enumerated() {
                var e = k + 1 < starts.count ? starts[k + 1] - 3 : c
                while e > s && payload[e - 1] == 0 { e -= 1 }
                if e <= s { continue }
                let nal = Array(payload[s..<e])
                let t = nal[0] & 0x1F
                switch t {
                case 7: if !sps.contains(nal) && sps.count < 4 { sps.append(nal) }
                case 8: if !pps.contains(nal) && pps.count < 8 { pps.append(nal) }
                case 9: break
                default:
                    if t == 5 { key = true }
                    blob.append(TSRemuxer.u32(nal.count))
                    blob.append(contentsOf: nal)
                }
            }
            if blob.isEmpty { return }
            let off = offset
            try write(blob)
            V.append(VSample(off: off, size: blob.count, dts: d, pts: p, key: key))
        }

        func audio(_ payload: [UInt8], _ pts: Int64?) throws {
            aBuf.append(contentsOf: payload)
            var i = 0
            while i + 7 <= aBuf.count {
                if !(aBuf[i] == 0xFF && (aBuf[i + 1] & 0xF0) == 0xF0) { i += 1; continue }
                let prot = Int(aBuf[i + 1] & 1)
                let aot = Int((aBuf[i + 2] >> 6) & 3) + 1
                let sfi = Int((aBuf[i + 2] >> 2) & 15)
                let ch = (Int(aBuf[i + 2] & 1) << 2) | Int(aBuf[i + 3] >> 6)
                let fl = (Int(aBuf[i + 3] & 3) << 11) | (Int(aBuf[i + 4]) << 3) | Int(aBuf[i + 5] >> 5)
                let hdr = prot == 1 ? 7 : 9
                if fl < hdr || sfi >= TSRemuxer.aacRates.count { i += 1; continue }
                if i + fl > aBuf.count { break }
                if asc == nil {
                    asc = [UInt8((aot << 3) | (sfi >> 1)), UInt8(((sfi & 1) << 7) | (ch << 3))]
                    aRate = TSRemuxer.aacRates[sfi]
                    aChan = ch
                }
                if aFirst == nil, let pts = pts { aFirst = pts }
                let raw = Data(aBuf[(i + hdr)..<(i + fl)])
                let off = offset
                try write(raw)
                A.append((off: off, size: raw.count))
                i += fl
            }
            aBuf.removeSubrange(0..<min(i, aBuf.count))
        }

        // MARK: moov

        func rle(_ vals: [Int]) -> [(Int, Int)] {
            var e = [(Int, Int)]()
            for v in vals {
                if let l = e.last, l.1 == v { e[e.count - 1].0 += 1 } else { e.append((1, v)) }
            }
            return e
        }

        func moov() -> Data {
            typealias T = TSRemuxer
            let MS = 90000
            let v0 = V[0].dts
            var t0 = v0
            if let a = aFirst { t0 = min(t0, a) }
            var vdur = [Int]()
            for (i, s) in V.enumerated() {
                let d = i + 1 < V.count ? Int(V[i + 1].dts - s.dts) : (vdur.last ?? 3000)
                vdur.append(max(0, d))
            }
            let vmedia = vdur.reduce(0, +)
            let (w, h) = T.spsSize(sps[0])

            let matrix = [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000].reduce(Data()) { $0 + T.u32($1) }
            func edts(_ off: Int, _ dur: Int) -> Data {
                var ents = [Data]()
                if off > 0 { ents.append(T.u32(off) + T.u32(0xFFFF_FFFF) + T.u32(0x10000)) }
                ents.append(T.u32(dur) + T.u32(0) + T.u32(0x10000))
                return T.box("edts", T.fbox("elst", 0, 0, T.u32(ents.count), ents.reduce(Data()) { $0 + $1 }))
            }
            func hdlr(_ t: String, _ name: String) -> Data {
                T.fbox("hdlr", 0, 0, T.u32(0), Data(t.utf8), T.zeros(12), Data(name.utf8) + Data([0]))
            }
            let dinf = T.box("dinf", T.fbox("dref", 0, 0, T.u32(1), T.fbox("url ", 0, 1)))

            let st = rle(vdur)
            let ce = rle(V.map { max(0, Int($0.pts - $0.dts)) })
            let s0 = sps[0]
            var avccBody = Data([1, s0[1], s0[2], s0[3], 0xFF, UInt8(0xE0 | sps.count)])
            for x in sps { avccBody += T.u16(x.count) + Data(x) }
            avccBody += Data([UInt8(pps.count)])
            for x in pps { avccBody += T.u16(x.count) + Data(x) }
            let avcc = T.box("avcC", avccBody)
            let avc1 = T.box("avc1", T.zeros(6), T.u16(1), T.zeros(16), T.u16(w), T.u16(h), T.u32(0x480000), T.u32(0x480000), T.u32(0), T.u16(1), T.zeros(32), T.u16(0x18), T.u16(0xFFFF), avcc)
            var keys = V.enumerated().filter { $0.element.key }.map { $0.offset + 1 }
            if keys.isEmpty { keys = [1] }

            let stblV = T.box("stbl",
                T.fbox("stsd", 0, 0, T.u32(1), avc1),
                T.fbox("stts", 0, 0, T.u32(st.count), st.reduce(Data()) { $0 + T.u32($1.0) + T.u32($1.1) }),
                T.fbox("ctts", 0, 0, T.u32(ce.count), ce.reduce(Data()) { $0 + T.u32($1.0) + T.u32($1.1) }),
                T.fbox("stss", 0, 0, T.u32(keys.count), keys.reduce(Data()) { $0 + T.u32($1) }),
                T.fbox("stsc", 0, 0, T.u32(1), T.u32(1), T.u32(1), T.u32(1)),
                T.fbox("stsz", 0, 0, T.u32(0), T.u32(V.count), V.reduce(Data()) { $0 + T.u32($1.size) }),
                T.fbox("co64", 0, 0, T.u32(V.count), V.reduce(Data()) { $0 + T.u64($1.off) }))
            let voff = Int(v0 - t0)
            let vtrack = T.box("trak",
                T.fbox("tkhd", 0, 3, T.u32(0), T.u32(0), T.u32(1), T.u32(0), T.u32(voff + vmedia), T.zeros(8), T.u16(0), T.u16(0), T.u16(0), T.u16(0), matrix, T.u32(w << 16), T.u32(h << 16)),
                edts(voff, vmedia),
                T.box("mdia",
                    T.fbox("mdhd", 0, 0, T.u32(0), T.u32(0), T.u32(MS), T.u32(vmedia), T.u16(0x55C4), T.u16(0)),
                    hdlr("vide", "VideoHandler"),
                    T.box("minf", T.fbox("vmhd", 0, 1, T.u16(0), T.zeros(6)), dinf, stblV)))
            var traks = [vtrack]
            var total = voff + vmedia

            if let asc = asc, !A.isEmpty {
                let an = A.count
                let amedia = an * 1024
                let esds = T.fbox("esds", 0, 0, Data([3, 23, 0, 1, 0, 4, 15, 0x40, 0x15, 0, 0, 0]) + T.u32(0) + T.u32(0) + Data([5, 2]) + Data(asc) + Data([6, 1, 2]))
                let mp4a = T.box("mp4a", T.zeros(6), T.u16(1), T.zeros(8), T.u16(aChan), T.u16(16), T.u16(0), T.u16(0), T.u32(aRate << 16), esds)
                let stblA = T.box("stbl",
                    T.fbox("stsd", 0, 0, T.u32(1), mp4a),
                    T.fbox("stts", 0, 0, T.u32(1), T.u32(an), T.u32(1024)),
                    T.fbox("stsc", 0, 0, T.u32(1), T.u32(1), T.u32(1), T.u32(1)),
                    T.fbox("stsz", 0, 0, T.u32(0), T.u32(an), A.reduce(Data()) { $0 + T.u32($1.size) }),
                    T.fbox("co64", 0, 0, T.u32(an), A.reduce(Data()) { $0 + T.u64($1.off) }))
                let aoff = aFirst.map { Int($0 - t0) } ?? 0
                let amov = amedia * MS / max(aRate, 1)
                let atrack = T.box("trak",
                    T.fbox("tkhd", 0, 3, T.u32(0), T.u32(0), T.u32(2), T.u32(0), T.u32(aoff + amov), T.zeros(8), T.u16(0), T.u16(1), T.u16(0x100), T.u16(0), matrix, T.u32(0), T.u32(0)),
                    edts(aoff, amov),
                    T.box("mdia",
                        T.fbox("mdhd", 0, 0, T.u32(0), T.u32(0), T.u32(aRate), T.u32(amedia), T.u16(0x55C4), T.u16(0)),
                        hdlr("soun", "SoundHandler"),
                        T.box("minf", T.fbox("smhd", 0, 0, T.u16(0), T.u16(0)), dinf, stblA)))
                traks.append(atrack)
                total = max(total, aoff + amov)
            }
            let mvhd = T.fbox("mvhd", 0, 0, T.u32(0), T.u32(0), T.u32(MS), T.u32(total), T.u32(0x10000), T.u16(0x100), T.u16(0), T.zeros(8), matrix, T.zeros(24), T.u32(traks.count + 1))
            return T.box("moov", traks.reduce(mvhd) { $0 + $1 })
        }
    }
}
