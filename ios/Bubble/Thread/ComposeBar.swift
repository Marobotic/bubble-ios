import BubbleCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ComposeBar: View {
    @Binding var text: String
    @Binding var attachments: [Attachment]
    var replyingTo: String?
    var onCancelReply: () -> Void
    var onSend: () -> Void

    @Environment(AppModel.self) private var model
    @State private var showingPhotos = false
    @State private var showingCamera = false
    @State private var showingFiles = false
    @State private var picked: [PhotosPickerItem] = []

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let replyingTo {
                HStack {
                    Image(systemName: "arrowshape.turn.up.left")
                    Text(replyingTo).lineLimit(1)
                    Spacer()
                    Button("Cancel reply", systemImage: "xmark.circle.fill", action: onCancelReply)
                        .labelStyle(.iconOnly)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glass()
            }
            if !attachments.isEmpty { strip }
            GlassGroup(spacing: 4) { HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    Button("Photos", systemImage: "photo.on.rectangle") { showingPhotos = true }
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button("Camera", systemImage: "camera") { showingCamera = true }
                    }
                    Button("Files", systemImage: "folder") { showingFiles = true }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 19, weight: .medium))
                        // A menu tints its label.
                        .foregroundStyle(Color.primary)
                        .frame(width: 42, height: 42)
                        .glass(Circle())
                }
                .accessibilityLabel("Add attachment")
                HStack(alignment: .bottom) {
                    TextField(Wording.bubble, text: $text, axis: .vertical)
                        .lineLimit(1...6)
                        .padding(.vertical, 10)
                    if canSend {
                        Button(action: onSend) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 32)
                                .background(Color.bubbleBlue, in: Capsule())
                        }
                        .accessibilityLabel("Send")
                        .padding(.bottom, 5)
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 5)
                .glass(RoundedRectangle(cornerRadius: 21, style: .continuous))
                .animation(.spring(duration: 0.25), value: canSend)
            } }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .photosPicker(isPresented: $showingPhotos, selection: $picked, maxSelectionCount: 10,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            model.perform {
                for item in items {
                    let type = item.supportedContentTypes.first
                    guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                    let file = Self.temporaryFile(extension: type?.preferredFilenameExtension ?? "jpg")
                    try data.write(to: file)
                    add(file, mime: type?.preferredMIMEType ?? "image/jpeg")
                }
            }
        }
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            model.perform {
                for source in try result.get() {
                    let scoped = source.startAccessingSecurityScopedResource()
                    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                    let copy = Self.temporaryFile(extension: source.pathExtension)
                    try FileManager.default.copyItem(at: source, to: copy)
                    let mime = UTType(filenameExtension: source.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                    add(copy, mime: mime, name: source.lastPathComponent)
                }
            }
        }
        .fullScreenCover(isPresented: $showingCamera) {
            CameraView { file, mime in add(file, mime: mime) }.ignoresSafeArea()
        }
    }

    private var strip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(attachments) { attachment in
                    Group {
                        if attachment.kind == .photo || attachment.kind == .video {
                            MediaThumbnail(attachment: attachment)
                        } else {
                            VStack {
                                Image(systemName: "doc.fill")
                                Text(attachment.name ?? "File").font(.caption2).lineLimit(1)
                            }
                            .padding(4)
                        }
                    }
                    .frame(width: 72, height: 72)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(alignment: .topTrailing) {
                        Button("Remove", systemImage: "xmark.circle.fill") {
                            attachments.removeAll { $0.id == attachment.id }
                        }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(Color.white, Color.black.opacity(0.6))
                        .padding(2)
                    }
                }
            }
        }
    }

    private func add(_ file: URL, mime: String, name: String? = nil) {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        attachments.append(Attachment(mime: mime, size: size, name: name, url: file))
    }

    private static func temporaryFile(extension ext: String) -> URL {
        let name = UUID().uuidString
        return FileManager.default.temporaryDirectory.appendingPathComponent(ext.isEmpty ? name : "\(name).\(ext)")
    }
}

/// For a number without Bubble: say so, and hand over to the phone's own Messages, which asks once more.
/// Nothing is ever sent as SMS by itself.
struct TextMessageBar: View {
    var name: String
    @Binding var text: String
    var onSend: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Text("\(name) is not on Bubble. SMS costs money.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            TextField(Wording.sms, text: $text, axis: .vertical)
                .lineLimit(1...6)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glass(RoundedRectangle(cornerRadius: 21, style: .continuous))
            Button(action: onSend) {
                Text(Wording.sendAsSMS)
                    .bold()
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .glass(tint: .green)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}
