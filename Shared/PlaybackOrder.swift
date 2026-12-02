import Foundation

enum ShuffleMode: String, CaseIterable, Identifiable {
    case songs = "Songs", albums = "Albums"
    var id: String { rawValue }
}

enum PlaybackOrder {
    static func albumKey(_ track: MusicItem) -> String {
        if let id = track.albumId, !id.isEmpty { return "album:" + id }
        guard let album = track.album, !album.isEmpty else { return "song:" + track.id }
        return "album:" + artistKey(album) + "|" + artistKey(track.albumArtist ?? track.artistNames.first ?? "")
    }
    static func shuffled<R: RandomNumberGenerator>(_ tracks: [MusicItem], mode: ShuffleMode,
        avoidingFirstTrack: String?, avoidingFirstAlbum: String?, using random: inout R) -> [MusicItem] {
        if mode == .songs {
            var result = tracks.shuffled(using: &random)
            if result.first?.id == avoidingFirstTrack,
               let alternative = result.indices.filter({ result[$0].id != avoidingFirstTrack }).randomElement(using: &random) {
                result.swapAt(0, alternative)
            }
            return result
        }
        let groups = Dictionary(grouping: Array(tracks.enumerated()), by: { albumKey($0.element) })
        var albums = groups.keys.sorted().shuffled(using: &random)
        if albums.first == avoidingFirstAlbum,
           let alternative = albums.indices.filter({ albums[$0] != avoidingFirstAlbum }).randomElement(using: &random) {
            albums.swapAt(0, alternative)
        }
        return albums.flatMap { key in
            (groups[key] ?? []).sorted {
                let left = ($0.element.parentIndexNumber ?? 1, $0.element.indexNumber ?? Int.max, $0.offset)
                let right = ($1.element.parentIndexNumber ?? 1, $1.element.indexNumber ?? Int.max, $1.offset)
                return left < right
            }.map(\.element)
        }
    }
    static func shuffled(_ tracks: [MusicItem], mode: ShuffleMode = .songs,
        avoidingFirstTrack: String?, avoidingFirstAlbum: String?) -> [MusicItem] {
        var random = SystemRandomNumberGenerator()
        return shuffled(tracks, mode: mode, avoidingFirstTrack: avoidingFirstTrack,
                        avoidingFirstAlbum: avoidingFirstAlbum, using: &random)
    }
}
