import Foundation

#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(Darwin)
    import Darwin
#endif

/// Whose an uncommitted change is.
///
/// Several conversations often share one checkout, and the working tree shows all of their
/// changes as one pile. Before a person tells any of them to commit, the question is which file is
/// whose. The transcripts already say it: every edit a conversation made through its file tools
/// names the file, and every shell command it ran has a time and the words of the command. So a
/// changed path belongs to the conversation whose edit of that very file was running when the file
/// was last written, and failing that to the only conversation whose shell command named the file
/// while it was written. Anything else is not traced, which is said rather than guessed.
actor EditLedger {
    /// One tool call that can write files, with when it ran.
    struct Call: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            /// A file tool's edit of one file, by its absolute path.
            case edit(String)
            /// A shell command, with the file names its words carry.
            case shell(Set<String>)
        }

        var session: String
        var kind: Kind
        var start: Date
        /// When the tool answered. Nil while it is still running.
        var end: Date?
    }

    /// How far back a write is looked for. A change older than this is reported as not traced.
    static let window: TimeInterval = 14 * 86_400
    /// How far a file's time may sit outside the call that wrote it: a transcript stamps a line
    /// when it is written, not when the tool touched the disk.
    static let slack: TimeInterval = 2
    /// The longest a shell command is looked back for while finding the one that was running.
    static let longest: TimeInterval = 3_600
    static let fileTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]
    private static let rescanAfter: TimeInterval = 5
    /// How long a question waits for the first reading of the transcripts after a start, before
    /// it is answered with "cannot say".
    private static let patience: TimeInterval = 3
    /// How long it waits for a later look at what was appended: a write made seconds ago is worth
    /// a moment, and the repository's state is worth more than the moment.
    private static let briefly: TimeInterval = 0.4

    private let root: URL
    private let clock: @Sendable () -> Date
    private var offsets: [String: Int] = [:]
    private var calls: [String: Call] = [:]
    private var byPath: [String: [String]] = [:]
    private var shells: [(id: String, start: Date)] = []
    private var passes = 0
    private var scanning: Task<Void, Never>?
    private var lastScan: Date?

    init(root: URL, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.root = root
        self.clock = clock
    }

    func warm() { _ = ensureScan() }

    /// The conversation whose write each path is, by the transcript id of its conversation, for
    /// the paths that can be traced. Nil when the transcripts have not been read yet, which is
    /// "cannot say", never "nobody's".
    func owners(of paths: [String], root repository: String) async -> [String: String]? {
        if let scan = ensureScan() {
            await PassWait.wait(for: scan, atMost: passes > 0 ? Self.briefly : Self.patience)
        }
        guard passes > 0 else { return nil }
        var found: [String: String] = [:]
        for path in paths {
            let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
            let full = (repository as NSString).appendingPathComponent(trimmed)
            guard let written = Self.modified(full),
                let session = owner(of: full, written: written)
            else { continue }
            found[path] = session
        }
        return found
    }

    /// A file tool's edit of this file that was running when it was written wins; otherwise the
    /// one conversation whose shell command named the file while it was written.
    func owner(of path: String, written: Date) -> String? {
        let now = clock()
        for id in (byPath[Self.standard(path)] ?? []).reversed() {
            guard let call = calls[id] else { continue }
            if Self.ran(call, at: written, now: now) { return call.session }
        }
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty else { return nil }
        var sessions = Set<String>()
        var index = Self.firstStart(after: written.addingTimeInterval(Self.slack), in: shells)
        while index > 0 {
            index -= 1
            let entry = shells[index]
            if entry.start < written.addingTimeInterval(-Self.longest) { break }
            guard let call = calls[entry.id], case .shell(let names) = call.kind,
                names.contains(name), Self.ran(call, at: written, now: now)
            else { continue }
            sessions.insert(call.session)
        }
        return sessions.count == 1 ? sessions.first : nil
    }

    private static func ran(_ call: Call, at moment: Date, now: Date) -> Bool {
        let end = call.end ?? now
        return moment >= call.start.addingTimeInterval(-slack)
            && moment <= end.addingTimeInterval(slack)
    }

    /// The first entry that started after a moment, by halving: the list is in starting order.
    private static func firstStart(after moment: Date, in list: [(id: String, start: Date)]) -> Int {
        var low = 0
        var high = list.count
        while low < high {
            let middle = (low + high) / 2
            if list[middle].start <= moment { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func ensureScan() -> Task<Void, Never>? {
        if let scanning { return scanning }
        if let lastScan, clock().timeIntervalSince(lastScan) < Self.rescanAfter { return nil }
        let root = root
        let offsets = offsets
        let open = Set(calls.compactMap { $0.value.end == nil ? $0.key : nil })
        let since = clock().addingTimeInterval(-Self.window)
        let task = Task.detached(priority: .utility) { [weak self] in
            let pass = EditScan.pass(root: root, offsets: offsets, open: open, since: since)
            await self?.absorb(pass)
        }
        scanning = task
        return task
    }

    private func absorb(_ pass: EditScan.Pass) {
        offsets = pass.offsets
        for (id, call) in pass.started { calls[id] = call }
        for (id, end) in pass.ended where calls[id] != nil { calls[id]?.end = end }
        let cutoff = clock().addingTimeInterval(-Self.window)
        calls = calls.filter { ($0.value.end ?? $0.value.start) >= cutoff || $0.value.end == nil }
        index()
        passes += 1
        scanning = nil
        lastScan = clock()
    }

    private func index() {
        var paths: [String: [(String, Date)]] = [:]
        var order: [(id: String, start: Date)] = []
        for (id, call) in calls {
            switch call.kind {
            case .edit(let path): paths[path, default: []].append((id, call.start))
            case .shell: order.append((id, call.start))
            }
        }
        byPath = paths.mapValues { $0.sorted { $0.1 < $1.1 }.map(\.0) }
        shells = order.sorted { $0.start < $1.start }
    }

    static func modified(_ path: String) -> Date? {
        WorkScan.facts(path)?.modified
    }

    static func standard(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    /// Puts what a test wrote in place of a pass, so the rules can be asked about without a disk.
    func place(_ entries: [String: Call]) {
        calls = entries
        index()
        passes += 1
        lastScan = clock()
    }
}

/// Reading the calls that can write files out of transcripts.
enum EditScan {
    struct Pass: Sendable {
        var offsets: [String: Int]
        var started: [String: EditLedger.Call] = [:]
        var ended: [String: Date] = [:]
    }

    /// Reads what each transcript written to within the window gained since the last look. A
    /// transcript nobody has written to for longer than the window cannot hold a write inside it.
    static func pass(root: URL, offsets: [String: Int], open: Set<String>, since: Date) -> Pass {
        var pass = Pass(offsets: offsets)
        var waiting = open
        for transcript in WorkScan.transcripts(under: root) where transcript.modifiedAt >= since {
            let path = transcript.url.path
            let size = transcript.size
            var offset = offsets[path] ?? 0
            if size < offset { offset = 0 }
            guard size > offset,
                let data = try? Data(contentsOf: transcript.url, options: .mappedIfSafe)
            else { continue }
            pass.offsets[path] = read(
                data, from: offset, session: transcript.session, since: since, waiting: &waiting,
                into: &pass)
        }
        return pass
    }

    private static func read(
        _ data: Data, from offset: Int, session: String, since: Date, waiting: inout Set<String>,
        into pass: inout Pass
    ) -> Int {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
            guard let start = raw.baseAddress else { return offset }
            var cursor = offset
            var reached = offset
            while cursor < raw.count {
                guard let newline = memchr(start + cursor, 0x0a, raw.count - cursor) else { break }
                let length = start.distance(to: UnsafeRawPointer(newline)) - cursor
                let line = UnsafeRawBufferPointer(start: start + cursor, count: length)
                cursor += length + 1
                reached = cursor
                if !waiting.isEmpty, WorkScan.contains(line, "tool_result") {
                    for id in answered(in: line) where waiting.contains(id) {
                        waiting.remove(id)
                        if let at = WorkScan.timestamp(in: line) { pass.ended[id] = at }
                    }
                }
                guard WorkScan.contains(line, "\"tool_use\""), names(line) else { continue }
                for (id, call) in calls(in: line, session: session, since: since) {
                    pass.started[id] = call
                    waiting.insert(id)
                }
            }
            return reached
        }
    }

    /// Whether the line can hold a call worth reading, judged by its bytes before any decoding.
    private static func names(_ line: UnsafeRawBufferPointer) -> Bool {
        if WorkScan.contains(line, "\"name\":\"Bash\"") { return true }
        return EditLedger.fileTools.contains { WorkScan.contains(line, "\"name\":\"\($0)\"") }
    }

    /// The ids a tool answer line answers, read from its bytes. An id quoted inside a tool's own
    /// output is escaped there, so it never reads as the line's own key.
    private static func answered(in line: UnsafeRawBufferPointer) -> [String] {
        let key = "\"tool_use_id\":\""
        guard let base = line.baseAddress else { return [] }
        var found: [String] = []
        var from = 0
        while from < line.count,
            let at = WorkScan.offset(
                of: key,
                in: UnsafeRawBufferPointer(start: base + from, count: line.count - from))
        {
            let begin = from + at + key.utf8.count
            guard begin < line.count,
                let quote = memchr(base + begin, 0x22, min(80, line.count - begin))
            else { break }
            let length = (base + begin).distance(to: UnsafeRawPointer(quote))
            found.append(
                String(
                    decoding: UnsafeRawBufferPointer(start: base + begin, count: length),
                    as: UTF8.self))
            from = begin + length
        }
        return found
    }

    private static func calls(
        in line: UnsafeRawBufferPointer, session: String, since: Date
    ) -> [(String, EditLedger.Call)] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
            let message = object["message"] as? [String: Any],
            let blocks = message["content"] as? [[String: Any]],
            let at = (object["timestamp"] as? String).flatMap(TranscriptParser.parseTimestamp),
            at >= since
        else { return [] }
        let cwd = object["cwd"] as? String
        var found: [(String, EditLedger.Call)] = []
        for block in blocks where block["type"] as? String == "tool_use" {
            guard let id = block["id"] as? String, let name = block["name"] as? String,
                let input = block["input"] as? [String: Any]
            else { continue }
            if name == "Bash", let command = input["command"] as? String {
                found.append(
                    (id, .init(session: session, kind: .shell(fileNames(in: command)), start: at)))
            } else if EditLedger.fileTools.contains(name),
                let raw = (input["file_path"] ?? input["notebook_path"]) as? String
            {
                let path = raw.hasPrefix("/") || cwd == nil
                    ? raw : (cwd! as NSString).appendingPathComponent(raw)
                found.append(
                    (
                        id,
                        .init(
                            session: session, kind: .edit(EditLedger.standard(path)), start: at)
                    ))
            }
        }
        return found
    }

    static let mostNames = 256

    /// The file and folder names a command's words carry: every word that looks like a path, cut
    /// to its last component. A command that writes a file almost always names it (a redirect, an
    /// editor's argument, a script's own variable), and a word without a dot or a slash is almost
    /// never one.
    static func fileNames(in command: String) -> Set<String> {
        var names = Set<String>()
        var word = ""
        func close() {
            defer { word = "" }
            guard word.contains(".") || word.contains("/") else { return }
            var trimmed = Substring(word)
            while trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
            while let first = trimmed.first, ".".contains(first), trimmed.count > 1,
                trimmed.dropFirst().first == "/"
            {
                trimmed = trimmed.dropFirst(2)
            }
            let last = trimmed.split(separator: "/").last.map(String.init) ?? ""
            guard last.count >= 3, last.count <= 128, last != "..", names.count < mostNames else {
                return
            }
            names.insert(last)
        }
        for character in command {
            if character.isLetter || character.isNumber || "_.-/+@~".contains(character) {
                word.append(character)
            } else {
                close()
            }
        }
        close()
        return names
    }
}

/// Puts whose each change is on a repository's snapshot.
enum EditOwners {
    static func stamp(
        _ snapshot: GitSnapshot, ledger: EditLedger, store: SessionStore, index: TranscriptIndex,
        observer: ObserverLoop
    ) async -> GitSnapshot {
        var stamped = snapshot
        guard !snapshot.changes.isEmpty,
            let traced = await ledger.owners(
                of: snapshot.changes.map(\.path), root: snapshot.root)
        else { return stamped }
        stamped.ownersTraced = true
        guard !traced.isEmpty else { return stamped }
        let names = await WorkQuery.names(store: store, index: index, observer: observer)
        var published: [String: String] = [:]
        for offset in stamped.changes.indices {
            guard let transcript = traced[stamped.changes[offset].path] else { continue }
            if published[transcript] == nil {
                published[transcript] = await store.sessionID(forClaudeID: transcript) ?? transcript
            }
            guard let id = published[transcript], let summary = names[id] else { continue }
            stamped.changes[offset].owner = GitOwner(
                sessionID: id, title: summary.title,
                active: summary.turnOpen ?? summary.active ?? false)
        }
        return stamped
    }
}
