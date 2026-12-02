import SwiftUI
import QuickLook

struct ManagerView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var downloads: DownloadManager

    var body: some View {
        GeometryReader { geo in
            let guardW = DuoLayout.guardWidth(size: geo.size, settings: app.managerTab == 2)
            let insets = Presenter.windowInsets()
            ZStack {
                Theme.bg
                Group {
                    switch app.managerTab {
                    case 2: SettingsView()
                    case 3: VideosView()
                    default: DownloadsView()
                    }
                }
                .padding(.top, insets.top)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                VStack {
                    Spacer()
                    HStack {
                        Spacer(minLength: 0)
                        navPill
                    }
                }
                .padding(.trailing, 12)
                .padding(.bottom, 14 + insets.bottom)

                if let toast = app.toast {
                    VStack {
                        ToastView(toast: toast).padding(.leading, 14).padding(.trailing, 14 + guardW)
                        Spacer()
                    }
                    .padding(.top, insets.top + 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .environment(\.cameraGuard, guardW)
            .environment(\.bottomInset, insets.bottom)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        .ignoresSafeArea(.all, edges: .all)
        .background(Theme.bg.ignoresSafeArea())
        .statusBarHidden(app.managerTab != 2)
        .tint(Theme.blue)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: app.toast?.id)
    }

    private var active: Int { downloads.items.filter { $0.isActive || $0.state == .queued }.count }

    /// The same floating Liquid Glass pill as the browser, so the whole app moves the same way.
    private var navPill: some View {
        VStack(spacing: 0) {
            tabButton("arrow.down.circle.fill", tag: 0)
                .overlay(alignment: .topTrailing) {
                    if active > 0 {
                        Text("\(active)").font(.system(size: 10, weight: .heavy)).foregroundStyle(.black)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Theme.blue, in: Capsule())
                            .offset(x: -4, y: 4)
                    }
                }
            tabButton("play.rectangle.fill", tag: 3)
        }
        .padding(.vertical, 6)
        .modifier(GlassPill())
    }

    private func tabButton(_ icon: String, tag: Int) -> some View {
        Button { app.managerTab = tag } label: {
            Image(systemName: icon).font(.system(size: 22, weight: .semibold))
                .foregroundStyle(app.managerTab == tag ? Theme.blue : .white)
                .frame(width: 54, height: 54)
                .background { if app.managerTab == tag { Circle().fill(Theme.blue.opacity(0.22)).padding(3) } }
                .contentShape(Rectangle())
        }
    }
}

// MARK: - Downloads

enum DownloadFilter: String, CaseIterable, Identifiable {
    case all = "All", active = "Active", video = "Video", audio = "Audio", images = "Images", docs = "Documents", archives = "Archives", other = "Other"
    var id: String { rawValue }

    func matches(_ item: DownloadItem) -> Bool {
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch self {
        case .all: return true
        case .active: return item.state != .done
        case .video: return Media.video.contains(ext)
        case .audio: return Media.audio.contains(ext)
        case .images: return ["jpg", "jpeg", "png", "gif", "heic", "webp", "bmp", "tiff", "svg"].contains(ext)
        case .docs: return ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "epub", "csv", "pages", "numbers", "key", "cbz", "cbr"].contains(ext)
        case .archives: return ["zip", "rar", "7z", "tar", "gz", "bz2", "xz", "dmg", "iso", "ipa", "apk", "pkg"].contains(ext)
        case .other:
            return !DownloadFilter.allCases.filter { ![.all, .active, .other].contains($0) }.contains { $0.matches(item) }
        }
    }
}

struct DownloadsView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var dm: DownloadManager
    @State private var showAdd = false
    @State private var addText = ""
    @State private var preview: URL?
    @State private var share: ShareItem?
    @State private var filter: DownloadFilter = .all
    @State private var query = ""
    @State private var searching = false

    private var shown: [DownloadItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return dm.items.filter { filter.matches($0) && (q.isEmpty || $0.name.lowercased().contains(q)) }
    }

    private func open(_ item: DownloadItem) {
        if item.state == .done, let u = item.fileURL, FileManager.default.fileExists(atPath: u.path) { app.openFile(u) { preview = $0 } }
    }

    var body: some View {
        VStack(spacing: 0) {
            TopZone {
            ScreenHeader(title: "Downloads", onBack: { app.showManager = false }) {
                GlassIconButton("magnifyingglass") { searching.toggle(); if !searching { query = "" } }
                Menu {
                    Button { addText = ""; showAdd = true } label: { Label("Add Link…", systemImage: "link.badge.plus") }
                    Button { app.downloadClipboard() } label: { Label("Paste & Download", systemImage: "doc.on.clipboard") }
                    Button { Paths.showInFiles() } label: { Label("Show in Files App", systemImage: "folder") }
                    Divider()
                    Button { dm.pauseAll() } label: { Label("Pause All", systemImage: "pause.fill") }
                    Button { dm.resumeAll() } label: { Label("Resume All", systemImage: "play.fill") }
                    Button { dm.clearFinished() } label: { Label("Clear Finished", systemImage: "checkmark.circle") }
                } label: { GlassIcon(name: "plus") }
            }
            if searching { GlassSearchField(text: $query, prompt: "Search downloads").coverDrop() }
            SpeedCard().padding(.horizontal, 14).padding(.bottom, 8).coverDrop()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(DownloadFilter.allCases) { f in
                            Button { filter = f } label: {
                                Text(f.rawValue).font(.footnote.weight(.semibold))
                                    .foregroundStyle(filter == f ? Color.black : Color.white)
                                    .padding(.horizontal, 14).padding(.vertical, 7)
                                    .background(filter == f ? Theme.blue : Theme.card2, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
            List {
                if shown.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "arrow.down.to.line.circle").font(.system(size: 46)).foregroundStyle(Theme.secondary)
                        Text(dm.items.isEmpty ? "Nothing downloading" : "Nothing here").font(.headline).foregroundStyle(.white)
                        if dm.items.isEmpty {
                            Text("Open a download link in the browser, paste a link with the + button, or send one from Safari. See Settings for the one-tap Safari button.")
                                .font(.footnote).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 30).padding(.horizontal, 24)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                ForEach(shown) { item in
                    DownloadRow(item: item, onOpen: { open(item) },
                                onShare: { if let u = item.fileURL { share = ShareItem(items: [u]) } })
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 5, leading: 14, bottom: 5, trailing: 14))
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            switch item.state {
                            case .done:
                                Button { open(item) } label: { Label("Open", systemImage: "play.fill") }.tint(Theme.blue)
                            case .paused:
                                Button { dm.resume(item.id) } label: { Label("Resume", systemImage: "play.fill") }.tint(Theme.green)
                            case .failed:
                                Button { item.chunks == nil ? dm.retry(item.id) : dm.resume(item.id) } label: { Label("Retry", systemImage: "arrow.clockwise") }.tint(Theme.green)
                            default:
                                Button { dm.pause(item.id) } label: { Label("Pause", systemImage: "pause.fill") }.tint(Theme.bolt)
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) { dm.remove(item.id, deleteFile: item.state == .done) } label: {
                                Label(item.state == .done ? "Delete" : "Cancel", systemImage: "trash")
                            }
                            .tint(Theme.red)
                            if item.state == .done {
                                Button { dm.remove(item.id) } label: { Label("Remove", systemImage: "xmark.circle") }.tint(.gray)
                                Button { if let u = item.fileURL { share = ShareItem(items: [u]) } } label: { Label("Share", systemImage: "square.and.arrow.up") }.tint(Theme.blue)
                            }
                        }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .contentMargins(.bottom, 300, for: .scrollContent)
        }
        .background(Theme.bg)
        .alert("Add a link", isPresented: $showAdd) {
            TextField("https://…", text: $addText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Download") {
                let t = addText.trimmingCharacters(in: .whitespacesAndNewlines)
                if let u = URL(string: t), dm.add(url: u) != nil { } else { app.show("That isn't a web link.") }
            }
            Button("Cancel", role: .cancel) {}
        }
        .quickLookPreview($preview)
        .sheet(item: $share) { item in ShareSheet(items: item.items) }
    }
}

struct SpeedCard: View {
    @Environment(\.cameraGuard) private var cameraGuard
    @EnvironmentObject var dm: DownloadManager

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: "bolt.fill").foregroundStyle(Theme.bolt)
                Text(dm.totalSpeed > 0 ? Fmt.speed(dm.totalSpeed) : "Idle")
                    .font(.system(size: 24, weight: .heavy, design: .rounded)).foregroundStyle(.white)
                    .contentTransition(.numericText())
                Spacer()
                let n = dm.items.filter { $0.isActive }.count
                Text(n == 0 ? "" : "\(n) active").font(.subheadline).foregroundStyle(Theme.secondary)
            }
            Sparkline(values: dm.speedHistory)
                .frame(height: 28)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .cameraNotch(cameraGuard > 0 && cameraGuard <= DuoLayout.cameraW, fill: Theme.card, stroke: Theme.stroke)
    }
}

struct Sparkline: View {
    let values: [Double]
    var body: some View {
        GeometryReader { g in
            let top = max(values.max() ?? 1, 1)
            let step = g.size.width / CGFloat(max(values.count - 1, 1))
            let pts: [CGPoint] = values.enumerated().map { i, v in
                CGPoint(x: CGFloat(i) * step, y: g.size.height - CGFloat(v / top) * g.size.height)
            }
            ZStack {
                Path { p in
                    guard let first = pts.first else { return }
                    p.move(to: CGPoint(x: first.x, y: g.size.height))
                    for pt in pts { p.addLine(to: pt) }
                    p.addLine(to: CGPoint(x: pts.last?.x ?? 0, y: g.size.height))
                    p.closeSubpath()
                }
                .fill(LinearGradient(colors: [Theme.blue.opacity(0.45), Theme.blue.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                Path { p in
                    guard let first = pts.first else { return }
                    p.move(to: first)
                    for pt in pts.dropFirst() { p.addLine(to: pt) }
                }
                .stroke(Theme.blue, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

struct DownloadRow: View {
    let item: DownloadItem
    let onOpen: () -> Void
    let onShare: () -> Void
    @EnvironmentObject var dm: DownloadManager
    @EnvironmentObject var app: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 22)).foregroundStyle(item.state == .failed ? Theme.red : Theme.blue)
                    .frame(width: 40, height: 40)
                    .background(Theme.card2, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(2)
                    Text(subtitle).font(.caption).foregroundStyle(item.state == .failed ? Theme.red : Theme.secondary).lineLimit(2)
                }
                Spacer(minLength: 6)
                controls
            }
            if item.state != .done {
                ProgressView(value: item.progress)
                    .tint(item.state == .failed ? Theme.red : (item.turbo ? Theme.bolt : Theme.blue))
            }
        }
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.stroke))
        .contentShape(Rectangle())
        .onTapGesture { if item.state == .done { onOpen() } }
        .contextMenu {
            if item.state == .done {
                Button { onOpen() } label: { Label("Open", systemImage: "eye") }
                Button { onShare() } label: { Label("Share", systemImage: "square.and.arrow.up") }
                Button { Paths.showInFiles() } label: { Label("Show in Files", systemImage: "folder") }
            }
            Button {
                UIPasteboard.general.string = item.url
                app.noteOwnCopy()
                app.show("Link copied")
            } label: { Label("Copy Link", systemImage: "link") }
            Button(role: .destructive) { dm.remove(item.id) } label: { Label(item.state == .done ? "Remove from List" : "Cancel & Remove", systemImage: "xmark.circle") }
            if item.state == .done {
                Button(role: .destructive) { dm.remove(item.id, deleteFile: true) } label: { Label("Delete File", systemImage: "trash") }
            }
        }
    }

    private var icon: String {
        switch item.state {
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .paused: return "pause.circle.fill"
        default: return "arrow.down.circle.fill"
        }
    }

    private var subtitle: String {
        switch item.state {
        case .done: return Fmt.bytes(item.total)
        case .queued: return "Waiting for a free slot…"
        case .starting: return "Connecting…"
        case .paused, .failed:
            let base = item.total > 0 ? "\(Fmt.bytes(item.received)) of \(Fmt.bytes(item.total))" : Fmt.bytes(item.received)
            return item.message.isEmpty ? base : "\(base) · \(item.message)"
        case .downloading:
            var parts: [String] = []
            parts.append(item.total > 0 ? "\(Fmt.bytes(item.received)) of \(Fmt.bytes(item.total))" : Fmt.bytes(item.received))
            if item.speed > 0 { parts.append(Fmt.speed(item.speed)) }
            if item.total > 0, item.speed > 0 { parts.append(Fmt.eta(Double(item.total - item.received) / item.speed)) }
            if item.hls { parts.append("stream") } else if item.turbo { parts.append("turbo") }
            return parts.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    @ViewBuilder
    private var controls: some View {
        switch item.state {
        case .downloading, .starting, .queued:
            Button { dm.pause(item.id) } label: { roundIcon("pause.fill") }.buttonStyle(.plain)
        case .paused:
            Button { dm.resume(item.id) } label: { roundIcon("play.fill") }.buttonStyle(.plain)
        case .failed:
            Button { item.chunks == nil ? dm.retry(item.id) : dm.resume(item.id) } label: { roundIcon("arrow.clockwise") }.buttonStyle(.plain)
        case .done:
            Button { onShare() } label: { roundIcon("square.and.arrow.up") }.buttonStyle(.plain)
        }
    }

    private func roundIcon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
            .frame(width: 36, height: 36).background(Theme.card2, in: Circle())
    }
}

// MARK: - Files

struct FilesView: View {
    @State private var path: [URL] = []
    var body: some View {
        NavigationStack(path: $path) {
            FolderView(folder: Paths.downloads, title: "Downloads")
                .navigationDestination(for: URL.self) { url in
                    FolderView(folder: url, title: url.lastPathComponent)
                }
        }
    }
}

struct FolderView: View {
    let folder: URL
    let title: String
    @EnvironmentObject var app: AppState
    @EnvironmentObject var dm: DownloadManager
    @State private var entries: [URL] = []
    @State private var preview: URL?
    @State private var share: ShareItem?
    @State private var renaming: URL?
    @State private var renameText = ""
    @State private var newFolder = false
    @State private var folderName = ""

    @Environment(\.dismiss) private var dismiss
    private var backAction: (() -> Void)? {
        folder == Paths.downloads ? nil : { dismiss() }
    }

    var body: some View {
        VStack(spacing: 0) {
        ScreenHeader(title: title, onBack: backAction) {
            Menu {
                Button { Paths.showInFiles() } label: { Label("Open in Files App", systemImage: "folder.badge.gearshape") }
                Button {
                    FilePicker.present { urls in
                        for u in urls {
                            let dest = Paths.unique(in: folder, name: u.lastPathComponent)
                            try? FileManager.default.copyItem(at: u, to: dest)
                        }
                        reload()
                    }
                } label: { Label("Import from Files…", systemImage: "square.and.arrow.down") }
                Button { folderName = ""; newFolder = true } label: { Label("New Folder", systemImage: "folder.badge.plus") }
            } label: { GlassIcon(name: "ellipsis") }
        }
        List {
            if entries.isEmpty {
                Text("This folder is empty.").foregroundStyle(Theme.secondary).listRowBackground(Color.clear)
            }
            ForEach(entries, id: \.self) { url in
                row(url).listRowBackground(Theme.card)
            }
            .onDelete { offsets in
                for i in offsets { try? FileManager.default.removeItem(at: entries[i]) }
                reload()
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.bottom, 300, for: .scrollContent)
        }
        .background(Theme.bg.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { reload() }
        .onChange(of: dm.items.filter { $0.state == .done }.count) { _, _ in reload() }
        .quickLookPreview($preview)
        .sheet(item: $share) { item in ShareSheet(items: item.items) }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let from = renaming {
                    let to = from.deletingLastPathComponent().appendingPathComponent(Paths.sanitize(renameText))
                    try? FileManager.default.moveItem(at: from, to: to)
                    reload()
                }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .alert("New Folder", isPresented: $newFolder) {
            TextField("Name", text: $folderName)
            Button("Create") {
                let n = Paths.sanitize(folderName)
                try? FileManager.default.createDirectory(at: folder.appendingPathComponent(n), withIntermediateDirectories: true)
                reload()
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder
    private func row(_ url: URL) -> some View {
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        if isDir {
            NavigationLink(value: url) {
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill").foregroundStyle(Theme.blue).font(.title3).frame(width: 30)
                    Text(url.lastPathComponent).foregroundStyle(.white)
                }
            }
            .contextMenu { menu(url) }
        } else {
            Button { app.openFile(url) { preview = $0 } } label: {
                HStack(spacing: 12) {
                    Image(systemName: symbol(for: url)).foregroundStyle(Theme.bolt).font(.title3).frame(width: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent).foregroundStyle(.white).lineLimit(2)
                        Text(Fmt.bytes(size(url))).font(.caption).foregroundStyle(Theme.secondary)
                    }
                }
            }
            .contextMenu { menu(url) }
        }
    }

    @ViewBuilder
    private func menu(_ url: URL) -> some View {
        Button { share = ShareItem(items: [url]) } label: { Label("Share", systemImage: "square.and.arrow.up") }
        Button { renameText = url.lastPathComponent; renaming = url } label: { Label("Rename", systemImage: "pencil") }
        Button(role: .destructive) { try? FileManager.default.removeItem(at: url); reload() } label: { Label("Delete", systemImage: "trash") }
    }

    private func size(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }

    private func symbol(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "zip", "rar", "7z", "tar", "gz", "cbz", "cbr", "cb7": return "doc.zipper"
        case "mp4", "mov", "mkv", "m4v", "avi", "webm": return "film"
        case "mp3", "m4a", "flac", "wav", "aac": return "music.note"
        case "jpg", "jpeg", "png", "gif", "heic", "webp": return "photo"
        case "pdf", "epub", "doc", "docx", "txt": return "doc.text"
        case "ipa", "dmg", "pkg", "apk", "exe": return "shippingbox"
        default: return "doc"
        }
    }

    private func reload() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])) ?? []
        entries = urls.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return da > db
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject private var log = VideoLog.shared
    @EnvironmentObject var app: AppState
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var store: BrowserStore
    @EnvironmentObject var dm: DownloadManager
    @State private var home = ""
    @State private var copied = false
    @State private var confirmClear = false

    var body: some View {
        VStack(spacing: 0) {
            TopZone {
                ScreenHeader(title: "Settings", onBack: { app.showManager = false }) { EmptyView() }
                HStack(spacing: 12) {
                    Image(systemName: "bolt.fill").font(.system(size: 22, weight: .bold)).foregroundStyle(.black)
                        .frame(width: 46, height: 46)
                        .background(Theme.blue, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("FlashDown").font(.headline).foregroundStyle(.white)
                        Text("Version 1.0 · browser and download manager").font(.caption).foregroundStyle(Theme.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14).padding(.vertical, 6)
            }
            Form {
                Section {
                    Stepper(value: $settings.maxConnections, in: 4...32) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Max connections per file")
                            Text("\(settings.maxConnections). FlashDown ramps up to this while the speed keeps rising.")
                                .font(.caption).foregroundStyle(Theme.secondary)
                        }
                    }
                    Stepper(value: $settings.maxActive, in: 1...6) {
                        Text("Downloads at once: \(settings.maxActive)")
                    }
                    Toggle("Keep downloading in the background", isOn: $settings.keepAlive)
                    Toggle("Keep the screen awake while downloading", isOn: $settings.keepAwake)
                    Toggle("Notify when a download finishes", isOn: $settings.notify)
                } header: { Text("Speed") } footer: {
                    Text("Background mode plays an inaudible sound while a download runs, so iOS doesn't pause the app.")
                }
                .listRowBackground(Theme.card)

                Section {
                    Button { copyBookmarklet() } label: {
                        Label(copied ? "Copied! Now follow the steps below" : "Copy the Safari button", systemImage: "safari")
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        step(1, "Tap Copy the Safari button above.")
                        step(2, "In Safari, bookmark any page, then open Bookmarks and tap Edit.")
                        step(3, "Tap that bookmark, name it \"FlashDown\", and paste into the address field. Save.")
                        step(4, "On a slow download page, tap Bookmarks › FlashDown. The page's link jumps straight into FlashDown.")
                    }
                    .padding(.vertical, 4)
                    Text("Even simpler: long-press any download link in Safari, tap Copy Link, then open FlashDown. A banner offers to download it right away.")
                        .font(.footnote).foregroundStyle(Theme.secondary)
                } header: { Text("Send downloads from Safari") }
                .listRowBackground(Theme.card)

                Section {
                    if log.lines.isEmpty {
                        Text("Nothing yet. Play a video in the browser, then come back here.").font(.footnote).foregroundStyle(Theme.secondary)
                    } else {
                        Text(log.lines.suffix(24).joined(separator: "\n"))
                            .font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.secondary).textSelection(.enabled)
                        Button("Copy log") { UIPasteboard.general.string = log.lines.joined(separator: "\n") }
                        Button("Clear", role: .destructive) { log.lines = [] }
                    }
                } header: { Text("Video diagnostics") } footer: { Text("What FlashDown saw when you pressed play. Send a screenshot of this if a video doesn't open the player.") }
                .listRowBackground(Theme.card)

                Section {
                    HStack {
                        TextField("Home page", text: $home)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .onSubmit { saveHome() }
                        Button("Set") { saveHome() }
                    }
                    Toggle("Hide the bars while scrolling", isOn: $settings.autoHideBars)
                    Toggle("Page fills the whole screen", isOn: $settings.fillStrip)
                    Picker("Search engine", selection: $settings.engine) {
                        ForEach(SearchEngine.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Text("Scroll down and the bars tuck away; scroll up, tap the small pill, or reach the top to bring them back. If the page's right edge hides behind the iPhone Duo's status area, turn off \"Page fills the whole screen\". Blocked \(store.blockedTotal) pop-ups and redirects so far.")
                        .font(.footnote).foregroundStyle(Theme.secondary)
                } header: { Text("Browser") }
                .listRowBackground(Theme.card)

                Section {
                    Button { Paths.showInFiles() } label: { Label("Open FlashDown's folder in Files", systemImage: "folder") }
                    Button(role: .destructive) { confirmClear = true } label: { Label("Clear browsing data", systemImage: "trash") }
                } header: { Text("Storage") } footer: {
                    Text("Finished downloads live in Files › On My iPhone › FlashDown › Downloads.")
                }
                .listRowBackground(Theme.card)

            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .contentMargins(.bottom, 300, for: .scrollContent)
            .onAppear { home = settings.homeURL }
            .onChange(of: settings.keepAlive) { _, _ in dm.settingsChanged() }
            .onChange(of: settings.keepAwake) { _, _ in dm.settingsChanged() }
            .confirmationDialog("Clear cookies, caches and history?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear", role: .destructive) { store.clearBrowsingData(); app.show("Browsing data cleared") }
            }
        }
    }

    private func saveHome() {
        let t = home.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.homeURL = t.isEmpty ? "https://www.google.com" : (t.contains("://") ? t : "https://" + t)
        home = settings.homeURL
        app.show("Home page saved")
    }

    private func copyBookmarklet() {
        UIPasteboard.general.string = AppState.bookmarklet
        app.noteOwnCopy()
        copied = true
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)").font(.caption.weight(.heavy)).foregroundStyle(.black)
                .frame(width: 20, height: 20).background(Theme.bolt, in: Circle())
            Text(text).font(.footnote).foregroundStyle(.white)
        }
    }
}
