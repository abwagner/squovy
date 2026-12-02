import XCTest
@testable import Tentacle

final class ChildFriendlyPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private func song(_ tags: [String]? = nil, id: String = "song", ticks: Int64 = 123) throws -> MusicItem {
        var song = try JSONDecoder().decode(MusicItem.self, from: Data("{\"Id\":\"\(id)\",\"Name\":\"Song\",\"Type\":\"Audio\",\"RunTimeTicks\":\(ticks)}".utf8))
        song.tags = tags
        return song
    }
    func testRequiresOneFreshMatchingApprovedReview() throws {
        let good = "tentacle-child-v1:allowed:1700000000:song:123"
        XCTAssertEqual(ChildFriendlyPolicy.review(try song([good]), now: now), .allowed)
        for tags in [[], ["Explicit"], [good, good], [good, "tentacle-child-v1:blocked:1700000000:song:123"],
                     ["tentacle-child-v1:allowed:1600000000:song:123"], ["tentacle-child-v1:allowed:1800000000:song:123"],
                     ["tentacle-child-v1:allowed:1700000000:other:123"], ["tentacle-child-v1:allowed:1700000000:song:999"],
                     ["tentacle-child-v2:allowed:1700000000:song:123"]] {
            let item = try song(tags)
            XCTAssertEqual(ChildFriendlyPolicy.review(item, now: now), .unreviewed)
            XCTAssertFalse(ChildFriendlyPolicy.allows(item, enabled: true, now: now))
            XCTAssertTrue(ChildFriendlyPolicy.allows(item, enabled: false, now: now))
        }
        XCTAssertEqual(ChildFriendlyPolicy.review(try song(["tentacle-child-v1:blocked:1700000000:song:123"]), now: now), .blocked)
    }
    func testCombinedAndOfflineCopiesKeepReviewBoundToSourceSong() throws {
        let session = ServerSession(server: URL(string: "https://music.example.com")!, token: "private", userID: "user", username: "user", deviceID: "phone")
        let original = try song(["tentacle-child-v1:allowed:1700000000:song:123"])
        let saved = try JSONDecoder().decode(MusicItem.self, from: JSONEncoder().encode(original.scoped(to: session)))
        XCTAssertEqual(ChildFriendlyPolicy.review(saved, now: now), .allowed)
        XCTAssertEqual(saved.remoteItem.tags, original.tags)
    }
    @MainActor func testAllEntryPointsRefuseUnreviewedAudioWithoutLoadingIt() throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let player = MusicPlayer(normalizationDefaults: defaults)
        defer { player.stop() }
        player.childFriendly = true
        player.play([try song()])
        XCTAssertNil(player.sourceURL)
        XCTAssertNotNil(player.error)
        player.resume()
        XCTAssertNil(player.sourceURL)
        let reopened = MusicPlayer(normalizationDefaults: defaults)
        XCTAssertTrue(reopened.childFriendly)
        reopened.stop()
    }
}
