import XCTest
@testable import Tentacle

final class PlaylistTrackSortTests: XCTestCase {
    private func track(_ id: String, title: String, album: String? = nil, artist: String? = nil,
                       disc: Int = 1, number: Int = 1, duration: Int = 180, date: String? = nil,
                       entry: String? = nil) throws -> MusicItem {
        var json: [String: Any] = ["Id": id, "Name": title, "Type": "Audio", "IndexNumber": number,
                                  "ParentIndexNumber": disc, "RunTimeTicks": Int64(duration) * 10_000_000]
        if let album { json["Album"] = album; json["AlbumId"] = album }
        if let artist { json["Artists"] = [artist]; json["AlbumArtist"] = artist }
        if let date { json["DateCreated"] = date }
        if let entry { json["PlaylistItemId"] = entry }
        return try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testTitleDirectionsAreNaturalAndStableForCaseTiesAndDuplicateEntries() throws {
        let tracks = try [track("same", title: "Song 10", entry: "first"), track("two", title: "Song 2"),
                          track("same", title: "song 10", entry: "second")]
        XCTAssertEqual(PlaylistTrackSort.title.ordered(tracks).map(\.playlistItemId), [nil, "first", "second"])
        XCTAssertEqual(PlaylistTrackSort.titleDescending.ordered(tracks).map(\.playlistItemId), ["first", "second", nil])
        XCTAssertEqual(PlaylistTrackSort.playlist.ordered(tracks), tracks)
        XCTAssertEqual(tracks.map(\.id), ["same", "two", "same"])
    }

    func testAlbumDirectionsKeepDiscAndTrackOrderAndMissingAlbumsLast() throws {
        let tracks = try [track("a2", title: "A", album: "Alpha", disc: 2),
                          track("b", title: "B", album: "Beta"), track("a1b", title: "C", album: "Alpha", number: 2),
                          track("missing", title: "D"), track("a1a", title: "E", album: "Alpha")]
        XCTAssertEqual(PlaylistTrackSort.album.ordered(tracks).map(\.id), ["a1a", "a1b", "a2", "b", "missing"])
        XCTAssertEqual(PlaylistTrackSort.albumDescending.ordered(tracks).map(\.id), ["b", "a1a", "a1b", "a2", "missing"])
    }

    func testArtistDirectionsAndDurationUnknowns() throws {
        let tracks = try [track("b", title: "Beta", artist: "Zebra", duration: 60),
                          track("a", title: "Alpha", artist: "Ant", duration: 240),
                          track("unknown", title: "Unknown", duration: 0)]
        XCTAssertEqual(PlaylistTrackSort.artist.ordered(tracks).map(\.id), ["a", "b", "unknown"])
        XCTAssertEqual(PlaylistTrackSort.artistDescending.ordered(tracks).map(\.id), ["b", "a", "unknown"])
        XCTAssertEqual(PlaylistTrackSort.shortest.ordered(tracks).map(\.id), ["b", "a", "unknown"])
        XCTAssertEqual(PlaylistTrackSort.longest.ordered(tracks).map(\.id), ["a", "b", "unknown"])
    }

    func testNewestUsesLibraryDateAndKeepsUnknownLast() throws {
        let tracks = try [track("old", title: "Old", date: "2020-01-01T00:00:00Z"),
                          track("unknown", title: "Unknown"), track("new", title: "New", date: "2026-01-01T00:00:00Z")]
        XCTAssertEqual(PlaylistTrackSort.newest.ordered(tracks).map(\.id), ["new", "old", "unknown"])
    }

    func testSavedPreferenceIsScopedToPlaylistAndAccount() throws {
        let suite = "PlaylistTrackSortTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = ServerSession(server: URL(string: "https://music.example.com")!, token: "test", userID: "a", username: "A", deviceID: "d")
        let other = ServerSession(server: session.server, token: "other", userID: "b", username: "B", deviceID: "d")
        PlaylistTrackSort.album.save(for: "one", session: session, defaults: defaults)
        XCTAssertEqual(PlaylistTrackSort.saved(for: "one", session: session, defaults: defaults), .album)
        XCTAssertEqual(PlaylistTrackSort.saved(for: "two", session: session, defaults: defaults), .playlist)
        XCTAssertEqual(PlaylistTrackSort.saved(for: "one", session: other, defaults: defaults), .playlist)
    }

    private struct SeededRandom: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state }
    }

    func testSongShuffleStillRandomizesSortedPlaylistAndPreservesDuplicateEntries() throws {
        let tracks = try (0..<12).map { try track("song-\($0 % 11)", title: "Song \($0)", album: "Album \($0 / 4)", entry: "entry-\($0)") }
        let sorted = PlaylistTrackSort.album.ordered(tracks)
        var orders = Set<[String]>()
        for seed in 1...20 {
            var random = SeededRandom(state: UInt64(seed))
            let queue = PlaybackOrder.shuffled(sorted, mode: .songs, avoidingFirstTrack: sorted.first?.id, avoidingFirstAlbum: nil, using: &random)
            XCTAssertEqual(queue.count, sorted.count)
            XCTAssertEqual(Set(queue.compactMap(\.playlistItemId)), Set(tracks.compactMap(\.playlistItemId)))
            XCTAssertNotEqual(queue.first?.id, sorted.first?.id)
            orders.insert(queue.compactMap(\.playlistItemId))
        }
        XCTAssertGreaterThan(orders.count, 1)
    }

    func testAlbumShuffleAfterTitleSortKeepsAlbumGroupsInTrackOrder() throws {
        let tracks = try [track("a2", title: "A", album: "Alpha", number: 2),
                          track("b2", title: "B", album: "Beta", number: 2),
                          track("a1", title: "C", album: "Alpha"), track("b1", title: "D", album: "Beta")]
        let sorted = PlaylistTrackSort.title.ordered(tracks)
        var random = SeededRandom(state: 7)
        let queue = PlaybackOrder.shuffled(sorted, mode: .albums, avoidingFirstTrack: nil,
            avoidingFirstAlbum: PlaybackOrder.albumKey(tracks[0]), using: &random)
        XCTAssertEqual(queue.map(\.id), ["b1", "b2", "a1", "a2"])
    }

    @MainActor
    func testNextFollowsTheShuffleQueueInBothModesAfterDisplaySortChanges() throws {
        let tracks = try (0..<8).map { try track("song-\($0)", title: "Song \(7 - $0)", album: "Album \($0 / 4)", number: $0 % 4 + 1) }
        let oldSong = UserDefaults.standard.object(forKey: "last-shuffle-start")
        let oldAlbum = UserDefaults.standard.object(forKey: "last-shuffle-album")
        defer {
            UserDefaults.standard.set(oldSong, forKey: "last-shuffle-start")
            UserDefaults.standard.set(oldAlbum, forKey: "last-shuffle-album")
        }
        let player = MusicPlayer()
        defer { player.stop() }
        for mode in ShuffleMode.allCases {
            player.playShuffled(PlaylistTrackSort.album.ordered(tracks), mode: mode)
            let queue = player.queue
            XCTAssertEqual(Set(queue.map(\.id)), Set(tracks.map(\.id)))
            _ = PlaylistTrackSort.titleDescending.ordered(tracks)
            for next in queue.dropFirst() {
                player.next()
                XCTAssertEqual(player.current?.id, next.id)
            }
            XCTAssertEqual(player.queue, queue)
        }
    }

    func testThumbnailRequestUsesAlbumArtAndSmallImageSize() throws {
        var song = try track("song", title: "Song", album: "album")
        song = MusicItem(id: song.id, name: song.name, type: "Audio", album: song.album, artists: nil,
            albumArtist: nil, albumId: song.albumId, indexNumber: nil, parentIndexNumber: nil,
            runTimeTicks: nil, imageTags: nil, albumPrimaryImageTag: "cover")
        let session = ServerSession(server: URL(string: "https://music.example.com/jellyfin")!, token: "test", userID: "a", username: "A", deviceID: "d")
        let url = try XCTUnwrap(JellyfinClient(session: session).artworkURL(song, maxWidth: 96))
        XCTAssertEqual(url.path, "/jellyfin/Items/album/Images/Primary")
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "maxWidth" }?.value, "96")
    }
}
