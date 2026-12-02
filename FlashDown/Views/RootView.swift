import SwiftUI

/// How much room the system reserves on one side (the iPhone Duo's status strip). The app draws under it, so the
/// page fills the whole screen like Safari, and only the controls that could hit the camera corner step around it.
private struct StripInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
private struct CameraGuardKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
private struct BottomInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
private struct TopInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
extension EnvironmentValues {
    var stripInset: CGFloat {
        get { self[StripInsetKey.self] }
        set { self[StripInsetKey.self] = newValue }
    }
    /// Width kept free of buttons along the top, for the iPhone Duo's corner camera and status widget. Pages may
    /// scroll behind that corner, but a button there could never be tapped, so no control is ever placed in it.
    var cameraGuard: CGFloat {
        get { self[CameraGuardKey.self] }
        set { self[CameraGuardKey.self] = newValue }
    }
    /// The home-indicator height. The app draws under every system area, so the bottom bar adds this itself.
    /// The status-bar height. The page draws under it; only the address bubble steps below it.
    var topInset: CGFloat {
        get { self[TopInsetKey.self] }
        set { self[TopInsetKey.self] = newValue }
    }
    var bottomInset: CGFloat {
        get { self[BottomInsetKey.self] }
        set { self[BottomInsetKey.self] = newValue }
    }
}

struct RootView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var store: BrowserStore

    var body: some View {
        GeometryReader { geo in
            let side = max(geo.safeAreaInsets.leading, geo.safeAreaInsets.trailing)
            let wide = UIDevice.current.userInterfaceIdiom == .phone && geo.size.width / max(geo.size.height, 1) > 0.6
            let guardW: CGFloat = wide ? DuoLayout.cameraW : 0
            let insets = Presenter.windowInsets()
            // Hiding the status bar can shrink the window's top inset; keep the largest seen for this width so the
            // layout does not jump when the bars tuck away.
            let top = RootView.stableTop(insets.top, key: Int(geo.size.width))
            content(guardW: guardW)
                .environment(\.topInset, top)
                .environment(\.cameraGuard, guardW)
                .environment(\.stripInset, side)
                .environment(\.bottomInset, insets.bottom)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        // Draw under EVERY system area (status strip, status bar, home indicator) and ignore the keyboard too, so
        // opening it never squeezes the layout. The insets are added back by hand where controls need them.
        .ignoresSafeArea(.all, edges: .all)
        .background(Theme.bg.ignoresSafeArea())
        .statusBarHidden(true)
        .fullScreenCover(isPresented: $app.showManager) { ManagerView() }
        .task { await store.start() }
    }

    private static var topMemo: [Int: CGFloat] = [:]
    private static func stableTop(_ t: CGFloat, key: Int) -> CGFloat {
        let v = max(topMemo[key] ?? 0, t)
        topMemo[key] = v
        return v
    }

    private func content(guardW: CGFloat) -> some View {
        ZStack(alignment: .top) {
            Theme.bg.ignoresSafeArea()
            BrowserView()
            VStack(spacing: 8) {
                if app.clipboardOffer {
                    ClipboardBanner()
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let toast = app.toast {
                    ToastView(toast: toast)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.top, Presenter.windowInsets().top + 8)
            .padding(.leading, 14)
            .padding(.trailing, 14 + guardW)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: app.toast?.id)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: app.clipboardOffer)
        }
    }
}

struct ToastView: View {
    let toast: Toast
    @EnvironmentObject var app: AppState
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "bolt.fill").foregroundStyle(Theme.bolt)
            Text(toast.text).font(.subheadline.weight(.medium)).foregroundStyle(.white).lineLimit(2)
            Spacer(minLength: 4)
            if let title = toast.actionTitle {
                Button(title) { toast.action?(); app.toast = nil }
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Theme.blue)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(Theme.card2, in: Capsule())
        .overlay(Capsule().stroke(Theme.stroke))
        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
    }
}

/// "There's a link on the clipboard": the quickest way to move a slow Safari download over.
struct ClipboardBanner: View {
    @EnvironmentObject var app: AppState
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "link").foregroundStyle(Theme.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Link on your clipboard").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                Text("Download it with FlashDown?").font(.caption).foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 4)
            Button { app.clipboardOffer = false } label: {
                Image(systemName: "xmark").font(.footnote.weight(.bold)).foregroundStyle(Theme.secondary)
                    .padding(8)
            }
            Button { app.downloadClipboard() } label: {
                Text("Download").font(.subheadline.weight(.bold)).foregroundStyle(.black)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Theme.bolt, in: Capsule())
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(Theme.card2, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Theme.stroke))
        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
    }
}
