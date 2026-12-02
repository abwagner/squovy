import Foundation

enum JellyfinError: LocalizedError {
    case invalidServer, insecureServer, unauthorized, http(Int), invalidResponse
    var errorDescription: String? {
        switch self {
        case .invalidServer: "Enter a complete server URL, such as https://music.example.com."
        case .insecureServer: "Squovy only supports HTTPS. Enter your server’s HTTPS address."
        case .unauthorized: "Jellyfin rejected your login or your session expired. Check your credentials or sign in again."
        case .http(let code): "Jellyfin returned HTTP \(code). Check the server address and try again."
        case .invalidResponse: "The server did not return a valid Jellyfin response."
        }
    }
}

// Do not follow redirects carrying a user's authorization header to another origin.
final class SameOriginRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let original = task.originalRequest?.url, let next = request.url,
              original.scheme == next.scheme, original.host == next.host,
              original.port == next.port else { completionHandler(nil); return }
        completionHandler(request)
    }
}

struct JellyfinClient {
    let session: ServerSession
    let transport: URLSession
    var librarySessions: [ServerSession]? = nil
    var requiresAllServers = false
    var offlineItems: (@Sendable (String, LibrarySection, String, LibrarySort) async -> [MusicItem])? = nil
    var offlineSongs: (@Sendable (String) async -> [MusicItem])? = nil
    var serverResult: (@Sendable (String, Bool) -> Void)? = nil
    var isCombinedLibrary: Bool { librarySessions != nil }
    static let transport = URLSession(configuration: .ephemeral, delegate: SameOriginRedirects(), delegateQueue: nil)

    init(session: ServerSession, transport: URLSession = Self.transport) {
        self.session = session
        self.transport = transport
    }

    static func serverURL(_ text: String) throws -> URL {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host != nil, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { throw JellyfinError.invalidServer }
        guard scheme == "https" else { throw JellyfinError.insecureServer }
        return url
    }

    func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: session.server.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = query.isEmpty ? nil : query
        return components.url!
    }

    func request(_ path: String, query: [URLQueryItem] = []) -> URLRequest {
        var request = URLRequest(url: url(path, query: query))
        let token = session.token.isEmpty ? "" : ", Token=\"\(session.token)\""
        request.setValue("MediaBrowser Client=\"Squovy\", Device=\"iPhone\", DeviceId=\"\(session.deviceID)\", Version=\"0.1.0\"\(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        return request
    }

    func data(for request: URLRequest) async throws -> Data {
        guard session.server.scheme?.lowercased() == "https", request.url?.scheme?.lowercased() == "https" else { throw JellyfinError.insecureServer }
        let (data, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw JellyfinError.invalidResponse }
        if http.statusCode == 401 || http.statusCode == 403 { throw JellyfinError.unauthorized }
        guard (200..<300).contains(http.statusCode) else { throw JellyfinError.http(http.statusCode) }
        return data
    }

    static func login(server: URL, username: String, password: String, deviceID: String,
                      transport: URLSession = Self.transport) async throws -> ServerSession {
        let client = Self(session: ServerSession(server: server, token: "", userID: "", username: username, deviceID: deviceID), transport: transport)
        var request = client.request("Users/AuthenticateByName")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["Username": username, "Pw": password])
        let result = try JSONDecoder().decode(LoginResponse.self, from: await client.data(for: request))
        return ServerSession(server: server, token: result.accessToken, userID: result.user.id,
                             username: result.user.name, deviceID: deviceID)
    }

    func page(section: LibrarySection, start: Int = 0, search: String = "", sort: LibrarySort = .name) async throws -> ItemPage {
        if isCombinedLibrary { return try await combinedPage(section: section, start: start, search: search, sort: sort) }
        if section == .artists { return try await artistPage(start: start, search: search, sort: sort) }
        var query = [URLQueryItem(name: "UserId", value: session.userID),
                     .init(name: "Recursive", value: "true"), .init(name: "IncludeItemTypes", value: section.itemType),
                     .init(name: "SortBy", value: sort.serverSort), .init(name: "SortOrder", value: sort.serverDirection),
                     .init(name: "Fields", value: "PrimaryImageAspectRatio,DateCreated,Tags"),
                     .init(name: "StartIndex", value: String(start)), .init(name: "Limit", value: "100")]
        if !search.isEmpty { query.append(.init(name: "SearchTerm", value: search)) }
        return try JSONDecoder().decode(ItemPage.self, from: await data(for: request("Items", query: query)))
    }

    private func artistPage(start: Int, search: String, sort: LibrarySort) async throws -> ItemPage {
        // Merge across server pages before applying pagination, so variants on different pages coalesce.
        var artists: [MusicItem] = []
        var total = 1
        repeat {
            try Task.checkCancellation()
            let query: [URLQueryItem] = [.init(name: "UserId", value: session.userID),
                .init(name: "IncludeItemTypes", value: "Audio"), .init(name: "Recursive", value: "true"),
                .init(name: "SortBy", value: "SortName"), .init(name: "StartIndex", value: String(artists.count)),
                .init(name: "Limit", value: "500"), .init(name: "Fields", value: "DateCreated,Tags")]
            let page = try JSONDecoder().decode(ItemPage.self, from: await data(for: request("Artists", query: query)))
            guard !page.items.isEmpty else { break }
            artists += page.items
            total = page.totalRecordCount
        } while artists.count < total
        if artists.isEmpty || sort == .recentlyAdded {
            let tracks: [MusicItem]
            do { tracks = try await MetadataMusicCache.shared.tracks(using: self) }
            catch { if artists.isEmpty { throw error }; tracks = [] }
            var metadata: [String: MusicItem] = [:]
            for track in tracks {
                for name in track.artistNames {
                    let key = artistKey(name)
                    if metadata[key] == nil || (track.libraryAddedDate ?? .distantPast) > (metadata[key]?.libraryAddedDate ?? .distantPast) {
                        metadata[key] = .metadataArtist(name: name, sample: track)
                    }
                }
            }
            if artists.isEmpty { artists = Array(metadata.values) }
            else {
                for index in artists.indices {
                    if let newest = metadata[artistKey(artists[index].name)],
                       (newest.libraryAddedDate ?? .distantPast) > (artists[index].libraryAddedDate ?? .distantPast) {
                        artists[index].dateCreated = newest.dateCreated
                        artists[index].dateLastMediaAdded = newest.dateLastMediaAdded
                    }
                }
            }
        }
        let matches = sort.ordered(deduplicatedArtists(artists).filter {
            search.isEmpty || artistKey($0.name).contains(artistKey(search))
        })
        return ItemPage(items: Array(matches.dropFirst(start).prefix(100)), totalRecordCount: matches.count)
    }

    func tracks(in item: MusicItem) async throws -> [MusicItem] {
        if isCombinedLibrary { return try await combinedTracks(in: item) }
        if item.type == "MetadataArtist" {
            return try await MetadataMusicCache.shared.tracks(using: self).filter { track in
                track.artistNames.contains { artistKey($0) == artistKey(item.name) }
            }
        }
        var result: [MusicItem] = []
        var total = 1
        repeat {
            var query: [URLQueryItem] = [.init(name: "UserId", value: session.userID),
                .init(name: "StartIndex", value: String(result.count)), .init(name: "Limit", value: "200"),
                .init(name: "Fields", value: "DateCreated,Tags")]
            let path: String
            if item.type == "Playlist" {
                path = "Playlists/\(item.id)/Items"
            } else {
                path = "Items"
                query += [.init(name: "Recursive", value: "true"), .init(name: "IncludeItemTypes", value: "Audio"),
                          .init(name: "SortBy", value: "ParentIndexNumber,IndexNumber,SortName")]
                query.append(.init(name: ["MusicArtist", "Person"].contains(item.type ?? "") ? "ArtistIds" : "ParentId", value: ["MusicArtist", "Person"].contains(item.type ?? "") ? (item.artistIDs ?? [item.id]).joined(separator: ",") : item.id))
            }
            let page = try JSONDecoder().decode(ItemPage.self, from: await data(for: request(path, query: query)))
            if page.items.isEmpty { break }
            result += page.items
            total = page.totalRecordCount
        } while result.count < total
        return result.filter { $0.type == "Audio" }
    }

    func removeFromPlaylist(_ playlistID: String, track: MusicItem) async throws {
        if isCombinedLibrary {
            let source = try sourceClient(forID: playlistID)
            guard track.serverKey == source.session.connectionID else { throw PlaylistEditError.crossServer }
            return try await source.removeFromPlaylist(rawID(playlistID, session: source.session), track: track.remoteItem)
        }
        guard let entryID = track.playlistItemId, !entryID.isEmpty else {
            throw PlaylistEditError.missingEntry
        }
        var request = request("Playlists/\(playlistID)/Items", query: [.init(name: "EntryIds", value: entryID)])
        request.httpMethod = "DELETE"
        do { _ = try await data(for: request) }
        catch JellyfinError.unauthorized { throw PlaylistEditError.permission }
    }

    func allPlaylists() async throws -> [MusicItem] {
        var items: [MusicItem] = []
        var total = 1
        repeat {
            try Task.checkCancellation()
            let page = try await page(section: .playlists, start: items.count)
            guard !page.items.isEmpty else { break }
            items += page.items
            total = page.totalRecordCount
        } while items.count < total
        return items
    }

    func addToPlaylist(_ playlistID: String, tracks: [MusicItem]) async throws {
        if isCombinedLibrary {
            let source = try sourceClient(forID: playlistID)
            guard tracks.allSatisfy({ $0.serverKey == source.session.connectionID }) else { throw PlaylistEditError.crossServer }
            return try await source.addToPlaylist(rawID(playlistID, session: source.session), tracks: tracks.map(\.remoteItem))
        }
        guard !tracks.isEmpty else { return }
        var request = request("Playlists/\(playlistID)/Items", query: [
            .init(name: "Ids", value: tracks.map(\.id).joined(separator: ",")),
            .init(name: "UserId", value: session.userID)])
        request.httpMethod = "POST"
        do { _ = try await data(for: request) }
        catch JellyfinError.unauthorized { throw PlaylistEditError.permission }
    }

    func createPlaylist(named name: String, tracks: [MusicItem]) async throws -> String {
        guard let first = tracks.first else { throw PlaylistEditError.missingPlaylistDetails }
        if isCombinedLibrary {
            let source = try sourceClient(for: first)
            guard tracks.allSatisfy({ $0.serverKey == source.session.connectionID }) else { throw PlaylistEditError.crossServer }
            let id = try await source.createPrivateAudioPlaylist(named: name, trackIDs: tracks.map(\.remoteItem.id))
            await CombinedLibraryCache.shared.invalidate()
            return id
        }
        return try await createPrivateAudioPlaylist(named: name, trackIDs: tracks.map(\.id))
    }

    func createEmptyPlaylist(named name: String, serverKey: String) async throws -> String {
        guard let destination = (librarySessions ?? [session]).first(where: { $0.connectionID == serverKey }) else {
            throw PlaylistEditError.destinationUnavailable
        }
        let source = JellyfinClient(session: destination, transport: transport)
        let id = try await source.createPrivateAudioPlaylist(named: name, trackIDs: [])
        await CombinedLibraryCache.shared.invalidate()
        return id
    }

    private func createPrivateAudioPlaylist(named name: String, trackIDs: [String]) async throws -> String {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw PlaylistEditError.missingPlaylistName }
        struct Creation: Decodable {
            let id: String
            enum CodingKeys: String, CodingKey { case id = "Id" }
        }
        var request = request("Playlists")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "Name": title, "Ids": trackIDs, "UserId": session.userID,
            "MediaType": "Audio", "IsPublic": false
        ])
        do {
            return try JSONDecoder().decode(Creation.self, from: await data(for: request)).id
        } catch JellyfinError.unauthorized { throw PlaylistEditError.permission }
    }

    // Use the supported ApiKey parameter for native AVPlayer/AsyncImage requests.
    // The legacy api_key spelling was removed in Jellyfin 12.
    // Never log these URLs: they contain the user's token.
    func streamURL(_ item: MusicItem) -> URL {
        guard session.server.scheme?.lowercased() == "https" else { return URL(string: "https://disconnected.invalid")! }
        if isCombinedLibrary {
            guard let source = try? sourceClient(for: item) else { return URL(string: "https://disconnected.invalid")! }
            return source.streamURL(item.remoteItem)
        }
        return url("Audio/\(item.id)/universal", query: [.init(name: "ApiKey", value: session.token),
            .init(name: "UserId", value: session.userID), .init(name: "DeviceId", value: session.deviceID),
            .init(name: "Container", value: "mp3,aac,m4a,flac,wav"),
            .init(name: "TranscodingContainer", value: "mp3"), .init(name: "AudioCodec", value: "mp3"),
            .init(name: "MaxStreamingBitrate", value: "320000"), .init(name: "EnableRedirection", value: "false")])
    }

    func downloadRequest(_ item: MusicItem) -> URLRequest {
        guard session.server.scheme?.lowercased() == "https" else { return URLRequest(url: URL(string: "https://disconnected.invalid")!) }
        if isCombinedLibrary {
            guard let source = try? sourceClient(for: item) else { return URLRequest(url: URL(string: "https://disconnected.invalid")!) }
            return source.downloadRequest(item.remoteItem)
        }
        // Normalize downloads to MP3 so offline playback never depends on server transcoding.
        return request("Audio/\(item.id)/stream.mp3", query: [
            .init(name: "UserId", value: session.userID), .init(name: "DeviceId", value: session.deviceID),
            .init(name: "AudioCodec", value: "mp3"), .init(name: "AudioBitRate", value: "320000"),
            .init(name: "Static", value: "false"), .init(name: "EnableAutoStreamCopy", value: "false"),
            .init(name: "MaxAudioChannels", value: "2")])
    }

    func streamStatus(_ item: MusicItem) async throws -> Int {
        var request = URLRequest(url: streamURL(item))
        request.httpMethod = "HEAD"
        request.timeoutInterval = 15
        let (_, response) = try await transport.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw JellyfinError.invalidResponse }
        return response.statusCode
    }

    func artworkURL(_ item: MusicItem, maxWidth: Int = 600) -> URL? {
        guard session.server.scheme?.lowercased() == "https" else { return nil }
        if isCombinedLibrary {
            if let artworkID = item.artworkID {
                return (try? sourceClient(forID: artworkID))?.artworkURL(item, maxWidth: maxWidth)
            }
            return (try? sourceClient(for: item))?.artworkURL(item.remoteItem, maxWidth: maxWidth)
        }
        if item.isArtist {
            // Artist images are independent of album covers. Metadata rows can use
            // the native ArtistItems ID even when the song DTO has no portrait tag.
            guard let id = item.artworkID.map({ rawID($0, session: session) })
                    ?? (item.type == "MetadataArtist" ? nil : item.id) else { return nil }
            var query: [URLQueryItem] = [.init(name: "ApiKey", value: session.token),
                .init(name: "maxWidth", value: String(max(1, min(maxWidth, 2000))))]
            if let tag = item.imageTags?["Primary"] { query.append(.init(name: "tag", value: tag)) }
            return url("Items/\(id)/Images/Primary", query: query)
        }
        let ownImage = item.imageTags?["Primary"]
        guard let id = ownImage != nil ? (item.artworkID.map { rawID($0, session: session) } ?? item.id) : item.albumId,
              let tag = ownImage ?? item.albumPrimaryImageTag else { return nil }
        return url("Items/\(id)/Images/Primary", query: [.init(name: "ApiKey", value: session.token),
            .init(name: "tag", value: tag), .init(name: "maxWidth", value: String(max(1, min(maxWidth, 2000))))])
    }
}

enum PlaylistEditError: LocalizedError {
    case missingEntry, permission, crossServer, missingPlaylistDetails, missingPlaylistName, destinationUnavailable
    var errorDescription: String? {
        switch self {
        case .crossServer: "Songs can only be added to playlists on their own Jellyfin server."
        case .missingPlaylistDetails: "Choose at least one song and enter a playlist name."
        case .missingPlaylistName: "Enter a playlist name."
        case .destinationUnavailable: "Connect to the selected Jellyfin server to create this playlist."
        case .missingEntry: "Refresh the playlist while connected to Jellyfin before removing this song."
        case .permission: "Jellyfin did not allow this change. Check that you are signed in and have permission to edit this playlist."
        }
    }
}

// Cache only the metadata needed for the fallback; never persist a second copy of the token.
actor MetadataMusicCache {
    static let shared = MetadataMusicCache()
    private var cachedSession: ServerSession?
    private var cachedTracks: [MusicItem] = []
    private var expires = Date.distantPast
    private var generation = UUID()
    func invalidate(for session: ServerSession) {
        if cachedSession == nil || cachedSession == session { expires = .distantPast; generation = UUID() }
    }

    func tracks(using client: JellyfinClient) async throws -> [MusicItem] {
        if cachedSession == client.session && expires > Date() && !client.requiresAllServers { return cachedTracks }
        let version = generation
        var tracks: [MusicItem] = []
        if let sessions = client.librarySessions {
            var lastError: Error?
            var successes = 0
            for session in sessions {
                do {
                    let source = JellyfinClient(session: session, transport: client.transport)
                    tracks += try await self.tracks(using: source).map { $0.scoped(to: session) }
                    client.serverResult?(session.connectionID, true)
                    successes += 1
                } catch {
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    lastError = error
                    client.serverResult?(session.connectionID, false)
                    if !client.requiresAllServers { tracks += await client.offlineSongs?(session.connectionID) ?? [] }
                }
            }
            if (successes == 0 || client.requiresAllServers), let lastError { throw lastError }
            if version == generation && !Task.isCancelled {
                cachedSession = client.session; cachedTracks = tracks; expires = Date().addingTimeInterval(300)
            }
            return tracks
        }
        var total = 1
        repeat {
            try Task.checkCancellation()
            let request = client.request("Items", query: [
                .init(name: "UserId", value: client.session.userID),
                .init(name: "IncludeItemTypes", value: "Audio"), .init(name: "Recursive", value: "true"),
                .init(name: "Fields", value: "DateCreated,Tags"),
                .init(name: "SortBy", value: "Album,ParentIndexNumber,IndexNumber,SortName"),
                .init(name: "StartIndex", value: String(tracks.count)), .init(name: "Limit", value: "500")])
            let page = try JSONDecoder().decode(ItemPage.self, from: await client.data(for: request))
            guard !page.items.isEmpty else { break }
            tracks += page.items
            total = page.totalRecordCount
        } while tracks.count < total
        if version == generation && !Task.isCancelled {
            cachedSession = client.session
            cachedTracks = tracks
            expires = Date().addingTimeInterval(300)
        }
        return tracks
    }
}
