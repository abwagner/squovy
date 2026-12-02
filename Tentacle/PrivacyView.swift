import SwiftUI

struct PrivacyView: View {
    var body: some View {
        List {
            Section("Your privacy") {
                Text("Your music stays on your iPhone or your Jellyfin server. Squovy has no advertising, analytics, or tracking. Apple may process diagnostics according to your device settings.")
            }
            Section("Stored on your iPhone") {
                Text("• Session tokens are saved in Keychain; passwords are never saved.")
                Text("• Music, artwork, library metadata, and preferences are stored locally.")
                Text("• Disconnecting a server removes its login and hides its saved music without deleting the files.")
                Text("• Turn off Save for offline listening to remove a selection’s files; shared files stay while another saved selection needs them.")
            }
            Section("Connections") {
                Text("Squovy only supports HTTPS connections. Your Jellyfin server receives login, library, playlist, playback, and download requests, plus an app-generated device identifier. Its operator controls its logs and storage. Your network or VPN must allow access to the server.")
            }
            Section("Optional recommendations") {
                Text("When enabled, your own HTTPS recommendation companion receives your Jellyfin access token to verify your account, song identifiers, and thumbs ratings. Ratings are stored there for your Jellyfin account and the original mix seed. AudioMuse analyzes music from your server. Squovy does not provide a recommendation service.")
            }
            Section("Optional content review") {
                Text("Child-friendly listening reads review tags from your Jellyfin library. If you run the separate review tool, lyrics are processed by the private model you configure and reports are stored on that worker. Optional LRCLIB lookups send track titles, artists, albums and durations to lrclib.net. Squovy does not provide an analysis service.")
            }
            Section("Bug reports") {
                if BugReportReceiver.configured != nil {
                    Text("When you tap Send report, Squovy support stores your description, app and iOS versions, and any screenshot you explicitly include in a private support tracker. Review attachments for private information. To request deletion, email support@tentacleplayer.app with the report reference.")
                }
                Text("For TestFlight builds, beta feedback goes through Apple. Apple may share your name, email address, screenshots, and diagnostics with the developer according to its TestFlight privacy terms.")
                Text("You can also email reports to support@tentacleplayer.app. You can review the message before sending. Reports include your description and the app and iOS versions; you can remove the screenshot before sending. Review it for private information before sending. Logs, credentials, and listening history are not collected for reports.")
            }
        }
        .navigationTitle("Privacy")
        .navigationBarTitleDisplayMode(.inline)
    }
}
