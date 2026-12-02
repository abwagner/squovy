import SwiftUI

enum InstantMixError: LocalizedError {
    case offline, empty
    var errorDescription: String? {
        switch self {
        case .offline: "Connect to Jellyfin to create an Instant Mix."
        case .empty: "No playable songs were found for this Instant Mix."
        }
    }
}

extension JellyfinClient {
    func instantMix(from item: MusicItem) async throws -> [MusicItem] {
        if isCombinedLibrary {
            let seed: MusicItem
            if item.type == "MetadataArtist" && item.serverKey == nil {
                guard let song = try await tracks(in: item).first else { throw InstantMixError.empty }
                seed = song
            } else { seed = item }
            let source = try sourceClient(for: seed)
            return try await source.instantMix(from: seed.remoteItem).map { $0.scoped(to: source.session) }
        }
        // Locally grouped artists have no Jellyfin ID. Seed their mix with a real song.
        let seedID: String
        if item.type == "MetadataArtist" {
            guard let song = try await tracks(in: item).first else { throw InstantMixError.empty }
            seedID = song.id
        } else { seedID = item.id }
        try Task.checkCancellation()
        let page = try JSONDecoder().decode(ItemPage.self, from: await data(for: request("Items/\(seedID)/InstantMix", query: [
            .init(name: "UserId", value: session.userID), .init(name: "Limit", value: "200"),
            .init(name: "Fields", value: "DateCreated,Tags"), .init(name: "EnableImages", value: "true")
        ])))
        let songs = page.items.filter { $0.type == "Audio" }
        guard !songs.isEmpty else { throw InstantMixError.empty }
        return songs
    }
}

struct InstantMixButton: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var connection: ConnectionStatus
    let item: MusicItem
    var body: some View {
        Button { model.startInstantMix(from: item) } label: {
            Label("Instant Mix", systemImage: "wand.and.stars")
        }.disabled(connection.isOffline || model.client == nil || model.instantMixLoading)
    }
}

// These preferences affect recommendations, never Jellyfin metadata or safety reviews.
struct MixContext: Equatable {
    let account: String
    let seedID: String
    let companion: URL
}
enum MixVote: Int, Codable { case down = -1, up = 1 }
struct RecommendationMix: Decodable {
    struct Entry: Decodable { let id: String; let score: Double }
    let seedId: String
    let items: [Entry]
    let feedback: [String: Int]
}
enum RecommendationError: LocalizedError {
    case response(String)
    var errorDescription: String? { if case let .response(message) = self { return message }; return nil }
}
extension JellyfinClient {
    func configuredMix(from item: MusicItem, enabled: Bool, companionAddress: String) async throws -> (songs: [MusicItem], context: MixContext?, feedback: [String: Int]) {
        guard enabled else { return (try await instantMix(from: item), nil, [:]) }
        guard !companionAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RecommendationError.response("Add your HTTPS AudioMuse companion address in Settings.")
        }
        let result = try await curatedMix(from: item, companion: Self.serverURL(companionAddress))
        return (result.songs, result.context, result.feedback)
    }
    func companionRequest(base: URL, path: String, value: Int? = nil) async throws -> Data {
        let base = try Self.serverURL(base.absoluteString)
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        request.setValue(session.server.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")), forHTTPHeaderField: "X-Jellyfin-Server")
        if let value {
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["value": value])
        }
        let (data, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw JellyfinError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw RecommendationError.response(message ?? "Recommendation service returned HTTP \(http.statusCode).")
        }
        return data
    }
    func curatedMix(from item: MusicItem, companion: URL) async throws -> (songs: [MusicItem], context: MixContext, feedback: [String: Int]) {
        if isCombinedLibrary {
            let seed: MusicItem
            if item.type == "MetadataArtist" && item.serverKey == nil {
                guard let first = try await tracks(in: item).first else { throw InstantMixError.empty }
                seed = first
            } else { seed = item }
            let source = try sourceClient(for: seed)
            let result = try await source.curatedMix(from: seed.remoteItem, companion: companion)
            return (result.songs.map { $0.scoped(to: source.session) }, result.context,
                Dictionary(uniqueKeysWithValues: result.feedback.map { (source.session.connectionID + ":" + $0.key, $0.value) }))
        }
        let seed: MusicItem
        if item.type != "Audio" {
            guard let first = try await tracks(in: item).first else { throw InstantMixError.empty }
            seed = first
        } else { seed = item }
        let result = try JSONDecoder().decode(RecommendationMix.self, from: await companionRequest(base: companion, path: "v1/mixes/\(seed.id)"))
        guard result.seedId == seed.id, result.items.count <= 30 else { throw JellyfinError.invalidResponse }
        var seen = Set<String>()
        let ids = result.items.map(\.id).filter { seen.insert($0).inserted }
        guard !ids.isEmpty else { throw InstantMixError.empty }
        let page = try JSONDecoder().decode(ItemPage.self, from: await data(for: request("Items", query: [
            .init(name: "UserId", value: session.userID), .init(name: "Ids", value: ids.joined(separator: ",")),
            .init(name: "Fields", value: "DateCreated,Tags"), .init(name: "EnableImages", value: "true")
        ])))
        let byID = Dictionary(page.items.filter { $0.type == "Audio" }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let songs = ids.compactMap { byID[$0] }
        guard !songs.isEmpty else { throw InstantMixError.empty }
        return (songs, MixContext(account: session.connectionID, seedID: result.seedId, companion: companion), result.feedback)
    }
}
struct MixFeedbackButtons: View {
    @EnvironmentObject private var player: MusicPlayer
    var body: some View {
        if let context = player.mixContext, let track = player.current {
            VStack(spacing: 6) {
                if track.id != context.seedID && track.id != context.account + ":" + context.seedID {
                    HStack(spacing: 24) {
                        voteButton(.down, track: track, title: "Poor fit for this mix", icon: "hand.thumbsdown")
                        voteButton(.up, track: track, title: "Good fit for this mix", icon: "hand.thumbsup")
                    }.buttonStyle(.bordered).disabled(player.mixFeedbackSaving)
                }
                if player.lastMixRatedTrack != nil {
                    Button("Undo last rating") { Task { await player.undoMixRating() } }
                        .font(.caption).disabled(player.mixFeedbackSaving)
                }
                Text("For this mix · tap again to clear").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private func voteButton(_ vote: MixVote, track: MusicItem, title: String, icon: String) -> some View {
        let selected = player.mixVote(for: track) == vote
        return Button { Task { await player.rateMixTrack(track, vote: selected ? nil : vote) } } label: {
            Image(systemName: icon + (selected ? ".fill" : "")).frame(width: 32, height: 28)
        }.accessibilityLabel(title).accessibilityValue(selected ? "Selected; tap to clear" : "Not selected")
    }
}
