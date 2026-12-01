import SwiftUI
import QuickLook

struct ManagerView: View {
    @Environment(\.cameraGuard) private var cameraGuard
    @EnvironmentObject var app: AppState
    @EnvironmentObject var downloads: DownloadManager

    var body: some View {
        TabView(selection: $app.managerTab) {
            DownloadsView()
                .tabItem { Label("Downloads", systemImage: "bolt.fill") }
                .badge(downloads.items.filter { $0.isActive || $0.state == .queued }.count)
                .tag(0)
            VideosView()
                .tabItem { Label("Videos", systemImage: "play.rectangle.fill") }
                .tag(3)
            FilesView()
                .tabItem { Label("Files", systemImage: "folder.fill") }
                .tag(1)
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                .tag(2)
        }
        .tint(Theme.blue)
        .background(Theme.bg.ignoresSafeArea())
        .fullScreenCover(item: $app.playing) { PlayerScreen(item: $0) }
        .ignoresSafeArea(.container, edges: .horizontal)
        .overlay(alignment: .top) {
            if let toast = app.toast {
                ToastView(toast: toast).padding(.leading, 14).padding(.trailing, 14 + cameraGuard).padding(.top, 54)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: app.toast?.id)
    }
}

// MARK: - Downloads

struct DownloadsView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var dm: DownloadManager
    @State private var showAdd = false
    @State private var addText = ""
    @State private var preview: URL?
    @State private var share: ShareItem?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    SpeedCard()
                    if dm.items.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "arrow.down.to.line.circle").font(.system(size: 46)).foregroundStyle(Theme.secondary)
                            Text("Nothing downloading").font(.headline).foregroundStyle(.white)
                            Text("Open a download link in the browser, paste a link with the + button, or send one from Safari. See Settings for the one-tap Safari button.")
                                .font(.footnote).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                        }
                        .padding(.top, 40).padding(.horizontal, 24)
                    }
                    ForEach(dm.items) { item in
                        DownloadRow(item: item, onOpen: { if let u = item.fileURL, FileManager.default.fileExists(atPath: u.path) { app.openFile(u) { preview = $0 } } },
                                    onShare: { if let u = item.fileURL { share = ShareItem(items: [u]) } })
                    }
                }
                .padding(14)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Downloads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { app.showManager = false } label: { Label("Browser", systemImage: "chevron.left") }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { addText = ""; showAdd = true } label: { Label("Add Link…", systemImage: "link.badge.plus") }
                        Button { app.downloadClipboard() } label: { Label("Paste & Download", systemImage: "doc.on.clipboard") }
                        Divider()
                        Button { dm.pauseAll() } label: { Label("Pause All", systemImage: "pause.fill") }
                        Button { dm.resumeAll() } label: { Label("Resume All", systemImage: "play.fill") }
                        Button { dm.clearFinished() } label: { Label("Clear Finished", systemImage: "checkmark.circle") }
                    } label: { Image(systemName: "plus.circle.fill").font(.title3) }
                }
            }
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
}

struct SpeedCard: View {
    @EnvironmentObject var dm: DownloadManager

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: "bolt.fill").foregroundStyle(Theme.bolt)
                Text(dm.totalSpeed > 0 ? Fmt.speed(dm.totalSpeed) : "Idle")
                    .font(.system(size: 30, weight: .heavy, design: .rounded)).foregroundStyle(.white)
                    .contentTransition(.numericText())
                Spacer()
                let n = dm.items.filter { $0.isActive }.count
                Text(n == 0 ? "" : "\(n) active").font(.subheadline).foregroundStyle(Theme.secondary)
            }
            Sparkline(values: dm.speedHistory)
                .frame(height: 46)
        }
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Theme.stroke))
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

    var body: some View {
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
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if folder == Paths.downloads {
                    Button { app.showManager = false } label: { Label("Browser", systemImage: "chevron.left") }
                }
            }
            ToolbarItem(placement: .topBarLeading) {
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
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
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
    @EnvironmentObject var app: AppState
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var store: BrowserStore
    @EnvironmentObject var dm: DownloadManager
    @State private var home = ""
    @State private var copied = false
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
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

                Section {
                    HStack { Text("FlashDown"); Spacer(); Text("1.0").foregroundStyle(Theme.secondary) }
                }
                .listRowBackground(Theme.card)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { app.showManager = false } label: { Label("Browser", systemImage: "chevron.left") }
                }
            }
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
