import XCTest
@testable import Tentacle

@MainActor
final class PlaylistShortcutsTests: XCTestCase {
    private let session = ServerSession(server: URL(string: "https://jellyfin.invalid")!, token: "token",
                                        userID: "user", username: "User", deviceID: "device")
    private func item(_ id: String, type: String = "Playlist") throws -> MusicItem {
        try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject:
            ["Id": id, "Name": "Same name", "Type": type]))
    }
    private func store(_ root: URL) -> DownloadStore {
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session)
        return store
    }

    func testPlaylistPickerFetchesAllPagesAndKeepsDuplicateNamesDistinct() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var library = ShortcutPlaylistLibrary(session: session, downloads: store(root), offline: false)
        var starts: [Int] = []
        library.fetchPage = { start in
            starts.append(start)
            return ItemPage(items: [try self.item("\(start)")], totalRecordCount: 2)
        }
        let entities = try await library.playlists().map { PlaylistEntity(item: $0, session: session) }
        XCTAssertEqual(starts, [0, 1])
        XCTAssertEqual(entities.map(\.name), ["Same name", "Same name"])
        XCTAssertNotEqual(entities[0].id, entities[1].id)
    }

    func testOfflinePickerAndPlaybackNeverFetchAndPreservePlaylistOrder() async throws {
        try await checkSavedPlaylist(offline: true)
    }

    func testServerFailureFallsBackToDownloadedPlaylist() async throws {
        try await checkSavedPlaylist(offline: false)
    }

    private func checkSavedPlaylist(offline: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = store(root)
        let first = try item("first", type: "Audio"), second = try item("second", type: "Audio")
        let file = root.appendingPathComponent("fixture.mp3")
        try Data([1, 2, 3]).write(to: file)
        try downloads.importFile(file, item: first)
        try downloads.importFile(file, item: second)
        let playlist = try item("playlist")
        downloads.start([second, first], collection: playlist, client: JellyfinClient(session: session))
        var library = ShortcutPlaylistLibrary(session: session, downloads: downloads, offline: offline)
        library.fetchPage = { _ in
            if offline { XCTFail("Offline picker must not contact Jellyfin") }
            throw URLError(.notConnectedToInternet)
        }
        library.fetchTracks = { _ in
            if offline { XCTFail("Offline playback must not contact Jellyfin") }
            throw URLError(.notConnectedToInternet)
        }
        let lists = try await library.playlists()
        XCTAssertEqual(lists.map(\.id), [playlist.id])
        let tracks = try await library.tracks(for: PlaylistEntity(item: playlist, session: session))
        XCTAssertEqual(tracks.map(\.id), [second.id, first.id])
    }

    func testWrongAccountIsRejectedBeforeFetching() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var library = ShortcutPlaylistLibrary(session: session, downloads: store(root), offline: false)
        library.fetchTracks = { _ in XCTFail("Wrong account must not fetch songs"); return [] }
        let other = ServerSession(server: session.server, token: session.token, userID: "other",
                                  username: "Other", deviceID: session.deviceID)
        do {
            _ = try await library.tracks(for: PlaylistEntity(item: item("playlist"), session: other))
            XCTFail("Expected account error")
        } catch { XCTAssertEqual(error as? PlaylistShortcutError, .accountChanged) }
    }

    func testOnlinePlaybackUsesPlaylistIDAndRejectsEmptyPlaylist() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var library = ShortcutPlaylistLibrary(session: session, downloads: store(root), offline: false)
        library.fetchTracks = { item in
            XCTAssertEqual(item.id, "playlist")
            XCTAssertEqual(item.type, "Playlist")
            return []
        }
        do {
            _ = try await library.tracks(for: PlaylistEntity(item: item("playlist"), session: session))
            XCTFail("Expected empty playlist error")
        } catch { XCTAssertEqual(error as? PlaylistShortcutError, .empty) }
    }
}
