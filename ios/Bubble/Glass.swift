import SwiftUI

// The floating controls. From iOS 26 on the system draws the glass; before that a blurred shape with a
// light edge stands in, never a flat bar.

extension View {
    @ViewBuilder func glass(_ shape: some Shape = Capsule(), tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular.tint(tint).interactive(), in: shape)
        } else {
            background(tint ?? .clear, in: shape)
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.18), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        }
    }

    /// Something that floats at the bottom while the list runs on under it.
    @ViewBuilder func floatingBottom(@ViewBuilder _ content: () -> some View) -> some View {
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .bottom, spacing: 0, content: content)
        } else {
            safeAreaInset(edge: .bottom, spacing: 0) { content().background(.bar) }
        }
    }
}

extension View {
    /// Something that floats at the top; the list fades out under it. Only for iOS 26 and later.
    @ViewBuilder func floatingTop(@ViewBuilder _ content: () -> some View) -> some View {
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .top, spacing: 0, content: content).scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }
}

/// Glass shapes near each other flow into one another when they move.
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing, content: content)
        } else {
            content()
        }
    }
}

/// A round button that floats, with a word under it when it has one.
struct RoundButton: View {
    var title: String
    var symbol: String
    var size: CGFloat = 56
    var showsTitle = true
    /// Switched on: white with a dark icon.
    var isOn = false
    var tint: Color?
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.4, weight: .medium))
                    .foregroundStyle(isOn ? Color.black : Color.primary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: size, height: size)
                    .glass(Circle(), tint: isOn ? .white : tint)
                if showsTitle { Text(title).font(.caption).foregroundStyle(.primary) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// The title of a list, and the way to the other half of the app: Messages and Phone are two places, not five tabs.
struct HalfSwitch: View {
    var title: String
    @Environment(AppModel.self) private var model

    var body: some View {
        let other = model.half.other
        let news = other == .messages ? model.unreadCount : model.newMissedCalls
        Button {
            model.half = other
        } label: {
            HStack(spacing: 5) {
                Text(title).font(.headline)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                if news > 0 { Circle().fill(Color.red).frame(width: 8, height: 8) }
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title). Switch to \(other.title)" + (news > 0 ? ", \(news) new" : ""))
    }
}
