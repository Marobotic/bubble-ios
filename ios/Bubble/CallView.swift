import BubbleCore
import SwiftUI

/// Audio or video, either way, at any time. Their picture fills the screen; everything else floats on it.
struct CallView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.layoutDirection) private var direction
    /// Of my picture. Left and right are those of the screen, in every language.
    @State private var corner = Tour.shows("call-video-tile") ? Alignment.bottomTrailing : .bottomLeading
    @State private var drag = CGSize.zero
    /// A while without a touch puts the buttons away, and a tap on the video brings them back.
    @State private var controlsHidden = false
    /// Inside the safe areas.
    @State private var room = CGSize(width: 390, height: 760)
    /// Height of what stands at the top.
    @State private var under: CGFloat = 0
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
                        .accessibilityLabel("Their video")
                    // Only while there are no buttons: on iOS 27.0.1 it takes the touches on them too, although it stands below, and then nobody can hang up.
                    if controlsHidden {
                        Color.clear
                            .contentShape(Rectangle())
                            .ignoresSafeArea()
                            .onTapGesture { hideControls(false) }
                            .accessibilityHidden(true)
                            .transition(.identity)
                    }
                }
                if call.videoOn && isConnected(call) { preview(call).transition(.scale(scale: 1.6, anchor: .bottomLeading).combined(with: .opacity)) }
                controls(call)
                if hasColumn(call) { column(call) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { room = $0 }
        .task(id: Attention(model.call, hidden: controlsHidden)) {
            // Never taken away from somebody using VoiceOver, or while there is nothing to look at.
            guard !controlsHidden, model.call.map(showsRemote) == true, !UIAccessibility.isVoiceOverRunning, !Tour.keepsCallButtons else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { hideControls(true) }
        }
        .animation(.spring(duration: 0.4), value: model.call.map(isConnected))
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        // Held to the ear the screen goes off. Whether it does by itself: `Runtime.updateSleep`.
        .onChange(of: model.call.map { !$0.showsVideo && !$0.speaker }, initial: true) { _, atEar in
            UIDevice.current.isProximityMonitoringEnabled = atEar == true
        }
        // There when it connects, and when their picture comes or goes.
        .onChange(of: model.call.map(isConnected)) { hideControls(false) }
        .onChange(of: model.call.map(showsRemote)) { hideControls(false) }
        .onChange(of: model.call.map { $0.showsVideo && isConnected($0) } == true, initial: true) { _, pictures in AppDelegate.turns = pictures }
        .onDisappear {
            AppDelegate.turns = false
            UIDevice.current.isProximityMonitoringEnabled = false
        }
    }

    /// What keeps the buttons on the screen for a while longer.
    private struct Attention: Equatable {
        var hidden: Bool, picture: Bool?, muted: Bool?, camera: Bool?, speaker: Bool?

        init(_ call: ActiveCall?, hidden: Bool) {
            self.hidden = hidden
            picture = call?.remoteVideoOn
            muted = call?.muted
            camera = call?.videoOn
            speaker = call?.speaker
        }
    }

    private func hideControls(_ hide: Bool) { withAnimation(.spring(duration: 0.35)) { controlsHidden = hide } }
    private func hidden(_ call: ActiveCall) -> Bool { controlsHidden && showsRemote(call) }

    /// With a picture the buttons stand at the right edge. A call that rings has its own.
    private func hasColumn(_ call: ActiveCall) -> Bool { call.showsVideo && !(call.direction == .incoming && call.state == .ringing) }

    private var isRightToLeft: Bool { direction == .rightToLeft }
    private var isWide: Bool { room.width > room.height }
    /// Of a button in the column: five, the gaps between them, and the wider one before End have to fit.
    private var key: CGFloat { max(36, min(56, (room.height - 28) / 6.05)) }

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
                .overlay {
                    if call.videoPaused {
                        Image(systemName: "pause.fill").font(.title2)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.black.opacity(0.5))
                    }
                }
                .frame(width: isWide ? 164 : 112, height: isWide ? 112 : 164)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .contentShape(Rectangle())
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
        // Clear of the name and beside the buttons, and out in the corner without them.
        .padding(.trailing, hidden(call) ? 0 : key + 12)
        .padding(.top, under + 16)
        .padding(.bottom, 16)
        .environment(\.layoutDirection, .leftToRight)
        .zIndex(1)
    }

    // MARK: Around it

    private func controls(_ call: ActiveCall) -> some View {
        let name = model.contacts.displayName(call.peer)
        return VStack(spacing: 10) {
            VStack(spacing: 10) {
                if !hidden(call) { heading(call, name).transition(.move(edge: .top).combined(with: .opacity)) }
                notes(call)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in withAnimation(.spring(duration: 0.35)) { under = height } }
            Spacer()
            if call.direction == .incoming && call.state == .ringing { ringing(call) } else if !hasColumn(call) { buttons(call) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    /// Who it is, how long it has been, and how good the connection is.
    private func heading(_ call: ActiveCall, _ name: String) -> some View {
        VStack(spacing: 10) {
            if showsRemote(call) {
                HStack(alignment: .top) {
                    away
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
                    // Whoever is called decides first.
                    if !(call.direction == .incoming && call.state == .ringing) { away }
                    Spacer()
                    quality(call)
                }
                Avatar(name: name, photo: model.contacts.first(with: call.peer)?.photo, size: 128).padding(.top, 20)
                Text(name).font(.largeTitle.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.6)
                status(call).font(.title3).opacity(0.8)
            }
        }
        // Held sideways the column reaches as high as this.
        .padding(isRightToLeft ? .leading : .trailing, hasColumn(call) && isWide ? key + 12 : 0)
    }

    /// To the rest of the app; the call goes on.
    private var away: some View {
        Button { model.callAway = true } label: {
            Image(systemName: "chevron.down").font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44).glass(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back to Bubble")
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
            if call.remoteMuted, !hidden(call) { note("They are muted", "mic.slash.fill") }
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
                    #if TEST_BUILD
                    if let delay = quality.delay { Text(delay.summary) }
                    #endif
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

    /// The buttons of a call with pictures, one above the other in reach of the thumb. The same on Android: order, sizes, names.
    private func column(_ call: ActiveCall) -> some View {
        let calls = model.graph.calls
        return ZStack(alignment: .bottomTrailing) {
            if !hidden(call) {
                GlassGroup(spacing: 4) {
                    VStack(spacing: key * 0.2) {
                        columnButton("Flip camera", "arrow.triangle.2.circlepath.camera.fill") { await calls.flipCamera() }
                            .disabled(!call.videoOn)
                            .opacity(call.videoOn ? 1 : 0.35)
                        columnButton("Camera", call.videoOn ? "video.fill" : "video.slash.fill", on: call.videoOn) { await calls.setVideo(!call.videoOn) }
                        columnButton("Mute", call.muted ? "mic.slash.fill" : "mic.fill", on: call.muted) { await calls.setMuted(!call.muted) }
                        columnButton("Speaker", call.speaker ? "speaker.wave.3.fill" : "speaker.fill", on: call.speaker) { await calls.setSpeaker(!call.speaker) }
                        columnButton("End", "phone.down.fill", tint: .red) { await calls.end() }
                            .padding(.top, key * 0.25)
                    }
                }
                .transition(.offset(x: key + 40).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .padding([.trailing, .bottom], 16)
        // At the right edge in every language: the thumb does not change sides.
        .environment(\.layoutDirection, .leftToRight)
    }

    /// Dark glass: their picture can be white, and the icons are.
    private func columnButton(_ title: String, _ symbol: String, on: Bool = false, tint: Color = .black.opacity(0.42), action: @escaping () async -> Void) -> some View {
        RoundButton(title: title, symbol: symbol, size: key, showsTitle: false, isOn: on, tint: tint) { Task { await action() } }
    }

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
