import XCTest
@testable import Tentacle

final class MockProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

final class JellyfinClientTests: XCTestCase {
    private var transport: URLSession!
    private let session = ServerSession(server: URL(string: "https://music.example.com/jellyfin/")!,
        token: "test-token", userID: "user", username: "Andrew", deviceID: "device")
    override func setUp() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockProtocol.self]
        transport = URLSession(configuration: configuration)
    }
    override func tearDown() { transport.invalidateAndCancel(); MockProtocol.handler = nil }
    func testCombinedMetadataArtistKeepsItsOwnPhotoAndSourceServer() throws {
        let native = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"artist-photo","Name":"Artist","Type":"MusicArtist","ImageTags":{"Primary":"portrait"}}"#.utf8))
        let artist = MusicItem.metadataArtist(name: native.name, sample: native.scoped(to: session))
        var client = JellyfinClient(session: session, transport: transport)
        client.librarySessions = [session]
        let url = try XCTUnwrap(client.artworkURL(artist))
        XCTAssertEqual(url.path, "/jellyfin/Items/artist-photo/Images/Primary")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first { $0.name == "tag" }?.value, "portrait")
        XCTAssertEqual(query?.first { $0.name == "ApiKey" }?.value, session.token)
    }

    func testArtistDeduplicationPrefersAvailablePortraitWithoutLosingIDs() throws {
        let empty = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"a","Name":"alt-j","Type":"MusicArtist"}"#.utf8))
        let photo = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"b","Name":"Alt-j","Type":"MusicArtist","ImageTags":{"Primary":"portrait"}}"#.utf8))
        let rows = deduplicatedArtists([empty, photo])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].imageTags?["Primary"], "portrait")
        XCTAssertEqual(Set(rows[0].artistIDs ?? []), Set(["a", "b"]))
    }

    func testMetadataArtistUsesMatchingNativeReferenceInsteadOfAlbumCover() throws {
        let track = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"song","Name":"Song","Type":"Audio","AlbumId":"album","AlbumPrimaryImageTag":"cover","ArtistItems":[{"Id":"other","Name":"Other"},{"Id":"artist-native","Name":"Alt-j"}]}"#.utf8))
        let artist = MusicItem.metadataArtist(name: "alt-j", sample: track.scoped(to: session))
        var client = JellyfinClient(session: session, transport: transport)
        client.librarySessions = [session]
        let url = try XCTUnwrap(client.artworkURL(artist))
        XCTAssertEqual(url.path, "/jellyfin/Items/artist-native/Images/Primary")
        XCTAssertFalse(url.absoluteString.contains("cover"))
        XCTAssertEqual(track.scoped(to: session).remoteItem.artistItems, track.artistItems)
    }

    func testArtistMergeKeepsNativePortraitReferenceWithoutAnImageTag() throws {
        let track = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"song","Name":"Song","Type":"Audio","ArtistItems":[{"Id":"artist-native","Name":"Artist"}]}"#.utf8))
        var missing = MusicItem.metadataArtist(name: "ARTIST", sample: track)
        missing.artworkID = nil
        let linked = MusicItem.metadataArtist(name: "artist", sample: track)
        let merged = deduplicatedArtists([missing, linked])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].artworkID, "artist-native")
    }

    func testMetadataArtistWithoutNativeReferenceDoesNotUseAlbumCover() throws {
        let track = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"song","Name":"Song","Type":"Audio","AlbumId":"album","AlbumPrimaryImageTag":"cover"}"#.utf8))
        let client = JellyfinClient(session: session, transport: transport)
        XCTAssertNotNil(client.artworkURL(track))
        XCTAssertNil(client.artworkURL(.metadataArtist(name: "Artist", sample: track)))
    }

    func testServerValidationRequiresHTTPS() throws {
        XCTAssertThrowsError(try JellyfinClient.serverURL("http://192.168.1.10:8096"))
        XCTAssertEqual(try JellyfinClient.serverURL("https://music.example.com:8920").port, 8920)
        for invalid in ["music.example.com", "ftp://music.example.com", "https://user:password@example.com", "https://example.com?api_key=secret"] {
            XCTAssertThrowsError(try JellyfinClient.serverURL(invalid))
        }
    }
    func testLegacyHTTPLoginAndRequestsAreBlockedBeforeTransport() async throws {
        MockProtocol.handler = { _ in XCTFail("HTTP must never reach the transport"); return (200, Data()) }
        let server = URL(string: "http://legacy.example.com")!
        let client = JellyfinClient(session: ServerSession(server: server, token: "secret", userID: "user", username: "User", deviceID: "device"), transport: transport)
        do { _ = try await client.page(section: .albums); XCTFail("Expected HTTPS requirement") }
        catch JellyfinError.insecureServer { }
        do { _ = try await JellyfinClient.login(server: server, username: "user", password: "password", deviceID: "device", transport: transport); XCTFail("Expected HTTPS requirement") }
        catch JellyfinError.insecureServer { }
        let song = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"song","Name":"Song","Type":"Audio","AlbumId":"album","AlbumPrimaryImageTag":"art"}"#.utf8))
        XCTAssertFalse(client.streamURL(song).absoluteString.contains("secret"))
        XCTAssertNil(client.downloadRequest(song).value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(client.artworkURL(song))
    }

    func testLoginPreservesReverseProxyPathAndUsesJSONBody() async throws {
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/jellyfin/Users/AuthenticateByName")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.contains("DeviceId=\"device\"") == true)
            XCTAssertNil(request.url?.query)
            return (200, Data(#"{"AccessToken":"new-token","User":{"Id":"new-user","Name":"Andrew"}}"#.utf8))
        }
        let result = try await JellyfinClient.login(server: session.server, username: "Andrew", password: "secret", deviceID: "device", transport: transport)
        XCTAssertEqual(result.token, "new-token")
        XCTAssertEqual(result.userID, "new-user")
    }
    func testLibraryRequestUsesTokenHeaderAndSearchIsEncoded() async throws {
        MockProtocol.handler = { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "SearchTerm" }?.value, "AC/DC & Friends")
            XCTAssertEqual(query.first { $0.name == "StartIndex" }?.value, "100")
            XCTAssertFalse(request.url!.absoluteString.contains("test-token"))
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")!.contains("test-token"))
            return (200, Data(#"{"Items":[{"Id":"album","Name":"Album","Type":"MusicAlbum"}],"TotalRecordCount":101}"#.utf8))
        }
        let page = try await JellyfinClient(session: session, transport: transport).page(section: .albums, start: 100, search: "AC/DC & Friends")
        XCTAssertEqual(page.items.first?.id, "album")
        XCTAssertEqual(page.totalRecordCount, 101)
    }
    func testTracksFetchEveryPageAndPreservePlaylistOrder() async throws {
        var offsets: [String] = []
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/jellyfin/Playlists/playlist/Items")
            let offset = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "StartIndex" }!.value!
            offsets.append(offset)
            let id = offset == "0" ? "second" : "first"
            return (200, Data("{\"Items\":[{\"Id\":\"\(id)\",\"Name\":\"Song\",\"Type\":\"Audio\"}],\"TotalRecordCount\":2}".utf8))
        }
        let item = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"playlist","Name":"Road trip","Type":"Playlist"}"#.utf8))
        let tracks = try await JellyfinClient(session: session, transport: transport).tracks(in: item)
        XCTAssertEqual(offsets, ["0", "1"])
        XCTAssertEqual(tracks.map(\.id), ["second", "first"])
    }
    func testArtistsUseAudioMetadataFilter() async throws {
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/jellyfin/Artists")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "IncludeItemTypes" }?.value, "Audio")
            return (200, Data(#"{"Items":[{"Id":"artist","Name":"An Artist","Type":"MusicArtist"}],"TotalRecordCount":1}"#.utf8))
        }
        let page = try await JellyfinClient(session: session, transport: transport).page(section: .artists)
        XCTAssertEqual(page.items.first?.name, "An Artist")
    }
    func testPlaylistRemovalUsesEntryIDInsteadOfSongIDAndAcceptsNoContent() async throws {
        var deleted: [String] = []
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/jellyfin/Playlists/playlist/Items")
            if request.httpMethod == "DELETE" {
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
                deleted.append(query.first { $0.name == "EntryIds" }!.value!)
                XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")!.contains("test-token"))
                return (204, Data())
            }
            return (200, Data(#"{"Items":[{"Id":"song","Name":"Song","Type":"Audio","PlaylistItemId":"first-entry"},{"Id":"song","Name":"Song","Type":"Audio","PlaylistItemId":"second-entry"}],"TotalRecordCount":2}"#.utf8))
        }
        let client = JellyfinClient(session: session, transport: transport)
        let tracks = try await client.tracks(in: .playlist(id: "playlist", name: "Mix"))
        XCTAssertEqual(tracks.map(\.playlistItemId), ["first-entry", "second-entry"])
        try await client.removeFromPlaylist("playlist", track: tracks[1])
        XCTAssertEqual(deleted, ["second-entry"])
    }
    func testPlaylistRemovalRejectsMissingEntryBeforeMakingRequest() async throws {
        MockProtocol.handler = { _ in XCTFail("Must not delete using a song ID"); return (204, Data()) }
        let track = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"song","Name":"Song","Type":"Audio"}"#.utf8))
        do {
            try await JellyfinClient(session: session, transport: transport).removeFromPlaylist("playlist", track: track)
            XCTFail("Expected missing entry error")
        } catch PlaylistEditError.missingEntry { }
    }
    func testPlaylistRemovalReportsPermissionAndServerFailures() async throws {
        let track = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"song","Name":"Song","PlaylistItemId":"entry"}"#.utf8))
        let client = JellyfinClient(session: session, transport: transport)
        MockProtocol.handler = { _ in (403, Data()) }
        do {
            try await client.removeFromPlaylist("playlist", track: track)
            XCTFail("Expected permission error")
        } catch PlaylistEditError.permission { }
        MockProtocol.handler = { _ in (500, Data()) }
        do {
            try await client.removeFromPlaylist("playlist", track: track)
            XCTFail("Expected server error")
        } catch JellyfinError.http(500) { }
    }
    func testAddingSongsUsesSongIDsInSelectionOrderAndAcceptsNoContent() async throws {
        var calls = 0
        MockProtocol.handler = { request in
            calls += 1
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/jellyfin/Playlists/mix/Items")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "Ids" }?.value, "second,first")
            XCTAssertEqual(query.first { $0.name == "UserId" }?.value, "user")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")!.contains("test-token"))
            XCTAssertFalse(request.url!.absoluteString.contains("test-token"))
            return (204, Data())
        }
        let tracks = try JSONDecoder().decode([MusicItem].self, from: Data(#"[{"Id":"second","Name":"Second","PlaylistItemId":"entry2"},{"Id":"first","Name":"First","PlaylistItemId":"entry1"}]"#.utf8))
        let client = JellyfinClient(session: session, transport: transport)
        try await client.addToPlaylist("mix", tracks: tracks)
        try await client.addToPlaylist("mix", tracks: [])
        XCTAssertEqual(calls, 1)
    }
    func testNewPlaylistIsPrivateAndUsesTheSelectedSongsServer() async throws {
        let second = ServerSession(server: URL(string: "https://another.example.com")!, token: "second-token",
                                   userID: "second-user", username: "Reviewer", deviceID: "device")
        var client = JellyfinClient(session: session, transport: transport)
        client.librarySessions = [session, second]
        let tracks = try JSONDecoder().decode([MusicItem].self, from: Data(#"[{"Id":"b","Name":"B"},{"Id":"a","Name":"A"}]"#.utf8))
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url?.absoluteString, "https://another.example.com/Playlists")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.contains("second-token") == true)
            let json = try Self.playlistRequestBody(request)
            XCTAssertEqual(json["Name"] as? String, "New Mix")
            XCTAssertEqual(json["Ids"] as? [String], ["b", "a"])
            XCTAssertEqual(json["UserId"] as? String, "second-user")
            XCTAssertEqual(json["MediaType"] as? String, "Audio")
            XCTAssertEqual(json["IsPublic"] as? Bool, false)
            return (200, Data(#"{"Id":"new-playlist"}"#.utf8))
        }
        let id = try await client.createPlaylist(named: " New Mix ", tracks: tracks.map { $0.scoped(to: second) })
        XCTAssertEqual(id, "new-playlist")

        MockProtocol.handler = { _ in XCTFail("Mixed-server selections must never create a playlist"); return (500, Data()) }
        do {
            _ = try await client.createPlaylist(named: "Cross-server", tracks: [tracks[0].scoped(to: session), tracks[1].scoped(to: second)])
            XCTFail("Expected cross-server error")
        } catch PlaylistEditError.crossServer { }
    }

    func testEmptyPlaylistIsPrivateAndUsesTheChosenAccount() async throws {
        let second = ServerSession(server: session.server, token: "second-token",
                                   userID: "second-user", username: "Reviewer", deviceID: "device")
        var client = JellyfinClient(session: session, transport: transport)
        client.librarySessions = [session, second]
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/jellyfin/Playlists")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.contains("second-token") == true)
            let json = try Self.playlistRequestBody(request)
            XCTAssertEqual(json["Name"] as? String, "New Mix")
            XCTAssertEqual(json["Ids"] as? [String], [])
            XCTAssertEqual(json["UserId"] as? String, "second-user")
            XCTAssertEqual(json["MediaType"] as? String, "Audio")
            XCTAssertEqual(json["IsPublic"] as? Bool, false)
            return (200, Data(#"{"Id":"new-playlist"}"#.utf8))
        }
        let id = try await client.createEmptyPlaylist(named: " New Mix ", serverKey: second.connectionID)
        XCTAssertEqual(id, "new-playlist")

        MockProtocol.handler = { _ in
            XCTFail("An unavailable destination must never create a playlist")
            return (500, Data())
        }
        do {
            _ = try await client.createEmptyPlaylist(named: "Other Mix", serverKey: "disconnected")
            XCTFail("Expected an unavailable destination error")
        } catch PlaylistEditError.destinationUnavailable { }
    }

    private static func playlistRequestBody(_ request: URLRequest) throws -> [String: Any] {
        let data: Data
        if let body = request.httpBody {
            data = body
        } else {
            let stream = try XCTUnwrap(request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            var bytes = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            var count = stream.read(&buffer, maxLength: buffer.count)
            while count > 0 {
                bytes.append(contentsOf: buffer.prefix(count))
                count = stream.read(&buffer, maxLength: buffer.count)
            }
            data = bytes
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testPlaylistPickerFetchesEveryServerPage() async throws {
        var offsets: [String] = []
        MockProtocol.handler = { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "IncludeItemTypes" }?.value, "Playlist")
            let offset = query.first { $0.name == "StartIndex" }!.value!
            offsets.append(offset)
            return (200, Data("{\"Items\":[{\"Id\":\"\(offset)\",\"Name\":\"Mix\",\"Type\":\"Playlist\"}],\"TotalRecordCount\":2}".utf8))
        }
        let lists = try await JellyfinClient(session: session, transport: transport).allPlaylists()
        XCTAssertEqual(lists.map(\.id), ["0", "1"])
        XCTAssertEqual(offsets, ["0", "1"])
    }
    func testAddingSongsReportsPermissionFailure() async throws {
        MockProtocol.handler = { _ in (403, Data()) }
        let track = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"song","Name":"Song"}"#.utf8))
        do {
            try await JellyfinClient(session: session, transport: transport).addToPlaylist("mix", tracks: [track])
            XCTFail("Expected permission error")
        } catch PlaylistEditError.permission { }
    }
    func testMetadataFallbackCombinesTagsAndFindsArtistTracks() async throws {
        var offsets: [String] = []
        MockProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Artists") {
                return (200, Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8))
            }
            let offset = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "StartIndex" }!.value!
            offsets.append(offset)
            if offset == "0" {
                return (200, Data(#"{"Items":[{"Id":"a","Name":"First song","Type":"Audio","Artists":[" Artist One ","Guest"],"AlbumArtist":"Artist One"}],"TotalRecordCount":2}"#.utf8))
            }
            return (200, Data(#"{"Items":[{"Id":"b","Name":"Second song","Type":"Audio","Artists":["artist one"],"AlbumArtist":""}],"TotalRecordCount":2}"#.utf8))
        }
        let client = JellyfinClient(session: session, transport: transport)
        let artists = try await client.page(section: .artists)
        XCTAssertEqual(artists.items.map(\.name), ["Artist One", "Guest"])
        let tracks = try await client.tracks(in: artists.items[0])
        XCTAssertEqual(tracks.map(\.id), ["a", "b"])
        let search = try await client.page(section: .artists, search: "guest")
        XCTAssertEqual(search.items.map(\.name), ["Guest"])
        XCTAssertEqual(offsets, ["0", "1"], "The fallback should reuse its metadata cache")
    }
    func testArtistVariantsAcrossPagesMergeAndQueryAllIDs() async throws {
        MockProtocol.handler = { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            if request.url!.path.hasSuffix("/Artists") {
                let offset = query.first { $0.name == "StartIndex" }!.value!
                let name = offset == "0" ? "alt-j" : "alt‐J"
                let id = offset == "0" ? "first" : "second"
                return (200, Data("{\"Items\":[{\"Id\":\"\(id)\",\"Name\":\"\(name)\",\"Type\":\"MusicArtist\"}],\"TotalRecordCount\":2}".utf8))
            }
            XCTAssertEqual(query.first { $0.name == "ArtistIds" }?.value, "first,second")
            return (200, Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8))
        }
        let client = JellyfinClient(session: session, transport: transport)
        let page = try await client.page(section: .artists)
        XCTAssertEqual(page.totalRecordCount, 1)
        XCTAssertEqual(page.items[0].artistIDs, ["first", "second"])
        _ = try await client.tracks(in: page.items[0])
    }
    func testDownloadUsesHeaderAuthenticationAndCompatibleAudio() throws {
        let item = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"song","Name":"Song"}"#.utf8))
        let request = JellyfinClient(session: session).downloadRequest(item)
        XCTAssertEqual(request.url?.path, "/jellyfin/Audio/song/stream.mp3")
        XCTAssertFalse(request.url!.absoluteString.contains("test-token"))
        XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")!.contains("test-token"))
    }
    func testUnauthorizedIsActionable() async throws {
        MockProtocol.handler = { _ in (401, Data()) }
        do {
            _ = try await JellyfinClient(session: session, transport: transport).page(section: .albums)
            XCTFail("Expected rejection")
        } catch JellyfinError.unauthorized { } catch { XCTFail("Unexpected \(error)") }
    }
    func testArtworkUsesSupportedQueryAuthentication() throws {
        let item = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"album","Name":"Album","ImageTags":{"Primary":"image-tag"}}"#.utf8))
        let url = try XCTUnwrap(JellyfinClient(session: session).artworkURL(item))
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(query.first { $0.name == "ApiKey" }?.value, "test-token")
        XCTAssertNil(query.first { $0.name == "api_key" })
        XCTAssertEqual(url.path, "/jellyfin/Items/album/Images/Primary")
    }
    func testPlaybackDiagnosticsUseHeadAndKeepHTTPStatus() async throws {
        MockProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "HEAD")
            XCTAssertEqual(request.url?.path, "/jellyfin/Audio/track/universal")
            return (403, Data())
        }
        let item = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"track","Name":"Song"}"#.utf8))
        let status = try await JellyfinClient(session: session, transport: transport).streamStatus(item)
        XCTAssertEqual(status, 403)
    }
    func testStreamUsesCompatibleTranscodingAndDisablesRemoteRedirects() throws {
        let item = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"track","Name":"Song","RunTimeTicks":900000000}"#.utf8))
        let url = JellyfinClient(session: session).streamURL(item)
        XCTAssertEqual(url.path, "/jellyfin/Audio/track/universal")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(query.first { $0.name == "ApiKey" }?.value, "test-token")
        XCTAssertNil(query.first { $0.name == "api_key" })
        XCTAssertEqual(query.first { $0.name == "EnableRedirection" }?.value, "false")
        XCTAssertEqual(query.first { $0.name == "TranscodingContainer" }?.value, "mp3")
        XCTAssertEqual(item.duration, 90)
    }
    func testMaintenanceCanInvalidateArtistMetadataToDiscoverNewReleases() async throws {
        let cache = MetadataMusicCache()
        var revision = 1
        var fetches = 0
        MockProtocol.handler = { _ in
            fetches += 1
            return (200, Data("{\"Items\":[{\"Id\":\"song-\(revision)\",\"Name\":\"Song\",\"Type\":\"Audio\"}],\"TotalRecordCount\":1}".utf8))
        }
        let client = JellyfinClient(session: session, transport: transport)
        let first = try await cache.tracks(using: client)
        revision = 2
        let cached = try await cache.tracks(using: client)
        XCTAssertEqual(first.map(\.id), cached.map(\.id))
        XCTAssertEqual(fetches, 1)
        await cache.invalidate(for: session)
        let refreshed = try await cache.tracks(using: client)
        XCTAssertEqual(refreshed.map(\.id), ["song-2"])
        XCTAssertEqual(fetches, 2)
    }

}
