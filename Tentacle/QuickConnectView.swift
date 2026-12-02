import SwiftUI

struct QuickConnectDestination: Identifiable {
    let id = UUID()
    let server: URL
}

struct QuickConnectView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let server: URL
    @State private var code: String?
    @State private var error: String?
    @State private var attempt = UUID()
    @State private var cancelled = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    Text(server.absoluteString).font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if let code {
                        Text(code).font(.system(size: 42, weight: .bold, design: .monospaced))
                            .minimumScaleFactor(0.5).lineLimit(1).textSelection(.enabled)
                            .accessibilityLabel("Quick Connect code")
                            .accessibilityValue(code.map(String.init).joined(separator: " "))
                        Text("On a device already signed into this Jellyfin server, open your user menu → Quick Connect and enter this code to authorize Squovy. You can also use Jellyfin in a browser on this iPhone.")
                            .multilineTextAlignment(.center)
                        Link("Open Jellyfin in browser", destination: server)
                    }
                    if let error {
                        Text(error).foregroundStyle(.red).multilineTextAlignment(.center)
                        Button("Get a new code") { attempt = UUID() }.buttonStyle(.borderedProminent)
                    } else {
                        ProgressView(code == nil ? "Requesting a code…" : "Waiting for authorization…")
                    }
                }.padding(28).frame(maxWidth: 520).frame(maxWidth: .infinity)
            }
            .navigationTitle("Quick Connect").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { cancelled = true; dismiss() } } }
        }
        .task(id: attempt) {
            code = nil
            error = nil
            do {
                let client = JellyfinClient.quickConnectClient(server: server, deviceID: model.deviceID)
                let challenge = try await client.initiateQuickConnect()
                try Task.checkCancellation()
                code = challenge.code
                let session = try await client.waitForQuickConnect(challenge)
                try Task.checkCancellation()
                guard !cancelled else { return }
                try model.completeSignIn(session)
            } catch {
                guard !Task.isCancelled else { return }
                code = nil
                self.error = error.localizedDescription
            }
        }
    }
}
