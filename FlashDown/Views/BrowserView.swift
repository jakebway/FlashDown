import SwiftUI
import WebKit

/// Hosts the current tab's web view.
struct WebContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .black
        attach(v)
        return v
    }

    func updateUIView(_ v: UIView, context: Context) {
        if v.subviews.first !== webView {
            v.subviews.forEach { $0.removeFromSuperview() }
            attach(v)
        }
    }

    private func attach(_ v: UIView) {
        webView.removeFromSuperview()
        webView.frame = v.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        v.addSubview(webView)
    }
}

struct BrowserView: View {
    @EnvironmentObject var store: BrowserStore
    @EnvironmentObject var shield: Shield

    var body: some View {
        VStack(spacing: 0) {
            if let tab = store.current {
                BrowserScreen(tab: tab)
            } else {
                VStack(spacing: 16) {
                    Spacer()
                    Image(systemName: "bolt.shield.fill").font(.system(size: 54)).foregroundStyle(Theme.blue)
                    Text(shield.status.isEmpty ? "Starting FlashDown…" : shield.status)
                        .font(.subheadline).foregroundStyle(Theme.secondary)
                    ProgressView().tint(.white)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}

struct BrowserScreen: View {
    @ObservedObject var tab: BrowserTab
    @EnvironmentObject var store: BrowserStore
    @EnvironmentObject var app: AppState
    @EnvironmentObject var settings: AppSettings
    @Environment(\.stripInset) private var strip
    @Environment(\.bottomInset) private var bottomInset

    @State private var showTabs = false
    @State private var showLibrary = false
    @State private var showFiles = false
    @State private var share: ShareItem?
    @State private var finding = false
    @State private var findText = ""
    @State private var keyboard: CGFloat = 0

    private var badge: Int { max(tab.fileCount, tab.media.count) }
    private var hidden: Bool { tab.chromeHidden && settings.autoHideBars && !finding }

    var body: some View {
        VStack(spacing: 0) {
            if !hidden {
                AddressBar(tab: tab)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            ZStack(alignment: .top) {
                Theme.bg
                WebContainer(webView: tab.webView)
                    .padding(.trailing, settings.fillStrip ? 0 : strip)
                if tab.isLoading {
                    ProgressView(value: tab.progress)
                        .progressViewStyle(.linear)
                        .tint(Theme.bolt)
                        .scaleEffect(x: 1, y: 0.6)
                }
                if hidden {
                    VStack {
                        Spacer()
                        miniPill
                    }
                    .padding(.bottom, 10 + bottomInset)
                    .transition(.opacity)
                }
            }
            if !hidden {
                bottomBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: hidden)
        // The keyboard floats over the page instead of resizing the layout, so the find bar rides on top of it.
        .overlay(alignment: .bottom) {
            if finding { findBar.padding(.bottom, keyboard > 0 ? keyboard : 60 + bottomInset) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            if let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue {
                keyboard = max(0, UIScreen.main.bounds.height - end.origin.y)
            }
        }
        .sheet(isPresented: $showTabs) { TabsView() }
        .sheet(isPresented: $showLibrary) { LibrarySheet(tab: tab) }
        .sheet(isPresented: $showFiles) { PageFilesSheet(tab: tab) }
        .sheet(item: $share) { item in ShareSheet(items: item.items) }
    }

    /// The small floating bar shown while the full bars are tucked away. Tap it (or scroll up) to bring them back.
    private var miniPill: some View {
        Button { tab.setChrome(hidden: false) } label: {
            HStack(spacing: 8) {
                Image(systemName: tab.url?.scheme == "https" ? "lock.fill" : "globe").font(.system(size: 11))
                Text(host).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if badge > 0 {
                    Image(systemName: "bolt.fill").font(.system(size: 11)).foregroundStyle(Theme.bolt)
                }
                SpeedText(font: .system(size: 11, weight: .bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Theme.stroke))
            .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
        }
    }

    private var host: String {
        guard let u = tab.url, let h = u.host else { return "FlashDown" }
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }

    private var findBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondary)
            TextField("Find in page", text: $findText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { tab.find(findText) }
                .foregroundStyle(tab.findFound ? .white : Theme.red)
            Button { tab.find(findText, forward: false) } label: { Image(systemName: "chevron.up") }
            Button { tab.find(findText) } label: { Image(systemName: "chevron.down") }
            Button("Done") { finding = false; tab.endFind() }.fontWeight(.semibold)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.card)
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            barButton("chevron.left", enabled: tab.canGoBack) { tab.back() }
            barButton("chevron.right", enabled: tab.canGoForward) { tab.forward() }
            Button { showFiles = true } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "bolt.fill").font(.system(size: 25, weight: .semibold))
                        .foregroundStyle(badge > 0 ? Theme.bolt : Theme.secondary)
                    if badge > 0 {
                        Text("\(min(badge, 99))")
                            .font(.system(size: 10, weight: .heavy)).foregroundStyle(.black)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Theme.bolt, in: Capsule())
                            .offset(x: 15, y: -10)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 60)
                .contentShape(Rectangle())
            }
            Button { app.openDownloads() } label: { DownloadsButtonLabel() }
            Button {
                tab.takeSnapshot()
                showTabs = true
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).stroke(.white, lineWidth: 2.5).frame(width: 28, height: 28)
                    Text("\(store.tabs.count)").font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity, minHeight: 60)
                .contentShape(Rectangle())
            }
            menu
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6)
        .padding(.bottom, bottomInset)
        .background(Theme.card.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }

    private func barButton(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 24, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 60)
                .contentShape(Rectangle())
                .opacity(enabled ? 1 : 0.3)
        }
        .disabled(!enabled)
    }

    private var menu: some View {
        Menu {
            Button { store.newTab() } label: { Label("New Tab", systemImage: "plus.square") }
            Button { store.newTab(privateMode: true) } label: { Label("New Private Tab", systemImage: "eyeglasses") }
            Divider()
            Button { store.toggleBookmark(for: tab) } label: {
                Label(store.isBookmarked(tab.url) ? "Remove Bookmark" : "Add Bookmark", systemImage: store.isBookmarked(tab.url) ? "star.slash" : "star")
            }
            Button { showLibrary = true } label: { Label("Bookmarks & History", systemImage: "book") }
            Button { finding = true } label: { Label("Find in Page", systemImage: "magnifyingglass") }
            Button { tab.setDesktop(!tab.desktopMode) } label: {
                Label(tab.desktopMode ? "Request Mobile Site" : "Request Desktop Site", systemImage: tab.desktopMode ? "iphone" : "desktopcomputer")
            }
            Divider()
            if let url = tab.url {
                Button { share = ShareItem(items: [url]) } label: { Label("Share Page", systemImage: "square.and.arrow.up") }
                Button {
                    UIPasteboard.general.url = url
                    app.noteOwnCopy()
                    app.show("Link copied")
                } label: { Label("Copy Link", systemImage: "link") }
                Button {
                    if DownloadManager.shared.add(url: url) != nil {
                        app.show("Added to FlashDown", actionTitle: "View") { app.openDownloads() }
                    }
                } label: { Label("Download This Link", systemImage: "bolt.fill") }
            }
            Button { tab.goHome() } label: { Label("Home", systemImage: "house") }
            Divider()
            Text("Blocked \(store.blockedTotal) pop-ups and redirects")
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 27))
                .frame(maxWidth: .infinity, minHeight: 60)
                .contentShape(Rectangle())
        }
    }
}

/// Small leaf views that watch the download manager, so the toolbar and its menu don't redraw every second.
struct DownloadsButtonLabel: View {
    @EnvironmentObject var dm: DownloadManager
    var body: some View {
        VStack(spacing: 1) {
            Image(systemName: "arrow.down.circle.fill").font(.system(size: 27))
                .foregroundStyle(dm.totalSpeed > 0 ? Theme.blue : .white)
            if dm.totalSpeed > 0 {
                Text(Fmt.speed(dm.totalSpeed)).font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.blue)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 60)
        .contentShape(Rectangle())
    }
}

struct SpeedText: View {
    let font: Font
    @EnvironmentObject var dm: DownloadManager
    var body: some View {
        if dm.totalSpeed > 0 {
            Text(Fmt.speed(dm.totalSpeed)).font(font).foregroundStyle(Theme.blue)
        }
    }
}

struct AddressBar: View {
    @ObservedObject var tab: BrowserTab
    @State private var text = ""
    @FocusState private var focused: Bool
    @Environment(\.cameraGuard) private var cameraGuard

    private var display: String {
        guard let u = tab.url, u.scheme?.hasPrefix("http") == true else { return "" }
        let host = u.host ?? u.absoluteString
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: tab.isPrivate ? "eyeglasses" : (tab.url?.scheme == "https" ? "lock.fill" : "globe"))
                    .font(.system(size: 13)).foregroundStyle(tab.isPrivate ? Theme.bolt : Theme.secondary)
                TextField("Search or enter address", text: $text)
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.webSearch)
                    .submitLabel(.go)
                    .foregroundStyle(.white)
                    .onSubmit { tab.load(text); focused = false }
                if focused && !text.isEmpty {
                    Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.secondary) }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Theme.card2, in: Capsule())

            Button { tab.reloadOrStop() } label: {
                Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 36, height: 36)
            }
        }
        .padding(.leading, 12).padding(.trailing, 12 + cameraGuard).padding(.vertical, 8)
        .background(Theme.bg)
        .onAppear { text = display }
        .onChange(of: tab.url) { _, _ in if !focused { text = display } }
        .onChange(of: tab.id) { _, _ in text = display }
        .onChange(of: focused) { _, now in
            if now {
                text = tab.url?.absoluteString ?? ""
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    UIApplication.shared.sendAction(#selector(UIResponder.selectAll(_:)), to: nil, from: nil, for: nil)
                }
            } else {
                text = display
            }
        }
    }
}

// MARK: - Tabs

struct TabsView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) private var dismiss
    private let columns = [GridItem(.adaptive(minimum: 160), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(store.tabs) { tab in
                        TabCard(tab: tab, selected: tab.id == store.currentID)
                            .onTapGesture { store.select(tab); dismiss() }
                    }
                }
                .padding(14)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("\(store.tabs.count) Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { store.newTab(privateMode: true); dismiss() } label: { Label("New Private Tab", systemImage: "eyeglasses") }
                        Button(role: .destructive) { store.closeAll(); dismiss() } label: { Label("Close All Tabs", systemImage: "xmark.square") }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.fontWeight(.semibold) }
                ToolbarItem(placement: .bottomBar) {
                    Button { store.newTab(); dismiss() } label: { Label("New Tab", systemImage: "plus") }
                }
            }
        }
        .presentationDetents([.large])
    }
}

struct TabCard: View {
    @ObservedObject var tab: BrowserTab
    @EnvironmentObject var store: BrowserStore
    let selected: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if tab.isPrivate { Image(systemName: "eyeglasses").font(.caption).foregroundStyle(Theme.bolt) }
                Text(tab.title).font(.caption.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                Spacer(minLength: 0)
                Button { store.close(tab) } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.secondary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            ZStack {
                Theme.card
                if let img = tab.snapshot {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Image(systemName: "globe").font(.largeTitle).foregroundStyle(Theme.secondary)
                }
            }
            .frame(height: 190)
            .clipped()
        }
        .background(Theme.card2)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(selected ? Theme.blue : Theme.stroke, lineWidth: selected ? 2.5 : 1))
    }
}

// MARK: - Bookmarks and history

struct LibrarySheet: View {
    @ObservedObject var tab: BrowserTab
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) private var dismiss
    @State private var mode = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $mode) {
                    Text("Bookmarks").tag(0)
                    Text("History").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(12)
                List {
                    if mode == 0 {
                        ForEach(store.bookmarks) { b in
                            row(b.title, b.url)
                        }
                        .onDelete { store.bookmarks.remove(atOffsets: $0) }
                    } else {
                        ForEach(store.history) { h in
                            row(h.title, h.url)
                        }
                        .onDelete { store.history.remove(atOffsets: $0) }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(mode == 0 ? "Bookmarks" : "History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if mode == 1 && !store.history.isEmpty { Button("Clear", role: .destructive) { store.clearHistory() } }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.fontWeight(.semibold) }
            }
        }
    }

    private func row(_ title: String, _ url: String) -> some View {
        Button {
            tab.load(url)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.white).lineLimit(1)
                Text(url).font(.caption).foregroundStyle(Theme.secondary).lineLimit(1)
            }
        }
        .listRowBackground(Theme.card)
    }
}

// MARK: - Videos and files found on the page

struct VariantChoice {
    var title: String
    var headers: [String: String]
    var variants: [HLSVariant]
}

struct PageFilesSheet: View {
    @ObservedObject var tab: BrowserTab
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var app: AppState
    @State private var files: [PageFile] = []
    @State private var loading = true
    @State private var choice: VariantChoice?
    @State private var working: UUID?

    private var otherFiles: [PageFile] {
        let have = Set(tab.media.map { $0.url })
        return files.filter { !have.contains($0.url) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if loading && tab.media.isEmpty {
                    ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if tab.media.isEmpty && otherFiles.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "bolt.slash").font(.system(size: 40)).foregroundStyle(Theme.secondary)
                        Text("No videos or files found yet").foregroundStyle(Theme.secondary)
                        Text("Press play on the video, then open this again. Videos appear here as soon as the page starts loading them.")
                            .font(.footnote).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).padding(.horizontal, 30)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if !tab.media.isEmpty {
                            Section("Videos & audio") {
                                ForEach(tab.media) { m in mediaRow(m) }
                            }
                            .listRowBackground(Theme.card)
                        }
                        if !otherFiles.isEmpty {
                            Section("Files") {
                                ForEach(otherFiles) { f in fileRow(f) }
                            }
                            .listRowBackground(Theme.card)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("On this page")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if otherFiles.count > 1 {
                        Button("Download All Files") {
                            for f in otherFiles { if let u = URL(string: f.url) { tab.handOff(u) } }
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.fontWeight(.semibold) }
            }
            .confirmationDialog("Choose a quality", isPresented: Binding(get: { choice != nil }, set: { if !$0 { choice = nil } }),
                                titleVisibility: .visible, presenting: choice) { c in
                ForEach(c.variants) { v in
                    Button(v.label) {
                        DownloadManager.shared.addHLS(url: v.url, headers: c.headers, name: c.title)
                        started()
                    }
                }
            }
        }
        .onAppear {
            tab.scanFiles { found in
                files = found
                tab.fileCount = found.count
                loading = false
            }
        }
    }

    private func started() {
        app.show("Downloading with FlashDown", actionTitle: "View") { app.openDownloads() }
        dismiss()
    }

    private func name(for m: MediaItem) -> String {
        var t = m.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { t = URL(string: m.url).map { Net.nameFromURL($0) } ?? "video" }
        if t.count > 80 { t = String(t.prefix(80)) }
        return t
    }

    private func ext(for m: MediaItem) -> String {
        let e = ((URL(string: m.url)?.pathExtension) ?? "").lowercased()
        if !e.isEmpty && e.count <= 5 { return e }
        return m.kind == .audio ? "mp3" : "mp4"
    }

    private func mediaRow(_ m: MediaItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: m.kind == .audio ? "music.note" : "play.rectangle.fill")
                .foregroundStyle(Theme.blue).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(name(for: m)).foregroundStyle(.white).lineLimit(2)
                Text(label(for: m)).font(.caption2).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            Button { download(m) } label: {
                Group {
                    if working == m.id { ProgressView().tint(.black) }
                    else { Image(systemName: "bolt.fill").foregroundStyle(.black) }
                }
                .frame(width: 22, height: 22)
                .padding(10).background(Theme.bolt, in: Circle())
            }
            .buttonStyle(.plain)
        }
    }

    private func label(for m: MediaItem) -> String {
        let host = URL(string: m.url)?.host ?? ""
        switch m.kind {
        case .hls: return "Stream · \(host)"
        case .audio: return "Audio · \(host)"
        case .video: return "\(ext(for: m).uppercased()) · \(host)"
        }
    }

    private func download(_ m: MediaItem) {
        guard let u = URL(string: m.url) else { return }
        let title = name(for: m)
        if m.kind != .hls {
            tab.handOff(u, name: title + "." + ext(for: m))
            dismiss()
            return
        }
        working = m.id
        tab.requestHeaders(for: u) { headers in
            Task { @MainActor in
                defer { working = nil }
                do {
                    let list = try await HLS.variants(url: u, headers: headers)
                    if list.count > 1 {
                        choice = VariantChoice(title: title, headers: headers, variants: list)
                    } else {
                        DownloadManager.shared.addHLS(url: list.first?.url ?? u, headers: headers, name: title)
                        started()
                    }
                } catch {
                    app.show("Couldn't read that video stream.")
                }
            }
        }
    }

    private func fileRow(_ f: PageFile) -> some View {
        HStack(spacing: 12) {
            Image(systemName: f.kind == "media" ? "play.rectangle.fill" : "doc.fill")
                .foregroundStyle(Theme.blue).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(f.title).foregroundStyle(.white).lineLimit(2)
                Text(f.url).font(.caption2).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            Button {
                if let u = URL(string: f.url) { tab.handOff(u); dismiss() }
            } label: {
                Image(systemName: "bolt.fill").foregroundStyle(.black)
                    .frame(width: 22, height: 22)
                    .padding(10).background(Theme.bolt, in: Circle())
            }
            .buttonStyle(.plain)
        }
    }
}
