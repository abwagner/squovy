import XCTest
@testable import Tentacle

@MainActor
final class LegacyDownloadRetirementTests: XCTestCase {
    private let session = ServerSession(server: URL(string: "https://retirement.invalid")!, token: "token", userID: "User", username: "User", deviceID: "device")
    private func item(_ id: String, type: String = "Audio") throws -> MusicItem {
        try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: ["Id": id, "Name": id, "Type": type]))
    }
    private func cached(_ song: MusicItem, store: DownloadStore, root: URL) throws {
        let file = root.appendingPathComponent("fixture")
        try Data([1, 2, 3]).write(to: file)
        try store.importFile(file, item: song)
    }
    func testUpgradeRetiresOnlyLegacyOwnersAndPreservesSharedPhoneFilesAndTasks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FakeBackgroundTransfers(root: root)
        let original = DownloadStore(root: root, transfers: transport)
        original.configure(session: session)
        let shared = try item("shared"), retired = try item("retired"), pendingShared = try item("pending-shared"), pendingRetired = try item("pending-retired")
        try cached(shared, store: original, root: root)
        try cached(retired, store: original, root: root)
        let retiredURL = try XCTUnwrap(original.localURL(for: retired))
        let legacy = try item("watch-transfer:mix", type: "WatchTransfer")
        let client = JellyfinClient(session: session)
        original.start([shared, retired, pendingShared, pendingRetired], collection: legacy, client: client)
        original.start([shared, pendingShared], collection: .playlist(id: "phone", name: "Phone"), client: client)
        let sharedTask = try XCTUnwrap(transport.requests.first { $0.value.url?.path.contains("/pending-shared/") == true }?.key)
        let retiredTask = try XCTUnwrap(transport.requests.first { $0.value.url?.path.contains("/pending-retired/") == true }?.key)
        // Older queues could omit per-task owners even when groups were persisted.
        let queue = root.appendingPathComponent("background.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: queue)) as? [String: Any])
        var transfers = try XCTUnwrap(json["transfers"] as? [String: [String: Any]])
        transfers[sharedTask]?.removeValue(forKey: "collectionIDs")
        json["transfers"] = transfers
        try JSONSerialization.data(withJSONObject: json).write(to: queue)
        let upgraded = DownloadStore(root: root, transfers: transport)
        upgraded.configure(session: session)
        XCTAssertEqual(upgraded.collections.map(\.id), ["phone"])
        XCTAssertNotNil(upgraded.localURL(for: shared))
        XCTAssertNil(upgraded.localURL(for: retired))
        XCTAssertFalse(FileManager.default.fileExists(atPath: retiredURL.path))
        XCTAssertTrue(transport.active.contains(sharedTask))
        XCTAssertFalse(transport.cancelled.contains(sharedTask))
        XCTAssertTrue(transport.cancelled.contains(retiredTask))
        XCTAssertEqual(upgraded.totalBytes, 3)
        let reopened = DownloadStore(root: root, transfers: transport)
        reopened.configure(session: session)
        XCTAssertEqual(reopened.collections.map(\.id), ["phone"])
        XCTAssertNotNil(reopened.localURL(for: shared))
        XCTAssertTrue(reopened.isTrackQueued(pendingShared.id))
    }
    func testUpgradeInfersMissingOwnershipAndRetiresEmptyLegacyGroups() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FakeBackgroundTransfers(root: root)
        let original = DownloadStore(root: root, transfers: transport)
        original.configure(session: session)
        let song = try item("song"), legacy = try item("watch-transfer:mix", type: "WatchTransfer")
        original.start([song], collection: legacy, client: JellyfinClient(session: session))
        let task = try XCTUnwrap(transport.active.first)
        let queue = root.appendingPathComponent("background.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: queue)) as? [String: Any])
        var records = try XCTUnwrap(json["transfers"] as? [String: [String: Any]])
        records[task]?.removeValue(forKey: "collectionIDs")
        json["transfers"] = records
        try JSONSerialization.data(withJSONObject: json).write(to: queue)
        let upgraded = DownloadStore(root: root, transfers: transport)
        upgraded.configure(session: session)
        XCTAssertTrue(upgraded.collections.isEmpty)
        XCTAssertTrue(transport.cancelled.contains(task))
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.path))
        // An explicit legacy owner must also be retired when its collection has no members.
        original.start([song], collection: legacy, client: JellyfinClient(session: session))
        json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: queue)) as? [String: Any])
        var groups = try XCTUnwrap(json["groups"] as? [[String: Any]])
        groups[0]["trackIDs"] = []
        json["groups"] = groups
        try JSONSerialization.data(withJSONObject: json).write(to: queue)
        let again = DownloadStore(root: root, transfers: transport)
        again.configure(session: session)
        XCTAssertTrue(again.collections.isEmpty)
        XCTAssertFalse(again.isDownloading)
        XCTAssertTrue(transport.active.isEmpty)
    }
    func testGroupLessLegacyQueuePreservesPendingPhoneOwnershipFromIndex() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FakeBackgroundTransfers(root: root)
        let original = DownloadStore(root: root, transfers: transport)
        original.configure(session: session)
        let song = try item("song")
        let client = JellyfinClient(session: session)
        original.start([song], collection: .playlist(id: "phone", name: "Phone"), client: client)
        original.start([song], collection: try item("watch-transfer:last", type: "WatchTransfer"), client: client)
        let task = try XCTUnwrap(transport.active.first)
        let queue = root.appendingPathComponent("background.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: queue)) as? [String: Any])
        json.removeValue(forKey: "groups")
        var records = try XCTUnwrap(json["transfers"] as? [String: [String: Any]])
        records[task]?.removeValue(forKey: "collectionIDs")
        json["transfers"] = records
        try JSONSerialization.data(withJSONObject: json).write(to: queue)
        let upgraded = DownloadStore(root: root, transfers: transport)
        upgraded.configure(session: session)
        XCTAssertEqual(upgraded.collections.map(\.id), ["phone"])
        XCTAssertTrue(transport.active.contains(task))
        XCTAssertFalse(transport.cancelled.contains(task))
        XCTAssertEqual(upgraded.collectionProgress["phone"]?.requested, 1)
    }
    func testNativeRetirementIsRestrictedToFormerOutgoingSpool() {
        let root = URL(fileURLWithPath: "/app/WatchSync")
        XCTAssertTrue(RetiredWatchCleanup.owns(root.appendingPathComponent("Outgoing/file.mp3"), root: root))
        XCTAssertFalse(RetiredWatchCleanup.owns(URL(fileURLWithPath: "/app/Offline/file.mp3"), root: root))
        XCTAssertFalse(RetiredWatchCleanup.owns(root.appendingPathComponent("Outgoing/../metadata.json"), root: root))
        XCTAssertFalse(RetiredWatchCleanup.owns(root.appendingPathComponent("Outgoing/nested/file.mp3"), root: root))
    }
    func testAccountIdentityKeepsExistingNamespaceAndPreferenceKeys() {
        let upper = ServerSession(server: URL(string: "https://retirement.invalid/")!, token: "other", userID: "USER", username: "Other", deviceID: "other")
        XCTAssertEqual(AccountIdentity.id(session), AccountIdentity.id(upper))
        XCTAssertEqual(AccountIdentity.id(session), DownloadStore.digest("https://retirement.invalid|user"))
        XCTAssertEqual(AccountIdentity.digest("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}
