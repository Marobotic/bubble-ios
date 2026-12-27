import AVKit
import BubbleCore
import SwiftUI

/// A photo, or a video's first frame.
struct MediaThumbnail: View {
    var attachment: Attachment
    @Environment(AppModel.self) private var model
    @State private var picture: UIImage?

    var body: some View {
        Color(.secondarySystemBackground)
            .overlay {
                if let picture {
                    Image(uiImage: picture).resizable().scaledToFill()
                } else if attachment.kind == .photo {
                    ProgressView()
                }
                if attachment.kind == .video {
                    Image(systemName: "play.circle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(Color.white, Color.black.opacity(0.4))
                }
            }
            .clipped()
            .task(id: attachment.id) { await load() }
    }

    /// A failed load is not an error to announce: it is tried again when the bubble reappears.
    private func load() async {
        let source = model.graph.attachments
        if attachment.kind == .photo {
            guard let file = try? await source.file(for: attachment), let full = UIImage(contentsOfFile: file.path) else { return }
            let scale = min(1, 700 / max(full.size.width, full.size.height, 1))
            let size = CGSize(width: full.size.width * scale, height: full.size.height * scale)
            picture = await full.byPreparingThumbnail(ofSize: size) ?? full
        } else if attachment.kind == .video {
            // A sample video may still be being written on first launch.
            for _ in 0..<5 {
                guard let asset = source.asset(for: attachment) else { return }
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                if let frame = try? await generator.image(at: .zero).image {
                    picture = UIImage(cgImage: frame)
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}

/// Media bubbles have no padding; several make a grid.
struct MediaGrid: View {
    var items: [Attachment]
    var onOpen: (Attachment) -> Void
    @Environment(\.photoSpace) private var photoSpace

    var body: some View {
        Group {
            if items.count == 1, let item = items.first {
                let ratio = CGFloat(item.height ?? 4) / CGFloat(max(item.width ?? 3, 1))
                tile(item).frame(width: 220, height: min(max(220 * ratio, 140), 300))
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(114), spacing: 2), count: 2), spacing: 2) {
                    ForEach(items) { tile($0).frame(width: 114, height: 114) }
                }
                .frame(width: 230)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }

    private func tile(_ item: Attachment) -> some View {
        MediaThumbnail(attachment: item)
            .contentShape(Rectangle())
            .onTapGesture { onOpen(item) }
            .zoomSource(item.id, in: photoSpace)
            .accessibilityElement()
            .accessibilityLabel(item.kind == .video ? "Video" : "Photo")
            .accessibilityAddTraits(.isButton)
    }
}

struct MediaViewer: View {
    var items: [Attachment]
    @State var selection: String
    var space: Namespace.ID?
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var shareable: URL?

    var body: some View {
        NavigationStack {
            TabView(selection: $selection) {
                ForEach(items) { item in
                    Page(item: item, current: item.id == selection).tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(Color.black.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    if let shareable { ShareLink(item: shareable) }
                }
            }
            .toolbarBackground(.visible, for: .navigationBar)
            .task(id: selection) {
                shareable = nil
                guard let item = items.first(where: { $0.id == selection }) else { return }
                if item.kind == .photo {
                    shareable = try? await model.graph.attachments.file(for: item)
                } else if let url = model.graph.attachments.asset(for: item)?.url, url.isFileURL {
                    // A video is shared once it is on the phone; viewing it only streams.
                    shareable = url
                }
            }
        }
        .zooms(from: selection, in: space)
    }

    private struct Page: View {
        var item: Attachment
        var current: Bool
        @Environment(AppModel.self) private var model
        @State private var player: AVPlayer?
        @State private var picture: UIImage?
        @State private var zoom: CGFloat = 1
        @GestureState private var pinch: CGFloat = 1

        var body: some View {
            if item.kind == .video {
                VideoPlayer(player: player)
                    .onAppear {
                        // AVPlayer plays as it buffers; it never waits for the whole file.
                        if player == nil, let asset = model.graph.attachments.asset(for: item) {
                            player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                        }
                        if current { player?.play() }
                    }
                    .onChange(of: current) { _, isCurrent in
                        if isCurrent { player?.play() } else { player?.pause() }
                    }
                    .onDisappear { player?.pause() }
            } else {
                Group {
                    if let picture {
                        Image(uiImage: picture).resizable().scaledToFit()
                    } else {
                        ProgressView()
                    }
                }
                .scaleEffect(max(1, zoom * pinch))
                .gesture(
                    MagnifyGesture()
                        .updating($pinch) { value, state, _ in state = value.magnification }
                        .onEnded { zoom = min(max(1, zoom * $0.magnification), 4) })
                .onTapGesture(count: 2) { withAnimation { zoom = zoom > 1 ? 1 : 2 } }
                .task {
                    if let file = try? await model.graph.attachments.file(for: item) {
                        picture = UIImage(contentsOfFile: file.path)
                    }
                }
            }
        }
    }
}

/// Somebody's photo, large.
struct PortraitView: View {
    var photo: Data
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image = UIImage(data: photo) {
                Image(uiImage: image).resizable().scaledToFit()
            }
        }
        .onTapGesture { dismiss() }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Close photo")
    }
}
