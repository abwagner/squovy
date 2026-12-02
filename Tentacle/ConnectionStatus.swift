import Foundation
import Combine
import Network

@MainActor
final class ConnectionStatus: ObservableObject {
    @Published var isOffline: Bool
    @Published private(set) var refreshID = UUID()
    @Published private(set) var unavailableServers: Set<String> = []
    private var networkOffline: Bool
    private var servers: Set<String> = []
    private let monitor: NWPathMonitor?
    init(monitoring: Bool = true, initiallyOffline: Bool = false) {
        isOffline = initiallyOffline
        networkOffline = initiallyOffline
        monitor = monitoring ? NWPathMonitor() : nil
        monitor?.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied
            DispatchQueue.main.async {
                guard let self else { return }
                self.networkOffline = offline
                if !offline { self.unavailableServers = [] }
                self.update()
            }
        }
        monitor?.start(queue: DispatchQueue(label: "Tentacle connectivity"))
    }
    func configure(sessions: [ServerSession]) {
        servers = Set(sessions.map(\.connectionID))
        unavailableServers = []
        update()
    }
    func report(server: String, reachable: Bool) {
        guard servers.contains(server) else { return }
        var next = unavailableServers
        if reachable { next.remove(server) } else { next.insert(server) }
        if next != unavailableServers { unavailableServers = next }
        update()
    }
    func retry() { unavailableServers = []; update(); refreshID = UUID() }
    private func update() {
        let offline = networkOffline || (!servers.isEmpty && unavailableServers.isSuperset(of: servers))
        if offline != isOffline { isOffline = offline }
    }
    func canStream(_ item: MusicItem) -> Bool {
        guard !isOffline else { return false }
        if let origins = item.originKeys, !origins.isEmpty { return origins.contains { !unavailableServers.contains($0) } }
        return !(item.serverKey.map { unavailableServers.contains($0) } ?? false)
    }
    deinit { monitor?.cancel() }
}
