import BubbleCore
import SwiftUI

struct CallView: View {
    @Environment(AppModel.self) private var model
    @State private var corner = Alignment.topTrailing
    @State private var drag = CGSize.zero

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let call = model.call {
                if showsRemote(call) {
                    CallVideoSurface(isLocal: false, mediaReady: call.mediaReady).ignoresSafeArea()
                }
                if call.videoOn { preview(call) }
                controls(call)
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        // Held to the ear the screen goes off; during video it stays on.
        .onChange(of: model.call.map { !$0.videoOn && !$0.speaker }, initial: true) { _, atEar in
            UIDevice.current.isProximityMonitoringEnabled = atEar == true
            UIApplication.shared.isIdleTimerDisabled = model.call?.videoOn == true
        }
        .onDisappear {
            UIDevice.current.isProximityMonitoringEnabled = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    /// Their video covers the screen once there is a connection to carry it.
    private func showsRemote(_ call: ActiveCall) -> Bool {
        guard call.remoteVideoOn, case .connected = call.state else { return false }
        return true
    }

    private func preview(_ call: ActiveCall) -> some View {
        GeometryReader { geometry in
            CallVideoSurface(isLocal: true, frontCamera: call.frontCamera, mediaReady: call.mediaReady)
                .frame(width: 104, height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .offset(drag)
                .gesture(
                    DragGesture(coordinateSpace: .named("call"))
                        .onChanged { drag = $0.translation }
                        .onEnded { value in
                            let left = value.location.x < geometry.size.width / 2
                            let top = value.location.y < geometry.size.height / 2
                            withAnimation(.spring(duration: 0.3)) {
                                corner = Alignment(horizontal: left ? .leading : .trailing, vertical: top ? .top : .bottom)
                                drag = .zero
                            }
                        })
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner)
                .accessibilityLabel("Your camera")
        }
        .coordinateSpace(.named("call"))
        .padding(16)
        // Keeps the preview clear of the buttons.
        .padding(.bottom, 190)
        .zIndex(1)
    }

    private func controls(_ call: ActiveCall) -> some View {
        let calls = model.graph.calls
        let name = model.contacts.displayName(call.peer)
        return VStack(spacing: 10) {
            if !showsRemote(call) {
                Avatar(name: name, photo: model.contacts.first(with: call.peer)?.photo, size: 120)
                    .padding(.top, 40)
            }
            Text(name).font(.title.weight(.semibold))
            if call.remoteMuted {
                Label("Muted", systemImage: "mic.slash.fill").font(.footnote).opacity(0.8)
            }
            Group {
                if call.onHold { Text("On hold") } else { status(call.state) }
            }
            .font(.subheadline)
            .opacity(0.8)
            Spacer()
            HStack(spacing: 18) {
                control("Mute", "mic.slash.fill", on: call.muted) { await calls.setMuted(!call.muted) }
                control("Speaker", "speaker.wave.3.fill", on: call.speaker) { await calls.setSpeaker(!call.speaker) }
                control("Video", "video.fill", on: call.videoOn) { await calls.setVideo(!call.videoOn) }
                if call.videoOn {
                    control("Flip", "arrow.triangle.2.circlepath.camera.fill", on: false) { await calls.flipCamera() }
                }
            }
            HStack(spacing: 80) {
                Button {
                    Task { await calls.end() }
                } label: {
                    Image(systemName: "phone.down.fill")
                        .font(.title)
                        .frame(width: 72, height: 72)
                        .background(Color.red, in: Circle())
                }
                .accessibilityLabel("End call")
                if call.direction == .incoming && call.state == .ringing {
                    Button {
                        Task { await calls.answer() }
                    } label: {
                        Image(systemName: "phone.fill")
                            .font(.title)
                            .frame(width: 72, height: 72)
                            .background(Color.green, in: Circle())
                    }
                    .accessibilityLabel("Answer")
                }
            }
            .padding(.top, 16)
        }
        .padding(.bottom, 24)
    }

    @ViewBuilder private func status(_ state: ActiveCall.State) -> some View {
        switch state {
        case .dialing: Text("Calling…")
        case .ringing: Text("Ringing…")
        case .connecting: Text("Connecting…")
        case .connected(let since):
            TimelineView(.periodic(from: since, by: 1)) { context in
                Text(context.date.timeIntervalSince(since).clock).monospacedDigit()
            }
        case .ended: Text("Call ended")
        }
    }

    private func control(_ title: String, _ symbol: String, on: Bool, action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(on ? Color.black : Color.white)
                    .frame(width: 64, height: 64)
                    .background(on ? Color.white : Color.white.opacity(0.2), in: Circle())
                Text(title).font(.caption)
            }
        }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
