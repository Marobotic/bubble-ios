import BubbleCore
import ContactsUI
import SafariServices
import SwiftUI
import UniformTypeIdentifiers

// System screens wrapped for SwiftUI.

struct WebLink: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

/// The camera, for a photo or a video.
struct CameraView: UIViewControllerRepresentable {
    var onPicked: (URL, String) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let parent: CameraView
        init(_ parent: CameraView) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let movie = info[.mediaURL] as? URL {
                parent.onPicked(movie, "video/quicktime")
            } else if let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.85) {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
                if (try? data.write(to: file)) != nil { parent.onPicked(file, "image/jpeg") }
            }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

/// The system contact editor. A contact in the address book is edited in place (the system saves it);
/// a new one is prefilled. `onSave` is for sample data, whose contacts are not in the address book.
struct ContactEditor: UIViewControllerRepresentable {
    var contact: Contact
    var onSave: (Contact) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UINavigationController {
        if !Backend.useSampleData,
           let stored = try? CNContactStore().unifiedContact(withIdentifier: contact.id,
                                                             keysToFetch: [CNContactViewController.descriptorForRequiredKeys()]) {
            let viewer = CNContactViewController(for: stored)
            viewer.contactStore = CNContactStore()
            viewer.allowsEditing = true
            let close = dismiss
            viewer.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in close() })
            return UINavigationController(rootViewController: viewer)
        }
        let card = CNMutableContact()
        card.givenName = contact.givenName
        card.familyName = contact.familyName
        card.imageData = contact.photo
        card.phoneNumbers = contact.numbers.filter { !$0.isLent }.map {
            CNLabeledValue(label: $0.label == "mobile" ? CNLabelPhoneNumberMobile : $0.label,
                           value: CNPhoneNumber(stringValue: $0.raw))
        }
        let editor = CNContactViewController(forNewContact: card)
        editor.delegate = context.coordinator
        return UINavigationController(rootViewController: editor)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, CNContactViewControllerDelegate {
        private let parent: ContactEditor
        init(_ parent: ContactEditor) { self.parent = parent }

        func contactViewController(_ viewController: CNContactViewController, didCompleteWith card: CNContact?) {
            if Backend.useSampleData, let card {
                var saved = parent.contact
                saved.givenName = card.givenName
                saved.familyName = card.familyName
                saved.numbers = card.phoneNumbers.map {
                    let label = $0.label.map { CNLabeledValue<CNPhoneNumber>.localizedString(forLabel: $0) } ?? "phone"
                    return Contact.LabeledNumber(label: label, raw: $0.value.stringValue)
                }
                if card.isKeyAvailable(CNContactImageDataKey) { saved.photo = card.imageData }
                parent.onSave(saved)
            }
            parent.dismiss()
        }
    }
}
