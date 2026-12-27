import BubbleCore
import SwiftUI
import UIKit

// MARK: - Colours (DESIGN.md)

extension Color {
    static let bubbleBlue = Color(red: 0x0A / 255, green: 0x84 / 255, blue: 1)
    static let incomingBubble = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x26 / 255, green: 0x26 / 255, blue: 0x29 / 255, alpha: 1)
            : UIColor(red: 0xE9 / 255, green: 0xE9 / 255, blue: 0xEB / 255, alpha: 1)
    })
}

// MARK: - Avatar

/// Draws somebody who has no photo. The one place to change when the final artwork is chosen.
protocol PlaceholderPicture {
    associatedtype Picture: View
    /// `name` is for artwork that differs from person to person.
    @ViewBuilder func picture(name: String, isGroup: Bool, size: CGFloat) -> Picture
}

/// The same plain figure for everybody. Never initials.
struct Silhouette: PlaceholderPicture {
    func picture(name: String, isGroup: Bool, size: CGFloat) -> some View {
        ZStack {
            LinearGradient(colors: [Color(.systemGray3), Color(.systemGray)], startPoint: .top, endPoint: .bottom)
            Image(systemName: isGroup ? "person.2.fill" : "person.fill")
                .font(.system(size: size * (isGroup ? 0.38 : 0.5)))
                .foregroundStyle(.white)
        }
    }
}

struct Avatar: View {
    static let placeholder = Silhouette()

    var name: String
    var photo: Data?
    var size: CGFloat = 44
    var isGroup = false

    var body: some View {
        Group {
            if let photo, let image = UIImage(data: photo) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Self.placeholder.picture(name: name, isGroup: isGroup, size: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

// MARK: - Motion

private struct PhotoSpaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    /// Where photos grow from when they are opened; nil = they just open.
    var photoSpace: Namespace.ID? {
        get { self[PhotoSpaceKey.self] }
        set { self[PhotoSpaceKey.self] = newValue }
    }
}

extension View {
    /// A picture that grows into the full screen when it is opened, and shrinks back. Before iOS 18 it slides up.
    @ViewBuilder func zoomSource(_ id: String, in space: Namespace.ID?) -> some View {
        if #available(iOS 18.0, *), let space {
            matchedTransitionSource(id: id, in: space)
        } else {
            self
        }
    }

    @ViewBuilder func zooms(from id: String, in space: Namespace.ID?) -> some View {
        if #available(iOS 18.0, *), let space {
            navigationTransition(.zoom(sourceID: id, in: space))
        } else {
            self
        }
    }
}

// MARK: - Dates

extension Date {
    /// "9:41 AM", "Yesterday", "Tuesday" or "12/3/26", as lists show it.
    var listLabel: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(self) { return formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(self) { return "Yesterday" }
        if timeIntervalSinceNow > -6 * 86_400 { return formatted(.dateTime.weekday(.wide)) }
        return formatted(date: .numeric, time: .omitted)
    }

    /// The centred line in a conversation.
    var headerLabel: String {
        let time = formatted(date: .omitted, time: .shortened)
        let calendar = Calendar.current
        if calendar.isDateInToday(self) { return "Today \(time)" }
        if calendar.isDateInYesterday(self) { return "Yesterday \(time)" }
        return "\(formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())) at \(time)"
    }
}

extension TimeInterval {
    /// 75 → "1:15".
    var clock: String {
        let total = max(0, Int(self))
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// A round button with a label under it, as on contact cards and conversation details.
struct ActionButton: View {
    var title: String
    var symbol: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.caption)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.borderless)
    }
}
