import Foundation

extension JellyfinClient {
    func sourceClient(forID id: String) throws -> JellyfinClient {
        guard let source = librarySessions?.first(where: { id.hasPrefix($0.connectionID + ":") }) else {
            throw CombinedLibraryError.disconnected
        }
        return JellyfinClient(session: source, transport: transport)
    }
    func sourceClient(for item: MusicItem) throws -> JellyfinClient {
        if let key = item.serverKey, let source = librarySessions?.first(where: { $0.connectionID == key }) {
            return JellyfinClient(session: source, transport: transport)
        }
        return try sourceClient(forID: item.albumId ?? item.id)
    }
    func rawID(_ id: String, session: ServerSession) -> String {
        let prefix = session.connectionID + ":"
        return id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : id
    }
    func combinedPage(section: LibrarySection, start: Int, search: String, sort: LibrarySort) async throws -> ItemPage {
        let key = AccountIdentity.digest(session.token + "|" + section.rawValue + "|" + search + "|" + sort.rawValue)
        let all: [MusicItem]
        if let cached = await CombinedLibraryCache.shared.read(key) { all = cached }
        else {
            var items: [MusicItem] = []
            var successes = 0
            var lastError: Error?
            var incomplete = false
            for source in librarySessions ?? [] {
                do {
                    let client = JellyfinClient(session: source, transport: transport)
                    var offset = 0
                    var sourceItems: [MusicItem] = []
                    while true {
                        try Task.checkCancellation()
                        let page = try await client.page(section: section, start: offset, search: search, sort: sort)
                        sourceItems += page.items.map { $0.scoped(to: source) }
                        offset += page.items.count
                        if page.items.isEmpty || offset >= page.totalRecordCount { break }
                    }
                    items += sourceItems
                    serverResult?(source.connectionID, true)
                    successes += 1
                } catch {
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    lastError = error
                    incomplete = true
                    items += await offlineItems?(source.connectionID, section, search, sort) ?? []
                    serverResult?(source.connectionID, false)
                }
            }
            guard successes > 0 || !items.isEmpty else { throw lastError ?? CombinedLibraryError.disconnected }
            if section == .artists {
                // One artist row spans servers; fetch its songs by metadata across those origins.
                items = deduplicatedArtists(items.map { .metadataArtist(name: $0.name, sample: $0) })
            }
            all = sort.ordered(items)
            if !incomplete { await CombinedLibraryCache.shared.save(all, key: key) }
        }
        return ItemPage(items: Array(all.dropFirst(start).prefix(100)), totalRecordCount: all.count)
    }
    func combinedTracks(in item: MusicItem) async throws -> [MusicItem] {
        if item.type == "MetadataArtist" && item.serverKey == nil {
            return try await MetadataMusicCache.shared.tracks(using: self).filter {
                $0.artistNames.contains { artistKey($0) == artistKey(item.name) }
            }
        }
        let source = try sourceClient(for: item)
        do {
            let tracks = try await source.tracks(in: item.remoteItem)
            serverResult?(source.session.connectionID, true)
            return tracks.map { $0.scoped(to: source.session) }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            serverResult?(source.session.connectionID, false)
            throw error
        }
    }
}

enum CombinedLibraryError: LocalizedError {
    case disconnected
    var errorDescription: String? { "This song’s Jellyfin server is no longer connected. Add it again in Settings." }
}

actor CombinedLibraryCache {
    static let shared = CombinedLibraryCache()
    private var entries: [String: (Date, [MusicItem])] = [:]
    func read(_ key: String) -> [MusicItem]? {
        guard let entry = entries[key], entry.0 > Date() else { return nil }
        return entry.1
    }
    func save(_ items: [MusicItem], key: String) {
        entries = entries.filter { $0.value.0 > Date() }
        entries[key] = (Date().addingTimeInterval(60), items)
    }
    func invalidate() { entries = [:] }
}
