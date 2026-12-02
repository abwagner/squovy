import XCTest
@testable import Tentacle

@MainActor
final class PlaybackOrderTests: XCTestCase {
    private struct SeededRandom: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state }
    }
    private func song(_ id: String, album: String? = nil, disc: Int = 1, number: Int = 1) throws -> MusicItem {
        var json: [String: Any] = ["Id": id, "Name": id, "Type": "Audio", "IndexNumber": number, "ParentIndexNumber": disc]
        if let album { json["AlbumId"] = album; json["Album"] = album }
        return try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: json))
    }
    func testSongShufflePermutesIndividualSongsAndDoesNotForceAlbumBlocks() throws {
        let songs = try (0..<12).map { try song("song-\($0)", album: "album-\($0 / 4)", number: $0 % 4 + 1) }
        var orders: Set<[String]> = []
        var interleaved = false
        for seed in 1...24 {
            var random = SeededRandom(state: UInt64(seed))
            let queue = PlaybackOrder.shuffled(songs, mode: .songs, avoidingFirstTrack: nil, avoidingFirstAlbum: nil, using: &random)
            XCTAssertEqual(Set(queue.map(\.id)), Set(songs.map(\.id)))
            orders.insert(queue.map(\.id))
            let albums = queue.map(PlaybackOrder.albumKey)
            for album in Set(albums) {
                let positions = albums.indices.filter { albums[$0] == album }
                if positions.last! - positions.first! + 1 > positions.count { interleaved = true }
            }
        }
        XCTAssertGreaterThan(orders.count, 1)
        XCTAssertTrue(interleaved, "Song shuffle must not silently become album shuffle")
    }
    func testNewSongShuffleDoesNotRepeatPreviousStartingSongWhenAlternativesExist() throws {
        let songs = try [song("a"), song("b"), song("c")]
        var previous = "a"
        for _ in 0..<10 {
            var random = SeededRandom(state: 42)
            let queue = PlaybackOrder.shuffled(songs, mode: .songs, avoidingFirstTrack: previous, avoidingFirstAlbum: nil, using: &random)
            XCTAssertNotEqual(queue.first?.id, previous)
            previous = try XCTUnwrap(queue.first?.id)
        }
    }
    func testAlbumShuffleGroupsOnlySelectedSongsInDiscAndTrackOrder() throws {
        let a2 = try song("a2", album: "a", number: 2), a1 = try song("a1", album: "a", number: 1)
        let aDisc2 = try song("ad2", album: "a", disc: 2), b = try song("b1", album: "b")
        var random = SeededRandom(state: 9)
        let queue = PlaybackOrder.shuffled([aDisc2, b, a2, a1], mode: .albums, avoidingFirstTrack: nil, avoidingFirstAlbum: "album:a", using: &random)
        XCTAssertEqual(queue.map(\.id), ["b1", "a1", "a2", "ad2"])
        XCTAssertEqual(queue.count, 4, "Do not fetch or add songs outside the chosen playlist")
    }
    func testDuplicateEntriesAndSongsWithoutAlbumMetadataAreRetained() throws {
        let a = try song("a"), b = try song("b")
        for mode in ShuffleMode.allCases {
            var random = SeededRandom(state: 7)
            let queue = PlaybackOrder.shuffled([a, a, b], mode: mode, avoidingFirstTrack: nil, avoidingFirstAlbum: nil, using: &random)
            XCTAssertEqual(queue.filter { $0.id == "a" }.count, 2)
            XCTAssertEqual(queue.filter { $0.id == "b" }.count, 1)
        }
        XCTAssertNotEqual(PlaybackOrder.albumKey(a), PlaybackOrder.albumKey(b))
    }
    func testNextFollowsShuffledQueueRatherThanReturningToAlbumOrder() throws {
        let previousTrack = UserDefaults.standard.object(forKey: "last-shuffle-start")
        let previousAlbum = UserDefaults.standard.object(forKey: "last-shuffle-album")
        let player = MusicPlayer()
        defer {
            player.stop()
            UserDefaults.standard.set(previousTrack, forKey: "last-shuffle-start")
            UserDefaults.standard.set(previousAlbum, forKey: "last-shuffle-album")
        }
        let songs = try (0..<10).map { try song("track-\($0)", album: "album-\($0 / 5)", number: $0 % 5 + 1) }
        player.playShuffled(songs)
        let queued = player.queue.map(\.id)
        for id in queued { XCTAssertEqual(player.current?.id, id); player.next() }
        XCTAssertEqual(player.index, queued.count - 1)
        player.playShuffled(songs)
        XCTAssertNotEqual(player.current?.id, queued.first)
        player.play(songs)
        XCTAssertEqual(player.queue.map(\.id), songs.map(\.id), "Plain Play preserves playlist order")
    }
    func testPlaylistShuffleChoiceIsScopedToAccountAndDefaultsToSongs() {
        let first = ServerSession(server: URL(string: "https://shuffle.invalid")!, token: "token", userID: "first", username: "First", deviceID: "device")
        let second = ServerSession(server: first.server, token: first.token, userID: "second", username: "Second", deviceID: first.deviceID)
        let id = UUID().uuidString
        XCTAssertEqual(PlaylistPlaybackPreferences.mode(for: id, session: first), .songs)
        PlaylistPlaybackPreferences.set(.albums, for: id, session: first)
        XCTAssertEqual(PlaylistPlaybackPreferences.mode(for: id, session: first), .albums)
        XCTAssertEqual(PlaylistPlaybackPreferences.mode(for: id, session: second), .songs)
        UserDefaults.standard.removeObject(forKey: "playlist-shuffle:" + AccountIdentity.id(first) + ":" + id)
    }
}
