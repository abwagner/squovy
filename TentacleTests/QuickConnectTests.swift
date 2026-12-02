import XCTest
@testable import Tentacle

final class QuickConnectTests: XCTestCase {
    private var transport: URLSession!
    private var client: JellyfinClient!
    private let challenge = QuickConnectChallenge(secret: "private-secret", code: "123456", authenticated: false)

    override func setUp() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockProtocol.self]
        transport = URLSession(configuration: configuration)
        client = .quickConnectClient(server: URL(string: "https://music.example.com/jellyfin/")!, deviceID: "device", transport: transport)
    }
    override func tearDown() {
        transport.invalidateAndCancel()
        MockProtocol.handler = nil
    }

    func testInitiateChecksEnabledAndPreservesServerPathAndDeviceIdentity() async throws {
        var methods: [String] = []
        MockProtocol.handler = { request in
            methods.append(request.httpMethod!)
            XCTAssertNil(request.url?.query)
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")!.contains("DeviceId=\"device\""))
            XCTAssertFalse(request.value(forHTTPHeaderField: "Authorization")!.contains("Token="))
            if request.url!.path == "/jellyfin/QuickConnect/Enabled" { return (200, Data("true".utf8)) }
            XCTAssertEqual(request.url!.path, "/jellyfin/QuickConnect/Initiate")
            return (200, Data(#"{"Secret":"private-secret","Code":"123456","Authenticated":false}"#.utf8))
        }
        let result = try await client.initiateQuickConnect()
        XCTAssertEqual(result.code, "123456")
        XCTAssertEqual(methods, ["GET", "POST"])
    }

    func testDisabledServerDoesNotInitiate() async throws {
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url!.lastPathComponent, "Enabled")
            return (200, Data("false".utf8))
        }
        do { _ = try await client.initiateQuickConnect(); XCTFail("Expected disabled") }
        catch QuickConnectError.disabled { }
    }

    func testPendingThenAuthorizedExchangesSecretInJSONAndUsesReturnedAccount() async throws {
        var polls = 0
        MockProtocol.handler = { request in
            if request.url!.lastPathComponent == "Connect" {
                polls += 1
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems?.first?.value, "private-secret")
                return (200, Data("{\"Secret\":\"private-secret\",\"Code\":\"123456\",\"Authenticated\":\(polls > 1)}".utf8))
            }
            XCTAssertEqual(request.url!.path, "/jellyfin/Users/AuthenticateWithQuickConnect")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(request.url!.query)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            // URLSession supplies streamed request bodies to custom URLProtocol handlers.
            let stream = request.httpBodyStream!
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 1024)
            let count = stream.read(&bytes, maxLength: bytes.count)
            let body = try JSONSerialization.jsonObject(with: Data(bytes.prefix(count))) as! [String: String]
            XCTAssertEqual(body, ["Secret": "private-secret"])
            return (200, Data(#"{"AccessToken":"new-token","User":{"Id":"approved-user","Name":"Approved"}}"#.utf8))
        }
        let session = try await client.waitForQuickConnect(challenge, pollInterval: .zero)
        XCTAssertEqual(polls, 2)
        XCTAssertEqual(session.userID, "approved-user")
        XCTAssertEqual(session.username, "Approved")
        XCTAssertEqual(session.token, "new-token")
        XCTAssertEqual(session.server, client.session.server)
        XCTAssertEqual(session.deviceID, "device")
    }

    func testExpiredCodeDoesNotExchangeCredentials() async throws {
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url!.lastPathComponent, "Connect")
            return (404, Data())
        }
        do { _ = try await client.waitForQuickConnect(challenge); XCTFail("Expected expiry") }
        catch QuickConnectError.expired { }
    }

    func testLocalDeadlineStopsPolling() async throws {
        MockProtocol.handler = { _ in XCTFail("Expired flow must not poll"); return (200, Data()) }
        do { _ = try await client.waitForQuickConnect(challenge, timeout: .zero); XCTFail("Expected expiry") }
        catch QuickConnectError.expired { }
    }

    func testCancellationWhileWaitingDoesNotExchangeOrPollAgain() async throws {
        let polled = expectation(description: "Pending poll")
        MockProtocol.handler = { request in
            XCTAssertEqual(request.url!.lastPathComponent, "Connect")
            polled.fulfill()
            return (200, Data(#"{"Secret":"private-secret","Code":"123456","Authenticated":false}"#.utf8))
        }
        let client = self.client!
        let challenge = self.challenge
        let task = Task { try await client.waitForQuickConnect(challenge, pollInterval: .seconds(60)) }
        await fulfillment(of: [polled], timeout: 2)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError { }
        catch let error as URLError where error.code == .cancelled { }
    }

    func testUnavailableEndpointIsReportedAsUnavailableNotExpired() async throws {
        MockProtocol.handler = { _ in (404, Data()) }
        do { _ = try await client.initiateQuickConnect(); XCTFail("Expected disabled") }
        catch QuickConnectError.disabled { }
    }
}
