import Foundation

enum PlaylistPlaybackPreferences {
    private static func key(_ id: String, session: ServerSession?) -> String {
        "playlist-shuffle:" + (session.map(AccountIdentity.id) ?? "offline") + ":" + id
    }
    static func mode(for id: String, session: ServerSession?) -> ShuffleMode {
        ShuffleMode(rawValue: UserDefaults.standard.string(forKey: key(id, session: session)) ?? "") ?? .songs
    }
    static func set(_ mode: ShuffleMode, for id: String, session: ServerSession?) {
        UserDefaults.standard.set(mode.rawValue, forKey: key(id, session: session))
    }
}
