import XCTest
import UIKit
@testable import Tentacle

@MainActor
final class OfflineOwnershipTests: XCTestCase {
    private let session = ServerSession(server: URL(string: "https://music.invalid")!, token: "token", userID: "user", username: "User", deviceID: "device")
    private func song(_ id: String) throws -> MusicItem {
        try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: [
            "Id": id, "Name": id, "Type": "Audio", "Album": "Album", "AlbumId": "album",
            "Artists": ["alt-j"], "AlbumArtist": "alt-j"]))
    }
    private func item(_ id: String, name: String, type: String) throws -> MusicItem {
        try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: ["Id": id, "Name": name, "Type": type]))
    }
    private func makeStore(_ root: URL, transfers: FakeBackgroundTransfers? = nil) -> DownloadStore {
        let store = DownloadStore(root: root, transfers: transfers ?? FakeBackgroundTransfers(root: root))
        store.configure(session: session)
        return store
    }
    private func importSong(_ song: MusicItem, bytes: Int, store: DownloadStore, root: URL) throws {
        let file = root.appendingPathComponent("fixture")
        try Data(repeating: 1, count: bytes).write(to: file)
        try store.importFile(file, item: song)
    }
    func testPlaylistAlbumAndArtistAreIndependentOwnersOfOnePhysicalCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transfers = FakeBackgroundTransfers(root: root)
        let store = makeStore(root, transfers: transfers)
        let first = try song("first"), second = try song("second"), third = try song("third")
        try importSong(first, bytes: 3, store: store, root: root)
        try importSong(second, bytes: 5, store: store, root: root)
        try importSong(third, bytes: 7, store: store, root: root)
        let playlist = MusicItem.playlist(id: "mix", name: "Road Trip")
        let album = try item("album", name: "Album", type: "MusicAlbum")
        let artist = try item("artist", name: "alt-j", type: "MusicArtist")
        let client = JellyfinClient(session: session)
        store.start([first, first, second], collection: playlist, client: client)
        XCTAssertNil(store.collection(for: album))
        XCTAssertNil(store.collection(for: artist))
        let sources = store.sources(for: [first, second])
        XCTAssertEqual(sources.count, 1)
        XCTAssertEqual(sources[0].kind, .playlist)
        XCTAssertEqual(sources[0].name, "Road Trip")
        XCTAssertEqual(sources[0].songCount, 2)
        XCTAssertEqual(store.storage(for: try XCTUnwrap(store.collection(for: playlist))).bytes, 8)
        store.start([first, second], collection: album, client: client)
        store.start([first, second, third], collection: artist, client: client)
        XCTAssertTrue(transfers.requests.isEmpty, "Already downloaded music must not transfer again")
        XCTAssertEqual(store.totalBytes, 15)
        XCTAssertEqual(store.storage(for: try XCTUnwrap(store.collection(for: album))).sharedBytes, 8)
        store.removeCollection(playlist.id)
        XCTAssertNotNil(store.collection(for: album))
        XCTAssertNotNil(store.collection(for: artist))
        XCTAssertEqual(store.totalBytes, 15)
        store.removeCollection(album.id)
        XCTAssertEqual(store.totalBytes, 15)
        let reopened = makeStore(root)
        XCTAssertNotNil(reopened.collection(for: artist))
        XCTAssertEqual(reopened.totalBytes, 15)
        reopened.removeCollection(reopened.collectionID(for: artist))
        XCTAssertTrue(reopened.savedTracks.isEmpty)
        XCTAssertEqual(reopened.totalBytes, 0)
    }
    func testArtistIdentitySurvivesCaseChangesAndNativeMetadataIDs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root)
        let song = try song("song")
        try importSong(song, bytes: 4, store: store, root: root)
        let original = try item("native", name: "alt-j", type: "MusicArtist")
        let variant = try item("metadata:variant", name: " Alt-J ", type: "MetadataArtist")
        let client = JellyfinClient(session: session)
        store.start([song], collection: original, client: client)
        let id = store.collectionID(for: original)
        XCTAssertEqual(store.collectionID(for: variant), id)
        store.start([song], collection: variant, client: client)
        XCTAssertEqual(store.collections.count, 1)
        let reopened = makeStore(root)
        let saved = try XCTUnwrap(reopened.collection(for: original))
        XCTAssertEqual(saved.id, id)
        XCTAssertEqual(MusicItem.offlineCollection(saved).type, "MetadataArtist")
        XCTAssertEqual(reopened.offlineTracks(in: original).map(\.id), [song.id])
    }
    func testLegacyArtistSaveWithoutSourceMetadataStillMatchesAndUpdates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root)
        let song = try song("song")
        try importSong(song, bytes: 4, store: store, root: root)
        let artist = try item("native", name: "alt-j", type: "MusicArtist")
        store.start([song], collection: artist, client: JellyfinClient(session: session))
        let indexURL = try XCTUnwrap(store.localURL(for: song)).deletingLastPathComponent().appendingPathComponent("index.json")
        var index = try JSONSerialization.jsonObject(with: Data(contentsOf: indexURL)) as! [String: Any]
        var collections = index["collections"] as! [[String: Any]]
        collections[0].removeValue(forKey: "source")
        collections[0]["id"] = "legacy-native"
        index["collections"] = collections
        try JSONSerialization.data(withJSONObject: index).write(to: indexURL)
        let reopened = makeStore(root)
        let metadata = MusicItem.metadataArtist(name: "Alt-J", sample: song)
        XCTAssertEqual(reopened.collection(for: metadata)?.id, "legacy-native")
        reopened.start([song], collection: metadata, client: JellyfinClient(session: session))
        XCTAssertEqual(reopened.collections.count, 1)
        XCTAssertEqual(reopened.collection(for: metadata)?.source?.type, "MetadataArtist")
    }
    func testSharedArtworkCountsOnceGloballyAndSurvivesUntilLastOwnerIsRemoved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root)
        let first = try song("first"), second = try song("second")
        try importSong(first, bytes: 3, store: store, root: root)
        try importSong(second, bytes: 5, store: store, root: root)
        let directory = try XCTUnwrap(store.localURL(for: first)).deletingLastPathComponent()
        let art = directory.appendingPathComponent(DownloadStore.digest("album") + ".jpg")
        try Data(repeating: 1, count: 10).write(to: art)
        let reopened = makeStore(root)
        let playlist = MusicItem.playlist(id: "mix", name: "Mix")
        let album = try item("album", name: "Album", type: "MusicAlbum")
        let client = JellyfinClient(session: session)
        reopened.start([first, first], collection: playlist, client: client)
        reopened.start([first, second], collection: album, client: client)
        XCTAssertEqual(reopened.totalBytes, 18)
        let playlistStorage = reopened.storage(for: try XCTUnwrap(reopened.collection(for: playlist)))
        XCTAssertEqual(playlistStorage.bytes, 13)
        XCTAssertEqual(playlistStorage.sharedBytes, 13)
        XCTAssertEqual(playlistStorage.songCount, 1)
        let albumStorage = reopened.storage(for: try XCTUnwrap(reopened.collection(for: album)))
        XCTAssertEqual(albumStorage.bytes, 18)
        XCTAssertEqual(albumStorage.sharedBytes, 13)
        reopened.removeCollection(playlist.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: art.path))
        XCTAssertEqual(reopened.totalBytes, 18)
        reopened.removeCollection(album.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: art.path))
        XCTAssertEqual(reopened.totalBytes, 0)
    }
    func testIndividualRemovalDoesNotOverrideAlbumOwner() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root)
        let song = try song("song")
        try importSong(song, bytes: 4, store: store, root: root)
        let album = try item("album", name: "Album", type: "MusicAlbum")
        let client = JellyfinClient(session: session)
        store.start([song], collection: album, client: client)
        XCTAssertFalse(store.canRemoveDownload(song))
        store.remove(song)
        XCTAssertNotNil(store.localURL(for: song))
        store.start([song], collection: song, client: client)
        XCTAssertTrue(store.canRemoveDownload(song))
        store.remove(song)
        XCTAssertNotNil(store.localURL(for: song))
        XCTAssertNotNil(store.collection(for: album))
        XCTAssertNil(store.collection(for: song))
    }
    func testInFlightTransfersRemainOwnedByArtistAfterPlaylistAndAlbumAreOff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transfers = FakeBackgroundTransfers(root: root)
        let store = makeStore(root, transfers: transfers)
        let first = try song("first"), second = try song("second"), third = try song("third")
        let playlist = MusicItem.playlist(id: "mix", name: "Mix")
        let album = try item("album", name: "Album", type: "MusicAlbum")
        let artist = try item("artist", name: "alt-j", type: "MusicArtist")
        let client = JellyfinClient(session: session)
        store.start([first, second], collection: playlist, client: client)
        store.start([first, second], collection: album, client: client)
        store.start([first, second, third], collection: artist, client: client)
        XCTAssertEqual(transfers.requests.count, 3)
        store.removeCollection(playlist.id)
        store.removeCollection(album.id)
        XCTAssertTrue(transfers.cancelled.isEmpty)
        XCTAssertTrue(store.isQueued(collectionID: store.collectionID(for: artist)))
        for id in transfers.active { try transfers.finish(id, contents: Data([1, 2])) }
        XCTAssertEqual(store.totalBytes, 6)
        XCTAssertEqual(store.offlineTracks(in: artist).count, 3)
        XCTAssertEqual(store.collections.count, 1)
        XCTAssertEqual(store.kind(of: try XCTUnwrap(store.collections.first)), .artist)
    }
    func testArtworkIsRetainedWhileAnotherAlbumSongIsStillDownloading() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root)
        let first = try song("first"), second = try song("second")
        try importSong(first, bytes: 3, store: store, root: root)
        let directory = try XCTUnwrap(store.localURL(for: first)).deletingLastPathComponent()
        let art = directory.appendingPathComponent(DownloadStore.digest("album") + ".jpg")
        try Data(repeating: 1, count: 10).write(to: art)
        let transfers = FakeBackgroundTransfers(root: root)
        let reopened = makeStore(root, transfers: transfers)
        let playlist = MusicItem.playlist(id: "mix", name: "Mix")
        let album = try item("album", name: "Album", type: "MusicAlbum")
        let client = JellyfinClient(session: session)
        reopened.start([first], collection: playlist, client: client)
        reopened.start([second], collection: album, client: client)
        XCTAssertEqual(reopened.storage(for: try XCTUnwrap(reopened.collection(for: album))).bytes, 10)
        reopened.removeCollection(playlist.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: art.path))
        for id in transfers.active { try transfers.finish(id, contents: Data(repeating: 1, count: 8)) }
        XCTAssertEqual(reopened.totalBytes, 18)
        reopened.removeCollection(album.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: art.path))
    }
}
