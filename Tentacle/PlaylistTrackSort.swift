import Foundation

enum PlaylistTrackSort: String, CaseIterable, Identifiable {
    case playlist = "Playlist order"
    case title = "Title A–Z", titleDescending = "Title Z–A"
    case album = "Album A–Z", albumDescending = "Album Z–A"
    case artist = "Artist A–Z", artistDescending = "Artist Z–A"
    case shortest = "Shortest first", longest = "Longest first"
    case newest = "Newest in library"
    var id: String { rawValue }

    func ordered(_ tracks: [MusicItem]) -> [MusicItem] {
        guard self != .playlist else { return tracks }
        return tracks.enumerated().sorted { left, right in
            let a = left.element, b = right.element
            switch self {
            case .playlist: return left.offset < right.offset
            case .title, .titleDescending:
                let comparison = Self.compare(a.name, b.name)
                if comparison != .orderedSame { return comparison == (self == .title ? .orderedAscending : .orderedDescending) }
            case .album, .albumDescending:
                let aName = (a.album ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let bName = (b.album ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if aName.isEmpty != bName.isEmpty { return !aName.isEmpty }
                let comparison = Self.compare(aName, bName)
                if comparison != .orderedSame { return comparison == (self == .album ? .orderedAscending : .orderedDescending) }
                // Same-named albums remain grouped by artist and album ID in either direction.
                let aGroup = artistKey(a.albumArtist ?? a.subtitle) + "|" + (a.albumId ?? "")
                let bGroup = artistKey(b.albumArtist ?? b.subtitle) + "|" + (b.albumId ?? "")
                if aGroup != bGroup { return aGroup < bGroup }
                let aPosition = (a.parentIndexNumber ?? 1, a.indexNumber ?? Int.max)
                let bPosition = (b.parentIndexNumber ?? 1, b.indexNumber ?? Int.max)
                if aPosition != bPosition { return aPosition < bPosition }
            case .artist, .artistDescending:
                let aName = a.artistNames.joined(separator: ", ").trimmingCharacters(in: .whitespacesAndNewlines)
                let bName = b.artistNames.joined(separator: ", ").trimmingCharacters(in: .whitespacesAndNewlines)
                if aName.isEmpty != bName.isEmpty { return !aName.isEmpty }
                let comparison = Self.compare(aName, bName)
                if comparison != .orderedSame { return comparison == (self == .artist ? .orderedAscending : .orderedDescending) }
                let titles = Self.compare(a.name, b.name)
                if titles != .orderedSame { return titles == .orderedAscending }
            case .shortest, .longest:
                if (a.duration > 0) != (b.duration > 0) { return a.duration > 0 }
                if a.duration != b.duration { return self == .shortest ? a.duration < b.duration : a.duration > b.duration }
            case .newest:
                let aDate = a.libraryAddedDate ?? .distantPast
                let bDate = b.libraryAddedDate ?? .distantPast
                if aDate != bDate { return aDate > bDate }
            }
            // Keep duplicate playlist entries and equal metadata in their original order.
            return left.offset < right.offset
        }.map(\.element)
    }

    private static func compare(_ a: String, _ b: String) -> ComparisonResult {
        a.compare(b, options: [.caseInsensitive, .numeric, .widthInsensitive], locale: .current)
    }

    private static func key(_ playlistID: String, session: ServerSession?) -> String {
        "playlist-track-sort:" + (session.map(AccountIdentity.id) ?? "offline") + ":" + playlistID
    }
    static func saved(for playlistID: String, session: ServerSession?, defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: key(playlistID, session: session)) ?? "") ?? .playlist
    }
    func save(for playlistID: String, session: ServerSession?, defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.key(playlistID, session: session))
    }
}
