import Foundation

struct MusicItem: Codable, Identifiable, Equatable {
    var id: String
    let name: String
    let type: String?
    let album: String?
    let artists: [String]?
    let albumArtist: String?
    var albumId: String?
    let indexNumber: Int?
    let parentIndexNumber: Int?
    let runTimeTicks: Int64?
    let imageTags: [String: String]?
    let albumPrimaryImageTag: String?
    var serverKey: String? = nil
    var originKeys: [String]? = nil
    var artistIDs: [String]? = nil
    var playlistItemId: String? = nil
    var dateCreated: String? = nil
    var dateLastMediaAdded: String? = nil
    var normalizationGain: Double? = nil
    var albumNormalizationGain: Double? = nil
    var tags: [String]? = nil
    var artworkID: String? = nil
    struct ArtistReference: Codable, Equatable {
        let id: String
        let name: String
        enum CodingKeys: String, CodingKey { case id = "Id", name = "Name" }
    }
    var artistItems: [ArtistReference]? = nil
    var albumArtists: [ArtistReference]? = nil
    var isArtist: Bool { ["MusicArtist", "MetadataArtist", "Person"].contains(type ?? "") }

    enum CodingKeys: String, CodingKey {
        case id = "Id", name = "Name", type = "Type", album = "Album"
        case artists = "Artists", albumArtist = "AlbumArtist", albumId = "AlbumId"
        case indexNumber = "IndexNumber", parentIndexNumber = "ParentIndexNumber"
        case runTimeTicks = "RunTimeTicks", imageTags = "ImageTags"
        case albumPrimaryImageTag = "AlbumPrimaryImageTag"
        case serverKey = "TentacleServerKey"
        case originKeys = "TentacleOriginKeys"
        case artistIDs = "ArtistIds"
        case playlistItemId = "PlaylistItemId"
        case dateCreated = "DateCreated"
        case dateLastMediaAdded = "DateLastMediaAdded"
        case normalizationGain = "NormalizationGain", albumNormalizationGain = "AlbumNormalizationGain"
        case tags = "Tags"
        case artworkID = "TentacleArtworkID"
        case artistItems = "ArtistItems", albumArtists = "AlbumArtists"
    }
    var subtitle: String {
        let credits = uniqueArtistNames(artists ?? [])
        return credits.isEmpty ? (albumArtist ?? album ?? "") : credits.joined(separator: ", ")
    }
    var artistNames: [String] {
        uniqueArtistNames((artists ?? []) + [albumArtist].compactMap { $0 })
    }
    static func metadataArtist(name: String, sample: MusicItem) -> MusicItem {
        var artist = MusicItem(id: "metadata:" + Data(artistKey(name).utf8).base64EncodedString(),
                  name: name, type: "MetadataArtist", album: nil, artists: nil,
                  albumArtist: nil, albumId: sample.albumId, indexNumber: nil,
                  parentIndexNumber: nil, runTimeTicks: nil, imageTags: sample.type == "MusicArtist" || sample.type == "Person" || sample.type == "MetadataArtist" ? sample.imageTags : nil,
                  albumPrimaryImageTag: sample.albumPrimaryImageTag)
        let reference = ((sample.artistItems ?? []) + (sample.albumArtists ?? []))
            .first { artistKey($0.name) == artistKey(name) }
        artist.artworkID = sample.artworkID ?? (sample.isArtist ? sample.id : reference?.id)
        artist.originKeys = sample.originKeys ?? sample.serverKey.map { [$0] }
        artist.dateCreated = sample.dateCreated
        artist.dateLastMediaAdded = sample.dateLastMediaAdded
        return artist
    }
    /// The visible artist is one logical row; native IDs remain intact for server requests.
    var libraryRowID: String {
        ["MusicArtist", "MetadataArtist", "Person"].contains(type ?? "") ? "artist:" + artistKey(name) : id
    }
    var duration: Double { Double(runTimeTicks ?? 0) / 10_000_000 }
}

struct ItemPage: Decodable {
    let items: [MusicItem]
    let totalRecordCount: Int
    enum CodingKeys: String, CodingKey { case items = "Items", totalRecordCount = "TotalRecordCount" }
}

struct LoginResponse: Decodable {
    let accessToken: String
    let user: User
    struct User: Decodable {
        let id: String
        let name: String
        enum CodingKeys: String, CodingKey { case id = "Id", name = "Name" }
    }
    enum CodingKeys: String, CodingKey { case accessToken = "AccessToken", user = "User" }
}

struct ServerSession: Codable, Equatable {
    let server: URL
    let token: String
    let userID: String
    let username: String
    let deviceID: String
}

enum LibrarySection: String, CaseIterable, Identifiable {
    case playlists = "Playlists", albums = "Albums", artists = "Artists"
    var id: String { rawValue }
    var itemType: String {
        switch self { case .albums: "MusicAlbum"; case .artists: "MusicArtist"; case .playlists: "Playlist" }
    }
    var symbol: String {
        switch self { case .albums: "square.stack"; case .artists: "person.2"; case .playlists: "music.note.list" }
    }
}

func artistKey(_ name: String) -> String {
    let scalars = name.precomposedStringWithCanonicalMapping.unicodeScalars.filter {
        ![0x200B, 0x2060, 0xFEFF, 0x00AD].contains($0.value)
    }.map { scalar -> String in
        scalar.properties.generalCategory == .dashPunctuation || scalar.value == 0x2212 ? "-" : String(scalar)
    }.joined()
    return scalars.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        .lowercased(with: Locale(identifier: "en_US_POSIX"))
}

func uniqueArtistNames(_ names: [String]) -> [String] {
    var seen: Set<String> = []
    return names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter {
        let key = artistKey($0)
        return !key.isEmpty && seen.insert(key).inserted
    }
}

func deduplicatedArtists(_ items: [MusicItem]) -> [MusicItem] {
    var groups: [String: MusicItem] = [:]
    // Jellyfin can return equal names in a different order on each refresh.
    // Choose the same representative without replacing any server IDs.
    for var item in items.sorted(by: { $0.id == $1.id ? $0.name < $1.name : $0.id < $1.id }) {
        let key = artistKey(item.name)
        guard !key.isEmpty else { continue }
        let ids = item.artistIDs ?? [item.id]
        if var existing = groups[key] {
            if existing.imageTags?["Primary"] == nil,
               item.imageTags?["Primary"] != nil || (existing.artworkID == nil && item.artworkID != nil) {
                let old = existing
                existing = item
                existing.artistIDs = old.artistIDs
                existing.originKeys = old.originKeys
                existing.dateCreated = old.dateCreated
                existing.dateLastMediaAdded = old.dateLastMediaAdded
            }
            existing.artistIDs = Array(Set((existing.artistIDs ?? [existing.id]) + ids)).sorted()
            let origins = (existing.originKeys ?? []) + (item.originKeys ?? [])
            if !origins.isEmpty { existing.originKeys = Array(Set(origins)).sorted() }
            if (item.libraryAddedDate ?? .distantPast) > (existing.libraryAddedDate ?? .distantPast) {
                existing.dateCreated = item.dateCreated
                existing.dateLastMediaAdded = item.dateLastMediaAdded
            }
            groups[key] = existing
        } else {
            item.artistIDs = ids
            groups[key] = item
        }
    }
    return groups.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
}

extension MusicItem {
    static func playlist(id: String, name: String) -> MusicItem {
        MusicItem(id: id, name: name, type: "Playlist", album: nil, artists: nil, albumArtist: nil,
                  albumId: nil, indexNumber: nil, parentIndexNumber: nil, runTimeTicks: nil,
                  imageTags: nil, albumPrimaryImageTag: nil)
    }
    var albumItem: MusicItem? {
        guard let albumId, !albumId.isEmpty else { return nil }
        var item = MusicItem(id: albumId, name: album ?? "Album", type: "MusicAlbum", album: album,
                         artists: artists, albumArtist: albumArtist, albumId: albumId, indexNumber: nil,
                         parentIndexNumber: nil, runTimeTicks: nil, imageTags: nil,
                         albumPrimaryImageTag: albumPrimaryImageTag)
        item.serverKey = serverKey
        item.originKeys = originKeys
        return item
    }
}


extension ServerSession {
    var connectionID: String { AccountIdentity.id(self) }
    static func libraryContext(_ sessions: [ServerSession]) -> ServerSession? {
        guard let first = sessions.first else { return nil }
        let revision = sessions.sorted { $0.connectionID < $1.connectionID }
            .map { $0.connectionID + "|" + $0.token }.joined(separator: "\n")
        return ServerSession(server: URL(string: "https://tentacle-library.invalid")!,
            token: AccountIdentity.digest(revision), userID: "combined-library", username: "Library", deviceID: first.deviceID)
    }
}

extension MusicItem {
    func scoped(to session: ServerSession) -> MusicItem {
        // Origin always comes from the authenticated client, never server-supplied metadata.
        var item = self
        let key = session.connectionID
        item.id = key + ":" + id
        item.albumId = albumId.map { key + ":" + $0 }
        item.artistIDs = artistIDs?.map { key + ":" + $0 }
        item.artworkID = artworkID.map { key + ":" + $0 }
        item.artistItems = artistItems?.map { .init(id: key + ":" + $0.id, name: $0.name) }
        item.albumArtists = albumArtists?.map { .init(id: key + ":" + $0.id, name: $0.name) }
        item.serverKey = key
        item.originKeys = [key]
        return item
    }
    var remoteItem: MusicItem {
        guard let serverKey else { return self }
        let prefix = serverKey + ":"
        func raw(_ id: String) -> String { id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : id }
        var item = self
        item.id = raw(id)
        item.albumId = albumId.map(raw)
        item.artistIDs = artistIDs?.map(raw)
        item.artworkID = artworkID.map(raw)
        item.artistItems = artistItems?.map { .init(id: raw($0.id), name: $0.name) }
        item.albumArtists = albumArtists?.map { .init(id: raw($0.id), name: $0.name) }
        item.serverKey = nil
        item.originKeys = nil
        return item
    }
}
