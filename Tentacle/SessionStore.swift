import Foundation
import Security
import SwiftUI
import AppIntents

struct SessionVault {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "tech.swagner.tentacle",
         kSecAttrAccount as String: "server-session"]
    }
    static func readAll() -> [ServerSession] {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return [] }
        return decode(data)
    }
    static func decode(_ data: Data) -> [ServerSession] {
        if let sessions = try? JSONDecoder().decode([ServerSession].self, from: data) { return sessions }
        return (try? JSONDecoder().decode(ServerSession.self, from: data)).map { [$0] } ?? []
    }
    static func read() -> ServerSession? { readAll().first }
    static func save(_ session: ServerSession) throws { try saveAll([session]) }
    static func saveAll(_ sessions: [ServerSession]) throws {
        guard !sessions.isEmpty else { try delete(); return }
        let data = try JSONEncoder().encode(sessions)
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw VaultError.failed }
    }
    static func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw VaultError.failed }
    }
    enum VaultError: LocalizedError {
        case failed
        var errorDescription: String? { "The saved session could not be updated in Keychain. Try again after unlocking your phone." }
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    @Published private(set) var session: ServerSession?
    @Published private(set) var servers: [ServerSession] = []
    @Published var error: String?
    @Published var shortcutPlaybackRequest: UUID?
    @Published private(set) var instantMixLoading = false
    private var instantMixTask: Task<Void, Never>?
    private var instantMixGeneration = UUID()
    let player = MusicPlayer()
    let connection = ConnectionStatus()
    let downloads = DownloadStore()
    lazy var offlineSync = AutomaticDownloadSync(downloads: downloads, connection: connection)
    var client: JellyfinClient? {
        guard let session else { return nil }
        var client = JellyfinClient(session: session)
        client.librarySessions = servers
        client.offlineItems = { [weak self] key, section, search, sort in
            await MainActor.run {
                guard let self, self.session == session else { return [] }
                return self.downloads.offlineLibraryItems(serverKey: key, section: section, search: search, sort: sort)
            }
        }
        client.offlineSongs = { [weak self] key in
            await MainActor.run {
                guard let self, self.session == session else { return [] }
                return self.downloads.savedTracks.filter { $0.serverKey == key && self.downloads.localURL(for: $0) != nil }
            }
        }
        client.serverResult = { [weak self] key, reachable in
            Task { @MainActor in
                guard let self, self.session == session else { return }
                self.connection.report(server: key, reachable: reachable)
            }
        }
        return client
    }
    func serverLabel(for item: MusicItem) -> String {
        guard servers.count > 1, let key = item.serverKey,
              let server = servers.first(where: { $0.connectionID == key }) else { return "" }
        return server.server.host ?? server.server.absoluteString
    }
    let deviceID: String

    init() {
        let key = "tentacle-device-id"
        deviceID = UserDefaults.standard.string(forKey: key) ?? UUID().uuidString
        UserDefaults.standard.set(deviceID, forKey: key)
        servers = SessionVault.readAll()
        session = ServerSession.libraryContext(servers)
        connection.configure(sessions: servers)
        player.client = client
        downloads.configure(session: session, clientOverride: client, legacySources: servers)
        player.downloads = downloads
        player.connection = connection
        offlineSync.configure(session: session, client: client)
    }
    func signIn(server: String, username: String, password: String) async throws {
        let previous = self.session
        let url = try JellyfinClient.serverURL(server)
        let session = try await JellyfinClient.login(server: url, username: username, password: password, deviceID: deviceID)
        try Task.checkCancellation()
        guard self.session == previous else { throw CancellationError() }
        try completeSignIn(session)
    }
    func completeSignIn(_ session: ServerSession) throws {
        _ = try JellyfinClient.serverURL(session.server.absoluteString)
        // A server can have one connected account; replacing its login must not expose old account files.
        let others = servers.filter { $0.server.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) != session.server.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        let updated = others + [session]
        try SessionVault.saveAll(updated)
        applyServers(updated)
    }
    func disconnect(_ server: ServerSession) {
        let updated = servers.filter { $0.connectionID != server.connectionID }
        do { try SessionVault.saveAll(updated); applyServers(updated) }
        catch { self.error = error.localizedDescription }
    }
    private func applyServers(_ updated: [ServerSession]) {
        instantMixTask?.cancel()
        instantMixGeneration = UUID()
        instantMixLoading = false
        player.stop()
        player.error = nil
        shortcutPlaybackRequest = nil
        servers = updated
        session = ServerSession.libraryContext(updated)
        connection.configure(sessions: updated)
        player.client = client
        downloads.configure(session: session, clientOverride: client, legacySources: updated)
        offlineSync.configure(session: session, client: client)
        Task { await CombinedLibraryCache.shared.invalidate() }
        TentacleShortcuts.updateAppShortcutParameters()
    }
    func startInstantMix(from item: MusicItem, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard let client, !connection.isOffline else { error = InstantMixError.offline.localizedDescription; return }
        instantMixTask?.cancel()
        let generation = UUID()
        instantMixGeneration = generation
        let revision = player.queueRevision
        instantMixLoading = true
        instantMixTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.instantMixGeneration == generation { self.instantMixLoading = false } }
            do {
                let configured = UserDefaults.standard.string(forKey: "recommendation-companion-url")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let result = try await client.configuredMix(from: item,
                    enabled: UserDefaults.standard.bool(forKey: "recommendation-companion-enabled"), companionAddress: configured)
                try Task.checkCancellation()
                guard self.session == client.session, self.instantMixGeneration == generation,
                      self.player.queueRevision == revision else { return }
                self.player.play(result.songs, mixContext: result.context, mixFeedback: result.feedback)
                completion?(true)
            } catch {
                guard !Task.isCancelled, self.session == client.session,
                      self.instantMixGeneration == generation, self.player.queueRevision == revision else { return }
                self.error = error.localizedDescription
                completion?(false)
            }
        }
    }
    func recommendationsPreferenceChanged() {
        instantMixTask?.cancel()
        instantMixGeneration = UUID()
        instantMixLoading = false
        player.clearMixContext()
    }
    func signOut() {
        do { try SessionVault.delete(); applyServers([]) }
        catch { self.error = error.localizedDescription }
    }
}
