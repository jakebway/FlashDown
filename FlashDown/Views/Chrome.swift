import SwiftUI

/// Shared look for every screen: Liquid Glass circles and bubbles, a compact title row, and nothing that eats screen space.

struct GlassCircle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(Theme.stroke))
        }
    }
}

struct GlassIcon: View {
    let name: String
    var body: some View {
        Image(systemName: name)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 42, height: 42)
            .modifier(GlassCircle())
    }
}

struct GlassIconButton: View {
    let name: String
    let action: () -> Void
    init(_ name: String, action: @escaping () -> Void) {
        self.name = name
        self.action = action
    }
    var body: some View {
        Button(action: action) { GlassIcon(name: name) }.buttonStyle(.plain)
    }
}

/// The title row at the top of Downloads, Videos, Files and Settings. Its buttons stay clear of the camera corner.
struct ScreenHeader<Trailing: View>: View {
    let title: String
    var onBack: (() -> Void)?
    let trailing: () -> Trailing
    @Environment(\.cameraGuard) private var cameraGuard

    init(title: String, onBack: (() -> Void)? = nil, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.onBack = onBack
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 10) {
            if let onBack { GlassIconButton("chevron.left", action: onBack) }
            Text(title).font(.system(size: 26, weight: .bold)).foregroundStyle(.white).lineLimit(1)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.leading, 14)
        // Only the camera cutout is in the corner: the title row steps around it, everything below it uses the full width.
        // (With the status widget showing, TopZone already keeps the whole block clear.)
        .padding(.trailing, 12 + (cameraGuard > 0 && cameraGuard <= DuoLayout.cameraW ? cameraGuard : 0))
        .padding(.vertical, 6)
    }
}

/// The static top of a screen. It stays left of the camera and status widget (so nothing tappable hides there), and
/// is at least as tall as that corner, so the scrolling content below never starts underneath it.
/// The Duo's top-right corner. With the status widget hidden (everywhere but Settings) only the camera cutout is left.
enum DuoLayout {
    static let cameraW: CGFloat = 60
    static let statusW: CGFloat = 124
}

/// A rounded card with a scooped-out notch at its top-right, so it runs the full width and flows around the camera.
struct CameraNotchedRect: Shape {
    var radius: CGFloat = 20
    var notchWidth: CGFloat = 56
    var notchDepth: CGFloat = 30
    /// Distance from the card's right edge to the notch's right edge.
    var notchInset: CGFloat = 12

    func path(in rect: CGRect) -> Path {
        let card = RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
        let notch = RoundedRectangle(cornerRadius: notchDepth / 1.6, style: .continuous).path(in: CGRect(
            x: rect.maxX - notchInset - notchWidth, y: rect.minY - notchDepth,
            width: notchWidth, height: notchDepth * 2))
        return card.subtracting(notch)
    }
}

extension View {
    /// Cuts the camera notch out of a card when the layout is the Duo's camera-only corner.
    @ViewBuilder func cameraNotch(_ on: Bool, fill: Color, stroke: Color) -> some View {
        if on {
            self.background(fill, in: CameraNotchedRect())
                .overlay(CameraNotchedRect().stroke(stroke))
        } else {
            self.background(fill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(stroke))
        }
    }
}

struct TopZone<Content: View>: View {
    let content: () -> Content
    @Environment(\.cameraGuard) private var cameraGuard

    init(@ViewBuilder content: @escaping () -> Content) { self.content = content }

    var body: some View {
        VStack(spacing: 0) { content() }
            .padding(.trailing, cameraGuard > DuoLayout.cameraW ? cameraGuard : 0)
            .frame(maxWidth: .infinity, minHeight: cameraGuard > DuoLayout.cameraW ? max(0, 172 - Presenter.windowInsets().top) : (cameraGuard > 0 ? max(0, 96 - Presenter.windowInsets().top) : 0), alignment: .top)
    }
}

struct FilterChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.footnote.weight(.semibold))
                .foregroundStyle(selected ? Color.black : Color.white)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(selected ? Theme.blue : Theme.card2, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct GlassSearchField: View {
    @Binding var text: String
    let prompt: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondary)
            TextField(prompt, text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .foregroundStyle(.white)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.secondary) }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .modifier(GlassPill())
        .padding(.horizontal, 14).padding(.bottom, 6)
    }
}


/// A full-bleed screen that works around the camera and status widget, like Downloads and Videos.
struct FullBleed<Content: View>: View {
    let content: () -> Content
    init(@ViewBuilder content: @escaping () -> Content) { self.content = content }

    var body: some View {
        GeometryReader { geo in
            let wide = UIDevice.current.userInterfaceIdiom == .phone && geo.size.width / max(geo.size.height, 1) > 0.6
            let guardW: CGFloat = wide ? DuoLayout.cameraW : 0
            let insets = Presenter.windowInsets()
            ZStack {
                Theme.bg
                content()
                    .padding(.top, insets.top)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .environment(\.cameraGuard, guardW)
            .environment(\.bottomInset, insets.bottom)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        .ignoresSafeArea(.all, edges: .all)
        .background(Theme.bg.ignoresSafeArea())
        .statusBarHidden(true)
        .tint(Theme.blue)
    }
}
