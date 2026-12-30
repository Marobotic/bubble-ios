import BubbleCore
import SwiftUI

struct KeypadView: View {
    @Environment(AppModel.self) private var model
    @State private var typed = ""
    @State private var offering: PhoneNumber?
    @State private var pressed: String?

    private static let keys: [(String, String)] = [
        ("1", " "), ("2", "ABC"), ("3", "DEF"), ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
        ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"), ("*", " "), ("0", "+"), ("#", " ")
    ]

    var body: some View {
        let match = model.contacts.dialMatch(typed)
        VStack(spacing: 16) {
            Spacer()
            Text(Numbers.formatPartial(typed))
                .font(.system(size: 36))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .truncationMode(.head)
                .frame(height: 44)
                .padding(.horizontal)
            Button(match?.name ?? " ") {
                // Fill in the whole number of the person shown.
                if let number = match?.numbers.compactMap(\.number).first { typed = number.e164 }
            }
            .disabled(match == nil)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(80), spacing: 24), count: 3), spacing: 14) {
                ForEach(Self.keys, id: \.0) { key, letters in
                    VStack(spacing: 0) {
                        Text(key).font(.system(size: 34))
                        Text(letters).font(.caption2.weight(.bold))
                    }
                    .frame(width: 80, height: 80)
                    .background(Color(pressed == key ? .systemFill : .secondarySystemFill), in: Circle())
                    .scaleEffect(pressed == key ? 1.06 : 1)
                    .animation(pressed == key ? nil : .easeOut(duration: 0.25), value: pressed)
                    .contentShape(Circle())
                    .onTapGesture { typed.append(key) }
                    .onLongPressGesture {
                        typed.append(key == "0" ? "+" : key)
                    } onPressingChanged: { isDown in
                        pressed = isDown ? key : nil
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(key)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { typed.append(key) }
                }
            }
            HStack(spacing: 24) {
                Color.clear.frame(width: 80, height: 1)
                Button(action: call) {
                    Image(systemName: "phone.fill")
                        .font(.title)
                        .foregroundStyle(.white)
                        .frame(width: 80, height: 80)
                        .glass(Circle(), tint: .green)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Call")
                Image(systemName: "delete.left.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(width: 80, height: 80)
                    .contentShape(Rectangle())
                    .onTapGesture { if !typed.isEmpty { typed.removeLast() } }
                    .onLongPressGesture { typed = "" }
                    .opacity(typed.isEmpty ? 0 : 1)
                    .accessibilityLabel("Delete")
                    .accessibilityAddTraits(.isButton)
            }
            .padding(.bottom, 24)
        }
        .sensoryFeedback(.impact(weight: .light), trigger: typed)
        .confirmationDialog(
            offering.map { model.contacts.displayName($0) } ?? "",
            isPresented: Binding(get: { offering != nil }, set: { if !$0 { offering = nil } }),
            titleVisibility: .visible,
            presenting: offering
        ) { number in
            Button("Bubble Audio") { model.call(number) }
            Button("Bubble Video") { model.call(number, video: true) }
        }
    }

    private func call() {
        guard !typed.isEmpty else {
            // As the phone app does: call with nothing typed brings back the last number that I called.
            if let last = model.callLog.lastCalled { typed = last.e164 }
            return
        }
        // Short codes and `*` codes are never Bubble numbers.
        guard typed.filter(\.isNumber).count >= 7, !typed.contains("*"), !typed.contains("#"),
              let number = Numbers.normalize(typed) else { return model.openPhone(typed) }
        Task {
            await model.lookUp([number])
            if model.isOnBubble(number) { offering = number } else { model.openPhone(typed) }
        }
    }
}
