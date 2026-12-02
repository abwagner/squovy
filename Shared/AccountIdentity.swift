import Foundation
import CryptoKit

/// Stable account namespace shared by offline files and playlist preferences.
/// Keep normalization unchanged so existing downloads and preferences remain accessible.
enum AccountIdentity {
    static func id(_ session: ServerSession) -> String {
        digest(session.server.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "|" + session.userID.lowercased())
    }
    static func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
}
