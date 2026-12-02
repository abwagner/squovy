import SwiftUI

struct DownloadProgressView: View {
    @EnvironmentObject var downloads: DownloadStore
    var collectionID: String? = nil
    private var status: CollectionDownloadProgress? {
        if let collectionID { return downloads.collectionProgress[collectionID] }
        return downloads.isDownloading ? CollectionDownloadProgress(completed: downloads.completed, requested: downloads.requested, fraction: downloads.progress) : nil
    }
    var body: some View {
        if let status {
            VStack(spacing: 8) {
                ProgressView(value: status.fraction)
                HStack {
                    Text("\(status.completed) of \(status.requested) songs saved")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(collectionID == nil ? "Cancel all" : "Cancel download") {
                        if let collectionID { downloads.cancel(collectionID: collectionID) }
                        else { downloads.cancel() }
                    }.font(.caption).buttonStyle(.borderless)
                }
                if collectionID == nil {
                    Text("Downloads continue when you lock your phone or switch apps. Saved selections retry missing songs automatically; turn off offline saving to stop maintaining a selection.").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 8)
        }
    }
}
