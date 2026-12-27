import BubbleCore
import SwiftUI

struct CallsView: View {
    @Environment(AppModel.self) private var model
    @State private var missedOnly = false
    @State private var path: [Route] = []

    var body: some View {
        NavigationStack(path: $path) {
            List(model.callLog.filter { !missedOnly || $0.missed }) { entry in
                HStack {
                    Button {
                        model.call(entry.number, video: entry.video)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.contacts.displayName(entry.number))
                                    .font(.headline)
                                    .foregroundStyle(entry.missed ? Color.red : Color.primary)
                                Label(entry.video ? "Bubble Video" : "Bubble Audio",
                                      systemImage: entry.video ? "video.fill"
                                          : entry.direction == .outgoing ? "phone.arrow.up.right.fill" : "phone.arrow.down.left.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(entry.date.listLabel).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button("Info", systemImage: "info.circle") {
                        path.append(.card(CardTarget(number: entry.number)))
                    }
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .buttonStyle(.borderless)
                }
                .swipeActions {
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        Task { await model.graph.calls.deleteLogEntry(entry.id) }
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Recents")
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Filter", selection: $missedOnly) {
                        Text("All").tag(false)
                        Text("Missed").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 180)
                }
            }
            .navigationDestination(for: Route.self) { RouteView(route: $0) }
        }
    }
}
