import Foundation
import UIKit

struct DownloadedTrack: Codable, Identifiable {
    let item: MusicItem
    let filename: String
    let bytes: Int64
    var id: String { item.id }
}

struct OfflineCollection: Codable, Identifiable {
    let id: String
    let name: String
    let trackIDs: [String]
    var type: String? = nil
    var source: MusicItem? = nil
}

enum OfflineCollectionKind: String, CaseIterable, Identifiable {
    case playlist = "Playlists", album = "Albums", artist = "Artists", song = "Songs"
    var id: String { rawValue }
    var singular: String {
        switch self { case .playlist: "playlist"; case .album: "album"; case .artist: "artist"; case .song: "song" }
    }
}

struct OfflineStorage {
    let bytes: Int64
    let sharedBytes: Int64
    let songCount: Int
    var label: String {
        let total = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        guard sharedBytes > 0 else { return total + " on device" }
        return total + " on device · " + ByteCountFormatter.string(fromByteCount: sharedBytes, countStyle: .file) + " shared"
    }
}

struct OfflineSource: Identifiable {
    let id: String
    let name: String
    let kind: OfflineCollectionKind
    let songCount: Int
    var label: String {
        if kind == .song { return songCount == 1 ? "Saved individually" : "\(songCount) songs saved individually" }
        return "\(songCount == 1 ? "1 song" : "\(songCount) songs") saved via “\(name)” \(kind.singular)"
    }
}

private struct OfflineIndex: Codable {
    var tracks: [String: DownloadedTrack] = [:]
    var collections: [OfflineCollection] = []
    var importedAccounts: [String]? = nil
}

private struct PendingTransfer: Codable {
    enum Kind: String, Codable { case audio, artwork }
    let item: MusicItem
    let kind: Kind
    var interruptions: Int? = nil
    var collectionIDs: [String]? = nil
}

private struct BackgroundBatch: Codable {
    let id: UUID
    let account: String
    var items: [MusicItem]
    var transfers: [String: PendingTransfer]
    var groups: [OfflineCollection]? = nil
}

struct CollectionDownloadProgress {
    let completed: Int
    let requested: Int
    let fraction: Double
}

enum OfflineAvailability {
    case none, partial, complete
}

@MainActor
final class DownloadStore: ObservableObject {
    @Published private(set) var tracks: [String: DownloadedTrack] = [:]
    @Published private(set) var collections: [OfflineCollection] = []
    @Published private(set) var artworkBytes: [String: Int64] = [:]
    @Published private(set) var activeID: String?
    @Published private(set) var completed = 0
    @Published private(set) var requested = 0
    @Published private(set) var isDownloading = false
    @Published var error: String?
    @Published private(set) var progress: Double = 0
    @Published private(set) var activeCollections: [OfflineCollection] = []
    @Published private(set) var collectionProgress: [String: CollectionDownloadProgress] = [:]
    private var importedAccounts: Set<String> = []
    private var hiddenTracks: [String: DownloadedTrack] = [:]
    private var hiddenCollections: [OfflineCollection] = []
    private var directory: URL?
    private var client: JellyfinClient?
    private var account: String?
    private var batch: BackgroundBatch?
    private var generation = UUID()
    private var fractions: [String: Double] = [:]
    private let root: URL
    private let transfers: BackgroundTransferManaging
    private var queueURL: URL { root.appendingPathComponent("background.json") }

    init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Offline", isDirectory: true),
         transfers: BackgroundTransferManaging? = nil) {
        self.root = root
        self.transfers = transfers ?? BackgroundDownloadSession(stagingRoot: root.appendingPathComponent("Incoming", isDirectory: true))
        self.transfers.onEvent = { [weak self] event in self?.receive(event) }
    }
    func configure(session: ServerSession?, clientOverride: JellyfinClient? = nil, legacySources: [ServerSession] = []) {
        generation = UUID()
        let saved: BackgroundBatch?
        do {
            saved = FileManager.default.fileExists(atPath: queueURL.path) ? try JSONDecoder().decode(BackgroundBatch.self, from: Data(contentsOf: queueURL)) : nil
        } catch {
            self.error = "Could not restore the background queue. Saved songs are still available."
            saved = nil
        }
        let newAccount = session.map(Self.accountKey)
        if let batch, batch.account != newAccount { cancel() }
        if let saved, saved.account != newAccount {
            transfers.cancel(Set(saved.transfers.keys))
            try? FileManager.default.removeItem(at: queueURL)
        }
        tracks = [:]
        hiddenTracks = [:]
        hiddenCollections = []
        importedAccounts = []
        collections = []
        artworkBytes = [:]
        directory = nil
        client = clientOverride ?? session.map { JellyfinClient(session: $0) }
        account = newAccount
        batch = saved?.account == newAccount ? saved : nil
        fractions = [:]
        guard let newAccount else { cancel(); reconcile(); return }
        let directory = root.appendingPathComponent(newAccount, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var excluded = root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try excluded.setResourceValues(values)
            self.directory = directory
            if clientOverride?.isCombinedLibrary == true {
                try importLegacySources(legacySources, into: directory)
            }
            let indexURL = directory.appendingPathComponent("index.json")
            if FileManager.default.fileExists(atPath: indexURL.path) {
                let index = try JSONDecoder().decode(OfflineIndex.self, from: Data(contentsOf: indexURL))
                importedAccounts = Set(index.importedAccounts ?? [])
                let existing = index.tracks.filter { _, record in
                    record.filename == Self.digest(record.id) + ".mp3" &&
                    FileManager.default.fileExists(atPath: directory.appendingPathComponent(record.filename).path)
                }
                if clientOverride?.isCombinedLibrary == true {
                    let prefixes = legacySources.map { $0.connectionID + ":" }
                    func visible(_ id: String) -> Bool { prefixes.contains { id.hasPrefix($0) } }
                    tracks = existing.filter { visible($0.key) }
                    hiddenTracks = existing.filter { !visible($0.key) }
                    collections = index.collections.filter { visible($0.id) || $0.trackIDs.contains(where: visible) }
                    let shown = Set(collections.map(\.id))
                    hiddenCollections = index.collections.filter { !shown.contains($0.id) }
                } else {
                    tracks = existing
                    collections = index.collections
                }
            }
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]) where file.pathExtension == "jpg" {
                artworkBytes[file.deletingPathExtension().lastPathComponent] = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
            if clientOverride?.isCombinedLibrary == true, var pending = batch {
                let ids = Set(legacySources.map(\.connectionID))
                let removed = Set(pending.transfers.filter { !ids.contains($0.value.item.serverKey ?? "") }.keys)
                transfers.cancel(removed)
                pending.transfers = pending.transfers.filter { !removed.contains($0.key) }
                pending.items = pending.items.filter { ids.contains($0.serverKey ?? "") }
                let visible = Set(collections.map(\.id))
                pending.groups = pending.groups?.filter { visible.contains($0.id) }
                batch = pending
                try saveBatch(pending)
            }
            migrateLegacyBatch()
            try retireLegacyWatchDownloads()
            try consolidateArtistSaves()
            updateProgress()
            reconcile()
        } catch {
            self.directory = nil
            self.error = "Could not open your offline library. Your saved audio has not been deleted."
        }
    }
    private func importLegacySources(_ sources: [ServerSession], into destination: URL) throws {
        let targetIndex = destination.appendingPathComponent("index.json")
        var combined = FileManager.default.fileExists(atPath: targetIndex.path)
            ? try JSONDecoder().decode(OfflineIndex.self, from: Data(contentsOf: targetIndex)) : OfflineIndex()
        var imported = Set(combined.importedAccounts ?? [])
        func link(_ original: URL, _ target: URL) throws {
            guard FileManager.default.fileExists(atPath: original.path), !FileManager.default.fileExists(atPath: target.path) else { return }
            try FileManager.default.linkItem(at: original, to: target)
        }
        for source in sources where !imported.contains(source.connectionID) {
            let folder = root.appendingPathComponent(source.connectionID, isDirectory: true)
            let index = folder.appendingPathComponent("index.json")
            if FileManager.default.fileExists(atPath: index.path) {
                let legacy = try JSONDecoder().decode(OfflineIndex.self, from: Data(contentsOf: index))
                let retired = legacy.collections.filter { $0.type == "WatchTransfer" || $0.id.hasPrefix("watch-transfer:") }
                let kept = legacy.collections.filter { $0.type != "WatchTransfer" && !$0.id.hasPrefix("watch-transfer:") }
                let retiredOnly = Set(retired.flatMap(\.trackIDs)).subtracting(kept.flatMap(\.trackIDs))
                for record in legacy.tracks.values where !retiredOnly.contains(record.id) {
                    guard record.filename == Self.digest(record.id) + ".mp3" else { continue }
                    let item = record.item.scoped(to: source)
                    let filename = Self.digest(item.id) + ".mp3"
                    let original = folder.appendingPathComponent(record.filename)
                    guard FileManager.default.fileExists(atPath: original.path) else { continue }
                    try link(original, destination.appendingPathComponent(filename))
                    if combined.tracks[item.id] == nil {
                        combined.tracks[item.id] = DownloadedTrack(item: item, filename: filename, bytes: record.bytes)
                    }
                    let oldArt = Self.digest(record.item.albumId ?? record.id) + ".jpg"
                    let newArt = Self.digest(item.albumId ?? item.id) + ".jpg"
                    try link(folder.appendingPathComponent(oldArt), destination.appendingPathComponent(newArt))
                }
                for collection in kept {
                    let id = source.connectionID + ":" + collection.id
                    guard !combined.collections.contains(where: { $0.id == id }) else { continue }
                    let legacyType = collection.type ?? (collection.trackIDs.contains(collection.id) ? "Audio" :
                        collection.trackIDs.contains(where: { legacy.tracks[$0]?.item.albumId == collection.id }) ? "MusicAlbum" : "Playlist")
                    let repaired = OfflineCollection(id: collection.id, name: collection.name, trackIDs: collection.trackIDs, type: legacyType)
                    let original = collection.source ?? MusicItem.offlineCollection(repaired)
                    let item = original.scoped(to: source)
                    combined.collections.append(OfflineCollection(id: id, name: collection.name,
                        trackIDs: collection.trackIDs.map { source.connectionID + ":" + $0 }, type: legacyType, source: item))
                }
            }
            imported.insert(source.connectionID)
        }
        combined.importedAccounts = Array(imported).sorted()
        try JSONEncoder().encode(combined).write(to: targetIndex,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // Only retire an old file after the new index is committed and both paths
        // reference the same inode. Removing a download later must actually free its storage.
        for source in sources {
            let folder = root.appendingPathComponent(source.connectionID, isDirectory: true)
            let index = folder.appendingPathComponent("index.json")
            guard let data = try? Data(contentsOf: index), let legacy = try? JSONDecoder().decode(OfflineIndex.self, from: data) else { continue }
            func retire(_ original: URL, _ target: URL) {
                guard let old = try? FileManager.default.attributesOfItem(atPath: original.path),
                      let new = try? FileManager.default.attributesOfItem(atPath: target.path),
                      let inode = old[.systemFileNumber] as? NSNumber,
                      inode == new[.systemFileNumber] as? NSNumber else { return }
                try? FileManager.default.removeItem(at: original)
            }
            for record in legacy.tracks.values where record.filename == Self.digest(record.id) + ".mp3" {
                let item = record.item.scoped(to: source)
                guard combined.tracks[item.id] != nil else { continue }
                retire(folder.appendingPathComponent(record.filename), destination.appendingPathComponent(Self.digest(item.id) + ".mp3"))
                retire(folder.appendingPathComponent(Self.digest(record.item.albumId ?? record.id) + ".jpg"),
                    destination.appendingPathComponent(Self.digest(item.albumId ?? item.id) + ".jpg"))
            }
        }
    }
    nonisolated static func digest(_ value: String) -> String {
        AccountIdentity.digest(value)
    }
    nonisolated private static func accountKey(_ session: ServerSession) -> String {
        AccountIdentity.id(session)
    }
    func savedItem(id: String) -> MusicItem? { tracks[id]?.item }
    func localURL(for item: MusicItem) -> URL? {
        guard let directory, let record = tracks[item.id] else { return nil }
        let url = directory.appendingPathComponent(record.filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    func artworkURL(for item: MusicItem) -> URL? {
        // Saved JPEGs here are album covers, never artist portraits.
        guard !item.isArtist, let directory else { return nil }
        let id = item.albumId ?? item.id
        let url = directory.appendingPathComponent(Self.digest(id) + ".jpg")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    var savedTracks: [MusicItem] { tracks.values.map(\.item).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    var totalBytes: Int64 { (Array(tracks.values) + Array(hiddenTracks.values)).reduce(0) { $0 + $1.bytes } + artworkBytes.values.reduce(0, +) }
    func kind(of collection: OfflineCollection) -> OfflineCollectionKind {
        switch collection.type {
        case "Playlist": return .playlist
        case "MusicAlbum": return .album
        case "MusicArtist", "MetadataArtist", "Person": return .artist
        case "Audio": return .song
        default:
            if collection.trackIDs.contains(collection.id) { return .song }
            if collection.trackIDs.contains(where: { tracks[$0]?.item.albumId == collection.id }) { return .album }
            return .playlist
        }
    }
    func collection(for item: MusicItem) -> OfflineCollection? {
        if let exact = collections.first(where: { $0.id == item.id }) { return exact }
        if ["MusicArtist", "MetadataArtist", "Person"].contains(item.type ?? "") {
            return collections.first { kind(of: $0) == .artist && artistKey($0.name) == artistKey(item.name) }
        }
        return nil
    }
    func collectionID(for item: MusicItem) -> String {
        if let saved = collection(for: item) { return saved.id }
        if ["MusicArtist", "MetadataArtist", "Person"].contains(item.type ?? "") {
            return "offline-artist:" + Self.digest(artistKey(item.name))
        }
        return item.id
    }
    func sources(for items: [MusicItem], excluding collectionID: String? = nil) -> [OfflineSource] {
        let ids = Set(items.map(\.id)).intersection(tracks.keys)
        return collections.compactMap { collection in
            let count = ids.intersection(collection.trackIDs).count
            guard collection.id != collectionID, count > 0 else { return nil }
            return OfflineSource(id: collection.id, name: collection.name, kind: kind(of: collection), songCount: count)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    func storage(for collection: OfflineCollection) -> OfflineStorage {
        let ids = Set(collection.trackIDs).intersection(tracks.keys)
        let otherIDs = Set(collections.filter { $0.id != collection.id }.flatMap(\.trackIDs))
        let pending = Dictionary((batch?.items ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func known(_ id: String) -> MusicItem? { tracks[id]?.item ?? pending[id] }
        let albumIDs = Set(collection.trackIDs.compactMap(known).map { $0.albumId ?? $0.id })
        let otherAlbumIDs = Set(otherIDs.compactMap(known).map { $0.albumId ?? $0.id })
        let keys = Set(albumIDs.map(Self.digest))
        let otherKeys = Set(otherAlbumIDs.map(Self.digest))
        let audio = ids.reduce(Int64(0)) { $0 + (tracks[$1]?.bytes ?? 0) }
        let sharedAudio = ids.intersection(otherIDs).reduce(Int64(0)) { $0 + (tracks[$1]?.bytes ?? 0) }
        let art = keys.reduce(Int64(0)) { $0 + (artworkBytes[$1] ?? 0) }
        let sharedArt = keys.intersection(otherKeys).reduce(Int64(0)) { $0 + (artworkBytes[$1] ?? 0) }
        return OfflineStorage(bytes: audio + art, sharedBytes: sharedAudio + sharedArt, songCount: ids.count)
    }
    func savedTracks(in collection: OfflineCollection) -> [MusicItem] {
        collection.trackIDs.compactMap { tracks[$0]?.item }.filter { localURL(for: $0) != nil }
    }
    func offlineTracks(in item: MusicItem) -> [MusicItem] {
        if let collection = collection(for: item) { return savedTracks(in: collection) }
        let matches: [MusicItem]
        if ["MetadataArtist", "MusicArtist", "Person"].contains(item.type ?? "") {
            matches = savedTracks.filter { $0.artistNames.contains { artistKey($0) == artistKey(item.name) } }
        } else {
            matches = savedTracks.filter { track in
                if let albumID = item.albumId { return track.albumId == albumID }
                if track.albumId == item.id { return true }
                return track.album == item.name && artistKey(track.albumArtist ?? "") == artistKey(item.albumArtist ?? "")
            }
        }
        return matches.filter { localURL(for: $0) != nil }.sorted {
            let left = ($0.album ?? "", $0.parentIndexNumber ?? 0, $0.indexNumber ?? 0, $0.name)
            let right = ($1.album ?? "", $1.parentIndexNumber ?? 0, $1.indexNumber ?? 0, $1.name)
            return left < right
        }
    }
    /// A full checkmark requires a known membership list; inferred albums/artists
    /// can promise saved songs, but cannot prove the whole server selection is saved.
    func offlineAvailability(for item: MusicItem, knownTracks: [MusicItem]? = nil, savedIDs: Set<String>? = nil) -> OfflineAvailability {
        func isSaved(_ track: MusicItem) -> Bool { savedIDs?.contains(track.id) ?? (localURL(for: track) != nil) }
        let expected = knownTracks?.map(\.id) ?? collection(for: item)?.trackIDs
        if let expected {
            let saved = expected.filter { id in tracks[id].map { isSaved($0.item) } ?? false }
            guard !saved.isEmpty else { return .none }
            return saved.count == expected.count ? .complete : .partial
        }
        // A badge only needs one saved match, not a sorted copy of the entire library
        // and a filesystem check for every track on every row.
        let hasMatch = tracks.values.contains { record in
            let track = record.item
            let matches: Bool
            if item.isArtist { matches = track.artistNames.contains { artistKey($0) == artistKey(item.name) } }
            else if let albumID = item.albumId { matches = track.albumId == albumID }
            else { matches = track.albumId == item.id || (track.album == item.name && artistKey(track.albumArtist ?? "") == artistKey(item.albumArtist ?? "")) }
            return matches && isSaved(track)
        }
        return hasMatch ? .partial : .none
    }
    func offlinePage(section: LibrarySection, start: Int = 0, search: String = "", sort: LibrarySort = .name) -> ItemPage {
        let items: [MusicItem]
        switch section {
        case .playlists:
            items = collections.filter { collection in
                let saved = savedTracks(in: collection)
                guard !saved.isEmpty else { return false }
                if let type = collection.type { return type == "Playlist" }
                return !saved.contains { $0.id == collection.id || $0.albumId == collection.id }
            }.map(MusicItem.offlineCollection)
        case .albums:
            var albums: [String: MusicItem] = [:]
            for track in savedTracks where localURL(for: track) != nil {
                guard let album = track.album, !album.isEmpty else { continue }
                let id = track.albumId ?? "offline-album:" + Self.digest(album + "|" + (track.albumArtist ?? ""))
                if albums[id] == nil {
                    var albumItem = MusicItem(id: id, name: album, type: "MusicAlbum", album: album,
                        artists: nil, albumArtist: track.albumArtist, albumId: track.albumId,
                        indexNumber: nil, parentIndexNumber: nil, runTimeTicks: nil, imageTags: nil,
                        albumPrimaryImageTag: track.albumPrimaryImageTag)
                    albumItem.serverKey = track.serverKey
                    albumItem.dateCreated = track.dateCreated
                    albums[id] = albumItem
                } else if (track.libraryAddedDate ?? .distantPast) > (albums[id]?.libraryAddedDate ?? .distantPast) {
                    albums[id]?.dateCreated = track.dateCreated
                }
            }
            for collection in collections where kind(of: collection) == .album {
                if let date = collection.source?.dateCreated, albums[collection.id] != nil { albums[collection.id]?.dateCreated = date }
            }
            items = Array(albums.values)
        case .artists:
            var artists: [String: MusicItem] = [:]
            for track in savedTracks where localURL(for: track) != nil {
                for name in track.artistNames {
                    let key = artistKey(name)
                    if artists[key] == nil || (track.libraryAddedDate ?? .distantPast) > (artists[key]?.libraryAddedDate ?? .distantPast) {
                        artists[key] = .metadataArtist(name: name, sample: track)
                    }
                }
            }
            items = Array(artists.values)
        }
        let matches = sort.ordered(items.filter { search.isEmpty || ($0.name + " " + $0.subtitle).localizedStandardContains(search) })
        return ItemPage(items: Array(matches.dropFirst(start).prefix(100)), totalRecordCount: matches.count)
    }
    func offlineLibraryItems(serverKey: String, section: LibrarySection, search: String, sort: LibrarySort) -> [MusicItem] {
        var result: [MusicItem] = []
        if section == .artists {
            for track in savedTracks where track.serverKey == serverKey && localURL(for: track) != nil {
                result += track.artistNames.map { .metadataArtist(name: $0, sample: track) }
            }
            result = deduplicatedArtists(result)
        } else {
            var start = 0
            while true {
                let page = offlinePage(section: section, start: start)
                result += page.items.filter { $0.serverKey == serverKey }
                start += page.items.count
                if page.items.isEmpty || start >= page.totalRecordCount { break }
            }
        }
        return sort.ordered(result.filter { search.isEmpty || ($0.name + " " + $0.subtitle).localizedStandardContains(search) })
    }
    func hasOfflineCollection(_ id: String, items: [MusicItem]) -> Bool {
        guard !items.isEmpty, let collection = collections.first(where: { $0.id == id }) else { return false }
        return collection.trackIDs == items.map(\.id) && items.allSatisfy { localURL(for: $0) != nil }
    }
    func removeCollection(_ id: String) {
        guard let directory, let collection = collections.first(where: { $0.id == id }) else { return }
        cancel(collectionID: id)
        guard !isQueued(collectionID: id) else { return }
        let remaining = collections.filter { $0.id != id }
        let retained = Set(remaining.flatMap(\.trackIDs))
        let removed = Set(collection.trackIDs).subtracting(retained)
        let files = removed.compactMap { tracks[$0]?.filename }
        let updated = tracks.filter { !removed.contains($0.key) }
        let removedArt = Set(removed.compactMap { tracks[$0]?.item }.map { Self.digest($0.albumId ?? $0.id) })
        let retainedArt = Set((updated.values.map(\.item) + (batch?.items ?? [])).map { Self.digest($0.albumId ?? $0.id) })
        let unusedArt = removedArt.subtracting(retainedArt).filter { artworkBytes[$0] != nil }
        do {
            try persist(tracks: updated, collections: remaining)
        } catch {
            self.error = "Could not update offline saving. Check free storage and try again."
            return
        }
        collections = remaining
        tracks = updated
        var cleanupFailed = false
        for filename in files {
            do { try FileManager.default.removeItem(at: directory.appendingPathComponent(filename)) }
            catch { cleanupFailed = true }
        }
        for key in unusedArt {
            do {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(key + ".jpg"))
                artworkBytes.removeValue(forKey: key)
            } catch { cleanupFailed = true }
        }
        if cleanupFailed { error = "Offline saving is off, but some audio files could not be removed from storage." }
    }
    func isQueued(collectionID: String) -> Bool { collectionProgress[collectionID] != nil }
    /// Update a saved playlist after a server edit without deleting shared audio files.
    func updateSavedPlaylist(_ playlist: MusicItem, items: [MusicItem], client: JellyfinClient) {
        guard account == Self.accountKey(client.session), collections.contains(where: { $0.id == playlist.id }) else { return }
        start(items, collection: playlist, client: client)
    }
    /// Recover source metadata for older saves as well as current indexed collections.
    func syncSource(for collection: OfflineCollection) -> MusicItem {
        if let source = collection.source { return source }
        let type: String
        switch kind(of: collection) {
        case .playlist: type = "Playlist"
        case .album: type = "MusicAlbum"
        case .artist: type = "MetadataArtist"
        case .song: type = "Audio"
        }
        return MusicItem(id: collection.id, name: collection.name, type: type, album: nil,
                         artists: nil, albumArtist: nil, albumId: nil, indexNumber: nil,
                         parentIndexNumber: nil, runTimeTicks: nil, imageTags: nil, albumPrimaryImageTag: nil)
    }
    func refreshSavedCollection(_ saved: OfflineCollection, items: [MusicItem], client: JellyfinClient) {
        guard account == Self.accountKey(client.session), collections.contains(where: { $0.id == saved.id }) else { return }
        let covered = items.allSatisfy { localURL(for: $0) != nil || isTrackQueued($0.id) }
        let newDates = items.contains { item in item.dateCreated != nil && tracks[item.id]?.item.dateCreated != item.dateCreated }
        let newLoudness = items.contains { item in
            guard let old = tracks[item.id]?.item else { return false }
            return old.normalizationGain != item.normalizationGain || old.albumNormalizationGain != item.albumNormalizationGain
        }
        let newReviews = items.contains { tracks[$0.id]?.item.tags != $0.tags }
        guard saved.trackIDs != items.map(\.id) || !covered || newDates || newLoudness || newReviews else { return }
        start(items, collection: syncSource(for: saved), client: client)
    }
    /// Songs covered by a saved playlist/album are accessed through that collection.
    var ungroupedDownloadedSongs: [MusicItem] {
        let grouped = Set(collections.filter { [.playlist, .album].contains(kind(of: $0)) }.flatMap(\.trackIDs))
        return savedTracks.filter { !grouped.contains($0.id) }
    }
    func isTrackQueued(_ id: String) -> Bool {
        batch?.transfers.values.contains { $0.kind == .audio && $0.item.id == id } == true
    }
    private func transferKey(_ record: PendingTransfer) -> String {
        record.kind.rawValue + ":" + (record.kind == .audio ? record.item.id : record.item.albumId ?? record.item.id)
    }
    private func migrateLegacyBatch() {
        guard var current = batch, current.groups == nil else { return }
        let ids = Set(current.items.map(\.id))
        let group = collections.last { Set($0.trackIDs) == ids } ??
            OfflineCollection(id: current.id.uuidString, name: "Downloads", trackIDs: current.items.map(\.id))
        current.groups = [group]
        for id in current.transfers.keys { current.transfers[id]?.collectionIDs = [group.id] }
        batch = current
    }
    /// Retire phone staging owned only by the removed companion. Phone collection ownership wins.
    /// Run before reconciling native downloads so an upgrade cannot resume retired transfers.
    private func retireLegacyWatchDownloads() throws {
        func isRetired(_ collection: OfflineCollection) -> Bool {
            collection.id.hasPrefix("watch-transfer:") || collection.type == "WatchTransfer" || collection.source?.type == "WatchTransfer"
        }
        let oldGroups = collections + (batch?.groups ?? [])
        var retiredIDs = Set(oldGroups.filter(isRetired).map(\.id))
        for record in batch?.transfers.values ?? [:].values {
            retiredIDs.formUnion((record.collectionIDs ?? []).filter { $0.hasPrefix("watch-transfer:") })
        }
        guard !retiredIDs.isEmpty else { return }
        let remaining = collections.filter { !retiredIDs.contains($0.id) }
        let remainingGroups = (batch?.groups ?? []).filter { !retiredIDs.contains($0.id) }
        let keptIDs = Set((remaining + remainingGroups).flatMap(\.trackIDs))
        let removedIDs = Set(oldGroups.filter { retiredIDs.contains($0.id) }.flatMap(\.trackIDs)).subtracting(keptIDs)
        let updated = tracks.filter { !removedIDs.contains($0.key) }
        var next = batch
        var cancelled: Set<String> = []
        if var pending = next {
            let oldPendingGroups = pending.groups ?? []
            let knownItems = Dictionary((tracks.values.map(\.item) + pending.items).map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
            var seenGroups: Set<String> = []
            let phoneGroups = (oldPendingGroups + remaining).filter {
                !retiredIDs.contains($0.id) && seenGroups.insert($0.id).inserted
            }
            pending.groups = phoneGroups
            for (id, var record) in pending.transfers {
                // Early queue versions omitted groups or task owners. Recover phone ownership
                // from the index too, including artwork shared by distinct songs on an album.
                func needs(_ group: OfflineCollection) -> Bool {
                    group.trackIDs.contains { trackID in
                        if record.kind == .audio { return trackID == record.item.id }
                        guard let item = knownItems[trackID] else { return false }
                        return (item.albumId ?? item.id) == (record.item.albumId ?? record.item.id)
                    }
                }
                let previous = record.collectionIDs ?? []
                let owners = Set(previous.filter { !retiredIDs.contains($0) } + phoneGroups.filter(needs).map(\.id))
                record.collectionIDs = owners.sorted()
                let retiredOnlyBatch = !oldPendingGroups.isEmpty && oldPendingGroups.allSatisfy { retiredIDs.contains($0.id) }
                if owners.isEmpty && (!previous.isEmpty || retiredOnlyBatch) {
                    pending.transfers.removeValue(forKey: id)
                    cancelled.insert(id)
                } else { pending.transfers[id] = record }
            }
            let wanted = Set((pending.groups ?? []).flatMap(\.trackIDs))
            pending.items = pending.items.filter { wanted.contains($0.id) }
            next = pending
        }
        // Persist ownership before cancelling tasks or deleting any files. A failed write retries
        // on next launch; no phone-owned audio is ever selected for removal.
        try persist(tracks: updated, collections: remaining)
        if let next { try saveBatch(next) }
        collections = remaining
        let deleted = removedIDs.compactMap { tracks[$0] }
        tracks = updated
        batch = next
        transfers.cancel(cancelled)
        for id in cancelled { try? FileManager.default.removeItem(at: transfers.stagedURL(for: id)) }
        if let directory {
            for record in deleted { try? FileManager.default.removeItem(at: directory.appendingPathComponent(record.filename)) }
            let oldArt = Set(deleted.map { Self.digest($0.item.albumId ?? $0.item.id) })
            let keptArt = Set((updated.values.map(\.item) + (next?.items ?? [])).map { Self.digest($0.albumId ?? $0.id) })
            for key in oldArt.subtracting(keptArt) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(key + ".jpg"))
                artworkBytes.removeValue(forKey: key)
            }
        }
        if batch?.transfers.isEmpty == true { finishBatch() }
    }
    /// Older indexes may have separately saved case/Unicode variants of one artist.
    private func consolidateArtistSaves() throws {
        let groups = Dictionary(grouping: collections.filter { kind(of: $0) == .artist }, by: { artistKey($0.name) })
        var replacements: [String: OfflineCollection] = [:]
        var aliases: [String: String] = [:]
        for group in groups.values where group.count > 1 {
            let ordered = group.sorted { $0.id < $1.id }
            let first = ordered[0]
            var seen: Set<String> = []
            let ids = ordered.flatMap(\.trackIDs).filter { seen.insert($0).inserted }
            let source = MusicItem.metadataArtist(name: first.name, sample: syncSource(for: first))
            replacements[first.id] = OfflineCollection(id: first.id, name: first.name, trackIDs: ids, type: "MetadataArtist", source: source)
            for old in ordered { aliases[old.id] = first.id }
        }
        var seen: Set<String> = []
        let updated = collections.compactMap { collection -> OfflineCollection? in
            let id = aliases[collection.id] ?? collection.id
            guard seen.insert(id).inserted else { return nil }
            return replacements[id] ?? collection
        }
        for old in batch?.groups ?? [] where kind(of: old) == .artist {
            if let saved = updated.first(where: { kind(of: $0) == .artist && artistKey($0.name) == artistKey(old.name) }), saved.id != old.id {
                aliases[old.id] = saved.id
            }
        }
        guard !aliases.isEmpty else { return }
        var next = batch
        if var pending = next {
            for id in pending.transfers.keys {
                let owners = (pending.transfers[id]?.collectionIDs ?? []).map { aliases[$0] ?? $0 }
                pending.transfers[id]?.collectionIDs = Array(Set(owners)).sorted()
            }
            let groupIDs = Set((pending.groups ?? []).map { aliases[$0.id] ?? $0.id })
            pending.groups = updated.filter { groupIDs.contains($0.id) }
            next = pending
        }
        try persist(tracks: tracks, collections: updated)
        if let next { try saveBatch(next) }
        collections = updated
        batch = next
    }
    func start(_ items: [MusicItem], collection: MusicItem, client: JellyfinClient) {
        let collectionID = collectionID(for: collection)
        guard directory != nil, account == Self.accountKey(client.session) else { return }
        self.client = client
        error = nil
        var seen: Set<String> = []
        let unique = items.filter { seen.insert($0.id).inserted }
        guard (!unique.isEmpty || collections.contains { $0.id == collectionID }), let account else { return }
        var next = batch ?? BackgroundBatch(id: UUID(), account: account, items: [], transfers: [:], groups: [])
        let existingItems = Set(next.items.map(\.id))
        next.items += unique.filter { !existingItems.contains($0.id) }
        let offlineCollection = OfflineCollection(id: collectionID, name: collection.name, trackIDs: items.map(\.id), type: collection.type, source: collection)
        next.groups = (next.groups ?? []).filter { $0.id != collectionID } + [offlineCollection]
        let wantedAudio = Set(unique.map(\.id))
        let wantedArtwork = Set(unique.map { $0.albumId ?? $0.id })
        var cancelled: Set<String> = []
        for (id, var record) in next.transfers {
            let wanted = record.kind == .audio ? wantedAudio.contains(record.item.id) : wantedArtwork.contains(record.item.albumId ?? record.item.id)
            if !wanted { record.collectionIDs = record.collectionIDs?.filter { $0 != collectionID } }
            if record.collectionIDs?.isEmpty == true {
                next.transfers.removeValue(forKey: id)
                cancelled.insert(id)
            } else { next.transfers[id] = record }
        }
        let retained = Set((next.groups ?? []).flatMap(\.trackIDs))
        next.items = next.items.filter { retained.contains($0.id) }
        var scheduled: [String: PendingTransfer] = [:]
        for item in unique {
            for kind in [PendingTransfer.Kind.audio, .artwork] {
                if kind == .audio && localURL(for: item) != nil { continue }
                if kind == .artwork && (artworkURL(for: item) != nil || client.artworkURL(item) == nil) { continue }
                let record = PendingTransfer(item: item, kind: kind, collectionIDs: [collectionID])
                let key = transferKey(record)
                if let existing = next.transfers.first(where: { transferKey($0.value) == key })?.key {
                    var owners = next.transfers[existing]?.collectionIDs ?? []
                    if !owners.contains(collectionID) { owners.append(collectionID) }
                    next.transfers[existing]?.collectionIDs = owners
                } else {
                    let id = kind.rawValue + "." + UUID().uuidString
                    next.transfers[id] = record
                    scheduled[id] = record
                }
            }
        }
        let updated = collections.filter { $0.id != collectionID } + [offlineCollection]
        var metadata = tracks
        for item in unique where item.dateCreated != nil || item.normalizationGain != nil || item.albumNormalizationGain != nil || item.tags != metadata[item.id]?.item.tags {
            if let saved = metadata[item.id] { metadata[item.id] = DownloadedTrack(item: item, filename: saved.filename, bytes: saved.bytes) }
        }
        do {
            try persist(tracks: metadata, collections: updated)
            // Persist added playlists and shared ownership before creating any new system tasks.
            try saveBatch(next)
            generation = UUID()
            collections = updated
            tracks = metadata
            batch = next
            updateProgress()
            transfers.cancel(cancelled)
            for id in cancelled { fractions.removeValue(forKey: id) }
            for (id, record) in scheduled { enqueue(record, id: id) }
            if next.transfers.isEmpty { finishBatch() }
            else { reconcile() }
        } catch { self.error = "Could not add this download. Check free storage and try again." }
    }
    func cancel(collectionID: String) {
        guard var next = batch, isQueued(collectionID: collectionID) else { return }
        next.groups = (next.groups ?? []).filter { $0.id != collectionID }
        var cancelled: Set<String> = []
        for (id, var record) in next.transfers {
            record.collectionIDs = (record.collectionIDs ?? []).filter { $0 != collectionID }
            if record.collectionIDs?.isEmpty == true {
                cancelled.insert(id)
                next.transfers.removeValue(forKey: id)
            } else { next.transfers[id] = record }
        }
        let retained = Set((next.groups ?? []).flatMap(\.trackIDs))
        next.items = next.items.filter { retained.contains($0.id) }
        do {
            try saveBatch(next)
            generation = UUID()
            batch = next
            for id in cancelled {
                fractions.removeValue(forKey: id)
                try? FileManager.default.removeItem(at: transfers.stagedURL(for: id))
            }
            transfers.cancel(cancelled)
            updateProgress()
            if next.transfers.isEmpty { finishBatch() }
            else { reconcile() }
        } catch { self.error = "Could not cancel this playlist. Check free storage and try again." }
    }
    func handleBackgroundEvents(completion: @escaping () -> Void) {
        transfers.handleBackgroundEvents(completion: completion)
    }
    private func enqueue(_ record: PendingTransfer, id: String) {
        guard let client else { return }
        var request: URLRequest
        if record.kind == .audio {
            request = client.downloadRequest(record.item)
        } else {
            guard let url = client.artworkURL(record.item),
                  var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { receive(.failed(id)); return }
            components.queryItems = components.queryItems?.filter { $0.name != "ApiKey" }
            request = client.request("")
            request.url = components.url
        }
        request.timeoutInterval = 120
        transfers.enqueue(request, identifier: id)
    }
    private func reconcile() {
        let version = generation
        transfers.taskIdentifiers { [weak self] identifiers in
            guard let self, self.generation == version else { return }
            let active = Set(identifiers)
            let expected = Set(self.batch?.transfers.keys.map { $0 } ?? [])
            self.transfers.cancel(active.subtracting(expected))
            guard let snapshot = self.batch else { self.updateProgress(); return }
            for (id, record) in snapshot.transfers {
                guard self.generation == version, self.batch?.transfers[id] != nil else { continue }
                let staged = self.transfers.stagedURL(for: id)
                if FileManager.default.fileExists(atPath: staged.path) {
                    self.receive(.downloaded(id, staged))
                } else if record.kind == .audio && self.localURL(for: record.item) != nil {
                    self.transfers.cancel([id])
                    self.complete(id)
                } else if !active.contains(id) {
                    // Use a fresh attempt identifier: late callbacks from the old attempt are ignored.
                    let replacement = record.kind.rawValue + "." + UUID().uuidString
                    self.batch?.transfers.removeValue(forKey: id)
                    self.batch?.transfers[replacement] = record
                    do {
                        if let batch = self.batch { try self.saveBatch(batch) }
                        self.enqueue(record, id: replacement)
                    } catch { self.queueFailure() }
                }
            }
            self.updateProgress()
        }
    }
    private func receive(_ event: BackgroundTransferEvent) {
        switch event {
        case .progress(let id, let fraction):
            guard batch?.transfers[id]?.kind == .audio else { return }
            fractions[id] = max(0, min(1, fraction))
            activeID = batch?.transfers[id]?.item.id
            updateProgress()
        case .downloaded(let id, let file):
            defer { try? FileManager.default.removeItem(at: file) }
            guard let record = batch?.transfers[id], batch?.account == account else { return }
            do {
                if record.kind == .audio { try importFile(file, item: record.item) }
                else {
                    guard let directory, let image = UIImage(contentsOfFile: file.path),
                          let jpeg = image.jpegData(compressionQuality: 0.85) else { throw JellyfinError.invalidResponse }
                    try jpeg.write(to: directory.appendingPathComponent(Self.digest(record.item.albumId ?? record.item.id) + ".jpg"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    artworkBytes[Self.digest(record.item.albumId ?? record.item.id)] = Int64(jpeg.count)
                }
                complete(id)
            } catch {
                self.error = "A download could not be saved. Completed songs are safe; check free storage and retry."
                complete(id)
            }
        case .interrupted(let id):
            // Explicit cancellation/account changes remove the record first, so late events cannot restart them.
            guard var record = batch?.transfers[id] else { return }
            guard (record.interruptions ?? 0) < 2 else { receive(.failed(id)); return }
            record.interruptions = (record.interruptions ?? 0) + 1
            let replacement = record.kind.rawValue + "." + UUID().uuidString
            batch?.transfers.removeValue(forKey: id)
            batch?.transfers[replacement] = record
            fractions.removeValue(forKey: id)
            do {
                if let batch { try saveBatch(batch) }
                enqueue(record, id: replacement)
                updateProgress()
            } catch { queueFailure() }
        case .failed(let id):
            guard let record = batch?.transfers[id] else { return }
            if record.kind == .audio {
                error = "A song could not be downloaded. Other transfers will continue. Check your connection and Jellyfin permissions, then retry the missing songs."
            }
            complete(id)
        }
    }
    private func complete(_ id: String) {
        guard batch?.transfers[id] != nil else { return }
        batch?.transfers.removeValue(forKey: id)
        fractions.removeValue(forKey: id)
        updateProgress()
        if batch?.transfers.isEmpty == true { finishBatch() }
        else {
            do { if let batch { try saveBatch(batch) } }
            catch { queueFailure() }
        }
    }
    private func updateProgress() {
        guard let batch else {
            isDownloading = false
            activeID = nil
            activeCollections = []
            collectionProgress = [:]
            return
        }
        requested = batch.items.count
        completed = batch.items.filter { localURL(for: $0) != nil }.count
        let partial = batch.transfers.reduce(0.0) { value, pair in
            value + (pair.value.kind == .audio ? fractions[pair.key] ?? 0 : 0)
        }
        progress = min(1, (Double(completed) + partial) / Double(max(1, requested)))
        isDownloading = !batch.transfers.isEmpty
        activeID = batch.transfers.values.first { $0.kind == .audio }?.item.id
        var statuses: [String: CollectionDownloadProgress] = [:]
        let active = (batch.groups ?? []).filter { group in
            batch.transfers.values.contains { $0.collectionIDs?.contains(group.id) == true }
        }
        for group in active {
            let ids = Set(group.trackIDs)
            let saved = ids.filter { tracks[$0].map { localURL(for: $0.item) != nil } == true }.count
            let fractional = batch.transfers.reduce(0.0) { sum, pair in
                sum + (pair.value.kind == .audio && pair.value.collectionIDs?.contains(group.id) == true ? fractions[pair.key] ?? 0 : 0)
            }
            statuses[group.id] = CollectionDownloadProgress(completed: saved, requested: ids.count,
                fraction: min(1, (Double(saved) + fractional) / Double(max(1, ids.count))))
        }
        activeCollections = active
        collectionProgress = statuses
    }
    private func finishBatch() {
        updateProgress()
        batch = nil
        activeID = nil
        isDownloading = false
        activeCollections = []
        collectionProgress = [:]
        try? FileManager.default.removeItem(at: queueURL)
    }
    private func saveBatch(_ batch: BackgroundBatch) throws {
        try JSONEncoder().encode(batch).write(to: queueURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    private func queueFailure() {
        cancel()
        error = "Could not update the background queue. Saved songs are safe; check free storage and retry."
    }
    nonisolated static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw JellyfinError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw JellyfinError.http(http.statusCode) }
        let mime = (http.mimeType ?? "").lowercased()
        guard mime.hasPrefix("audio/") || mime == "application/octet-stream" else { throw JellyfinError.invalidResponse }
    }
    // Move a completed file into place before publishing its index entry.
    func importFile(_ temporary: URL, item: MusicItem) throws {
        guard let directory else { throw JellyfinError.invalidResponse }
        let attributes = try FileManager.default.attributesOfItem(atPath: temporary.path)
        let bytes = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard bytes > 0 else { throw JellyfinError.invalidResponse }
        let filename = Self.digest(item.id) + ".mp3"
        let destination = directory.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.copyItem(at: temporary, to: destination)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
        var updated = tracks
        updated[item.id] = DownloadedTrack(item: item, filename: filename, bytes: Int64(bytes))
        do { try persist(tracks: updated, collections: collections) }
        catch { try? FileManager.default.removeItem(at: destination); throw error }
        tracks = updated
    }
    func cancel() {
        generation = UUID()
        if let batch {
            transfers.cancel(Set(batch.transfers.keys))
            for id in batch.transfers.keys { try? FileManager.default.removeItem(at: transfers.stagedURL(for: id)) }
        }
        batch = nil
        try? FileManager.default.removeItem(at: queueURL)
        fractions = [:]
        activeID = nil
        isDownloading = false
        activeCollections = []
        collectionProgress = [:]
    }
    func remove(_ item: MusicItem) {
        if collections.contains(where: { $0.id == item.id && kind(of: $0) == .song }) {
            removeCollection(item.id)
            return
        }
        guard canRemoveDownload(item) else {
            error = "This song is kept by a saved album, artist, or playlist. Turn off those selections to remove it."
            return
        }
        guard !isDownloading, let directory, let record = tracks[item.id] else { return }
        do {
            var updated = tracks
            updated.removeValue(forKey: item.id)
            try persist(tracks: updated, collections: collections)
            tracks = updated
            try FileManager.default.removeItem(at: directory.appendingPathComponent(record.filename))
        } catch { self.error = "Could not remove this download. Try again." }
    }
    func canRemoveDownload(_ item: MusicItem) -> Bool {
        let owners = collections.filter { $0.trackIDs.contains(item.id) }
        return owners.isEmpty || owners.contains { $0.id == item.id && kind(of: $0) == .song }
    }
    private func persist(tracks: [String: DownloadedTrack], collections: [OfflineCollection]) throws {
        guard let directory else { throw JellyfinError.invalidResponse }
        let allTracks = hiddenTracks.merging(tracks) { _, visible in visible }
        let visibleIDs = Set(collections.map(\.id))
        let allCollections = hiddenCollections.filter { !visibleIDs.contains($0.id) } + collections
        let data = try JSONEncoder().encode(OfflineIndex(tracks: allTracks, collections: allCollections,
            importedAccounts: Array(importedAccounts).sorted()))
        try data.write(to: directory.appendingPathComponent("index.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

extension MusicItem {
    static func offlineCollection(_ collection: OfflineCollection) -> MusicItem {
        if let source = collection.source { return source }
        return MusicItem(id: collection.id, name: collection.name, type: collection.type ?? "OfflineCollection", album: nil,
                         artists: nil, albumArtist: nil, albumId: nil, indexNumber: nil, parentIndexNumber: nil,
                         runTimeTicks: nil, imageTags: nil, albumPrimaryImageTag: nil)
    }
}
