import XCTest
@testable import Tentacle

@MainActor
final class FakeBackgroundTransfers: BackgroundTransferManaging {
    var onEvent: ((BackgroundTransferEvent) -> Void)?
    var requests: [String: URLRequest] = [:]
    var cancelled: Set<String> = []
    var active: Set<String> = []
    var beforeEnqueue: (() -> Void)?
    let root: URL
    init(root: URL) { self.root = root }
    func enqueue(_ request: URLRequest, identifier: String) {
        beforeEnqueue?()
        requests[identifier] = request
        active.insert(identifier)
    }
    func taskIdentifiers(_ completion: @escaping ([String]) -> Void) { completion(Array(active)) }
    func cancel(_ identifiers: Set<String>) { cancelled.formUnion(identifiers); active.subtract(identifiers) }
    func stagedURL(for identifier: String) -> URL { root.appendingPathComponent(identifier + ".download") }
    func handleBackgroundEvents(completion: @escaping () -> Void) { completion() }
    func finish(_ id: String, contents: Data) throws {
        let file = stagedURL(for: id)
        try contents.write(to: file)
        active.remove(id)
        onEvent?(.downloaded(id, file))
    }
}

@MainActor
final class BackgroundDownloadTests: XCTestCase {
    private func track(_ id: String = "song") throws -> MusicItem {
        try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: ["Id":id,"Name":"Offline song","Type":"Audio"]))
    }
    private func session(_ user: String = "one") -> ServerSession {
        ServerSession(server: URL(string: "https://music.example.com")!, token: "secret", userID: user, username: user, deviceID: "device")
    }
    func testEntireBatchIsDurableAndReattachesWithoutDuplicateTransfers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transport)
        let account = session()
        store.configure(session: account)
        transport.beforeEnqueue = {
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("background.json").path))
        }
        let first = try track("first"), second = try track("second")
        store.start([first, second], collection: first, client: JellyfinClient(session: account))
        XCTAssertEqual(transport.requests.count, 2)
        let manifest = try String(contentsOf: root.appendingPathComponent("background.json"), encoding: .utf8)
        XCTAssertFalse(manifest.contains("secret"))
        let relaunched = DownloadStore(root: root, transfers: transport)
        relaunched.configure(session: account)
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertTrue(relaunched.isDownloading)
        XCTAssertEqual(relaunched.requested, 2)
        for id in transport.active { try transport.finish(id, contents: Data([1,2,3])) }
        XCTAssertEqual(relaunched.completed, 2)
        XCTAssertEqual(relaunched.progress, 1)
        XCTAssertEqual(relaunched.collections.first?.trackIDs, ["first", "second"])
        XCTAssertFalse(relaunched.isDownloading)
        XCTAssertNotNil(relaunched.localURL(for: second))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("background.json").path))
    }
    func testMissingSystemTaskGetsFreshIdentityAndLateCallbackIsIgnored() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let firstTransport = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: firstTransport)
        let account = session(), item = try track()
        store.configure(session: account)
        store.start([item], collection: item, client: JellyfinClient(session: account))
        let oldID = try XCTUnwrap(firstTransport.active.first)
        let newTransport = FakeBackgroundTransfers(root: root)
        let restored = DownloadStore(root: root, transfers: newTransport)
        restored.configure(session: account)
        let newID = try XCTUnwrap(newTransport.active.first)
        XCTAssertNotEqual(oldID, newID)
        try newTransport.finish(oldID, contents: Data([9]))
        XCTAssertNil(restored.localURL(for: item))
        XCTAssertTrue(restored.isDownloading)
        newTransport.onEvent?(.progress(newID, 0.5))
        XCTAssertEqual(restored.progress, 0.5)
        try newTransport.finish(newID, contents: Data([1]))
        XCTAssertNotNil(restored.localURL(for: item))
        XCTAssertFalse(restored.isDownloading)
    }
    func testStagedCompletionIsImportedAfterRelaunchWithoutRedownloading() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transport)
        let account = session(), item = try track()
        store.configure(session: account)
        store.start([item], collection: item, client: JellyfinClient(session: account))
        let id = try XCTUnwrap(transport.active.first)
        try Data([7]).write(to: transport.stagedURL(for: id))
        transport.active = []
        let restored = DownloadStore(root: root, transfers: transport)
        restored.configure(session: account)
        XCTAssertNotNil(restored.localURL(for: item))
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertFalse(restored.isDownloading)
    }
    func testAccountSwitchCancelsPersistentBatchAndRejectsLateCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transport)
        let item = try track(), account = session()
        store.configure(session: account)
        store.start([item], collection: item, client: JellyfinClient(session: account))
        let id = try XCTUnwrap(transport.active.first)
        store.configure(session: session("other"))
        XCTAssertTrue(transport.cancelled.contains(id))
        try transport.finish(id, contents: Data([8]))
        XCTAssertNil(store.localURL(for: item))
        XCTAssertFalse(store.isDownloading)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("background.json").path))
    }
    func testSystemCancellationRetriesButExplicitCancellationDoesNot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transport)
        let item = try track(), account = session()
        store.configure(session: account)
        store.start([item], collection: item, client: JellyfinClient(session: account))
        let id = try XCTUnwrap(transport.active.first)
        transport.active.remove(id)
        transport.onEvent?(.interrupted(id))
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertTrue(store.isDownloading)
        let retry = try XCTUnwrap(transport.active.first)
        store.cancel()
        transport.onEvent?(.interrupted(retry))
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertFalse(store.isDownloading)
    }
    func testMultiplePlaylistsShareSongsAndCancelIndependently() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transport)
        let account = session()
        store.configure(session: account)
        let a = try track("a"), b = try track("b"), shared = try track("shared")
        let playlistA = try track("playlist-a"), playlistB = try track("playlist-b")
        store.start([a, shared], collection: playlistA, client: JellyfinClient(session: account))
        let aID = try XCTUnwrap(transport.requests.first { $0.value.url!.path.contains("/a/") }?.key)
        transport.onEvent?(.progress(aID, 0.4))
        store.start([shared, b], collection: playlistB, client: JellyfinClient(session: account))
        XCTAssertEqual(transport.requests.count, 3)
        XCTAssertEqual(store.activeCollections.count, 2)
        XCTAssertEqual(store.collectionProgress[playlistA.id]?.fraction, 0.2)
        XCTAssertEqual(store.collectionProgress[playlistB.id]?.fraction, 0)
        store.start([shared, b], collection: playlistB, client: JellyfinClient(session: account))
        XCTAssertEqual(transport.requests.count, 3)
        let sharedID = try XCTUnwrap(transport.requests.first { $0.value.url!.path.contains("/shared/") }?.key)
        store.cancel(collectionID: playlistA.id)
        XCTAssertTrue(transport.cancelled.contains(aID))
        XCTAssertFalse(transport.cancelled.contains(sharedID))
        XCTAssertFalse(store.isQueued(collectionID: playlistA.id))
        XCTAssertTrue(store.isQueued(collectionID: playlistB.id))
        transport.onEvent?(.interrupted(aID))
        XCTAssertEqual(transport.requests.count, 3)
        try transport.finish(sharedID, contents: Data([1]))
        XCTAssertEqual(store.collectionProgress[playlistB.id]?.completed, 1)
        let bID = try XCTUnwrap(transport.requests.first { $0.value.url!.path.contains("/b/") }?.key)
        try transport.finish(bID, contents: Data([2]))
        XCTAssertFalse(store.isDownloading)
        XCTAssertEqual(store.savedTracks.count, 2)
    }
    func testMultiplePlaylistMembershipAndProgressSurviveRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transport)
        let account = session(), a = try track("a"), b = try track("b")
        let playlistA = try track("playlist-a"), playlistB = try track("playlist-b")
        store.configure(session: account)
        store.start([a], collection: playlistA, client: JellyfinClient(session: account))
        store.start([b], collection: playlistB, client: JellyfinClient(session: account))
        let restored = DownloadStore(root: root, transfers: transport)
        restored.configure(session: account)
        XCTAssertEqual(restored.activeCollections.count, 2)
        XCTAssertEqual(transport.requests.count, 2)
        let aID = try XCTUnwrap(transport.requests.first { $0.value.url!.path.contains("/a/") }?.key)
        try transport.finish(aID, contents: Data([1]))
        XCTAssertFalse(restored.isQueued(collectionID: playlistA.id))
        XCTAssertTrue(restored.isQueued(collectionID: playlistB.id))
        XCTAssertEqual(restored.collectionProgress[playlistB.id]?.completed, 0)
        XCTAssertEqual(restored.collections.count, 2)
    }
    func testLegacySinglePlaylistQueueMigratesWithoutRestartingTransfers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transport)
        let account = session(), item = try track(), playlist = try track("playlist")
        store.configure(session: account)
        store.start([item], collection: playlist, client: JellyfinClient(session: account))
        let url = root.appendingPathComponent("background.json")
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        manifest.removeValue(forKey: "groups")
        var records = try XCTUnwrap(manifest["transfers"] as? [String: [String: Any]])
        for id in records.keys { records[id]?.removeValue(forKey: "collectionIDs") }
        manifest["transfers"] = records
        try JSONSerialization.data(withJSONObject: manifest).write(to: url)
        let restored = DownloadStore(root: root, transfers: transport)
        restored.configure(session: account)
        XCTAssertTrue(restored.isQueued(collectionID: playlist.id))
        XCTAssertEqual(transport.requests.count, 1)
        restored.cancel(collectionID: playlist.id)
        XCTAssertFalse(restored.isDownloading)
        XCTAssertEqual(transport.cancelled.count, 1)
    }
    func testCachedSongsCanBeSavedAsMultipleOfflinePlaylistsWithoutTransfers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transport)
        let account = session(), item = try track(), a = try track("playlist-a"), b = try track("playlist-b")
        store.configure(session: account)
        let source = root.appendingPathComponent("source")
        try Data([1]).write(to: source)
        try store.importFile(source, item: item)
        XCTAssertFalse(store.hasOfflineCollection(a.id, items: [item]))
        store.start([item], collection: a, client: JellyfinClient(session: account))
        store.start([item], collection: b, client: JellyfinClient(session: account))
        XCTAssertTrue(store.hasOfflineCollection(a.id, items: [item]))
        XCTAssertTrue(store.hasOfflineCollection(b.id, items: [item]))
        XCTAssertEqual(store.collections.count, 2)
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertFalse(store.isDownloading)
    }
    func testBackgroundConfigurationUsesSystemManagedTransfers() async throws {
        let configuration = BackgroundDownloadSession.configuration()
        XCTAssertEqual(configuration.identifier, BackgroundDownloadSession.identifier)
        XCTAssertTrue(configuration.sessionSendsLaunchEvents)
        XCTAssertFalse(configuration.isDiscretionary)
        XCTAssertTrue(configuration.waitsForConnectivity)
        XCTAssertEqual(configuration.httpMaximumConnectionsPerHost, 2)
    }
}
