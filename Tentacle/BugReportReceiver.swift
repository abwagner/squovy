import Foundation

struct SupportReport: Equatable {
    let description: String
    let appVersion: String
    let buildNumber: String
    let osVersion: String
    let screenshot: Data?
}

struct BugReportReceiver {
    let endpoint: URL
    private let transport: URLSession
    private static let supportTransport = URLSession(configuration: .ephemeral,
                                                     delegate: NoReportRedirects(), delegateQueue: nil)
    static let configured = (Bundle.main.object(forInfoDictionaryKey: "SquovyBugReportEndpoint") as? String)
        .flatMap { BugReportReceiver(address: $0) }

    init?(address: String, transport: URLSession? = nil) {
        guard let parts = URLComponents(string: address),
              parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let url = parts.url else { return nil }
        endpoint = url
        self.transport = transport ?? Self.supportTransport
    }

    struct Receipt: Decodable {
        let reportId: UUID
    }

    func send(_ report: SupportReport, id: UUID) async throws -> Receipt {
        var request = URLRequest(url: endpoint, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var body = [
            "reportId": id.uuidString.lowercased(),
            "description": report.description,
            "appVersion": report.appVersion,
            "buildNumber": report.buildNumber,
            "osVersion": report.osVersion
        ]
        if let screenshot = report.screenshot { body["screenshotBase64"] = screenshot.base64EncodedString() }
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...201).contains(http.statusCode),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              receipt.reportId == id else { throw URLError(.badServerResponse) }
        return receipt
    }
}

private final class NoReportRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
