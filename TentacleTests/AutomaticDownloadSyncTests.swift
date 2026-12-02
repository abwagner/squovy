import XCTest
@testable import Tentacle

@MainActor
final class AutomaticDownloadSyncTests: XCTestCase {
    private let session = ServerSession(server: URL(string: "https://music.invalid")!, token: "token", userID: "one", username: "One", deviceID: "device")
    private let now = Date(timeIntervalSince1970: 1_000)
    private func item(_ id: String, type: String = "Audio") throws -> MusicItem {
        try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: ["Id": id, "Name": id, "Type": type]))
    }
    private func fixture() throws -> (URL, FakeBackgroundTransfers, DownloadStore, AutomaticDownloadSync, ConnectionStatus) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let transport = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transport)
        store.configure(session: session)
        let connection = ConnectionStatus(monitoring: false)
        let sync = AutomaticDownloadSync(downloads: store, connection: connection)
        sync.configure(session: session)
        return (root, transport, store, sync, connection)
    }
    private func save(_ items: [MusicItem], as source: MusicItem, store: DownloadStore, transport: FakeBackgroundTransfers) throws {
        store.start(items, collection: source, client: JellyfinClient(session: session))
        for id in transport.active { try transport.finish(id, contents: Data([1, 2, 3])) }
    }
    func testRelaunchRecoversFailedSongsWithoutManualDownload() async throws {
        let (root, transport, store, _, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let song = try item("missing"), album = try item("album", type: "MusicAlbum")
        store.start([song], collection: album, client: JellyfinClient(session: session))
        for id in transport.active { transport.active.remove(id); transport.onEvent?(.failed(id)) }
        XCTAssertFalse(store.isDownloading)
        let reopened = DownloadStore(root: root, transfers: transport)
        reopened.configure(session: session)
        let sync = AutomaticDownloadSync(downloads: reopened, connection: ConnectionStatus(monitoring: false))
        sync.configure(session: session)
        sync.fetchTracks = { source, _ in XCTAssertEqual(source.type, "MusicAlbum"); return [song] }
        await sync.sync(now: now)
        XCTAssertTrue(reopened.isTrackQueued(song.id))
        XCTAssertEqual(reopened.collections.count, 1)
    }
    func testChangedPlaylistsDownloadNewSharedSongOnceAndKeepOrder() async throws {
        let (root, transport, store, sync, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try item("old"), new = try item("new")
        let first = MusicItem.playlist(id: "first", name: "First"), second = MusicItem.playlist(id: "second", name: "Second")
        try save([old], as: first, store: store, transport: transport)
        try save([old], as: second, store: store, transport: transport)
        let requests = transport.requests.count
        sync.fetchTracks = { _, _ in [new, old, new] }
        await sync.sync(now: now)
        XCTAssertEqual(transport.requests.count, requests + 1)
        XCTAssertEqual(store.collections.first { $0.id == first.id }?.trackIDs, [new.id, old.id, new.id])
        XCTAssertTrue(store.isQueued(collectionID: first.id))
        XCTAssertTrue(store.isQueued(collectionID: second.id))
        await sync.sync(now: now)
        XCTAssertEqual(transport.requests.count, requests + 1)
        store.removeCollection(first.id)
        XCTAssertTrue(store.isTrackQueued(new.id))
        XCTAssertNotNil(store.localURL(for: old))
    }
    func testFailuresRetryWithBackoffInsteadOfTightLoop() async throws {
        let (root, transport, store, sync, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let song = try item("song"), playlist = MusicItem.playlist(id: "mix", name: "Mix")
        try save([song], as: playlist, store: store, transport: transport)
        try FileManager.default.removeItem(at: XCTUnwrap(store.localURL(for: song)))
        var fetches = 0
        sync.fetchTracks = { _, _ in fetches += 1; return [song] }
        await sync.sync(now: now)
        for id in transport.active { transport.active.remove(id); transport.onEvent?(.failed(id)) }
        await sync.sync(now: now.addingTimeInterval(59))
        XCTAssertEqual(fetches, 1)
        await sync.sync(now: now.addingTimeInterval(60))
        XCTAssertEqual(fetches, 2)
        for id in transport.active { transport.active.remove(id); transport.onEvent?(.failed(id)) }
        await sync.sync(now: now.addingTimeInterval(120))
        XCTAssertEqual(fetches, 2)
        await sync.sync(now: now.addingTimeInterval(180))
        XCTAssertEqual(fetches, 3)
    }
    func testSwitchOffDuringFetchCannotRestoreRemovedSave() async throws {
        let (root, transport, store, sync, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let song = try item("song"), playlist = MusicItem.playlist(id: "mix", name: "Mix")
        try save([song], as: playlist, store: store, transport: transport)
        sync.fetchTracks = { _, _ in store.removeCollection(playlist.id); return [song] }
        await sync.sync(now: now)
        XCTAssertTrue(store.collections.isEmpty)
        XCTAssertTrue(transport.active.isEmpty)
    }
    func testAccountChangeDuringFetchCannotQueuePreviousAccountSongs() async throws {
        let (root, transport, store, sync, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let song = try item("song"), playlist = MusicItem.playlist(id: "mix", name: "Mix")
        try save([song], as: playlist, store: store, transport: transport)
        sync.fetchTracks = { _, _ in
            store.configure(session: nil); sync.configure(session: nil)
            return [song]
        }
        await sync.sync(now: now)
        XCTAssertTrue(store.collections.isEmpty)
        XCTAssertTrue(transport.active.isEmpty)
    }
    func testOfflineNeverFetchesAndOneFailedCollectionDoesNotBlockAnother() async throws {
        let (root, transport, store, sync, connection) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let song = try item("song"), new = try item("new")
        let broken = MusicItem.playlist(id: "broken", name: "Broken"), working = MusicItem.playlist(id: "working", name: "Working")
        try save([song], as: broken, store: store, transport: transport)
        try save([song], as: working, store: store, transport: transport)
        var fetches = 0
        sync.fetchTracks = { source, _ in
            fetches += 1
            if source.id == broken.id { throw URLError(.cannotConnectToHost) }
            return [song, new]
        }
        connection.isOffline = true
        await sync.sync(now: now)
        XCTAssertEqual(fetches, 0)
        connection.isOffline = false
        await sync.sync(now: now)
        XCTAssertEqual(fetches, 2)
        XCTAssertTrue(store.isTrackQueued(new.id))
        XCTAssertEqual(store.collections.first { $0.id == broken.id }?.trackIDs, [song.id])
    }
    func testReconnectStartsSyncAndLeavingForegroundKeepsNativeTransfersRunning() async throws {
        let (root, transport, store, sync, connection) = try fixture()
        defer { sync.setForeground(false); try? FileManager.default.removeItem(at: root) }
        let song = try item("song"), added = try item("added")
        try save([song], as: .playlist(id: "mix", name: "Mix"), store: store, transport: transport)
        connection.isOffline = true
        sync.fetchTracks = { _, _ in [song, added] }
        let queued = expectation(description: "Reconnect queues new song")
        transport.beforeEnqueue = { queued.fulfill() }
        sync.setForeground(true)
        connection.isOffline = false
        await fulfillment(of: [queued], timeout: 2)
        sync.setForeground(false)
        XCTAssertTrue(store.isTrackQueued(added.id))
        XCTAssertEqual(transport.active.count, 1)
    }
    func testPlaylistEditDuringFetchWinsOverStaleMembership() async throws {
        let (root, transport, store, sync, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try item("old"), edited = try item("edited"), stale = try item("stale")
        let playlist = MusicItem.playlist(id: "mix", name: "Mix")
        try save([old], as: playlist, store: store, transport: transport)
        sync.fetchTracks = { _, client in
            store.updateSavedPlaylist(playlist, items: [edited], client: client)
            return [old, stale]
        }
        await sync.sync(now: now)
        XCTAssertEqual(store.collections.first?.trackIDs, [edited.id])
        XCTAssertTrue(store.isTrackQueued(edited.id))
        XCTAssertFalse(store.isTrackQueued(stale.id))
    }
    func testEmptyPlaylistStaysMarkedAndKeepsSharedAudio() async throws {
        let (root, transport, store, sync, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let song = try item("song"), empty = MusicItem.playlist(id: "empty", name: "Empty"), other = MusicItem.playlist(id: "other", name: "Other")
        try save([song], as: empty, store: store, transport: transport)
        try save([song], as: other, store: store, transport: transport)
        sync.fetchTracks = { source, _ in source.id == empty.id ? [] : [song] }
        await sync.sync(now: now)
        XCTAssertEqual(store.collections.first { $0.id == empty.id }?.trackIDs, [])
        XCTAssertNotNil(store.localURL(for: song))
        XCTAssertEqual(store.collections.count, 2)
    }
    func testArtistNewReleaseAndStandaloneSongAreMaintained() async throws {
        let (root, transport, store, sync, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let song = try item("song"), individual = try item("individual"), new = try item("release")
        let artist = try item("artist", type: "MetadataArtist")
        try save([song], as: artist, store: store, transport: transport)
        try save([individual], as: individual, store: store, transport: transport)
        try FileManager.default.removeItem(at: XCTUnwrap(store.localURL(for: individual)))
        sync.fetchTracks = { source, _ in XCTAssertEqual(source.type, "MetadataArtist"); return [song, new] }
        await sync.sync(now: now)
        XCTAssertTrue(store.isTrackQueued(new.id))
        XCTAssertTrue(store.isTrackQueued(individual.id))
    }
}
