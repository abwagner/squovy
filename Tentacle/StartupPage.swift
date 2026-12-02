import Foundation

enum StartupPage: String, CaseIterable, Identifiable {
    case playlists = "Playlists"
    case albums = "Albums"
    case artists = "Artists"
    case settings = "Settings"
    var id: String { rawValue }
    var tab: String { rawValue }
}
