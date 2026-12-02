import XCTest
@testable import Tentacle

@MainActor
final class CombinedLibraryTests: XCTestCase {
    private func session(_ host: String, user: String = "user", token: String? = nil) -> ServerSession {
        ServerSession(server: URL(string: "https://\(host).invalid")!, token: token ?? "token-\(host)", userID: user, username: host, deviceID: "device")
    }
    private func item(_ id: String = "same", type: String = "Audio", artist: String = "Artist") throws -> MusicItem {
        try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: [
            "Id": id, "Name": id, "Type": type, "Album": "Album", "AlbumId": "album", "Artists": [artist],
            "AlbumArtist": artist, "AlbumPrimaryImageTag": "art", "PlaylistItemId": "entry"
        ]))
    }
    private func library(_ sessions: [ServerSession], transport: URLSession = .shared) -> JellyfinClient {
        var client = JellyfinClient(session: ServerSession.libraryContext(sessions)!, transport: transport)
        client.librarySessions = sessions
        return client
    }
    private func mockedTransport() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockProtocol.self]
        return URLSession(configuration: configuration)
    }
    func testIdentityScopingAndRoutingNeverMixServerTokensOrItemIDs() throws {
        let one = session("one"), two = session("two")
        let raw = try item()
        let first = raw.scoped(to: one), second = raw.scoped(to: two)
        XCTAssertNotEqual(first.id, second.id)
        var forged = raw
        forged.serverKey = two.connectionID
        forged.originKeys = [two.connectionID]
        XCTAssertEqual(forged.scoped(to: one).serverKey, one.connectionID)
        XCTAssertEqual(forged.scoped(to: one).originKeys, [one.connectionID])
        XCTAssertEqual(first.remoteItem, raw)
        XCTAssertEqual(first.albumItem?.serverKey, one.connectionID)
        let client = library([one, two])
        for (track, expected) in [(first, one), (second, two)] {
            let stream = client.streamURL(track)
            XCTAssertEqual(stream.host, expected.server.host)
            XCTAssertTrue(stream.path.contains("/Audio/same/"))
            XCTAssertEqual(URLComponents(url: stream, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "ApiKey" }?.value, expected.token)
            let request = client.downloadRequest(track)
            XCTAssertEqual(request.url?.host, expected.server.host)
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.contains(expected.token) == true)
            XCTAssertEqual(client.artworkURL(track)?.host, expected.server.host)
        }
        let disconnected = library([one])
        XCTAssertEqual(disconnected.streamURL(second).host, "disconnected.invalid")
        XCTAssertNil(disconnected.downloadRequest(second).value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(disconnected.artworkURL(second))
        let encoded = String(decoding: try JSONEncoder().encode(first), as: UTF8.self)
        XCTAssertFalse(encoded.contains(one.token))
    }
    func testCombinedPaginationIncludesCollidingIDsFromBothServers() async throws {
        let one = session("pages-one"), two = session("pages-two")
        let transport = mockedTransport()
        defer { transport.invalidateAndCancel(); MockProtocol.handler = nil }
        MockProtocol.handler = { request in
            let host = request.url!.host!
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            let offset = Int(query.first { $0.name == "StartIndex" }!.value!)!
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")!.contains(host.contains("one") ? one.token : two.token))
            let items: [[String: Any]] = offset == 0 ? (0..<60).map { ["Id": "song-\($0)", "Name": "Song \($0)", "Type": "MusicAlbum"] } : []
            return (200, try JSONSerialization.data(withJSONObject: ["Items": items, "TotalRecordCount": 60]))
        }
        let client = library([one, two], transport: transport)
        let first = try await client.page(section: .albums)
        let last = try await client.page(section: .albums, start: 100)
        XCTAssertEqual(first.totalRecordCount, 120)
        XCTAssertEqual(first.items.count, 100)
        XCTAssertEqual(last.items.count, 20)
        XCTAssertEqual(Set((first.items + last.items).map(\.id)).count, 120)
    }
    func testArtistsMergeCapitalizationAcrossServersAndLoadSongsFromEachOrigin() async throws {
        let one = session("artists-one"), two = session("artists-two")
        let transport = mockedTransport()
        defer { transport.invalidateAndCancel(); MockProtocol.handler = nil }
        MockProtocol.handler = { request in
            let first = request.url!.host!.contains("one")
            let value: [String: Any]
            if request.url!.path == "/Artists" {
                value = ["Id": "artist", "Name": first ? "alt-j" : "Alt-j", "Type": "MusicArtist"]
            } else {
                value = ["Id": "same-song", "Name": "Song", "Type": "Audio", "Artists": [first ? "alt-j" : "Alt-j"]]
            }
            return (200, try JSONSerialization.data(withJSONObject: ["Items": [value], "TotalRecordCount": 1]))
        }
        let client = library([one, two], transport: transport)
        let artists = try await client.page(section: .artists)
        XCTAssertEqual(artists.items.count, 1)
        let tracks = try await client.tracks(in: artists.items[0])
        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(Set(tracks.compactMap(\.serverKey)), [one.connectionID, two.connectionID])
    }
    func testPlaylistWritesRejectForeignTracksBeforeSendingAndRouteNativeIDs() async throws {
        let one = session("writes-one"), two = session("writes-two")
        let transport = mockedTransport()
        defer { transport.invalidateAndCancel(); MockProtocol.handler = nil }
        let song = try item().scoped(to: one)
        let foreign = try item().scoped(to: two)
        let playlist = MusicItem.playlist(id: "list", name: "List").scoped(to: one)
        let client = library([one, two], transport: transport)
        MockProtocol.handler = { _ in XCTFail("Cross-server write must not be sent"); return (500, Data()) }
        do { try await client.addToPlaylist(playlist.id, tracks: [foreign]); XCTFail("Expected cross-server rejection") }
        catch PlaylistEditError.crossServer { }
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url?.host, one.server.host)
            XCTAssertEqual(request.url?.path, "/Playlists/list/Items")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "Ids" }?.value, "same")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")!.contains(one.token))
            return (204, Data())
        }
        try await client.addToPlaylist(playlist.id, tracks: [song])
    }
    func testUnavailableServerContributesLocalSelectionsWithoutBreakingHealthyServer() async throws {
        let one = session("partial-one"), two = session("partial-two")
        let transport = mockedTransport()
        defer { transport.invalidateAndCancel(); MockProtocol.handler = nil }
        let saved = MusicItem.playlist(id: "saved", name: "Saved").scoped(to: two)
        var client = library([one, two], transport: transport)
        client.offlineItems = { key, _, _, _ in key == two.connectionID ? [saved] : [] }
        MockProtocol.handler = { request in
            if request.url!.host == two.server.host { throw URLError(.cannotConnectToHost) }
            return (200, try JSONSerialization.data(withJSONObject: ["Items": [["Id": "online", "Name": "Online", "Type": "Playlist"]], "TotalRecordCount": 1]))
        }
        let page = try await client.page(section: .playlists)
        XCTAssertEqual(page.totalRecordCount, 2)
        XCTAssertEqual(Set(page.items.compactMap(\.serverKey)), [one.connectionID, two.connectionID])
    }
    func testVaultDecodesOldSingleSessionAndMultipleSessions() throws {
        let one = session("vault-one"), two = session("vault-two")
        XCTAssertEqual(SessionVault.decode(try JSONEncoder().encode(one)), [one])
        XCTAssertEqual(SessionVault.decode(try JSONEncoder().encode([one, two])), [one, two])
        XCTAssertEqual(SessionVault.decode(Data("invalid".utf8)), [])
    }
    func testMigrationPreservesFilesAcrossDisconnectAndReconnectWithoutIDCollisions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let one = session("migration-one"), two = session("migration-two")
        let raw = try item()
        let source = root.appendingPathComponent("source")
        for (index, server) in [one, two].enumerated() {
            let legacy = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
            legacy.configure(session: server)
            try Data(repeating: UInt8(index + 1), count: 3).write(to: source)
            try legacy.importFile(source, item: raw)
            legacy.start([raw], collection: MusicItem.playlist(id: "same-list", name: "List"), client: JellyfinClient(session: server))
        }
        let all = library([one, two])
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: all.session, clientOverride: all, legacySources: [one, two])
        let first = raw.scoped(to: one), second = raw.scoped(to: two)
        XCTAssertEqual(store.savedTracks.count, 2)
        let oldFile = root.appendingPathComponent(one.connectionID).appendingPathComponent(DownloadStore.digest(raw.id) + ".mp3")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path), "Legacy hard links must be retired so removal frees storage")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.localURL(for: first))), Data(repeating: 1, count: 3))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.localURL(for: second))), Data(repeating: 2, count: 3))
        XCTAssertEqual(store.offlinePage(section: .playlists).items.count, 2)
        let single = library([one])
        store.configure(session: single.session, clientOverride: single, legacySources: [one])
        XCTAssertNotNil(store.localURL(for: first))
        XCTAssertNil(store.localURL(for: second))
        // A write while a server is disconnected must preserve that server's hidden records.
        let extra = try item("extra").scoped(to: one)
        try store.importFile(source, item: extra)
        store.configure(session: all.session, clientOverride: all, legacySources: [one, two])
        XCTAssertNotNil(store.localURL(for: second))
        XCTAssertNotNil(store.localURL(for: extra))
        XCTAssertEqual(store.savedTracks.count, 3)
        XCTAssertEqual(store.offlinePage(section: .artists).items.count, 1)
    }
    func testStrictArtistRefreshFailsRatherThanPruningUnavailableServerSongs() async throws {
        let one = session("strict-one"), two = session("strict-two")
        let transport = mockedTransport()
        defer { transport.invalidateAndCancel(); MockProtocol.handler = nil }
        var client = library([one, two], transport: transport)
        client.requiresAllServers = true
        MockProtocol.handler = { request in
            if request.url?.host == two.server.host { throw URLError(.cannotConnectToHost) }
            return (200, try JSONSerialization.data(withJSONObject: ["Items": [["Id": "song", "Name": "Song", "Type": "Audio"]], "TotalRecordCount": 1]))
        }
        do { _ = try await MetadataMusicCache.shared.tracks(using: client); XCTFail("Partial metadata cannot replace a saved artist's membership") }
        catch is URLError { }
    }

    func testLegacyShortcutResolvesToOriginalServerInCombinedLibrary() throws {
        let one = session("shortcut-one"), two = session("shortcut-two")
        let client = library([one, two])
        let store = DownloadStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let picker = ShortcutPlaylistLibrary(session: client.session, downloads: store, offline: false, client: client)
        let legacy = PlaylistEntity(item: .playlist(id: "list", name: "List"), session: two)
        XCTAssertEqual(try picker.playlistID(for: legacy), two.connectionID + ":list")
        let unrelated = PlaylistEntity(item: .playlist(id: "list", name: "List"), session: session("unrelated"))
        XCTAssertThrowsError(try picker.playlistID(for: unrelated))
    }

    func testConnectionStatusFallsBackOnlyForUnavailableSourcesAndRecovers() throws {
        let one = session("status-one"), two = session("status-two")
        let connection = ConnectionStatus(monitoring: false)
        connection.configure(sessions: [one, two])
        connection.report(server: one.connectionID, reachable: false)
        XCTAssertFalse(connection.isOffline)
        XCTAssertFalse(connection.canStream(try item().scoped(to: one)))
        XCTAssertTrue(connection.canStream(try item().scoped(to: two)))
        connection.report(server: two.connectionID, reachable: false)
        XCTAssertTrue(connection.isOffline)
        connection.retry()
        XCTAssertFalse(connection.isOffline)
        XCTAssertTrue(connection.unavailableServers.isEmpty)
    }
}
