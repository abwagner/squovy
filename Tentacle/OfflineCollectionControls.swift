import SwiftUI

struct OfflineCollectionControls: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var downloads: DownloadStore
    @EnvironmentObject var connection: ConnectionStatus
    let item: MusicItem
    let items: [MusicItem]
    let canSave: Bool
    private var saved: OfflineCollection? { downloads.collection(for: item) }
    private var collectionID: String { downloads.collectionID(for: item) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Save for offline listening", isOn: Binding(get: { saved != nil }, set: { save in
                if save {
                    if let client = model.client { downloads.start(items, collection: item, client: client) }
                } else { downloads.removeCollection(collectionID) }
            })).toggleStyle(.switch)
                .disabled(saved == nil && (!canSave || connection.isOffline || items.isEmpty || model.client == nil))
            if saved == nil && !canSave && !items.isEmpty {
                Text("Connect and refresh to save this entire selection independently.").font(.caption).foregroundStyle(.secondary)
            }
        }
        DownloadProgressView(collectionID: collectionID)
    }
}

struct OfflineItemSummary: View {
    @EnvironmentObject var downloads: DownloadStore
    let item: MusicItem
    var body: some View {
        if let collection = downloads.collection(for: item) {
            Text("Saved \(downloads.kind(of: collection).singular) · \(downloads.storage(for: collection).label)")
                .font(.caption).foregroundStyle(.mint)
        }
    }
}
