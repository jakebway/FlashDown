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
/// The iPhone Duo's top-right corner. Only the cover screen (77.2 x 112.3 mm) has a camera cutout: 6.1 mm across, its
/// centre 7.9 mm from the top and from the right edge. The inner screen has none. The status widget (hidden everywhere
/// but Settings) sits in a column right under the cutout.
enum DuoLayout {
    static let cameraW: CGFloat = 72
    static let statusW: CGFloat = 124
    static let coverWidthMM: CGFloat = 77.2

    /// The cover screen is the narrow one (about 466 pt wide); the unfolded inner screen is wider than 500 pt.
    static func onCover(width: CGFloat) -> Bool {
        UIDevice.current.userInterfaceIdiom == .phone && width <= 500
    }

    /// Width to keep clear along the top right. 0 when there is no camera (unfolded) and no widget.
    static func guardWidth(size: CGSize, settings: Bool = false) -> CGFloat {
        let wide = UIDevice.current.userInterfaceIdiom == .phone && size.width / max(size.height, 1) > 0.6
        guard wide else { return 0 }
        if settings { return statusW }
        return onCover(width: size.width) ? cameraW : 0
    }

    /// Camera centre and radius in screen points, for the cover screen.
    static func camera(screenWidth w: CGFloat) -> (center: CGPoint, radius: CGFloat) {
        let k = w / coverWidthMM
        return (CGPoint(x: w - 7.9 * k, y: 7.9 * k), 3.05 * k)
    }
}

/// A card with a smooth, round scoop taken out of its top-right where the Duo's camera sits, so it can run the full width.
struct CameraNotchedRect: Shape {
    var radius: CGFloat = 32
    var camera: CGPoint          // camera centre in the card's own coordinates
    var cameraRadius: CGFloat
    var gap: CGFloat = 10
    var fillet: CGFloat = 14

    func path(in rect: CGRect) -> Path {
        let r = min(radius, rect.height / 2, rect.width / 2)
        let R = cameraRadius + gap, f = fillet
        let top = rect.minY
        let k = (R + f) * (R + f) - (top - f - camera.y) * (top - f - camera.y)
        var pts: [CGPoint] = []
        func arc(_ c: CGPoint, _ rad: CGFloat, _ a0: CGFloat, _ a1: CGFloat) {
            let n = 28
            for i in 0...n {
                let t = a0 + (a1 - a0) * CGFloat(i) / CGFloat(n)
                pts.append(CGPoint(x: c.x + rad * cos(t), y: c.y + rad * sin(t)))
            }
        }
        let pi = CGFloat.pi
        pts.append(CGPoint(x: rect.minX + r, y: top))
        if k > 0, camera.x - sqrt(k) > rect.minX + r + 4, camera.x + sqrt(k) < rect.maxX - r - 4, abs(top - camera.y) < R {
            let dx = sqrt(k)
            let fl = CGPoint(x: camera.x - dx, y: top - f), fr = CGPoint(x: camera.x + dx, y: top - f)
            let aFL = atan2(camera.y - fl.y, camera.x - fl.x)
            let aFR = atan2(camera.y - fr.y, camera.x - fr.x)
            arc(fl, f, pi / 2, aFL)
            let pl = CGPoint(x: fl.x + (camera.x - fl.x) * f / (R + f), y: fl.y + (camera.y - fl.y) * f / (R + f))
            let pr = CGPoint(x: fr.x + (camera.x - fr.x) * f / (R + f), y: fr.y + (camera.y - fr.y) * f / (R + f))
            var aL = atan2(pl.y - camera.y, pl.x - camera.x); if aL < 0 { aL += 2 * pi }
            let aR = atan2(pr.y - camera.y, pr.x - camera.x)
            arc(camera, R, aL, aR)
            arc(fr, f, aFR, pi / 2)
        }
        pts.append(CGPoint(x: rect.maxX - r, y: top))
        arc(CGPoint(x: rect.maxX - r, y: top + r), r, -pi / 2, 0)
        arc(CGPoint(x: rect.maxX - r, y: rect.maxY - r), r, 0, pi / 2)
        arc(CGPoint(x: rect.minX + r, y: rect.maxY - r), r, pi / 2, pi)
        arc(CGPoint(x: rect.minX + r, y: top + r), r, pi, 3 * pi / 2)
        var p = Path()
        p.addLines(pts)
        p.closeSubpath()
        return p
    }
}

private struct CameraNotchCard: ViewModifier {
    let on: Bool
    let fill: Color
    let stroke: Color
    func body(content: Content) -> some View {
        content.background(
            GeometryReader { proxy in
                let g = proxy.frame(in: .global)
                let cam = DuoLayout.camera(screenWidth: UIScreen.main.bounds.width)
                let local = CGPoint(x: cam.center.x - g.minX, y: cam.center.y - g.minY)
                if on {
                    CameraNotchedRect(camera: local, cameraRadius: cam.radius).fill(fill)
                    CameraNotchedRect(camera: local, cameraRadius: cam.radius).stroke(stroke)
                } else {
                    RoundedRectangle(cornerRadius: 32, style: .continuous).fill(fill)
                    RoundedRectangle(cornerRadius: 32, style: .continuous).stroke(stroke)
                }
            }
        )
    }
}

extension View {
    /// On the Duo's cover screen, nudges a bar down a little so the camera corner never clips it.
    func coverDrop() -> some View {
        padding(.top, DuoLayout.onCover(width: UIScreen.main.bounds.width) ? 14 : 0)
    }

    /// Rounded card; on the Duo's cover screen it also flows around the camera.
    func cameraNotch(_ on: Bool, fill: Color, stroke: Color) -> some View {
        modifier(CameraNotchCard(on: on, fill: fill, stroke: stroke))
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
            let guardW = DuoLayout.guardWidth(size: geo.size)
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
