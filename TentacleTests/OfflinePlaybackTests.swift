import XCTest
import AVFoundation
import MediaPlayer
@testable import Tentacle

@MainActor
final class OfflinePlaybackTests: XCTestCase {
    private func session() -> ServerSession {
        ServerSession(server: URL(string: "https://unreachable.invalid")!, token: "expired-token", userID: "offline-user", username: "Offline", deviceID: "device")
    }
    private func item(_ id: String, name: String = "Saved song", type: String = "Audio", index: Int = 1) throws -> MusicItem {
        try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: [
            "Id": id, "Name": name, "Type": type, "Artists": [index == 1 ? "alt-j" : "Alt-j"],
            "AlbumArtist": "alt-j", "Album": "Offline album", "AlbumId": "album", "IndexNumber": index,
            "RunTimeTicks": 50_000_000]))
    }
    func testStrictModeSkipsUnreviewedDownloadsAndStopsAnUnreviewedCurrentSong() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session())
        let unknown = try item("unknown")
        var allowed = try item("allowed")
        allowed.tags = ["tentacle-child-v1:allowed:\(Int(Date().timeIntervalSince1970)):allowed:50000000"]
        try store.importFile(waveFile(in: root), item: unknown)
        try store.importFile(waveFile(in: root), item: allowed)
        let player = MusicPlayer(normalizationDefaults: defaults)
        player.downloads = store
        defer { player.stop() }
        player.childFriendly = true
        player.play([unknown, allowed, unknown])
        XCTAssertEqual(player.current?.id, allowed.id)
        XCTAssertEqual(player.sourceURL, store.localURL(for: allowed))
        player.jump(to: 2)
        XCTAssertNil(player.sourceURL)
        XCTAssertFalse(player.isPlaying)
        player.childFriendly = false
        player.play([unknown])
        XCTAssertNotNil(player.sourceURL)
        player.childFriendly = true
        XCTAssertNil(player.sourceURL)
        player.resume()
        XCTAssertNil(player.sourceURL)
    }

    func testNormalizationProcessesDownloadedAudioAndDoesNotResumeAfterPause() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session())
        var song = try item("normalized")
        song.normalizationGain = -6
        let file = try waveFile(in: root)
        try store.importFile(file, item: song)
        let player = MusicPlayer(normalizationDefaults: defaults)
        player.downloads = store
        player.normalizationMode = .album
        player.play([song, song])
        for _ in 0..<150 {
            if player.normalizationActive { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(player.normalizationActive, player.normalizationMessage ?? "Audio tap was not prepared")
        // The same entry points are used by CarPlay's song, Play all and Shuffle actions.
        player.next()
        for _ in 0..<150 {
            if player.normalizationActive { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(player.index, 1)
        XCTAssertEqual(player.normalizationMode, .album)
        XCTAssertTrue(player.normalizationActive, player.normalizationMessage ?? "Next song lost normalization")
        player.pause()
        player.normalizationMode = .track
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(player.isPlaying)
        player.normalizationMode = .off
        XCTAssertFalse(player.normalizationActive)
        player.stop()
    }

    private func waveFile(in root: URL) throws -> URL {
        var data = Data()
        func text(_ string: String) { data.append(contentsOf: string.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        let bytes = 22050 * 5 * 2
        text("RIFF"); number(UInt32(36 + bytes)); text("WAVEfmt "); number(UInt32(16))
        number(UInt16(1)); number(UInt16(1)); number(UInt32(22050)); number(UInt32(44100))
        number(UInt16(2)); number(UInt16(16)); text("data"); number(UInt32(bytes))
        data.append(Data(count: bytes))
        let file = root.appendingPathComponent("fixture.wav")
        try data.write(to: file)
        return file
    }
    func testSeekingDownloadedAudioUpdatesPositionWithoutResumingPausedPlayback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session())
        let song = try item("seek-local")
        try store.importFile(waveFile(in: root), item: song)
        let player = MusicPlayer()
        player.downloads = store
        defer { player.stop() }
        player.play([song])
        for _ in 0..<100 {
            if MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled)
        player.pause()
        player.seek(2.5)
        for _ in 0..<100 {
            if !player.isSeeking { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(player.isSeeking)
        XCTAssertEqual(player.elapsed, 2.5, accuracy: 0.2)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.error)
        player.stop()
        XCTAssertFalse(MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled)
    }

    func testRapidSeekKeepsLatestPositionAndInvalidTimesAreIgnored() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session())
        let song = try item("rapid-seek")
        try store.importFile(waveFile(in: root), item: song)
        let player = MusicPlayer()
        player.downloads = store
        defer { player.stop() }
        player.play([song])
        for _ in 0..<100 {
            if MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        player.pause()
        player.seek(4)
        player.seek(1.5)
        for _ in 0..<100 {
            if !player.isSeeking { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(player.isSeeking)
        XCTAssertEqual(player.elapsed, 1.5, accuracy: 0.2)
        player.seek(.nan)
        player.seek(.infinity)
        XCTAssertFalse(player.isSeeking)
        XCTAssertEqual(player.elapsed, 1.5, accuracy: 0.2)
        XCTAssertNil(player.error)
    }

    func testColdLoadedFileActuallyPlaysWithoutServerClient() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session())
        let song = try item("local")
        try store.importFile(waveFile(in: root), item: song)
        let reopened = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        reopened.configure(session: session())
        let connection = ConnectionStatus(monitoring: false, initiallyOffline: true)
        let player = MusicPlayer()
        player.downloads = reopened
        player.connection = connection
        defer { player.stop() }
        XCTAssertNil(player.client)
        player.play([song])
        XCTAssertEqual(player.sourceURL, reopened.localURL(for: song))
        XCTAssertTrue(player.sourceURL?.isFileURL == true)
        for _ in 0..<30 {
            if player.elapsed > 0.1 || player.error != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNil(player.error)
        XCTAssertGreaterThan(player.elapsed, 0.1)
        // Distinguish stale CarPlay rendering from incorrect app-published playback metadata.
        let info = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, song.name)
        XCTAssertGreaterThan((info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? NSNumber)?.doubleValue ?? 0, 0.1)
        XCTAssertEqual((info[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue, 1)
        player.pause()
        for _ in 0..<20 {
            if (MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue == 0 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual((MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue, 0)
    }
    func testOfflineQueueSkipsUnsavedTracksAndNeverSelectsStreamURL() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        store.configure(session: session())
        let first = try item("first"), missing = try item("missing"), last = try item("last", index: 2)
        let source = try waveFile(in: root)
        try store.importFile(source, item: first)
        try store.importFile(source, item: last)
        let connection = ConnectionStatus(monitoring: false, initiallyOffline: true)
        let player = MusicPlayer()
        player.client = JellyfinClient(session: session())
        player.downloads = store
        player.connection = connection
        defer { player.stop() }
        player.play([first, missing, last])
        player.next()
        XCTAssertEqual(player.current?.id, last.id)
        XCTAssertEqual(player.sourceURL, store.localURL(for: last))
        player.previous()
        XCTAssertEqual(player.current?.id, first.id)
        player.play([missing])
        XCTAssertNil(player.sourceURL)
        XCTAssertTrue(player.error?.contains("not downloaded") == true)
    }
    func testOfflinePlaylistsAlbumsArtistsAndSearchUseOnlySavedMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FakeBackgroundTransfers(root: root)
        let store = DownloadStore(root: root, transfers: transport)
        store.configure(session: session())
        let first = try item("first"), second = try item("second", index: 2)
        let file = try waveFile(in: root)
        try store.importFile(file, item: first)
        try store.importFile(file, item: second)
        let playlist = try item("playlist", name: "Offline playlist", type: "Playlist")
        store.start([second, first], collection: playlist, client: JellyfinClient(session: session()))
        XCTAssertTrue(transport.requests.isEmpty)
        let reopened = DownloadStore(root: root, transfers: FakeBackgroundTransfers(root: root))
        reopened.configure(session: session())
        let lists = reopened.offlinePage(section: .playlists)
        XCTAssertEqual(lists.items.map(\.name), ["Offline playlist"])
        XCTAssertEqual(reopened.offlineTracks(in: lists.items[0]).map(\.id), ["second", "first"])
        let albums = reopened.offlinePage(section: .albums)
        XCTAssertEqual(albums.items.map(\.name), ["Offline album"])
        XCTAssertEqual(reopened.offlineTracks(in: albums.items[0]).count, 2)
        let artists = reopened.offlinePage(section: .artists)
        XCTAssertEqual(artists.items.count, 1)
        XCTAssertEqual(reopened.offlineTracks(in: artists.items[0]).count, 2)
        XCTAssertEqual(reopened.offlinePage(section: .playlists, search: "OFFLINE").totalRecordCount, 1)
        XCTAssertEqual(reopened.offlinePage(section: .playlists, search: "absent").totalRecordCount, 0)
    }
}
