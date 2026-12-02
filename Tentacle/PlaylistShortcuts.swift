import AppIntents
import Foundation

struct PlaylistEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Playlist"
    static var defaultQuery = PlaylistQuery()
    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    init(id: String, name: String) { self.id = id; self.name = name }

    init(item: MusicItem, session: ServerSession) {
        // Bind saved shortcuts to the account, rather than a potentially reused server item ID.
        id = Self.scope(session) + ":" + item.id
        name = item.name
    }

    static func scope(_ session: ServerSession) -> String {
        DownloadStore.digest(session.server.absoluteString + "|" + session.userID)
    }
}

enum PlaylistShortcutError: LocalizedError {
    case signIn, empty, accountChanged
    var errorDescription: String? {
        switch self {
        case .signIn: "Open Squovy and sign in to Jellyfin first."
        case .empty: "This playlist has no playable songs. Connect to Jellyfin or download its songs in Squovy."
        case .accountChanged: "Your Jellyfin account changed. Choose the playlist again in Shortcuts."
        }
    }
}

/// Shared by the system picker and playback, including saved playlists without a server connection.
@MainActor
struct ShortcutPlaylistLibrary {
    let session: ServerSession
    let downloads: DownloadStore
    let offline: Bool
    let sources: [ServerSession]
    var fetchPage: (Int) async throws -> ItemPage
    var fetchTracks: (MusicItem) async throws -> [MusicItem]

    init(session: ServerSession, downloads: DownloadStore, offline: Bool, client: JellyfinClient? = nil) {
        self.session = session
        self.downloads = downloads
        self.offline = offline
        let client = client ?? JellyfinClient(session: session)
        sources = client.librarySessions ?? []
        fetchPage = { try await client.page(section: .playlists, start: $0) }
        fetchTracks = { try await client.tracks(in: $0) }
    }

    func playlists() async throws -> [MusicItem] {
        var saved: [MusicItem] = []
        while true {
            let page = downloads.offlinePage(section: .playlists, start: saved.count)
            saved += page.items
            if page.items.isEmpty || saved.count >= page.totalRecordCount { break }
        }
        if offline { return saved }
        do {
            var items: [MusicItem] = []
            var total = 1
            repeat {
                try Task.checkCancellation()
                let page = try await fetchPage(items.count)
                guard !page.items.isEmpty else { break }
                items += page.items
                total = page.totalRecordCount
            } while items.count < total
            return items
        } catch {
            if error is CancellationError { throw error }
            guard !saved.isEmpty else { throw error }
            return saved
        }
    }

    func playlistID(for entity: PlaylistEntity) throws -> String {
        let prefix = PlaylistEntity.scope(session) + ":"
        if entity.id.hasPrefix(prefix) { return String(entity.id.dropFirst(prefix.count)) }
        // Keep automations created before combined libraries working for the same source account.
        for source in sources {
            let legacy = PlaylistEntity.scope(source) + ":"
            if entity.id.hasPrefix(legacy) { return source.connectionID + ":" + entity.id.dropFirst(legacy.count) }
        }
        throw PlaylistShortcutError.accountChanged
    }

    func tracks(for entity: PlaylistEntity) async throws -> [MusicItem] {
        let id = try playlistID(for: entity)
        // Use the ID, never a name: separate playlists can legitimately share a title.
        let item = MusicItem(id: id, name: entity.name, type: "Playlist", album: nil, artists: nil,
                             albumArtist: nil, albumId: nil, indexNumber: nil, parentIndexNumber: nil,
                             runTimeTicks: nil, imageTags: nil, albumPrimaryImageTag: nil)
        let saved = downloads.offlineTracks(in: item)
        let tracks: [MusicItem]
        if offline { tracks = saved }
        else {
            do { tracks = try await fetchTracks(item) }
            catch {
                if error is CancellationError { throw error }
                guard !saved.isEmpty else { throw error }
                return saved
            }
        }
        guard !tracks.isEmpty else { throw PlaylistShortcutError.empty }
        return tracks
    }
}

struct PlaylistQuery: EntityStringQuery {
    @MainActor
    private func entities() async throws -> [PlaylistEntity] {
        let model = AppModel.shared
        guard let session = model.session else { throw PlaylistShortcutError.signIn }
        let items = try await ShortcutPlaylistLibrary(session: session, downloads: model.downloads,
                                                     offline: model.connection.isOffline, client: model.client).playlists()
        guard model.session == session else { throw PlaylistShortcutError.accountChanged }
        return items.map { PlaylistEntity(item: $0, session: session) }
    }

    func suggestedEntities() async throws -> [PlaylistEntity] { try await entities() }
    func entities(matching string: String) async throws -> [PlaylistEntity] {
        try await entities().filter { $0.name.localizedStandardContains(string) }
    }
    func entities(for identifiers: [String]) async throws -> [PlaylistEntity] {
        let entities = try await entities()
        let sources = await MainActor.run { AppModel.shared.servers }
        return identifiers.compactMap { id in
            if let match = entities.first(where: { $0.id == id }) { return match }
            for source in sources {
                let prefix = PlaylistEntity.scope(source) + ":"
                guard id.hasPrefix(prefix) else { continue }
                let scopedID = source.connectionID + ":" + id.dropFirst(prefix.count)
                if let match = entities.first(where: { $0.id.hasSuffix(":" + scopedID) }) {
                    return PlaylistEntity(id: id, name: match.name)
                }
            }
            return nil
        }
    }
}

struct OpenTentacleIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Squovy"
    static var description = IntentDescription("Open your Squovy music library.")
    static var openAppWhenRun: Bool = true
    func perform() async throws -> some IntentResult { .result() }
}

struct PlayPlaylistIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play Playlist"
    static var description = IntentDescription("Play a Jellyfin playlist without opening Squovy. Downloaded songs can play offline.")
    // AudioPlaybackIntent runs in the app process and permits starting audio in the background.
    // Requiring the foreground here makes Shortcuts ask the user to continue in the app.
    static var openAppWhenRun: Bool = false
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    @Parameter(title: "Playlist") var playlist: PlaylistEntity
    @Parameter(title: "Shuffle", default: false) var shuffle: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$playlist) with Shuffle \(\.$shuffle)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let model = AppModel.shared
        guard let session = model.session else { throw PlaylistShortcutError.signIn }
        let library = ShortcutPlaylistLibrary(session: session, downloads: model.downloads,
                                             offline: model.connection.isOffline, client: model.client)
        let tracks = try await library.tracks(for: playlist)
        guard model.session == session else { throw PlaylistShortcutError.accountChanged }
        if shuffle {
            let id = try library.playlistID(for: playlist)
            model.player.playShuffled(tracks, mode: PlaylistPlaybackPreferences.mode(for: id, session: session))
        } else { model.player.play(tracks) }
        model.shortcutPlaybackRequest = UUID()
        return .result()
    }
}

struct TentacleShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenTentacleIntent(), phrases: ["Open \(.applicationName)"],
                    shortTitle: "Open Squovy", systemImageName: "music.note.house")
        AppShortcut(intent: PlayPlaylistIntent(), phrases: ["Play a playlist in \(.applicationName)",
                    "Play \(\.$playlist) in \(.applicationName)"],
                    shortTitle: "Play Playlist", systemImageName: "music.note.list")
    }
}
