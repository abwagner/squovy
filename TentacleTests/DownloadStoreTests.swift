import XCTest
@testable import Tentacle

@MainActor
final class DownloadStoreTests: XCTestCase {
    private func track(_ id: String = "song") throws -> MusicItem {
        try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: ["Id":id,"Name":"Offline song","Type":"Audio"]))
    }
    private func session(_ user: String = "one", token: String = "secret") -> ServerSession {
        ServerSession(server: URL(string: "https://music.example.com")!, token: token, userID: user, username: user, deviceID: "device")
    }
    func testDownloadsSurviveRestartAndTokenRefreshWithoutPersistingCredentials() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session())
        let source = root.appendingPathComponent("source")
        try Data([1,2,3,4]).write(to: source)
        let song = try track("../unsafe-id")
        try store.importFile(source, item: song)
        let local = try XCTUnwrap(store.localURL(for: song))
        XCTAssertEqual(local.pathExtension, "mp3")
        XCTAssertEqual(try Data(contentsOf: local), Data([1,2,3,4]))
        let index = try Data(contentsOf: local.deletingLastPathComponent().appendingPathComponent("index.json"))
        XCTAssertFalse(String(decoding: index, as: UTF8.self).contains("secret"))
        let reopened = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        reopened.configure(session: session(token: "refreshed-token"))
        XCTAssertEqual(reopened.localURL(for: song), local)
        XCTAssertEqual(reopened.totalBytes, 4)
        reopened.remove(song)
        XCTAssertNil(reopened.localURL(for: song))
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
    }
    func testRefreshAddsLoudnessMetadataWithoutRedownloadingSavedAudio() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transfers = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transfers)
        let account = session()
        let client = JellyfinClient(session: account)
        store.configure(session: account)
        let source = root.appendingPathComponent("source")
        try Data([1, 2, 3]).write(to: source)
        var song = try track()
        try store.importFile(source, item: song)
        let playlist = MusicItem.playlist(id: "playlist", name: "Saved")
        store.start([song], collection: playlist, client: client)
        let saved = try XCTUnwrap(store.collections.first)
        let file = try XCTUnwrap(store.localURL(for: song))
        song.normalizationGain = -6
        song.albumNormalizationGain = -4
        song.tags = ["tentacle-child-v1:allowed:1700000000:track:123"]
        store.refreshSavedCollection(saved, items: [song], client: client)
        XCTAssertEqual(store.savedItem(id: song.id)?.normalizationGain, -6)
        XCTAssertTrue(transfers.requests.isEmpty)
        XCTAssertEqual(store.localURL(for: song), file)
        let reopened = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        reopened.configure(session: account)
        XCTAssertEqual(reopened.savedItem(id: song.id)?.albumNormalizationGain, -4)
        XCTAssertEqual(reopened.savedItem(id: song.id)?.tags, song.tags)
        song.tags = []
        store.refreshSavedCollection(saved, items: [song], client: client)
        XCTAssertEqual(store.savedItem(id: song.id)?.tags, [])
        XCTAssertTrue(transfers.requests.isEmpty)
    }

    func testOfflineFilesAreIsolatedByAccountAndSignOutHidesThem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session())
        let source = root.appendingPathComponent("source")
        try Data([1]).write(to: source)
        let song = try track()
        try store.importFile(source, item: song)
        store.configure(session: session("two"))
        XCTAssertNil(store.localURL(for: song))
        XCTAssertTrue(store.savedTracks.isEmpty)
        store.configure(session: session())
        XCTAssertNotNil(store.localURL(for: song))
        store.configure(session: nil)
        XCTAssertNil(store.localURL(for: song))
    }
    func testMissingAndEmptyFilesNeverBecomeAvailableOffline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session())
        let source = root.appendingPathComponent("empty")
        try Data().write(to: source)
        let song = try track()
        XCTAssertThrowsError(try store.importFile(source, item: song))
        XCTAssertNil(store.localURL(for: song))
        try Data([1]).write(to: source)
        try store.importFile(source, item: song)
        try FileManager.default.removeItem(at: XCTUnwrap(store.localURL(for: song)))
        store.configure(session: session())
        XCTAssertTrue(store.savedTracks.isEmpty)
    }
    func testCancelledBatchCannotPublishDownloads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        let account = session()
        store.configure(session: account)
        let item = try track()
        store.start([item], collection: item, client: JellyfinClient(session: account))
        store.cancel()
        await Task.yield()
        XCTAssertFalse(store.isDownloading)
        XCTAssertNil(store.activeID)
        XCTAssertTrue(store.tracks.isEmpty)
    }
    func testDownloadRejectsUnauthorizedAndHTMLResponses() async throws {
        let url = URL(string: "https://music.example.com/audio")!
        XCTAssertThrowsError(try DownloadStore.validate(HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!))
        XCTAssertThrowsError(try DownloadStore.validate(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type":"text/html"])!))
        XCTAssertNoThrow(try DownloadStore.validate(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type":"audio/mpeg"])!))
    }
    func testPlaylistEditPersistsOrderAndKeepsSharedDownloadsAndOtherPlaylists() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session())
        let source = root.appendingPathComponent("source")
        try Data([1]).write(to: source)
        let first = try track("first"), second = try track("second")
        try store.importFile(source, item: first)
        try store.importFile(source, item: second)
        let client = JellyfinClient(session: session())
        let playlist = MusicItem.playlist(id: "one", name: "One")
        let other = MusicItem.playlist(id: "two", name: "Two")
        store.start([first, second, first], collection: playlist, client: client)
        store.start([first], collection: other, client: client)
        store.updateSavedPlaylist(playlist, items: [second, first], client: client)
        let reopened = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        reopened.configure(session: session())
        XCTAssertEqual(reopened.offlineTracks(in: playlist).map(\.id), [second.id, first.id])
        XCTAssertEqual(reopened.offlineTracks(in: other).map(\.id), [first.id])
        XCTAssertNotNil(reopened.localURL(for: first))
        reopened.updateSavedPlaylist(playlist, items: [], client: client)
        XCTAssertTrue(reopened.offlineTracks(in: playlist).isEmpty)
        XCTAssertNotNil(reopened.localURL(for: second))
        XCTAssertEqual(reopened.offlineTracks(in: other).map(\.id), [first.id])
    }
    func testEditingQueuedPlaylistKeepsOtherPlaylistTransfers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transfers = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transfers)
        store.configure(session: session())
        let client = JellyfinClient(session: session())
        let first = try track("first"), second = try track("second")
        let playlist = MusicItem.playlist(id: "one", name: "One")
        let other = MusicItem.playlist(id: "two", name: "Two")
        store.start([first, second], collection: playlist, client: client)
        store.start([first], collection: other, client: client)
        store.updateSavedPlaylist(playlist, items: [second], client: client)
        XCTAssertTrue(store.isQueued(collectionID: other.id))
        XCTAssertTrue(store.isQueued(collectionID: playlist.id))
        XCTAssertEqual(store.collections.first { $0.id == playlist.id }?.trackIDs, [second.id])
        XCTAssertEqual(store.collections.first { $0.id == other.id }?.trackIDs, [first.id])
        XCTAssertEqual(store.collectionProgress[playlist.id]?.requested, 1)
    }
    func testTurningOfflineOffRemovesOnlyUnsharedFilesAndPersistsChoice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session())
        let source = root.appendingPathComponent("source")
        try Data([1]).write(to: source)
        let shared = try track("shared"), unique = try track("unique"), individual = try track("individual")
        for song in [shared, unique, individual] { try store.importFile(source, item: song) }
        let client = JellyfinClient(session: session())
        let playlist = MusicItem.playlist(id: "one", name: "One")
        let other = MusicItem.playlist(id: "two", name: "Two")
        store.start([shared, unique, individual], collection: playlist, client: client)
        store.start([shared], collection: other, client: client)
        store.start([individual], collection: individual, client: client)
        let uniqueURL = try XCTUnwrap(store.localURL(for: unique))
        store.removeCollection(playlist.id)
        XCTAssertFalse(store.collections.contains { $0.id == playlist.id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: uniqueURL.path))
        XCTAssertNotNil(store.localURL(for: shared))
        XCTAssertNotNil(store.localURL(for: individual))
        let reopened = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        reopened.configure(session: session())
        XCTAssertFalse(reopened.collections.contains { $0.id == playlist.id })
        XCTAssertEqual(reopened.offlineTracks(in: other).map(\.id), [shared.id])
        XCTAssertNil(reopened.localURL(for: unique))
    }
    func testTurningOfflineOffCancelsOnlyItsTransfersAndRejectsLateCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transfers = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transfers)
        store.configure(session: session())
        let client = JellyfinClient(session: session())
        let shared = try track("shared"), unique = try track("unique")
        let playlist = MusicItem.playlist(id: "one", name: "One")
        let other = MusicItem.playlist(id: "two", name: "Two")
        store.start([shared, unique], collection: playlist, client: client)
        store.start([shared], collection: other, client: client)
        let uniqueTransfer = try XCTUnwrap(transfers.requests.first { $0.value.url?.path.contains("unique") == true }?.key)
        store.removeCollection(playlist.id)
        XCTAssertTrue(transfers.cancelled.contains(uniqueTransfer))
        XCTAssertTrue(store.isQueued(collectionID: other.id))
        try transfers.finish(uniqueTransfer, contents: Data([1]))
        XCTAssertNil(store.localURL(for: unique))
        for id in transfers.active { try transfers.finish(id, contents: Data([1])) }
        XCTAssertNotNil(store.localURL(for: shared))
        XCTAssertFalse(store.collections.contains { $0.id == playlist.id })
        XCTAssertEqual(store.offlineTracks(in: other).map(\.id), [shared.id])
    }
    func testOfflineAvailabilityRequiresRealFilesAndKnownCompleteMembership() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session())
        let songs = try (1...2).map { index in
            try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: [
                "Id": "song-\(index)", "Name": "Song \(index)", "Type": "Audio",
                "Album": "Album", "AlbumId": "album", "Artists": ["Artist"], "AlbumArtist": "Artist"
            ]))
        }
        let playlist = MusicItem.playlist(id: "list", name: "List")
        store.start(songs, collection: playlist, client: JellyfinClient(session: session()))
        XCTAssertEqual(store.offlineAvailability(for: playlist), .none)
        XCTAssertTrue(store.offlinePage(section: .playlists).items.isEmpty)
        let source = root.appendingPathComponent("source")
        try Data([1, 2, 3]).write(to: source)
        try store.importFile(source, item: songs[0])
        XCTAssertEqual(store.offlineAvailability(for: playlist), .partial)
        XCTAssertEqual(store.offlineTracks(in: playlist).map(\.id), [songs[0].id])
        XCTAssertEqual(store.offlinePage(section: .playlists).items.map(\.id), [playlist.id])
        let album = try XCTUnwrap(songs[0].albumItem)
        let artist = try XCTUnwrap(store.offlinePage(section: .artists).items.first)
        XCTAssertEqual(store.offlineAvailability(for: album), .partial)
        XCTAssertEqual(store.offlineAvailability(for: artist, knownTracks: songs), .partial)
        let partialIDs = Set(store.tracks.values.compactMap { store.localURL(for: $0.item) == nil ? nil : $0.item.id })
        for item in [playlist, album, artist] {
            XCTAssertEqual(store.offlineAvailability(for: item, savedIDs: partialIDs), store.offlineAvailability(for: item))
        }
        try store.importFile(source, item: songs[1])
        XCTAssertEqual(store.offlineAvailability(for: playlist), .complete)
        XCTAssertEqual(store.offlineAvailability(for: album, knownTracks: songs), .complete)
        XCTAssertEqual(store.offlineAvailability(for: artist, knownTracks: songs), .complete)
        let completeIDs = Set(songs.map(\.id))
        XCTAssertEqual(store.offlineAvailability(for: playlist, savedIDs: completeIDs), .complete)
        XCTAssertEqual(store.offlineAvailability(for: artist, knownTracks: songs, savedIDs: completeIDs), .complete)
        // Inferring a selection from local files must not imply full server coverage.
        XCTAssertEqual(store.offlineAvailability(for: artist), .partial)
        try FileManager.default.removeItem(at: XCTUnwrap(store.localURL(for: songs[1])))
        XCTAssertEqual(store.offlineAvailability(for: playlist), .partial)
        XCTAssertEqual(store.offlineTracks(in: playlist).map(\.id), [songs[0].id])
        XCTAssertEqual(store.offlineTracks(in: album).map(\.id), [songs[0].id])
        XCTAssertEqual(store.offlineTracks(in: artist).map(\.id), [songs[0].id])
        try FileManager.default.removeItem(at: XCTUnwrap(store.localURL(for: songs[0])))
        XCTAssertTrue(store.offlinePage(section: .albums).items.isEmpty)
        XCTAssertTrue(store.offlinePage(section: .artists).items.isEmpty)
    }

}
