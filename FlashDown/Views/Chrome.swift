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
            Text(title).font(.system(size: 28, weight: .bold)).foregroundStyle(.white).lineLimit(1)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.leading, 14)
        .padding(.trailing, 12 + cameraGuard)
        .padding(.vertical, 6)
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
