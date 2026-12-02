import SwiftUI
import MessageUI
import StoreKit

struct BugReport {
    @MainActor static var visibleReports: Set<UUID> = []
    static let recipient = "support@tentacleplayer.app"
    static let subject = "Squovy bug report"
    static func body(description: String, version: String, build: String, system: String) -> String {
        "What happened:\n\(description)\n\nSquovy \(version) (\(build))\niOS \(system)"
    }
}

struct BugReportView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var presentationID = UUID()
    @State private var description = ""
    @State private var isTestFlight = false
    @State private var emailFallback = false
    @State private var composing = false
    @State private var sharing = false
    @State private var screenshot: UIImage?
    @State private var includeScreenshot = false
    @State private var screenshotJPEG: Data?
    @State private var showBetaFeedback = false
    @State private var sending = false
    @State private var sendError: String?
    @State private var pendingReport: (id: UUID, report: SupportReport)?
    @State private var receipt: BugReportReceiver.Receipt?
    private let receiver = BugReportReceiver.configured
    private var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown" }
    private var buildNumber: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown" }
    private var cleanDescription: String { description.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var attachedScreenshot: UIImage? { receiver == nil || includeScreenshot ? screenshot : nil }
    init(screenshot: UIImage? = nil) { _screenshot = State(initialValue: screenshot) }
    private var report: String {
        BugReport.body(description: description,
                       version: appVersion, build: buildNumber,
                       system: UIDevice.current.systemVersion)
    }
    var body: some View {
        NavigationStack {
            Form {
                if let receipt {
                    Section("Report sent") {
                        Text("Keep this reference if you contact support about your report.")
                        Text(receipt.reportId.uuidString.lowercased()).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                } else if isTestFlight && (showBetaFeedback || (receiver == nil && !emailFallback)) {
                    Section {
                        Text("Send feedback through TestFlight").font(.headline)
                        Text("Return to the screen with the problem, take an iPhone screenshot, and choose Share Beta Feedback from the screenshot options.")
                        Text("You can also open TestFlight, select Squovy, and choose Send Beta Feedback.")
                        Button("Return to Squovy") { dismiss() }
                        Button(receiver == nil ? "Use email instead" : "Back to report") {
                            emailFallback = true
                            showBetaFeedback = false
                        }
                    } header: { Text("Beta feedback") } footer: {
                        Text("Apple sends your feedback and selected screenshots to the developer through App Store Connect. TestFlight may also share your name, email address, and diagnostic information under Apple’s privacy terms.")
                    }
                } else {
                    Section {
                        TextEditor(text: $description).frame(minHeight: 150)
                            .accessibilityLabel("Bug description")
                    } header: { Text("What went wrong?") } footer: {
                        Text("Include what you expected and how to reproduce it. Please leave out passwords and other private information.")
                    }
                    Section {
                        Text(report).font(.footnote).textSelection(.enabled)
                        Text(receiver == nil ? "To: \(BugReport.recipient)" : "To: Squovy support").font(.footnote)
                    } header: { Text("Report preview") } footer: {
                        Text(receiver == nil
                             ? "The screenshot below is included unless you remove it. Nothing is sent until you send or share the report."
                             : "Reports are stored in Squovy’s private support tracker. Attach the screenshot below if you want to include it.")
                    }
                    if let screenshot {
                        Section {
                            if receiver != nil { Toggle("Include screenshot", isOn: $includeScreenshot) }
                            Image(uiImage: screenshot).resizable().scaledToFit()
                                .frame(maxHeight: 300).frame(maxWidth: .infinity)
                                .overlay(alignment: .topTrailing) {
                                    Button {
                                        self.screenshot = nil
                                        includeScreenshot = false
                                    } label: {
                                        Image(systemName: "xmark.circle.fill").font(.title2)
                                            .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.8))
                                            .frame(width: 44, height: 44)
                                    }.buttonStyle(.plain).accessibilityLabel("Remove screenshot")
                                }
                        } header: { Text("Screenshot") } footer: {
                            Text("Check the screenshot for private information before including it.")
                        }
                    }
                    Section {
                        if let receiver {
                            Button(sending ? "Sending…" : "Send report") { Task { await send(using: receiver) } }
                                .disabled(cleanDescription.isEmpty || cleanDescription.unicodeScalars.count > 4_000)
                            if cleanDescription.unicodeScalars.count > 4_000 {
                                Text("Use 4,000 characters or fewer.").font(.footnote)
                            }
                            if let sendError { Text(sendError).font(.footnote).foregroundStyle(.red) }
                        }
                        Button(MFMailComposeViewController.canSendMail() ? "Email report" : "Share report") {
                            if MFMailComposeViewController.canSendMail() { composing = true }
                            else { sharing = true }
                        }.disabled(cleanDescription.isEmpty)
                        if isTestFlight && receiver != nil {
                            Button("Send through TestFlight") { showBetaFeedback = true }
                        }
                    } footer: {
                        Text(MFMailComposeViewController.canSendMail()
                             ? "Review the email before sending it to support."
                             : "Choose your email app and send the report to \(BugReport.recipient).")
                    }
                }
            }
                .disabled(sending)
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle("Report a bug").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(receipt == nil ? "Cancel" : "Done") { dismiss() }.disabled(sending)
                    }
                }
                .sheet(isPresented: $composing) { BugReportMail(body: report, screenshot: attachedScreenshot) }
                .sheet(isPresented: $sharing) {
                    BugReportShare(body: "To: " + BugReport.recipient + "\n\n" + report, screenshot: attachedScreenshot)
                }
        }.interactiveDismissDisabled(sending).tint(.mint).preferredColorScheme(.dark)
            .task { isTestFlight = await FeedbackDistribution.isTestFlight() }
            .onAppear { BugReport.visibleReports.insert(presentationID) }
            .onDisappear { BugReport.visibleReports.remove(presentationID) }
    }
    private func send(using receiver: BugReportReceiver) async {
        guard !sending else { return }
        sendError = nil
        var attachment: Data?
        if let screenshot = attachedScreenshot {
            guard let jpeg = screenshotJPEG ?? reportJPEG(screenshot), jpeg.count <= 1_000_000 else {
                sendError = "The screenshot couldn’t be attached. Turn off Include screenshot to send the report."
                return
            }
            screenshotJPEG = jpeg
            attachment = jpeg
        }
        let payload = SupportReport(description: cleanDescription, appVersion: appVersion, buildNumber: buildNumber,
                                    osVersion: UIDevice.current.systemVersion, screenshot: attachment)
        let id: UUID
        if let pendingReport, pendingReport.report == payload { id = pendingReport.id }
        else { id = UUID() }
        pendingReport = (id, payload)
        sending = true
        defer { sending = false }
        do {
            receipt = try await receiver.send(payload, id: id)
            pendingReport = nil
            screenshot = nil
            screenshotJPEG = nil
        } catch {
            sendError = "Squovy couldn’t confirm delivery. Try again or send the report by email."
        }
    }

    private func reportJPEG(_ image: UIImage) -> Data? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let scale = min(1, 1280 / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }.jpegData(compressionQuality: 0.72)
    }
}

private struct BugReportMail: UIViewControllerRepresentable {
    let body: String
    let screenshot: UIImage?
    @Environment(\.dismiss) private var dismiss
    func makeCoordinator() -> Coordinator { Coordinator { dismiss() } }
    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let controller = MFMailComposeViewController()
        controller.setToRecipients([BugReport.recipient])
        controller.setSubject(BugReport.subject)
        controller.setMessageBody(body, isHTML: false)
        if let data = screenshot?.pngData() {
            controller.addAttachmentData(data, mimeType: "image/png", fileName: "tentacle-screenshot.png")
        }
        controller.mailComposeDelegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: MFMailComposeViewController, context: Context) { }
    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let dismiss: () -> Void
        init(dismiss: @escaping () -> Void) { self.dismiss = dismiss }
        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) { dismiss() }
    }
}

private struct BugReportShare: UIViewControllerRepresentable {
    let body: String
    let screenshot: UIImage?
    func makeUIViewController(context: Context) -> UIActivityViewController {
        var items: [Any] = [body]
        if let screenshot { items.append(screenshot) }
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.setValue(BugReport.subject, forKey: "subject")
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) { }
}

final class BugReportHostingController: UIHostingController<BugReportView> { }

@MainActor
enum BugReportPresenter {
    static func presentFromPhone() {
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive && $0.session.role == .windowApplication }
            .flatMap(\.windows).first { $0.isKeyWindow }
        present(from: window?.rootViewController)
    }
    static func capture(window: UIWindow?) -> UIImage? {
        guard let window, !window.bounds.isEmpty else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = window.screen.scale
        return UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
    }
    static func present(from root: UIViewController?) {
        guard BugReport.visibleReports.isEmpty, var presenter = root else { return }
        while let presented = presenter.presentedViewController {
            if presented is BugReportHostingController || presented is MFMailComposeViewController { return }
            presenter = presented
        }
        guard !presenter.isBeingDismissed, !presenter.isBeingPresented else { return }
        // Capture this app's window before presenting the report; keep the image only in memory.
        let screenshot = capture(window: presenter.view.window)
        presenter.present(BugReportHostingController(rootView: BugReportView(screenshot: screenshot)), animated: true)
    }
}

struct ShakeReportDetector: UIViewRepresentable {
    func makeUIView(context: Context) -> ShakeReportResponder { ShakeReportResponder() }
    func updateUIView(_ view: ShakeReportResponder, context: Context) { }
}

final class ShakeReportResponder: UIView {
    override var canBecomeFirstResponder: Bool { true }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
    }
    override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        guard motion == .motionShake else { super.motionEnded(motion, with: event); return }
        BugReportPresenter.present(from: window?.rootViewController)
    }
}

/// StoreKit identifies Apple’s sandbox distribution; local and simulator builds keep email reporting.
enum FeedbackDistribution {
    static func usesAppleFeedback(environment: AppStore.Environment?, locallySigned: Bool, simulator: Bool) -> Bool {
        environment == .sandbox && !locallySigned && !simulator
    }
    static func isTestFlight() async -> Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        guard Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") == nil else { return false }
        do {
            guard case .verified(let transaction) = try await AppTransaction.shared else { return false }
            return usesAppleFeedback(environment: transaction.environment, locallySigned: false, simulator: false)
        } catch { return false }
        #endif
    }
}
