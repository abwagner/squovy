import XCTest
@testable import Tentacle

@MainActor
final class SyncRegressionTests: XCTestCase {
    private let session = ServerSession(server: URL(string: "https://sync.invalid")!, token: "token", userID: "user", username: "User", deviceID: "device")
    private func item(_ id: String, name: String? = nil, type: String = "Audio", artists: [String]? = nil) throws -> MusicItem {
        var json: [String: Any] = ["Id": id, "Name": name ?? id, "Type": type]
        if let artists { json["Artists"] = artists }
        return try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: json))
    }
    private func fixture() -> (URL, FakeBackgroundTransfers, DownloadStore, AutomaticDownloadSync) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let transport = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transport)
        store.configure(session: session)
        let sync = AutomaticDownloadSync(downloads: store, connection: ConnectionStatus(monitoring: false))
        sync.configure(session: session)
        return (root, transport, store, sync)
    }
    private func importSong(_ song: MusicItem, store: DownloadStore, root: URL) throws {
        let file = root.appendingPathComponent("fixture")
        try Data([1,2,3]).write(to: file)
        try store.importFile(file, item: song)
    }
    func testNewPlaylistSongsJoinAnAlreadyRunningDownloadWithoutRestartingIt() async throws {
        let (root, transport, store, sync) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try item("old"), added = try item("added")
        let playlist = MusicItem.playlist(id: "mix", name: "Mix")
        store.start([old], collection: playlist, client: JellyfinClient(session: session))
        let originalID = try XCTUnwrap(transport.active.first)
        sync.fetchTracks = { _, _ in [old, added] }
        await sync.sync()
        XCTAssertTrue(transport.active.contains(originalID))
        XCTAssertFalse(transport.cancelled.contains(originalID))
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(store.collection(for: playlist)?.trackIDs, [old.id, added.id])
        XCTAssertEqual(store.collectionProgress[playlist.id]?.requested, 2)
    }
    func testReturningToForegroundWhileCancelledPassUnwindsDoesNotWaitForNextPoll() async throws {
        let (root, transport, store, sync) = fixture()
        defer { sync.setForeground(false); try? FileManager.default.removeItem(at: root) }
        let old = try item("old"), added = try item("added")
        try importSong(old, store: store, root: root)
        store.start([old], collection: .playlist(id: "mix", name: "Mix"), client: JellyfinClient(session: session))
        let began = expectation(description: "First maintenance pass started")
        let queued = expectation(description: "Replacement pass queues new track")
        var calls = 0
        sync.fetchTracks = { _, _ in
            calls += 1
            if calls == 1 {
                began.fulfill()
                try await Task.sleep(for: .seconds(30))
            }
            return [old, added]
        }
        transport.beforeEnqueue = { queued.fulfill() }
        sync.setForeground(true)
        await fulfillment(of: [began], timeout: 2)
        sync.setForeground(false)
        sync.setForeground(true)
        await fulfillment(of: [queued], timeout: 2)
        XCTAssertTrue(store.isTrackQueued(added.id))
    }
    func testInFlightMembershipRemovalPreservesOtherOwnerAndCancelsOnlyUnwantedAudio() throws {
        let (root, transport, store, _) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = try item("shared"), removed = try item("removed"), added = try item("added")
        let first = MusicItem.playlist(id: "a", name: "A"), other = MusicItem.playlist(id: "b", name: "B")
        let client = JellyfinClient(session: session)
        store.start([shared, removed], collection: first, client: client)
        store.start([shared], collection: other, client: client)
        let sharedID = try XCTUnwrap(transport.requests.first { $0.value.url!.path.contains("/shared/") }?.key)
        let removedID = try XCTUnwrap(transport.requests.first { $0.value.url!.path.contains("/removed/") }?.key)
        store.start([added], collection: first, client: client)
        XCTAssertTrue(transport.active.contains(sharedID))
        XCTAssertTrue(transport.cancelled.contains(removedID))
        XCTAssertFalse(transport.cancelled.contains(sharedID))
        XCTAssertTrue(store.isTrackQueued(added.id))
        XCTAssertEqual(store.requested, 2)
    }
    func testGroupedSongsAreHiddenButStorageCountsEveryPhysicalDownload() throws {
        let (root, _, store, _) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let playlistSong = try item("playlist-song"), albumSong = try item("album-song"), loose = try item("loose"), artistSong = try item("artist-song")
        for song in [playlistSong, albumSong, loose, artistSong] { try importSong(song, store: store, root: root) }
        let client = JellyfinClient(session: session)
        store.start([playlistSong], collection: .playlist(id: "mix", name: "Mix"), client: client)
        store.start([albumSong], collection: try item("album", type: "MusicAlbum"), client: client)
        store.start([artistSong], collection: try item("artist", type: "MusicArtist"), client: client)
        XCTAssertEqual(Set(store.ungroupedDownloadedSongs.map(\.id)), [loose.id, artistSong.id])
        XCTAssertEqual(store.totalBytes, 12)
        store.removeCollection("mix")
        XCTAssertEqual(store.totalBytes, 9)
    }
    func testArtistNamesCollapseCaseUnicodeHyphensAndInvisibleFormattingInCreditsAndLists() throws {
        let variants = ["alt-j", "Alt-j", " ALT‐J ", "alt‑j", "Ａｌｔ－Ｊ", "alt-\u{200B}j"]
        let artists = try variants.enumerated().map { try item(String($0.offset), name: $0.element, type: "MusicArtist") }
        XCTAssertEqual(deduplicatedArtists(artists).count, 1)
        XCTAssertEqual(deduplicatedArtists(artists).first?.artistIDs?.count, variants.count)
        let song = try item("song", artists: variants + ["Guest"])
        XCTAssertEqual(song.subtitle, "alt-j, Guest")
        XCTAssertEqual(song.artistNames, ["alt-j", "Guest"])
        XCTAssertNotEqual(artistKey("AC/DC"), artistKey("ACDC"))
    }
    func testReopeningMergesLegacyArtistSavesAndTheirActiveTransferOwners() throws {
        let (root, transport, store, _) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let client = JellyfinClient(session: session)
        store.start([try item("one")], collection: try item("a", name: "alt-j", type: "MusicArtist"), client: client)
        store.start([try item("two")], collection: try item("b", name: "Other", type: "MusicArtist"), client: client)
        let indexURL = root.appendingPathComponent(AccountIdentity.id(session) + "/index.json")
        let queueURL = root.appendingPathComponent("background.json")
        for (url, key) in [(indexURL, "collections"), (queueURL, "groups")] {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var groups = try XCTUnwrap(json[key] as? [[String: Any]])
            groups[1]["name"] = "Alt‐j"
            var source = groups[1]["source"] as? [String: Any] ?? [:]
            source["Name"] = "Alt‐j"; groups[1]["source"] = source
            json[key] = groups
            try JSONSerialization.data(withJSONObject: json).write(to: url)
        }
        let reopened = DownloadStore(root: root, transfers: transport)
        reopened.configure(session: session)
        XCTAssertEqual(reopened.collections.count, 1)
        XCTAssertEqual(Set(reopened.collections[0].trackIDs), ["one", "two"])
        let canonical = reopened.collections[0].id
        XCTAssertEqual(reopened.collectionProgress[canonical]?.requested, 2)
        reopened.cancel(collectionID: canonical)
        XCTAssertTrue(transport.active.isEmpty)
    }
}
