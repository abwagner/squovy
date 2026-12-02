import Foundation
import Combine

/// Discovers missing audio; the existing background session owns actual file transfers.
@MainActor
final class AutomaticDownloadSync {
    private let downloads: DownloadStore
    private let connection: ConnectionStatus
    private var session: ServerSession?
    private var configuredClient: JellyfinClient?
    private var generation = UUID()
    private var foreground = false
    private var loop: Task<Void, Never>?
    private var connectionSubscription: AnyCancellable?
    private var running = false
    private struct Attempt { var next: Date; var failures: Int }
    private var attempts: [String: Attempt] = [:]
    var fetchTracks: (MusicItem, JellyfinClient) async throws -> [MusicItem] = { try await $1.tracks(in: $0) }

    init(downloads: DownloadStore, connection: ConnectionStatus) {
        self.downloads = downloads
        self.connection = connection
        connectionSubscription = connection.$isOffline.removeDuplicates().dropFirst().sink { [weak self] offline in
            // @Published emits before its stored value changes. Read it on the next actor turn.
            Task { @MainActor in
                guard let self, self.connection.isOffline == offline else { return }
                self.loop?.cancel(); self.loop = nil
                if !offline { self.attempts = [:]; self.startLoop() }
            }
        }
    }
    deinit { loop?.cancel() }
    func configure(session: ServerSession?, client: JellyfinClient? = nil) {
        generation = UUID()
        loop?.cancel(); loop = nil
        self.session = session
        configuredClient = client ?? session.map { JellyfinClient(session: $0) }
        attempts = [:]
        startLoop()
    }
    func setForeground(_ foreground: Bool) {
        if foreground && !self.foreground { attempts = [:] }
        self.foreground = foreground
        loop?.cancel(); loop = nil
        if foreground { startLoop() }
    }
    private func startLoop() {
        guard foreground, session != nil, !connection.isOffline, loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                // A cancelled pass can still be unwinding when foreground/network state changes.
                while self?.running == true {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
                guard !Task.isCancelled else { return }
                await self?.sync()
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
    }
    func sync(now: Date = Date(), force: Bool = false) async {
        guard !running else { return }
        running = true
        defer { running = false }
        guard !connection.isOffline, let session else { return }
        let version = generation
        guard var client = configuredClient else { return }
        client.requiresAllServers = true
        let selections = downloads.collections
        let keys = Set(selections.map { "phone:" + $0.id })
        attempts = attempts.filter { keys.contains($0.key) }
        guard force || keys.contains(where: { (attempts[$0]?.next ?? .distantPast) <= now }) else { return }
        // A maintenance pass must see new artist tags/releases, rather than a browsing cache.
        await MetadataMusicCache.shared.invalidate(for: session)
        var fetched: [String: [MusicItem]] = [:]
        func sourceForFetch(_ source: MusicItem) -> MusicItem {
            ["MusicArtist", "Person", "MetadataArtist"].contains(source.type ?? "")
                ? .metadataArtist(name: source.name, sample: source) : source
        }
        func tracks(_ source: MusicItem) async throws -> [MusicItem] {
            let lookup = sourceForFetch(source)
            let key = lookup.type == "MetadataArtist" ? "artist:" + artistKey(lookup.name) : lookup.id
            if let cached = fetched[key] { return cached }
            let result = lookup.type == "Audio" ? [lookup] : try await fetchTracks(lookup, client)
            fetched[key] = result
            return result
        }
        for saved in selections {
            guard version == generation, !Task.isCancelled, !connection.isOffline else { return }
            let key = "phone:" + saved.id
            guard force || (attempts[key]?.next ?? .distantPast) <= now else { continue }
            do {
                let items = try await tracks(downloads.syncSource(for: saved))
                guard version == generation, !Task.isCancelled, !connection.isOffline else { return }
                guard let current = downloads.collections.first(where: { $0.id == saved.id }),
                      current.trackIDs == saved.trackIDs, current.source == saved.source else { continue }
                let missing = items.contains { downloads.localURL(for: $0) == nil }
                downloads.refreshSavedCollection(saved, items: items, client: client)
                record(key, now: now, incomplete: missing)
            } catch {
                guard version == generation, !Task.isCancelled else { return }
                record(key, now: now, incomplete: true)
            }
        }
    }
    private func record(_ id: String, now: Date, incomplete: Bool) {
        let failures = incomplete ? min((attempts[id]?.failures ?? 0) + 1, 5) : 0
        let delay = incomplete ? min(900, 60 * pow(2, Double(failures - 1))) : 300
        attempts[id] = Attempt(next: now.addingTimeInterval(delay), failures: failures)
    }
}
