import BubbleCore
import SwiftUI

/// Audio or video, either way, at any time. Their picture fills the screen; everything else floats on it.
struct CallView: View {
    @Environment(AppModel.self) private var model
    @State private var corner = Alignment.topTrailing
    @State private var drag = CGSize.zero
    /// A tap on the video puts the buttons away.
    @State private var controlsHidden = false
    @State private var showingDetails = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let call = model.call {
                background(call)
                // Before anybody answers there is only me to look at.
                if call.videoOn && !isConnected(call) {
                    CallVideoSurface(isLocal: true, frontCamera: call.frontCamera, mediaReady: call.mediaReady)
                        .overlay(Color.black.opacity(0.25))
                        .ignoresSafeArea()
                        .accessibilityLabel("Your camera")
                }
                if showsRemote(call) {
                    CallVideoSurface(isLocal: false, mediaReady: call.mediaReady)
                        .ignoresSafeArea()
                        .opacity(call.remoteVideoPaused ? 0.35 : 1)
                        .onTapGesture { withAnimation(.spring(duration: 0.3)) { controlsHidden.toggle() } }
                        .accessibilityLabel("Their video")
                }
                if call.videoOn && isConnected(call) { preview(call).transition(.scale(scale: 1.6, anchor: .topTrailing).combined(with: .opacity)) }
                if !hidden(call) { controls(call).transition(.opacity) }
            }
        }
        .animation(.spring(duration: 0.4), value: model.call.map(isConnected))
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        // Held to the ear the screen goes off, but never while there is a picture on it.
        .onChange(of: model.call.map { !$0.showsVideo && !$0.speaker }, initial: true) { _, atEar in
            UIDevice.current.isProximityMonitoringEnabled = atEar == true
            UIApplication.shared.isIdleTimerDisabled = model.call?.showsVideo == true || Runtime.staysAwake
        }
        .onChange(of: model.call.map(showsRemote)) { _, shows in
            if shows != true { controlsHidden = false }
        }
        .onDisappear {
            UIDevice.current.isProximityMonitoringEnabled = false
            UIApplication.shared.isIdleTimerDisabled = Runtime.staysAwake
        }
    }

    private func hidden(_ call: ActiveCall) -> Bool { controlsHidden && showsRemote(call) }

    private func isConnected(_ call: ActiveCall) -> Bool {
        if case .connected = call.state { return true }
        return false
    }

    /// Their video covers the screen once there is a connection to carry it.
    private func showsRemote(_ call: ActiveCall) -> Bool { call.remoteVideoOn && isConnected(call) }

    /// Their photo, out of focus, when there is no video.
    @ViewBuilder private func background(_ call: ActiveCall) -> some View {
        if let photo = model.contacts.first(with: call.peer)?.photo, let image = UIImage(data: photo) {
            Color.clear
                .overlay { Image(uiImage: image).resizable().scaledToFill().blur(radius: 60).opacity(0.6) }
                .ignoresSafeArea()
        } else {
            LinearGradient(colors: [Color(white: 0.24), Color(white: 0.07)], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
        }
    }

    // MARK: My picture

    private func preview(_ call: ActiveCall) -> some View {
        GeometryReader { geometry in
            CallVideoSurface(isLocal: true, frontCamera: call.frontCamera, mediaReady: call.mediaReady)
                .overlay(alignment: .bottomTrailing) {
                    Button {
                        Task { await model.graph.calls.flipCamera() }
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                            .font(.system(size: 13))
                            .frame(width: 32, height: 32)
                            .glass(Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(6)
                    .accessibilityLabel("Flip camera")
                }
                .overlay {
                    if call.videoPaused {
                        Image(systemName: "pause.fill").font(.title2)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.black.opacity(0.5))
                    }
                }
                .frame(width: 112, height: 164)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .offset(drag)
                .gesture(
                    DragGesture(coordinateSpace: .named("call"))
                        .onChanged { drag = $0.translation }
                        .onEnded { value in
                            let left = value.predictedEndLocation.x < geometry.size.width / 2
                            let top = value.predictedEndLocation.y < geometry.size.height / 2
                            withAnimation(.spring(duration: 0.35, bounce: 0.2)) {
                                corner = Alignment(horizontal: left ? .leading : .trailing, vertical: top ? .top : .bottom)
                                drag = .zero
                            }
                        })
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner)
                .accessibilityLabel("Your camera")
        }
        .coordinateSpace(.named("call"))
        .padding(.horizontal, 16)
        // Clear of the name and the buttons, and out in the corner without them.
        .padding(.top, hidden(call) ? 8 : 76)
        .padding(.bottom, hidden(call) ? 8 : 130)
        .zIndex(1)
    }

    // MARK: Around it

    private func controls(_ call: ActiveCall) -> some View {
        let name = model.contacts.displayName(call.peer)
        return VStack(spacing: 10) {
            if showsRemote(call) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(name).font(.headline)
                        status(call).font(.subheadline).opacity(0.8)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .glass(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    Spacer()
                    quality(call)
                }
            } else {
                HStack {
                    Spacer()
                    quality(call)
                }
                Avatar(name: name, photo: model.contacts.first(with: call.peer)?.photo, size: 128).padding(.top, 20)
                Text(name).font(.largeTitle.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.6)
                status(call).font(.title3).opacity(0.8)
            }
            notes(call)
            Spacer()
            if call.direction == .incoming && call.state == .ringing { ringing(call) } else { buttons(call) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    @ViewBuilder private func status(_ call: ActiveCall) -> some View {
        if call.onHold {
            Text("On hold")
        } else {
            switch call.state {
            case .dialing: Text("Calling…")
            case .ringing: Text(call.direction == .incoming ? (call.videoOn ? "Bubble Video" : "Bubble Audio") : "Ringing…")
            case .connecting: Text("Connecting…")
            case .connected(let since):
                TimelineView(.periodic(from: since, by: 1)) { context in
                    Text(context.date.timeIntervalSince(since).clock).monospacedDigit()
                }
            case .ended: Text("Call ended")
            }
        }
    }

    /// What is not as it should be, in words.
    private func notes(_ call: ActiveCall) -> some View {
        VStack(spacing: 6) {
            if call.videoPaused {
                note("Poor connection: video paused", "wifi.exclamationmark")
            } else if call.quality?.level == .poor {
                note("Poor connection", "wifi.exclamationmark")
            }
            if call.remoteVideoPaused { note("Their video is paused", "video.slash.fill") }
            if call.remoteMuted { note("They are muted", "mic.slash.fill") }
        }
        .animation(.spring(duration: 0.3), value: call.videoPaused)
        .animation(.spring(duration: 0.3), value: call.remoteMuted)
    }

    private func note(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glass()
            .transition(.scale(scale: 0.8).combined(with: .opacity))
    }

    // MARK: Quality

    /// How good the call is, and how good it may be. The menu grows out of the button.
    @ViewBuilder private func quality(_ call: ActiveCall) -> some View {
        if let quality = call.quality, isConnected(call) {
            Menu {
                Picker("Video quality", selection: Binding(
                    get: { call.videoQuality },
                    set: { choice in Task { await model.graph.calls.setQuality(choice) } })) {
                    ForEach(VideoQuality.allCases) { Text($0.title).tag($0) }
                }
                Section("This call") {
                    if let sending = quality.sending { Text("Sending \(sending.summary)") }
                    if let receiving = quality.receiving { Text("Receiving \(receiving.summary)") }
                    Text("\(quality.network.rawValue), \(ByteCountFormatter.string(fromByteCount: Int64(quality.bytes), countStyle: .file)) used")
                }
                BlockButtons(model: model, numbers: [call.peer], name: model.contacts.displayName(call.peer), call: true)
            } label: {
                Image(systemName: "cellularbars", variableValue: [0.3, 0.6, 1][quality.level.rawValue])
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle([Color.red, .yellow, .white][quality.level.rawValue])
                    .frame(width: 44, height: 44)
                    .glass(Circle())
            }
            .accessibilityLabel("Connection \(["poor", "fair", "good"][quality.level.rawValue]). Video quality")
        } else if call.direction == .incoming && call.state == .ringing {
            Menu {
                BlockButtons(model: model, numbers: [call.peer], name: model.contacts.displayName(call.peer), call: true)
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44).glass(Circle())
            }
            .accessibilityLabel("More")
        }
    }

    // MARK: Buttons

    private func buttons(_ call: ActiveCall) -> some View {
        let calls = model.graph.calls
        return GlassGroup(spacing: 10) {
            HStack(alignment: .top) {
                button("Speaker", call.speaker ? "speaker.wave.3.fill" : "speaker.fill", on: call.speaker) { await calls.setSpeaker(!call.speaker) }
                button("Camera", call.videoOn ? "video.fill" : "video.slash.fill", on: call.videoOn) { await calls.setVideo(!call.videoOn) }
                button("Mute", call.muted ? "mic.slash.fill" : "mic.fill", on: call.muted) { await calls.setMuted(!call.muted) }
                RoundButton(title: "End", symbol: "phone.down.fill", size: 62, tint: .red) { Task { await calls.end() } }
                    .frame(maxWidth: .infinity)
            }
            .padding(.vertical, 6)
        }
    }

    private func button(_ title: String, _ symbol: String, on: Bool, action: @escaping () async -> Void) -> some View {
        RoundButton(title: title, symbol: symbol, size: 62, isOn: on) { Task { await action() } }
            .frame(maxWidth: .infinity)
    }

    /// Within the app; when it is closed the system's own screen rings.
    private func ringing(_ call: ActiveCall) -> some View {
        let calls = model.graph.calls
        return VStack(spacing: 26) {
            if call.videoOn {
                Button {
                    Task { await calls.setVideo(false) }
                } label: {
                    Label("Answer without my camera", systemImage: "video.slash.fill")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 18)
                        .frame(minHeight: 44)
                        .glass()
                }
                .buttonStyle(.plain)
            }
            HStack {
                RoundButton(title: "Decline", symbol: "phone.down.fill", size: 76, tint: .red) { Task { await calls.end() } }
                Spacer()
                RoundButton(title: "Answer", symbol: call.videoOn ? "video.fill" : "phone.fill", size: 76, tint: .green) {
                    Task { await calls.answer() }
                }
            }
            .padding(.horizontal, 32)
        }
        .padding(.bottom, 12)
    }
}
