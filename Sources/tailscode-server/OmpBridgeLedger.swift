import Foundation

/// What omp-bridge kept about Oh My Pi's conversations. omp-bridge is the server that hosted
/// Oh My Pi before this bridge did: it listed a transcript under an id of its own once somebody
/// opened it, had a model name it, kept the person's marks for it and remembered the ones they
/// deleted, none of which Oh My Pi's transcripts say. Its files are read where it left them and
/// never written.
struct OmpBridgeLedger: Sendable, Equatable {
    struct Chat: Sendable, Equatable {
        /// The id omp-bridge listed the conversation under.
        var id: String
        /// Oh My Pi's own id for the session the conversation was last on.
        var session: String?
        /// The transcript the conversation was last read from.
        var file: String?
        /// The name it went by, empty when omp-bridge had none worth keeping.
        var title: String
        /// Whether a person chose that name.
        var titleChosen: Bool
        var updatedAt: Date
    }

    var chats: [Chat] = []
    /// What a person deleted there, as ids of Oh My Pi's sessions and of omp-bridge's own chats.
    var hidden: Set<String> = []
    /// The person's marks, by whichever id omp-bridge listed the conversation under.
    var marks: [String: SessionMarks] = [:]

    /// Where omp-bridge keeps its state for this user, wherever its own settings moved that.
    static func directory(home: String, environment: [String: String]) -> String {
        if let moved = environment["OMP_STATE_DIR"], !moved.isEmpty {
            return NSString(string: moved).expandingTildeInPath
        }
        return home + "/.omp-bridge"
    }

    /// When each of its files was last written: a reading is current for as long as this holds.
    static func stamp(directory: String) -> [Date?] {
        files(in: directory).map { url in
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
    }

    /// The ledger as it stands, or nil where omp-bridge left no list of chats that can be read.
    /// A chat or a mark written in a shape this cannot read is left out rather than costing the
    /// rest.
    static func read(directory: String) -> OmpBridgeLedger? {
        let files = files(in: directory)
        guard let listed = try? Data(contentsOf: files[0]),
            let records = try? JSONCoding.decoder.decode([Readable<Record>].self, from: listed)
        else { return nil }
        var ledger = OmpBridgeLedger()
        ledger.chats = records.compactMap(\.value).map { record in
            let title = (record.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return Chat(
                id: record.id, session: record.ompSessionID, file: record.ompSessionFile,
                title: isPlaceholder(title) ? "" : title, titleChosen: record.customTitle == true,
                updatedAt: record.updatedAt ?? .distantPast)
        }
        if let kept = try? Data(contentsOf: files[1]),
            let marks = try? JSONCoding.decoder.decode([String: Readable<SessionMarks>].self, from: kept)
        {
            ledger.marks = marks.compactMapValues(\.value)
        }
        if let deleted = try? Data(contentsOf: files[2]),
            let hidden = try? JSONDecoder().decode([String].self, from: deleted)
        {
            ledger.hidden = Set(hidden)
        }
        return ledger
    }

    private static func files(in directory: String) -> [URL] {
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        return ["sessions.json", "marks.json", "hidden.json"].map(folder.appendingPathComponent)
    }

    /// The names omp-bridge gave a chat nobody had said anything in yet.
    private static func isPlaceholder(_ title: String) -> Bool {
        title.isEmpty || title == "New chat" || title == "Session" || title.hasPrefix("New session")
    }

    private struct Record: Decodable {
        var id: String
        var title: String?
        var updatedAt: Date?
        var ompSessionID: String?
        var ompSessionFile: String?
        var customTitle: Bool?
    }

    private struct Readable<Value: Decodable>: Decodable {
        var value: Value?

        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }
}
