import XCTest
import CryptoKit
@testable import Tentacle

@MainActor
final class ArtistIdentityTests: XCTestCase {
    private func artist(_ id: String, _ name: String) throws -> MusicItem {
        try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject:
            ["Id": id, "Name": name, "Type": "MusicArtist"]))
    }
    func testCapitalizationOnlyVariantsKeepOneStableRowAcrossRefreshOrderChanges() throws {
        let variants = try [artist("b", "Alt-j"), artist("a", "alt-j"), artist("c", "ALT-J")]
        let first = deduplicatedArtists(variants)
        let refreshed = deduplicatedArtists(Array(variants.reversed()))
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first, refreshed)
        XCTAssertEqual(first[0].libraryRowID, "artist:alt-j")
        XCTAssertEqual(first[0].artistIDs, ["a", "b", "c"])
        XCTAssertEqual(variants[0].libraryRowID, variants[1].libraryRowID)
        // Distinct artists still have distinct row identities.
        XCTAssertNotEqual(try artist("other", "Alt-Jay").libraryRowID, first[0].libraryRowID)
    }
    func testCaseOnlyServerVariantsMergeBeforePaginationAndPlaySongsFromEveryNativeID() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.invalidateAndCancel(); MockProtocol.handler = nil }
        let names = ["alt-j", "Alt-j", "ALT-J"]
        MockProtocol.handler = { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            if request.url!.path.hasSuffix("/Artists") {
                let offset = Int(query.first { $0.name == "StartIndex" }!.value!)!
                return (200, try JSONSerialization.data(withJSONObject: ["Items": [["Id": "artist-\(offset)", "Name": names[offset], "Type": "MusicArtist"]], "TotalRecordCount": 3]))
            }
            XCTAssertEqual(query.first { $0.name == "ArtistIds" }?.value, "artist-0,artist-1,artist-2")
            return (200, try JSONSerialization.data(withJSONObject: ["Items": names.enumerated().map { ["Id": "song-\($0.offset)", "Name": "Song", "Type": "Audio", "Artists": [$0.element]] }, "TotalRecordCount": 3]))
        }
        let session = ServerSession(server: URL(string: "https://case-only.invalid")!, token: "token", userID: "user", username: "User", deviceID: "device")
        let client = JellyfinClient(session: session, transport: transport)
        let page = try await client.page(section: .artists, search: "AlT-j")
        XCTAssertEqual(page.totalRecordCount, 1)
        XCTAssertEqual(page.items.count, 1)
        let tracks = try await client.tracks(in: page.items[0])
        XCTAssertEqual(Set(tracks.map(\.id)), ["song-0", "song-1", "song-2"])
        let next = try await client.page(section: .artists, start: 1)
        XCTAssertTrue(next.items.isEmpty)
        XCTAssertEqual(next.totalRecordCount, 1)
    }
    func testDownloadedAlbumCoverCannotOverrideArtistPortrait() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = ServerSession(server: URL(string: "https://portrait.invalid")!, token: "token", userID: "user", username: "User", deviceID: "device")
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session)
        let track = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"song","Name":"Song","Type":"Audio","AlbumId":"album","AlbumPrimaryImageTag":"cover"}"#.utf8))
        let filename = SHA256.hash(data: Data("album".utf8)).map { String(format: "%02x", $0) }.joined() + ".jpg"
        let directory = root.appendingPathComponent(AccountIdentity.id(session))
        try Data([1, 2, 3]).write(to: directory.appendingPathComponent(filename))
        XCTAssertNotNil(store.artworkURL(for: track))
        XCTAssertNil(store.artworkURL(for: .metadataArtist(name: "Artist", sample: track)))
    }

    func testOfflineArtistsMergeCapitalizationWithoutLosingEitherSongs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: ServerSession(server: URL(string: "https://case-only.invalid")!, token: "token", userID: "user", username: "User", deviceID: "device"))
        let file = root.appendingPathComponent("fixture")
        try Data([1,2,3]).write(to: file)
        for (index, name) in ["alt-j", "Alt-j"].enumerated() {
            let song = try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: ["Id": "song-\(index)", "Name": "Song", "Type": "Audio", "Artists": [name]]))
            try store.importFile(file, item: song)
        }
        let page = store.offlinePage(section: .artists, search: "ALT-J")
        XCTAssertEqual(page.totalRecordCount, 1)
        XCTAssertEqual(Set(store.offlineTracks(in: page.items[0]).map(\.id)), ["song-0", "song-1"])
    }
}
