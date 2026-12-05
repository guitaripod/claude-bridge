import Foundation

/// Oh My Pi's conversations, read from the transcripts it writes under its sessions directory
/// (``OmpTranscript``). Nothing is started and nothing of Oh My Pi's is written: a listing is
/// one `lstat` a file, and a file is opened again only when its date has moved.
///
/// On a machine where omp-bridge hosted Oh My Pi, what that server knew and the transcripts do
/// not say is taken over (``OmpTakeover``): the names it gave, the conversations deleted there
/// and the person's marks.
actor OmpLibrary: AgentLibrary {
    /// Where omp-bridge left its state, and where this bridge keeps what it took over from it.
    struct Predecessor: Sendable, Equatable {
        var directory: String
        var kept: URL
    }

    private struct Shelved {
        var modified: Date
        var opening: OmpTranscript.Opening
        var lastSaid: Date?
    }

    private let root: String
    private var shelf: [String: Shelved] = [:]
    private var paths: [String: String] = [:]
    /// The session each conversation goes on in, by the conversation's id, where that is not
    /// the session the conversation began as.
    private var movedTo: [String: String] = [:]
    /// What each conversation ran on when it was last read whole. A listing reads only the top
    /// of a transcript, which says what the conversation began on; a whole reading knows where
    /// it ended up.
    private var readSettings: [String: AgentSetting] = [:]
    private let predecessor: Predecessor?
    private var takeover: OmpTakeover
    private var inherited = AgentInheritance()
    private var ledgerStamp: [Date?]?

    init(root: String, predecessor: Predecessor? = nil) {
        self.root = root
        self.predecessor = predecessor
        takeover = predecessor.map { OmpTakeover.load(from: $0.kept) } ?? OmpTakeover()
        inherited.formerIDs = takeover.formerIDs
    }

    /// Where Oh My Pi keeps its sessions for this user, wherever its own settings moved that.
    static func sessionsDirectory(home: String, environment: [String: String]) -> String {
        if let moved = environment["PI_CODING_AGENT_DIR"], !moved.isEmpty { return moved + "/sessions" }
        let configured = environment["PI_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? ".omp"
        return "\(home)/\(configured)/agent/sessions"
    }

    func page(after cursor: String?) async throws -> AgentSessionPage {
        let files = FileManager.default
        var copies: [String: Copy] = [:]
        var seen: Set<String> = []
        for project in (try? files.contentsOfDirectory(atPath: root)) ?? [] {
            let directory = root + "/" + project
            for name in (try? files.contentsOfDirectory(atPath: directory)) ?? [] where name.hasSuffix(".jsonl") {
                let path = directory + "/" + name
                guard let shelved = shelved(path) else { continue }
                seen.insert(path)
                if let folder = shelved.opening.directory, Self.isScratch(folder) { continue }
                let id = shelved.opening.sessionID ?? String(name.dropLast(6))
                copies[id] = Copy(id: id, path: path, shelved: shelved)
            }
        }
        shelf = shelf.filter { seen.contains($0.key) }
        var newest: [String: Copy] = [:]
        for copy in copies.values {
            let conversation = Self.conversation(of: copy, among: copies)
            guard let held = newest[conversation] else {
                newest[conversation] = copy
                continue
            }
            let later = copy.moved > held.moved || (copy.moved == held.moved && copy.id == conversation)
            if later { newest[conversation] = copy }
        }
        paths = newest.mapValues(\.path)
        movedTo = newest.filter { $0.key != $0.value.id }.mapValues(\.id)
        takeOver(on: Self.shelf(of: copies))
        let rows = newest.compactMap { id, copy -> AgentSessionRow? in
            guard !takeover.hidden.contains(id) else { return nil }
            return AgentSessionRow(
                id: id, directory: copy.shelved.opening.directory, title: title(of: id, copy.shelved.opening),
                updatedAt: copy.moved, setting: readSettings[id] ?? copy.shelved.opening.setting)
        }.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        return AgentSessionPage(rows: rows, nextCursor: nil)
    }

    func inheritance() async -> AgentInheritance { inherited }

    /// Reads omp-bridge's ledger when it was written since the last reading, and keeps what it
    /// says of the conversations on the shelf. A ledger that is gone or cannot be read changes
    /// nothing: what was taken over before stays.
    private func takeOver(on shelf: OmpTakeover.Shelf) {
        guard let predecessor else { return }
        let stamp = OmpBridgeLedger.stamp(directory: predecessor.directory)
        guard stamp != ledgerStamp else { return }
        ledgerStamp = stamp
        guard let ledger = OmpBridgeLedger.read(directory: predecessor.directory) else { return }
        let before = takeover
        takeover.take(ledger, on: shelf)
        if takeover != before { takeover.write(to: predecessor.kept) }
        inherited = AgentInheritance(
            marks: takeover.marks(in: ledger, on: shelf), formerIDs: takeover.formerIDs)
    }

    private static func shelf(of copies: [String: Copy]) -> OmpTakeover.Shelf {
        var shelf = OmpTakeover.Shelf()
        for copy in copies.values {
            let conversation = conversation(of: copy, among: copies)
            shelf.bySession[copy.id] = conversation
            shelf.byFile[copy.path] = conversation
        }
        return shelf
    }

    /// One file of a conversation. A conversation is more than one file once Oh My Pi moved it:
    /// each later file names the session it carries on, and holds everything said before.
    private struct Copy {
        var id: String
        var path: String
        var shelved: Shelved

        var moved: Date { shelved.lastSaid ?? shelved.opening.began ?? shelved.modified }
    }

    /// The id of the conversation a file belongs to: the session at the far end of the files it
    /// carries on, which is the id the conversation was first known by and stays listed under.
    private static func conversation(of copy: Copy, among copies: [String: Copy]) -> String {
        var current = copy
        var visited: Set<String> = [copy.id]
        while let earlier = current.shelved.opening.continues, let found = copies[earlier],
            visited.insert(earlier).inserted
        {
            current = found
        }
        return current.id
    }

    func transcript(of row: AgentConversations.Row) async -> AgentTranscript? {
        guard let path = paths[row.id] else { return nil }
        let reading = OmpTranscript.read(atPath: path)
        if let setting = reading.opening.setting { readSettings[row.id] = setting }
        return AgentTranscript(
            messages: reading.messages, title: title(of: row.id, reading.opening), model: reading.opening.model,
            effort: reading.opening.thinkingLevel)
    }

    func delete(_ id: String) async -> Bool { false }

    /// Picking the first session back up would revive the conversation as it was before Oh My Pi
    /// moved it, so a conversation is carried on in its newest copy.
    func sessionToResume(_ id: String) async -> String {
        _ = try? await page(after: nil)
        return movedTo[id] ?? id
    }

    func rest() async {}

    private func shelved(_ path: String) -> Shelved? {
        guard let modified = Self.modified(path) else { return nil }
        if let held = shelf[path], held.modified == modified { return held }
        guard let opening = OmpTranscript.opening(atPath: path) else { return nil }
        let fresh = Shelved(
            modified: modified, opening: opening, lastSaid: OmpClock.read(atPath: path).lastSaid)
        shelf[path] = fresh
        return fresh
    }

    /// What a conversation is called: the name a person chose for it in omp-bridge, else the
    /// one Oh My Pi gave the session, else the one omp-bridge's model gave it, else the first
    /// thing said in it, which names a transcript from the moment it is found. Oh My Pi writes
    /// an empty title row at the top of every session.
    private func title(of conversation: String, _ opening: OmpTranscript.Opening) -> String? {
        let kept = takeover.names[conversation]
        if let kept, kept.chosen { return kept.title }
        if let title = opening.title { return title }
        if let kept { return kept.title }
        guard let said = opening.firstSaid else { return nil }
        let made = SessionStore.deriveTitle(said, fallback: "")
        return made.isEmpty ? nil : made
    }

    /// A conversation held in a temporary folder is somebody's script or test, not a chat.
    static func isScratch(_ directory: String) -> Bool {
        ["/tmp", "/private/tmp", "/var/folders", "/var/tmp"].contains { directory.hasPrefix($0) }
    }

    /// When the file last changed, read with one `lstat`: a listing asks this of every
    /// transcript, and a whole attribute dictionary each time is most of what that would cost.
    private static func modified(_ path: String) -> Date? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
            let stamp = info.st_mtimespec
        #else
            let stamp = info.st_mtim
        #endif
        return Date(
            timeIntervalSince1970: TimeInterval(stamp.tv_sec) + TimeInterval(stamp.tv_nsec) / 1_000_000_000)
    }
}
