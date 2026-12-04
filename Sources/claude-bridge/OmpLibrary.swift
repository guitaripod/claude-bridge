import Foundation

/// Oh My Pi's conversations, read from the transcripts it writes under its sessions directory
/// (``OmpTranscript``). Nothing is started and nothing is written: a listing is one `lstat` a
/// file, and a file is opened again only when its date has moved.
actor OmpLibrary: AgentLibrary {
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

    init(root: String) { self.root = root }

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
        let rows = newest.map { id, copy in
            AgentSessionRow(
                id: id, directory: copy.shelved.opening.directory, title: Self.title(copy.shelved.opening),
                updatedAt: copy.moved)
        }.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        return AgentSessionPage(rows: rows, nextCursor: nil)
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
        return AgentTranscript(
            messages: reading.messages, title: Self.title(reading.opening), model: reading.opening.model)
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

    /// A transcript names itself after the first thing said in it from the moment it is found:
    /// Oh My Pi writes an empty title row at the top of every session.
    private static func title(_ opening: OmpTranscript.Opening) -> String? {
        if let title = opening.title { return title }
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
