import XCTest
import SwiftUI
@testable import Tentacle

final class InstantMixTests: XCTestCase {
    private var transport: URLSession!
    private var client: JellyfinClient!
    override func setUp() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockProtocol.self]
        transport = URLSession(configuration: config)
        client = JellyfinClient(session: ServerSession(server: URL(string: "https://music.example.com/jellyfin/")!,
            token: "test-token", userID: UUID().uuidString, username: "Test", deviceID: "device"), transport: transport)
    }
    override func tearDown() { transport.invalidateAndCancel(); MockProtocol.handler = nil }
    private func item(_ type: String, id: String = "seed") throws -> MusicItem {
        try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: ["Id": id, "Name": "Example", "Type": type]))
    }

    func testSupportedSeedsUseAuthenticatedGenericEndpointAndKeepServerOrder() async throws {
        MockProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url!.path, "/jellyfin/Items/seed/InstantMix")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")!.contains("test-token"))
            XCTAssertFalse(request.url!.absoluteString.contains("test-token"))
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "Limit" }?.value, "200")
            XCTAssertNotNil(query.first { $0.name == "UserId" }?.value)
            return (200, Data(#"{"Items":[{"Id":"second","Name":"Second","Type":"Audio"},{"Id":"album","Name":"Album","Type":"MusicAlbum"},{"Id":"first","Name":"First","Type":"Audio"}],"TotalRecordCount":3}"#.utf8))
        }
        for type in ["Audio", "MusicAlbum", "MusicArtist", "Playlist"] {
            let result = try await client.instantMix(from: item(type))
            XCTAssertEqual(result.map(\.id), ["second", "first"])
        }
    }

    func testEmptyMixIsAnErrorRatherThanAnEmptyPlaybackQueue() async throws {
        MockProtocol.handler = { _ in (200, Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8)) }
        do { _ = try await client.instantMix(from: item("Audio")); XCTFail("Expected empty mix") }
        catch InstantMixError.empty { }
    }

    func testServerDenialIsReported() async throws {
        MockProtocol.handler = { _ in (401, Data()) }
        do { _ = try await client.instantMix(from: item("Audio")); XCTFail("Expected denial") }
        catch JellyfinError.unauthorized { }
    }

    func testMetadataArtistUsesMatchingRealSongAsSeed() async throws {
        MockProtocol.handler = { request in
            if request.url!.path.hasSuffix("/InstantMix") {
                XCTAssertEqual(request.url!.path, "/jellyfin/Items/real-song/InstantMix")
                return (200, Data(#"{"Items":[{"Id":"mix-song","Name":"Mix","Type":"Audio"}],"TotalRecordCount":1}"#.utf8))
            }
            XCTAssertEqual(request.url!.path, "/jellyfin/Items")
            return (200, Data(#"{"Items":[{"Id":"unrelated","Name":"Other","Type":"Audio","Artists":["Other"]},{"Id":"real-song","Name":"Real","Type":"Audio","Artists":["Example"]}],"TotalRecordCount":2}"#.utf8))
        }
        let artist = try item("MetadataArtist", id: "metadata:not-a-server-id")
        let result = try await client.instantMix(from: artist)
        XCTAssertEqual(result.map(\.id), ["mix-song"])
    }

    func testCuratedMixAuthenticatesCompanionAndHydratesInRankOrder() async throws {
        MockProtocol.handler = { request in
            if request.url!.host == "mix.example.com" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jellyfin-Server"), "https://music.example.com/jellyfin")
                XCTAssertFalse(request.url!.absoluteString.contains("test-token"))
                return (200, Data(#"{"seedId":"seed","items":[{"id":"seed","score":1},{"id":"second","score":0.8},{"id":"unavailable","score":0.7},{"id":"third","score":0.6}],"feedback":{"second":1}}"#.utf8))
            }
            return (200, Data(#"{"Items":[{"Id":"third","Name":"Third","Type":"Audio"},{"Id":"seed","Name":"Seed","Type":"Audio"},{"Id":"second","Name":"Second","Type":"Audio"}],"TotalRecordCount":3}"#.utf8))
        }
        let result = try await client.curatedMix(from: item("Audio"), companion: URL(string: "https://mix.example.com")!)
        XCTAssertEqual(result.songs.map(\.id), ["seed", "second", "third"])
        XCTAssertEqual(result.context.account, client.session.connectionID)
        XCTAssertEqual(result.feedback, ["second": 1])
    }

    func testDisabledCompanionNeverReceivesRequestsEvenWithSavedAddress() async throws {
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url!.host, "music.example.com")
            XCTAssertTrue(request.url!.path.hasSuffix("/InstantMix"))
            return (200, Data(#"{"Items":[{"Id":"seed","Name":"Seed","Type":"Audio"}],"TotalRecordCount":1}"#.utf8))
        }
        let result = try await client.configuredMix(from: item("Audio"), enabled: false, companionAddress: "https://mix.example.com")
        XCTAssertNil(result.context)
        XCTAssertTrue(result.feedback.isEmpty)
    }

    func testEnabledCompanionRequiresAnAddressWithoutGenreFallback() async throws {
        MockProtocol.handler = { _ in XCTFail("An enabled companion without an address must not use Jellyfin fallback"); return (200, Data()) }
        do { _ = try await client.configuredMix(from: item("Audio"), enabled: true, companionAddress: ""); XCTFail("Expected configuration error") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Settings")) }
    }

    func testCuratedMixDoesNotFallBackWhenAnalysisIsPending() async throws {
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url!.host, "mix.example.com")
            return (503, Data(#"{"error":"Analysis pending."}"#.utf8))
        }
        do { _ = try await client.curatedMix(from: item("Audio"), companion: URL(string: "https://mix.example.com")!); XCTFail("Expected analysis error") }
        catch { XCTAssertEqual(error.localizedDescription, "Analysis pending.") }
    }

    func testCompanionRejectsHTTPBeforeSendingToken() async throws {
        MockProtocol.handler = { _ in XCTFail("Must not send token over HTTP"); return (200, Data()) }
        do { _ = try await client.companionRequest(base: URL(string: "http://mix.example.com")!, path: "v1/mixes/seed"); XCTFail("Expected HTTPS validation") }
        catch JellyfinError.insecureServer { }
    }

    @MainActor
    func testDislikedRecommendationsCannotRestartThroughHistoryOrDirectJump() throws {
        let player = MusicPlayer()
        let context = MixContext(account: "account", seedID: "seed", companion: URL(string: "https://mix.example.com")!)
        let tracks = try [item("Audio", id: "seed"), item("Audio", id: "rejected"), item("Audio", id: "accepted")]
        player.play(tracks, startingAt: 1, mixContext: context, mixFeedback: ["rejected": -1])
        XCTAssertEqual(player.current?.id, "accepted")
        player.jump(to: 1)
        XCTAssertEqual(player.current?.id, "accepted")
        player.previous()
        XCTAssertEqual(player.current?.id, "seed")
        player.play(tracks)
        XCTAssertNil(player.mixContext)
        XCTAssertTrue(player.mixFeedback.isEmpty)
    }

    @MainActor
    func testCurationScreenRendering() async throws {
        let player = MusicPlayer()
        let seed = try item("Audio", id: "seed")
        let song = try JSONDecoder().decode(MusicItem.self, from: Data(#"{"Id":"song","Name":"A Recommended Song","Type":"Audio","Artists":["An Artist"],"Album":"An Album"}"#.utf8))
        player.play([seed, song], startingAt: 1,
            mixContext: MixContext(account: "account", seedID: "seed", companion: URL(string: "https://mix.example.com")!),
            mixFeedback: ["song": 1])
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.rootViewController = UIHostingController(rootView: NowPlayingView().environmentObject(player).environmentObject(AppModel.shared).environmentObject(AppModel.shared.downloads).environmentObject(AppModel.shared.connection).preferredColorScheme(.dark))
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(300))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Now Playing mix curation"
        attachment.lifetime = .keepAlways
        add(attachment)
        window.isHidden = true
        player.stop()
    }

    @MainActor
    func testPlaybackRevisionChangesForNewQueueAndStopButNotNext() throws {
        let player = MusicPlayer()
        let tracks = try [item("Audio", id: "one"), item("Audio", id: "two")]
        let original = player.queueRevision
        player.play(tracks)
        let active = player.queueRevision
        XCTAssertNotEqual(original, active)
        player.next()
        XCTAssertEqual(player.queueRevision, active)
        player.play(tracks)
        XCTAssertNotEqual(player.queueRevision, active)
        let replay = player.queueRevision
        player.stop()
        XCTAssertNotEqual(player.queueRevision, replay)
    }
}
