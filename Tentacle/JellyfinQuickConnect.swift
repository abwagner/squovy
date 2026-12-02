import Foundation

struct QuickConnectChallenge: Decodable {
    let secret: String
    let code: String
    let authenticated: Bool
    enum CodingKeys: String, CodingKey {
        case secret = "Secret", code = "Code", authenticated = "Authenticated"
    }
}

enum QuickConnectError: LocalizedError {
    case disabled, expired
    var errorDescription: String? {
        switch self {
        case .disabled: "Quick Connect is unavailable on this server. Enable it in Jellyfin’s dashboard or sign in with your password."
        case .expired: "This Quick Connect code has expired. Request a new code and try again."
        }
    }
}

extension JellyfinClient {
    /// Use an unauthenticated client; an existing account token must never authorize this flow.
    static func quickConnectClient(server: URL, deviceID: String, transport: URLSession = Self.transport) -> Self {
        Self(session: ServerSession(server: server, token: "", userID: "", username: "", deviceID: deviceID), transport: transport)
    }

    func initiateQuickConnect() async throws -> QuickConnectChallenge {
        let enabled = try JSONDecoder().decode(Bool.self, from: await quickConnectData(request("QuickConnect/Enabled")))
        guard enabled else { throw QuickConnectError.disabled }
        var request = request("QuickConnect/Initiate")
        request.httpMethod = "POST"
        let challenge = try JSONDecoder().decode(QuickConnectChallenge.self, from: await quickConnectData(request))
        guard !challenge.secret.isEmpty, !challenge.code.isEmpty else { throw JellyfinError.invalidResponse }
        return challenge
    }

    func waitForQuickConnect(_ challenge: QuickConnectChallenge, timeout: Duration = .seconds(600),
                             pollInterval: Duration = .seconds(3)) async throws -> ServerSession {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            try Task.checkCancellation()
            let request = request("QuickConnect/Connect", query: [.init(name: "secret", value: challenge.secret)])
            let state = try JSONDecoder().decode(QuickConnectChallenge.self, from: await quickConnectData(request, expires: true))
            try Task.checkCancellation()
            if state.authenticated {
                var login = self.request("Users/AuthenticateWithQuickConnect")
                login.httpMethod = "POST"
                login.setValue("application/json", forHTTPHeaderField: "Content-Type")
                login.httpBody = try JSONSerialization.data(withJSONObject: ["Secret": challenge.secret])
                let result = try JSONDecoder().decode(LoginResponse.self, from: await quickConnectData(login, expires: true))
                try Task.checkCancellation()
                guard !result.accessToken.isEmpty, !result.user.id.isEmpty else { throw JellyfinError.invalidResponse }
                return ServerSession(server: session.server, token: result.accessToken, userID: result.user.id,
                                     username: result.user.name, deviceID: session.deviceID)
            }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: pollInterval)))
        }
        throw QuickConnectError.expired
    }

    private func quickConnectData(_ original: URLRequest, expires: Bool = false) async throws -> Data {
        var request = original
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do { return try await data(for: request) }
        catch JellyfinError.http(404) { throw expires ? QuickConnectError.expired : QuickConnectError.disabled }
        catch JellyfinError.unauthorized { throw QuickConnectError.disabled }
    }
}
