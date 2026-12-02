import XCTest
@testable import Tentacle

@MainActor
final class LibrarySortTests: XCTestCase {
    private func item(_ id: String, name: String, date: String? = nil, artist: String? = nil, album: String? = nil) throws -> MusicItem {
        var data: [String: Any] = ["Id": id, "Name": name, "Type": "Audio"]
        if let date { data["DateCreated"] = date }
        if let artist { data["Artists"] = [artist] }
        if let album { data["Album"] = album; data["AlbumId"] = album }
        return try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: data))
    }
    func testRecentOrderHandlesJellyfinFractionalDatesAndUnknownDatesWithoutInventingRecency() throws {
        let old = try item("old", name: "A", date: "2020-01-01T00:00:00Z")
        let new = try item("new", name: "Z", date: "2026-10-28T12:00:00.0000000Z")
        let unknown = try item("unknown", name: "B"), invalid = try item("invalid", name: "C", date: "0001-01-01T00:00:00.0000000Z")
        XCTAssertNotNil(new.libraryAddedDate)
        XCTAssertNil(invalid.libraryAddedDate)
        XCTAssertEqual(LibrarySort.recentlyAdded.ordered([unknown, old, invalid, new]).map(\.id), ["new", "old", "unknown", "invalid"])
        XCTAssertEqual(LibrarySort.name.ordered([new, old]).map(\.id), ["old", "new"])
    }
    func testAlbumRecentQuerySortsOnServerBeforeApplyingPagination() async throws {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [MockProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.invalidateAndCancel(); MockProtocol.handler = nil }
        MockProtocol.handler = { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "SortBy" }?.value, "DateCreated")
            XCTAssertEqual(query.first { $0.name == "SortOrder" }?.value, "Descending")
            XCTAssertEqual(query.first { $0.name == "StartIndex" }?.value, "100")
            XCTAssertTrue(query.first { $0.name == "Fields" }!.value!.contains("DateCreated"))
            return (200, Data(#"{"Items":[],"TotalRecordCount":101}"#.utf8))
        }
        let client = JellyfinClient(session: session(), transport: transport)
        let page = try await client.page(section: .albums, start: 100, sort: .recentlyAdded)
        XCTAssertEqual(page.totalRecordCount, 101)
    }
    private func session() -> ServerSession {
        ServerSession(server: URL(string: "https://recent.invalid")!, token: "token", userID: UUID().uuidString, username: "User", deviceID: "device")
    }
    func testRecentArtistsUseNewestMusicAndMergeCaseVariantsBeforePagination() async throws {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [MockProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.invalidateAndCancel(); MockProtocol.handler = nil }
        let artists: [[String: Any]] = (0..<101).map { ["Id": "artist-\($0)", "Name": String(format: "Artist %03d", $0), "Type": "MusicArtist"] }
        let formatter = ISO8601DateFormatter()
        let tracks: [[String: Any]] = (0..<101).map { index in
            ["Id": "song-\(index)", "Name": "Song", "Type": "Audio", "Artists": [String(format: "ARTIST %03d", index)], "DateCreated": formatter.string(from: Date(timeIntervalSince1970: 1_700_000_000 + Double(index * 100)))]
        }
        MockProtocol.handler = { request in
            let result = request.url!.path.hasSuffix("/Artists") ? artists + [["Id": "other-id", "Name": "ARTIST 100", "Type": "MusicArtist"]] : tracks
            return (200, try JSONSerialization.data(withJSONObject: ["Items": result, "TotalRecordCount": result.count]))
        }
        let client = JellyfinClient(session: session(), transport: transport)
        let first = try await client.page(section: .artists, sort: .recentlyAdded)
        XCTAssertEqual(first.totalRecordCount, 101)
        XCTAssertEqual(first.items.first?.name, "Artist 100")
        XCTAssertEqual(first.items.first?.artistIDs, ["artist-100", "other-id"])
        let last = try await client.page(section: .artists, start: 100, sort: .recentlyAdded)
        XCTAssertEqual(last.items.map(\.name), ["Artist 000"])
    }
    func testOfflineArtistAndAlbumListsUseCachedDates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root)); store.configure(session: session())
        let file = root.appendingPathComponent("fixture"); try Data([1,2,3]).write(to: file)
        let old = try item("old", name: "Old song", date: "2020-01-01T00:00:00Z", artist: "A old artist", album: "A old album")
        let new = try item("new", name: "New song", date: "2026-10-28T12:00:00Z", artist: "Z new artist", album: "Z new album")
        try store.importFile(file, item: old); try store.importFile(file, item: new)
        XCTAssertEqual(store.offlinePage(section: .artists, sort: .recentlyAdded).items.map(\.name), ["Z new artist", "A old artist"])
        XCTAssertEqual(store.offlinePage(section: .albums, sort: .recentlyAdded).items.map(\.name), ["Z new album", "A old album"])
        XCTAssertEqual(store.offlinePage(section: .albums).items.first?.name, "A old album")
    }
}
