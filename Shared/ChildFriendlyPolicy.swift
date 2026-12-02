import Foundation

/// Shared wire format with the web client and private lyric-review worker.
/// Tags are owner-managed screening results, not a guarantee about the recording.
enum ChildFriendlyPolicy {
    static let prefix = "tentacle-child-v1:"
    static let lifetime: TimeInterval = 30 * 24 * 3600
    enum Review: String { case allowed, blocked, unreviewed }
    static func review(_ item: MusicItem, now: Date = Date()) -> Review {
        let tags = (item.tags ?? []).filter { $0.hasPrefix(prefix) }
        guard tags.count == 1 else { return .unreviewed }
        let fields = tags[0].split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 5, let verdict = Review(rawValue: String(fields[1])),
              verdict != .unreviewed,
              fields[2].utf8.allSatisfy({ (48...57).contains($0) }),
              fields[4].utf8.allSatisfy({ (48...57).contains($0) }),
              let issuedInt = Int64(fields[2]), issuedInt > 0, issuedInt <= 9_007_199_254_740_991,
              let duration = Int64(fields[4]), duration > 0, duration <= 9_007_199_254_740_991,
              Double(issuedInt) <= now.timeIntervalSince1970 + 300,
              now.timeIntervalSince1970 - Double(issuedInt) <= lifetime,
              String(fields[3]) == item.remoteItem.id,
              duration == item.runTimeTicks, item.runTimeTicks != nil else { return .unreviewed }
        return verdict
    }
    static func allows(_ item: MusicItem, enabled: Bool, now: Date = Date()) -> Bool {
        !enabled || review(item, now: now) == .allowed
    }
}
