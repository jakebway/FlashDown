import SwiftUI
import WebKit

/// Hosts the current tab's web view.
struct WebContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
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
    @Environment(\.cameraGuard) private var cameraGuard
    @Environment(\.topInset) private var topInset

    @State private var showTabs = false
    @State private var showLibrary = false
    @State private var share: ShareItem?
    @State private var finding = false
    @State private var findText = ""
    @State private var keyboard: CGFloat = 0
    @State private var quality: VariantChoice?

    /// The address bubble shares the status-bar row (the left and middle of it are empty), so the page starts right under it.
    private var band: CGFloat { max(topInset, 50) }
    /// Space to leave at the right of the address bar for the Duo's clock/status widget. The unfolded screen is wide
    /// even when held upright, so go by width as well as by orientation.
    private func statusClear(width: CGFloat) -> CGFloat {
        // Only the camera cutout is left in the corner now that the status widget is hidden.
        if cameraGuard > 0 { return cameraGuard + 12 }
        return 12
    }
    private var hidden: Bool { tab.chromeHidden && settings.autoHideBars && !finding }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                Color(uiColor: tab.pageColor).animation(.easeOut(duration: 0.25), value: tab.pageColor)
                WebContainer(webView: tab.webView)
                    .padding(.trailing, settings.fillStrip ? 0 : strip)
                    .padding(.top, hidden ? 0 : band)
                // The address bubble floats over the top. When the bars tuck away it shrinks to a small pill at the top centre.
                // One bubble that morphs between the full address bar and the small pill, on the same curve as the bottom pill.
                GeometryReader { geo in
                    // Run right up to the camera / status widget, leaving the same gap there as on the left.
                    let right = statusClear(width: geo.size.width)
                    let full = max(140, geo.size.width - 12 - right)
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        AddressBar(tab: tab, compact: hidden, width: hidden ? min(170, geo.size.width - 24) : full, onTabs: { showTabs = true })
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 12).padding(.trailing, hidden ? 12 : right)
                    .padding(.top, hidden ? max(4, (topInset - 24) / 2) : max(5, (topInset - 40) / 2))
                }
                .frame(height: band)
                if store.addressFocused {
                    SuggestionsPanel(tab: tab)
                        .padding(.top, band + 4)
                        .padding(.leading, 12)
                        .padding(.trailing, max(12, statusClear(width: UIScreen.main.bounds.width) - 8))
                        .transition(.opacity)
                }
                if tab.isLoading {
                    ProgressView(value: tab.progress)
                        .progressViewStyle(.linear)
                        .tint(Theme.blue)
                        .scaleEffect(x: 1, y: 0.6)
                        .padding(.top, hidden ? 0 : band)
                }
                // Floating controls, bottom right (where the thumb is on the Duo, and clear of the camera corner).
                VStack {
                    Spacer()
                    HStack {
                        Spacer(minLength: 0)
                        if !hidden {
                            bottomBar.transition(.move(edge: .trailing).combined(with: .opacity))
                        }
                    }
                }
                .padding(.trailing, 12)
                .padding(.bottom, 14 + bottomInset)
            }
        }
        .animation(.easeOut(duration: 0.14), value: hidden)
        // The keyboard floats over the page instead of resizing the layout, so the find bar rides on top of it.
        .overlay(alignment: .bottom) {
            if finding { findBar.padding(.bottom, keyboard > 0 ? keyboard : 60 + bottomInset) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            if let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue {
                keyboard = max(0, UIScreen.main.bounds.height - end.origin.y)
            }
        }
        .fullScreenCover(isPresented: $showTabs) { TabsView() }
        .fullScreenCover(isPresented: $showLibrary) { LibrarySheet(tab: tab) }
        .sheet(item: $share) { item in ShareSheet(items: item.items) }
        .confirmationDialog("Video on this page", isPresented: Binding(get: { tab.pressed != nil }, set: { if !$0 { tab.pressed = nil } }),
                            titleVisibility: .visible) {
            ForEach(tab.pressed ?? []) { m in
                Button("Download · \(MediaActions.label(m))") {
                    MediaActions.download(m, tab: tab, app: app, choose: { quality = $0 }, started: {})
                }
                Button("Play · \(MediaActions.label(m))") { MediaActions.play(m, tab: tab, app: app) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .overlay {
            Color.clear.allowsHitTesting(false)
                .confirmationDialog("Choose a quality", isPresented: Binding(get: { quality != nil }, set: { if !$0 { quality = nil } }),
                                    titleVisibility: .visible, presenting: quality) { c in
                    ForEach(c.variants) { v in
                        Button(v.label) { MediaActions.startHLS(v, c, app: app) }
                    }
                }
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
        VStack(spacing: 0) {
            barButton("chevron.left", enabled: tab.canGoBack) { tab.back() }
            barButton("chevron.right", enabled: tab.canGoForward) { tab.forward() }
            Button { app.openDownloads() } label: { DownloadsButtonLabel() }
            Button {
                tab.takeSnapshot()
                showTabs = true
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).stroke(.white, lineWidth: 2.5).frame(width: 26, height: 26)
                    Text("\(store.tabs.count)").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                }
                .frame(width: 54, height: 54)
                .contentShape(Rectangle())
            }
            menu
        }
        .foregroundStyle(.white)
        .padding(.vertical, 6)
        .modifier(GlassPill())
    }

    private func barButton(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 24, weight: .semibold))
                .frame(width: 54, height: 54)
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
            }
            Button { tab.goHome() } label: { Label("Home", systemImage: "house") }
            Divider()
            Text("Blocked \(store.blockedTotal) pop-ups and redirects")
            Button { app.managerTab = 2; app.showManager = true } label: { Label("Settings", systemImage: "gearshape") }
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 27))
                .frame(width: 54, height: 54)
                .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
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
        .frame(width: 54, height: 54)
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
    var compact = false
    var width: CGFloat? = nil
    var onTabs: () -> Void = {}
    @EnvironmentObject var store: BrowserStore
    @State private var dragX: CGFloat = 0
    @State private var text = ""
    @FocusState private var focused: Bool
    @Environment(\.cameraGuard) private var cameraGuard

    private func swipeTab(_ dir: Int) {
        let idx = store.tabs.firstIndex(where: { $0.id == store.currentID }) ?? 0
        let next = idx + dir
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.easeOut(duration: 0.2)) {
            if next >= 0 && next < store.tabs.count { store.select(store.tabs[next]) }
            else if dir > 0 { _ = store.newTab() }
        }
    }

    private var display: String {
        guard let u = tab.url, u.scheme?.hasPrefix("http") == true else { return "" }
        let host = u.host ?? u.absoluteString
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    var body: some View {
        HStack(spacing: compact ? 0 : 8) {
            HStack(spacing: compact ? 5 : 8) {
                Image(systemName: tab.isPrivate ? "eyeglasses" : (tab.url?.scheme == "https" ? "lock.fill" : "globe"))
                    .font(.system(size: compact ? 9 : 13)).foregroundStyle(tab.isPrivate ? Theme.bolt : Theme.secondary)
                TextField("Search or enter address", text: $text)
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.webSearch)
                    .submitLabel(.go)
                    .font(.system(size: compact ? 12 : 17, weight: compact ? .semibold : .regular))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(focused ? .leading : .center)
                    .disabled(compact)
                    .onSubmit { tab.load(text); focused = false }
                if focused && !text.isEmpty && !compact {
                    Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.secondary) }
                }
            }
            Button { tab.reloadOrStop() } label: {
                Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: compact ? 0 : 30, height: compact ? 0 : 30)
                    .opacity(compact ? 0 : 1)
            }
            .buttonStyle(.plain)
            .disabled(compact)
        }
        .padding(.leading, compact ? 10 : 14).padding(.trailing, compact ? 10 : 8).padding(.vertical, compact ? 4 : 5)
        .frame(width: width)
        .modifier(GlassPill())
        .overlay {
            if compact {
                Color.clear.contentShape(Capsule()).onTapGesture {
                    tab.setChrome(hidden: false)
                    // Once the bar is back at full size, put the cursor in it ready to type.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { focused = true }
                }
            }
        }
        // Safari's gestures on the address bar: swipe sideways to change tab (past the last one opens a new tab),
        // swipe up to see all the tabs.
        .offset(x: dragX)
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onChanged { v in
                    guard !compact, !focused, abs(v.translation.width) > abs(v.translation.height) else { return }
                    dragX = v.translation.width * 0.35
                }
                .onEnded { v in
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { dragX = 0 }
                    guard !compact, !focused else { return }
                    let dx = v.translation.width, dy = v.translation.height
                    if abs(dx) > abs(dy), abs(dx) > 50 {
                        swipeTab(dx < 0 ? 1 : -1)
                    } else if dy < -40, abs(dy) > abs(dx) {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onTabs()
                    }
                }
        )
        .onAppear { text = display }
        .onChange(of: tab.url) { _, _ in if !focused { text = display } }
        .onChange(of: tab.id) { _, _ in text = display }
        .onChange(of: text) { _, now in if focused { store.addressText = now } }
        .onChange(of: focused) { _, now in
            store.addressFocused = now && !compact
            if now { store.addressText = tab.url?.absoluteString ?? "" }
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

// MARK: - Address suggestions

struct SuggestionsPanel: View {
    @ObservedObject var tab: BrowserTab
    @EnvironmentObject var store: BrowserStore

    var body: some View {
        let list = store.suggestions(for: store.addressText)
        ScrollView {
            VStack(spacing: 0) {
                ForEach(list) { s in
                    Button {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        tab.load(s.go)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: icon(s.kind)).foregroundStyle(Theme.blue).frame(width: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(s.title).foregroundStyle(.white).lineLimit(1)
                                if !s.detail.isEmpty {
                                    Text(s.detail).font(.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                            if s.kind == .search || s.kind == .remote || s.kind == .typed {
                                Image(systemName: "arrow.up.left").font(.footnote).foregroundStyle(Theme.secondary)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                                    .onTapGesture { store.addressText = s.go }
                            }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if s.id != list.last?.id { Divider().overlay(Theme.stroke).padding(.leading, 48) }
                }
            }
        }
        .frame(maxHeight: 420)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(GlassCard(dim: 0.6))
        .task(id: store.addressText) {
            try? await Task.sleep(nanoseconds: 120_000_000)
            if Task.isCancelled { return }
            await store.fetchRemoteSuggestions(for: store.addressText)
        }
    }

    private func icon(_ k: BrowserStore.Suggestion.Kind) -> String {
        switch k {
        case .typed: return "magnifyingglass"
        case .search: return "clock.arrow.circlepath"
        case .remote: return "magnifyingglass"
        case .history: return "clock"
        case .bookmark: return "star"
        }
    }
}

/// A rounded Liquid Glass card for floating panels.
struct GlassCard: ViewModifier {
    /// 0 is clear glass; higher darkens it so text stays readable over any page (Safari's suggestions use a thick, dark material).
    var dim: Double = 0
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        if #available(iOS 26.0, *) {
            content
                .environment(\.colorScheme, .dark)
                .glassEffect(dim > 0 ? .regular.tint(Color.black.opacity(dim)) : .regular, in: shape)
        } else {
            content
                .environment(\.colorScheme, .dark)
                .background(Color.black.opacity(dim), in: shape)
                .background(.thickMaterial, in: shape)
                .overlay(shape.stroke(Theme.stroke))
        }
    }
}

// MARK: - Tabs

struct TabsView: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.dismiss) private var dismiss
    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 14)]

    var body: some View {
        FullBleed { TabsContent(dismiss: { dismiss() }, columns: columns) }
    }
}

private struct TabsContent: View {
    @EnvironmentObject var store: BrowserStore
    @Environment(\.bottomInset) private var bottomInset
    @Environment(\.cameraGuard) private var cameraGuard
    let dismiss: () -> Void
    let columns: [GridItem]

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                ScreenHeader(title: store.tabs.count == 1 ? "1 Tab" : "\(store.tabs.count) Tabs", onBack: dismiss) { EmptyView() }
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(store.tabs) { tab in
                            TabCard(tab: tab, selected: tab.id == store.currentID)
                                .onTapGesture { store.select(tab); dismiss() }
                        }
                    }
                    .padding(14)
                    .padding(.trailing, cameraGuard > 0 ? cameraGuard + 16 : 0)
                    .padding(.bottom, bottomInset + 20)
                }
            }
            // Same floating pill as the browser, in the same spot.
            VStack(spacing: 0) {
                pillButton("plus") { store.newTab(); dismiss() }
                pillButton("eyeglasses") { store.newTab(privateMode: true); dismiss() }
                pillButton("xmark.square") { store.closeAll(); dismiss() }
            }
            .foregroundStyle(.white)
            .padding(.vertical, 6)
            .modifier(GlassPill())
            .padding(.trailing, 12)
            .padding(.bottom, 14 + bottomInset)
        }
    }

    private func pillButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 24, weight: .semibold))
                .frame(width: 54, height: 54)
                .contentShape(Rectangle())
        }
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
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else {
                    Image(systemName: "globe").font(.largeTitle).foregroundStyle(Theme.secondary)
                }
            }
            .frame(height: 210)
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
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        FullBleed { LibraryContent(tab: tab, dismiss: { dismiss() }) }
    }
}

private struct LibraryContent: View {
    @ObservedObject var tab: BrowserTab
    @EnvironmentObject var store: BrowserStore
    @Environment(\.bottomInset) private var bottomInset
    let dismiss: () -> Void
    @State private var mode = 0

    var body: some View {
        VStack(spacing: 0) {
            TopZone {
                ScreenHeader(title: mode == 0 ? "Bookmarks" : "History", onBack: dismiss) {
                    if mode == 1 && !store.history.isEmpty { GlassIconButton("trash") { store.clearHistory() } }
                }
                HStack(spacing: 8) {
                    FilterChip(title: "Bookmarks", selected: mode == 0) { mode = 0 }
                    FilterChip(title: "History", selected: mode == 1) { mode = 1 }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14).padding(.bottom, 8)
            }
            List {
                if mode == 0 {
                    ForEach(store.bookmarks) { b in row(b.title, b.url) }
                        .onDelete { store.bookmarks.remove(atOffsets: $0) }
                } else {
                    ForEach(store.history) { h in row(h.title, h.url) }
                        .onDelete { store.history.remove(atOffsets: $0) }
                }
                Color.clear.frame(height: bottomInset + 20).listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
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
                        MediaActions.startHLS(v, c, app: app)
                        dismiss()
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

    private func name(for m: MediaItem) -> String { MediaActions.title(m) }

    private func mediaRow(_ m: MediaItem) -> some View {
        HStack(spacing: 10) {
            Image(systemName: m.kind == .audio ? "music.note" : "play.rectangle.fill")
                .foregroundStyle(Theme.blue).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(name(for: m)).foregroundStyle(.white).lineLimit(2)
                Text(MediaActions.label(m)).font(.caption2).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            Button { MediaActions.play(m, tab: tab, app: app, before: { dismiss() }) } label: {
                Image(systemName: "play.fill").foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .padding(10).background(Theme.card2, in: Circle())
            }
            .buttonStyle(.plain)
            Button {
                MediaActions.download(m, tab: tab, app: app, choose: { choice = $0 }, started: { started() })
            } label: {
                Image(systemName: "bolt.fill").foregroundStyle(.black)
                    .frame(width: 22, height: 22)
                    .padding(10).background(Theme.bolt, in: Circle())
            }
            .buttonStyle(.plain)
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


/// Liquid Glass on iOS 26 and later (the same material Safari's own floating controls use); frosted material before that.
struct GlassPill: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Theme.stroke))
        }
    }
}
