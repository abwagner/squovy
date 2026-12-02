import Foundation
import WatchConnectivity

/// Upgrade-only retirement of the former phone-side transfer spool. This never contacts a
/// companion with messages, sends files, changes pairing, or reads/deletes Watch credentials.
/// Native queue cancellation requires WCSession activation; remove this migration once support
/// for upgrading from companion builds is no longer required.
final class RetiredWatchCleanup: NSObject, WCSessionDelegate {
    static let shared = RetiredWatchCleanup()
    private let root: URL
    private var started = false
    init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("WatchSync")) {
        self.root = root
        super.init()
    }
    static func owns(_ file: URL, root: URL) -> Bool {
        file.standardizedFileURL.deletingLastPathComponent().path == root.appendingPathComponent("Outgoing").standardizedFileURL.path
    }
    func start() {
        guard !started, FileManager.default.fileExists(atPath: root.path) else { return }
        started = true
        guard WCSession.isSupported() else { try? FileManager.default.removeItem(at: root); return }
        let session = WCSession.default
        session.delegate = self
        if session.activationState == .activated { retire(session) }
        else { session.activate() }
    }
    private func retire(_ session: WCSession) {
        for transfer in session.outstandingFileTransfers where Self.owns(transfer.file.fileURL, root: root) {
            transfer.cancel()
        }
        try? FileManager.default.removeItem(at: root)
        session.delegate = nil
    }
    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        guard activationState == .activated else { return } // Keep the spool for retry next launch.
        retire(session)
    }
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) {} // Never restart the retired connection.
}
