import Foundation
import Observation

/// The last notes sent to the real Dot and what came back, for the app's home screen. A small
/// JSON file in Application Support on this phone; nothing here is ever sent anywhere.
/// Never logged: the log gets counts only.
@MainActor @Observable
final class DotHistory {
    struct Note: Codable, Identifiable, Equatable, Sendable {
        let id: String
        var date = Date()
        /// What I said, as transcribed.
        var transcript = ""
        /// Choices I tapped after Dot asked, in order.
        var choices = [String]()
        /// Dot's first line as the card showed it, and the rest of the reply (Markdown).
        var headline = ""
        var more = ""
        var input = false
        var linkLabel = ""
        var linkURL = ""
        /// Dot's message, to open the ChatGPT app at it.
        var answerID = ""
        var answered: Date?
        /// "stop→sent 1.2 s · stop→answer 9.8 s · …"
        var timing = ""
        var failure = ""
    }

    static let shared = DotHistory()
    static let limit = 20
    private(set) var notes: [Note]

    private static let url: URL = {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("dot-history.json")
    }()

    private init() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        notes = (try? Data(contentsOf: Self.url)).flatMap { try? decoder.decode([Note].self, from: $0) } ?? []
    }

    /// Changes the entry of this note (newest first), making it if it is new.
    func update(_ noteID: String, _ change: (inout Note) -> Void) {
        var note = notes.first { $0.id == noteID } ?? Note(id: noteID)
        let before = note
        change(&note)
        guard note != before || !notes.contains(where: { $0.id == noteID }) else { return }
        notes.removeAll { $0.id == noteID }
        notes.append(note)
        notes.sort { $0.date > $1.date }
        notes = Array(notes.prefix(Self.limit))
        save()
    }

    func clear() {
        notes = []
        save()
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            // Written while the phone may be locked, like the log.
            try encoder.encode(notes).write(to: Self.url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            DotLog.line("history.saveFailed", "notes=\(notes.count) error=\((error as NSError).code)")
        }
    }

    /// Dot's reply without its status word and first line, which the headline already shows.
    static func more(_ full: String) -> String {
        let body = DotNotice.status(full)?.rest ?? full
        guard let end = body.firstIndex(where: \.isNewline) else { return "" }
        return body[end...].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
