import SwiftUI

struct OfflineBanner: View {
    @EnvironmentObject private var connection: ConnectionStatus
    var body: some View {
        if connection.isOffline || !connection.unavailableServers.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "wifi.slash")
                Text(connection.isOffline ? "No connection — only saved music is available." : "A server is unavailable — its saved music is still available.")
                    .font(.footnote)
                Spacer(minLength: 0)
                Button("Retry") {
                    Task {
                        await CombinedLibraryCache.shared.invalidate()
                        connection.retry()
                    }
                }.font(.footnote.bold()).frame(minHeight: 44)
            }.padding(.horizontal).background(.bar)
                .accessibilityElement(children: .contain)
        }
    }
}
