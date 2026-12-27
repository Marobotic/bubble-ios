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
            }
            if !attachments.isEmpty { strip }
            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    Button("Photos", systemImage: "photo.on.rectangle") { showingPhotos = true }
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button("Camera", systemImage: "camera") { showingCamera = true }
                    }
                    Button("Files", systemImage: "folder") { showingFiles = true }
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("Add attachment")
                HStack(alignment: .bottom) {
                    TextField(Wording.bubble, text: $text, axis: .vertical)
                        .lineLimit(1...6)
                        .padding(.vertical, 6)
                    if canSend {
                        Button(action: onSend) {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 28))
                                .foregroundStyle(.white, Color.bubbleBlue)
                        }
                        .accessibilityLabel("Send")
                        .padding(.bottom, 2)
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 3)
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color(.separator)))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.bar)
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
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color(.separator)))
            Button(action: onSend) {
                Text(Wording.sendAsSMS).bold().frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
        }
        .padding(10)
        .background(.bar)
    }
}
