#if CARPLAY
import XCTest
import CarPlay
@testable import Tentacle

@MainActor
final class CarPlayMixControlsTests: XCTestCase {
    private func song(_ id: String) throws -> MusicItem {
        try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject:
            ["Id": id, "Name": id, "Type": "Audio"]))
    }

    func testPhoneOptInAndConnectivityGateBothRenderingAndActions() async throws {
        let player = MusicPlayer()
        defer { player.stop() }
        player.play([try song("song")])
        var enabled = false, connected = true, loading = false, streamable = true
        var seeds: [String] = []
        let controls = CarPlayMixControls(player: player, enabled: { enabled }, canConnect: { connected }, canStream: { _ in streamable },
            loading: { loading }, startMix: { seeds.append($0.id) }, showError: { _ in XCTFail() })
        XCTAssertTrue(controls.buttons().isEmpty)
        let disabled = await controls.perform(.mix)
        XCTAssertFalse(disabled)
        enabled = true
        XCTAssertEqual(controls.buttons().map(\.accessibilityLabel), ["Start AudioMuse mix"])
        connected = false
        XCTAssertFalse(controls.buttons()[0].isEnabled)
        let offline = await controls.perform(.mix)
        XCTAssertFalse(offline)
        connected = true; loading = true
        let busy = await controls.perform(.mix)
        XCTAssertFalse(busy)
        loading = false
        streamable = false
        XCTAssertFalse(controls.buttons()[0].isEnabled, "Another server being online cannot enable an offline seed")
        let unavailableOrigin = await controls.perform(.mix)
        XCTAssertFalse(unavailableOrigin)
        streamable = true
        let started = await controls.perform(.mix)
        XCTAssertTrue(started)
        XCTAssertEqual(seeds, ["song"])
        enabled = false
        XCTAssertTrue(controls.buttons().isEmpty)
    }

    func testSeedIsNotRatedAndCombinedServerIdentityIsRecognized() async throws {
        let player = MusicPlayer()
        defer { player.stop() }
        let context = MixContext(account: "server", seedID: "seed", companion: URL(string: "https://mix.example.com")!)
        player.play([try song("server:seed"), try song("server:match")], mixContext: context)
        let controls = CarPlayMixControls(player: player, enabled: { true }, canConnect: { true },
            loading: { false }, startMix: { _ in }, showError: { _ in XCTFail() })
        XCTAssertEqual(controls.buttons().count, 1)
        let ratedSeed = await controls.perform(.down)
        XCTAssertFalse(ratedSeed)
        player.next()
        XCTAssertEqual(controls.buttons().map(\.accessibilityLabel),
                       ["Start AudioMuse mix", "Poor fit for this mix", "Good fit for this mix"])
        player.clearMixContext()
        XCTAssertEqual(controls.buttons().count, 1)
    }

    func testVotesToggleDownSkipsAndUndoTargetsOriginalSong() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockProtocol.self]
        let transport = URLSession(configuration: config)
        defer { transport.invalidateAndCancel(); MockProtocol.handler = nil }
        let session = ServerSession(server: URL(string: "https://music.example.com")!, token: "fixture-token",
                                    userID: "user", username: "Fixture", deviceID: "fixture")
        let player = MusicPlayer()
        defer { player.stop() }
        player.play(try [song("seed"), song("match"), song("next")], startingAt: 1,
            mixContext: MixContext(account: session.connectionID, seedID: "seed", companion: URL(string: "https://mix.example.com")!))
        player.client = JellyfinClient(session: session, transport: transport)
        var values: [Int] = []
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url?.host, "mix.example.com")
            XCTAssertEqual(request.url?.path, "/v1/mixes/seed/feedback/match")
            XCTAssertEqual(request.httpMethod, "PUT")
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var bytes = [UInt8](repeating: 0, count: 256)
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count > 0 { body = Data(bytes.prefix(count)) }
            }
            values.append((try JSONSerialization.jsonObject(with: body) as! [String: Int])["value"]!)
            return (200, Data(#"{"value":0}"#.utf8))
        }
        var errors: [String] = []
        let controls = CarPlayMixControls(player: player, enabled: { true }, canConnect: { true },
            loading: { false }, startMix: { _ in }, showError: { errors.append($0) })
        let up = await controls.perform(.up)
        XCTAssertTrue(up)
        XCTAssertTrue(controls.buttons().first { $0.accessibilityLabel == "Good fit for this mix" }!.isSelected)
        let clear = await controls.perform(.up)
        XCTAssertTrue(clear)
        let down = await controls.perform(.down)
        XCTAssertTrue(down)
        XCTAssertEqual(player.current?.id, "next")
        XCTAssertEqual(controls.buttons().last?.accessibilityLabel, "Undo last mix rating")
        let undone = await controls.perform(.undo)
        XCTAssertTrue(undone)
        XCTAssertNil(player.mixVote(for: try song("match")))
        XCTAssertEqual(values, [1, 0, -1, 0])
        XCTAssertTrue(errors.isEmpty)
        XCTAssertLessThanOrEqual(controls.buttons().count, 5)
    }

    func testFailedRatingShowsErrorWithoutChangingFeedbackOrQueue() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.invalidateAndCancel(); MockProtocol.handler = nil }
        let session = ServerSession(server: URL(string: "https://music.example.com")!, token: "fixture",
                                    userID: "user", username: "Fixture", deviceID: "fixture")
        let player = MusicPlayer()
        defer { player.stop() }
        player.play(try [song("seed"), song("match")], startingAt: 1,
            mixContext: MixContext(account: session.connectionID, seedID: "seed", companion: URL(string: "https://mix.example.com")!))
        player.client = JellyfinClient(session: session, transport: transport)
        MockProtocol.handler = { _ in (503, Data(#"{"error":"Analysis unavailable."}"#.utf8)) }
        var errors: [String] = []
        let controls = CarPlayMixControls(player: player, enabled: { true }, canConnect: { true },
            loading: { false }, startMix: { _ in }, showError: { errors.append($0) })
        let success = await controls.perform(.down)
        XCTAssertFalse(success)
        XCTAssertEqual(player.current?.id, "match")
        XCTAssertTrue(player.mixFeedback.isEmpty)
        XCTAssertEqual(errors, ["Analysis unavailable."])
    }

    func testInFlightRatingCannotChangeReplacementQueueOrShowStaleError() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.invalidateAndCancel(); MockProtocol.handler = nil }
        let session = ServerSession(server: URL(string: "https://music.example.com")!, token: "fixture",
                                    userID: "user", username: "Fixture", deviceID: "fixture")
        let player = MusicPlayer()
        defer { player.stop() }
        player.play(try [song("seed"), song("match")], startingAt: 1,
            mixContext: MixContext(account: session.connectionID, seedID: "seed", companion: URL(string: "https://mix.example.com")!))
        player.client = JellyfinClient(session: session, transport: transport)
        MockProtocol.handler = { _ in
            Thread.sleep(forTimeInterval: 0.1)
            return (503, Data(#"{"error":"Old queue error."}"#.utf8))
        }
        var errors: [String] = []
        let controls = CarPlayMixControls(player: player, enabled: { true }, canConnect: { true },
            loading: { false }, startMix: { _ in }, showError: { errors.append($0) })
        let pending = Task { await controls.perform(.down) }
        while !player.mixFeedbackSaving { await Task.yield() }
        let duplicate = await controls.perform(.up)
        XCTAssertFalse(duplicate, "Ignore repeated taps while feedback is saving")
        player.client = nil
        player.play([try song("replacement")])
        let completed = await pending.value
        XCTAssertFalse(completed)
        XCTAssertEqual(player.current?.id, "replacement")
        XCTAssertNil(player.mixContext)
        XCTAssertTrue(player.mixFeedback.isEmpty)
        XCTAssertTrue(errors.isEmpty)
    }
}
#endif
