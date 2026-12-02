import XCTest
import SwiftUI
import StoreKit
@testable import Tentacle

@MainActor
final class BugReportTests: XCTestCase {
    func testOnlyAppleSandboxDistributionDefaultsToTestFlightFeedback() {
        XCTAssertTrue(FeedbackDistribution.usesAppleFeedback(environment: .sandbox, locallySigned: false, simulator: false))
        XCTAssertFalse(FeedbackDistribution.usesAppleFeedback(environment: .production, locallySigned: false, simulator: false))
        XCTAssertFalse(FeedbackDistribution.usesAppleFeedback(environment: .xcode, locallySigned: false, simulator: false))
        XCTAssertFalse(FeedbackDistribution.usesAppleFeedback(environment: .sandbox, locallySigned: true, simulator: false))
        XCTAssertFalse(FeedbackDistribution.usesAppleFeedback(environment: .sandbox, locallySigned: false, simulator: true))
        XCTAssertFalse(FeedbackDistribution.usesAppleFeedback(environment: nil, locallySigned: false, simulator: false))
    }
    func testReportContainsOnlyUserDescriptionAndVersionInformation() {
        XCTAssertEqual(BugReport.body(description: "Next does not advance", version: "1.0", build: "12", system: "27.2"),
                       "What happened:\nNext does not advance\n\nSquovy 1.0 (12)\niOS 27.2")
        XCTAssertEqual(BugReport.recipient, "support@tentacleplayer.app")
    }
    func testBugReportReceiverRequiresCredentialFreeHTTPS() {
        for address in ["", "http://support.example.com", "https://user:pass@support.example.com",
                        "https://support.example.com?token=secret", "https://support.example.com#report"] {
            XCTAssertNil(BugReportReceiver(address: address))
        }
        XCTAssertNotNil(BugReportReceiver(address: "https://support.example.com/api/bug-reports"))
    }

    func testBugReportReceiverSendsOnlyPreviewedDataAndRequiresMatchingReceipt() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.invalidateAndCancel(); MockProtocol.handler = nil }
        let receiver = try XCTUnwrap(BugReportReceiver(address: "https://support.example.com/api/bug-reports",
                                                       transport: transport))
        let id = UUID()
        let report = SupportReport(description: "Next does not advance", appVersion: "1.0", buildNumber: "12",
                                   osVersion: "26.5", screenshot: nil)
        MockProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let body: Data
            if let data = request.httpBody { body = data }
            else {
                let stream = try XCTUnwrap(request.httpBodyStream)
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 1024)
                while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                    data.append(contentsOf: buffer.prefix(count))
                }
                body = data
            }
            let fields = try JSONDecoder().decode([String: String].self, from: body)
            XCTAssertEqual(fields, ["reportId": id.uuidString.lowercased(), "description": report.description,
                                    "appVersion": "1.0", "buildNumber": "12", "osVersion": "26.5"])
            return (201, try JSONEncoder().encode(["reportId": id.uuidString.lowercased()]))
        }
        let receipt = try await receiver.send(report, id: id)
        XCTAssertEqual(receipt.reportId, id)
        MockProtocol.handler = { _ in (200, try JSONEncoder().encode(["reportId": UUID().uuidString])) }
        do {
            _ = try await receiver.send(report, id: id)
            XCTFail("Unrelated receipt was accepted")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        }
    }

    func testScreenshotUsesOnlyTheProvidedAppWindowAndHandlesMissingWindow() throws {
        XCTAssertNil(BugReportPresenter.capture(window: nil))
        let controller = UIViewController()
        controller.view.backgroundColor = .systemBlue
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let screenshot = try XCTUnwrap(BugReportPresenter.capture(window: window))
        XCTAssertEqual(screenshot.size, window.bounds.size)
        XCTAssertNotNil(screenshot.pngData())
    }
    func testShakePresentsOneReviewScreenWithoutSendingAnything() async throws {
        let controller = UIHostingController(rootView: Text("Library"))
        let responder = ShakeReportResponder()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { controller.dismiss(animated: false); window.isHidden = true }
        controller.loadViewIfNeeded()
        controller.view.addSubview(responder)
        responder.motionEnded(.motionShake, with: nil)
        for _ in 0..<10 {
            if controller.presentedViewController != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let report = try XCTUnwrap(controller.presentedViewController as? BugReportHostingController)
        responder.motionEnded(.motionShake, with: nil)
        XCTAssertTrue(controller.presentedViewController === report)
        XCTAssertNil(report.presentedViewController)
    }
}
