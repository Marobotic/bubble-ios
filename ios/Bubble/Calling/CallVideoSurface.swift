import SwiftUI

/// Where video is drawn: the call's WebRTC views, or a stand-in on sample data.
struct CallVideoSurface: View {
    var isLocal: Bool
    var frontCamera = true
    /// Changes when the media appears, so the view is looked up again.
    var mediaReady = false

    var body: some View {
        if let media = Runtime.shared.media {
            HostedView(view: isLocal ? media.localView : media.remoteView)
                .background(Color.black)
                .allowsHitTesting(false)
        } else {
            ZStack {
                LinearGradient(colors: isLocal ? [.teal, .indigo] : [.indigo, .black],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(spacing: 6) {
                    Image(systemName: isLocal && !frontCamera ? "camera.fill" : "video.fill")
                    Text(isLocal ? "You" : "Their video").font(.caption)
                }
                .foregroundStyle(Color.white.opacity(0.7))
            }
        }
    }
}

/// Shows a view that somebody else owns. Only to look at: touches are for what lies around it.
private struct HostedView: UIViewRepresentable {
    let view: UIView

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.clipsToBounds = true
        container.isUserInteractionEnabled = false
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        guard view.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }
}
