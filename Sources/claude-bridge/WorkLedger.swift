import Foundation

#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(Darwin)
    import Darwin
#endif

/// One commit a conversation on this machine made, as a client reads it.
///
/// A chat list names a conversation by its title and sorts it by when it last moved, and neither
/// says what it shipped. The repository does: a commit is the one durable record of what a
/// conversation was for, so this is the commit with the conversation that made it beside it.
struct WorkCommit: Codable, Sendable, Equatable {
    var hash: String
    var short: String
    var subject: String
    /// When the change was written, which a rebase keeps. The time a history was last rewritten is
    /// not when the work happened.
    var at: Date
    /// The repository's top folder on this machine.
    var root: String
    var sessionID: String
    var title: String
    var directory: String?
    /// How many paths the commit changed, which is usually more than `paths` carries.
    var files: Int
    var paths: [String]
    /// The commit is on a remote. Nil for a repository with no remote, where the question has no
    /// answer rather than the answer no.
    var pushed: Bool?
    /// The nearest tag that holds the commit, as the repository spells it.
    var release: String?
    /// The conversation's own command names this commit's subject. False for a commit placed by
    /// its time alone, which is right far more often than not and is still an inference.
    var sure: Bool
}

struct WorkAnswer: Codable, Sendable, Equatable {
    var commits: [WorkCommit]
    /// Transcripts read so far.
    var scanned: Int
    /// Every transcript on the machine has been read. False while the first pass is still going,
    /// so a commit with no conversation beside it reads as not known yet rather than as nobody's.
    var complete: Bool
}

/// One `git commit` a conversation ran: when it started, when it answered, and the command's own
/// words folded to letters and digits so a commit's subject can be found in them whatever quoting
/// a shell put around it.
struct CommitCommand: Codable, Sendable, Equatable {
    var session: String
    var startedAt: Date
    var endedAt: Date?
    var directory: String?
    var folded: String
}

/// Which conversation made which commit, read from what is already on disk.
///
/// Nothing is written into a repository to know this: no trailer, no note, no hook. A conversation's
/// transcript holds every command it ran with the time it ran, and the repository holds every
/// commit with the time it was written and its subject, so the two are joined: a commit belongs to
/// the conversation whose `git commit` names its subject, and failing that to the only conversation
/// committing in that repository at that second. It works for history made before this existed,
/// and for a commit made with `-q`, which prints nothing a reader could have parsed.
actor WorkLedger {
    struct FileState: Codable, Sendable, Equatable {
        var offset: Int
        /// Commit commands still waiting for their answer, by tool call id, as indices into the
        /// ledger's commands.
        var open: [String: Int]
    }

    struct Saved: Codable, Sendable {
        var version: Int
        var files: [String: FileState]
        var commands: [CommitCommand]
    }

    struct Attribution: Sendable, Equatable {
        var session: String
        var sure: Bool
    }

    static let version = 1
    static let defaultLimit = 600
    static let maximumLimit = 3000
    static let pathLimit = 24
    /// How long a commit command is taken to have run when its answer was never seen.
    static let openWindow: TimeInterval = 600
    /// How far from a commit's time a command naming its subject is still looked for: a rebase or
    /// an amend moves the commit, never by days.
    static let subjectReach: TimeInterval = 3 * 86_400
    static let slack: TimeInterval = 2
    /// How long a commit command is remembered. The CLI drops a transcript after a month; half a
    /// year of commands is a few megabytes and still finds the chat behind last season's work.
    static let keeps: TimeInterval = 180 * 86_400
    private static let rescanAfter: TimeInterval = 5
    /// How long a question waits for the transcripts to be read before it is answered from what
    /// is known so far. A look at what a few conversations appended takes milliseconds and is
    /// always waited for; the first read of a machine's whole history is the one that can outlast
    /// this, and its answer says it is not complete.
    private static let patience: TimeInterval = 20
    private static let historyTTL: TimeInterval = 10

    private let root: URL
    private let stateURL: URL?
    private var files: [String: FileState] = [:]
    private var commands: [CommitCommand] = []
    private var loaded = false
    private var passes = 0
    private var scanning: Task<Void, Never>?
    private var lastScan: Date?
    private var roots: [String: String?] = [:]
    private var histories: [String: (at: Date, digest: String, history: WorkHistory)] = [:]
    private var joins: [String: (digest: String, commands: Int, placed: [String: Attribution])] = [:]

    init(root: URL, stateURL: URL?) {
        self.root = root
        self.stateURL = stateURL
    }

    /// Starts reading every transcript in the background, newest first, so the first question a
    /// client asks finds most of the answer already there.
    func warm() {
        _ = ensureScan()
    }

    /// The commits conversations on this machine made, newest first.
    ///
    /// - Parameters:
    ///   - agents: conversations whose only record is the bridge's own store.
    ///   - published: maps a transcript's id to the id and facts a client knows the conversation
    ///     by, nil for one a client could not open.
    func answer(
        since: Date?, limit: Int, session: String?, hash: String?, agents: [Session],
        published: @Sendable (String) async -> (id: String, title: String, directory: String?)?
    ) async -> WorkAnswer {
        if let scan = ensureScan() { await PassWait.wait(for: scan, atMost: Self.patience) }
        let complete = passes > 0 && scanning == nil
        let known = (commands + Self.commands(in: agents)).sorted { $0.startedAt < $1.startedAt }
        var found: [WorkCommit] = []
        var names: [String: (id: String, title: String, directory: String?)?] = [:]
        let earliest = known.first?.startedAt.addingTimeInterval(-Self.subjectReach)
        for repository in repositories(of: known) {
            let (history, digest) = history(of: repository, since: earliest)
            let placed = placed(history.commits, among: known, in: repository, digest: digest)
            for commit in history.commits {
                guard let attribution = placed[commit.hash] else { continue }
                if names[attribution.session] == nil {
                    names[attribution.session] = .some(await published(attribution.session))
                }
                guard let name = names[attribution.session] ?? nil else { continue }
                found.append(
                    WorkCommit(
                        hash: commit.hash, short: commit.short, subject: commit.subject,
                        at: commit.authoredAt, root: repository, sessionID: name.id,
                        title: name.title, directory: name.directory, files: commit.paths.count,
                        paths: Array(commit.paths.prefix(Self.pathLimit)),
                        pushed: history.hasRemote ? !history.unpushed.contains(commit.hash) : nil,
                        release: history.releases[commit.hash], sure: attribution.sure))
            }
        }
        var seen = Set<String>()
        var commits = found.sorted { ($0.at, $0.hash) > ($1.at, $1.hash) }
            .filter { seen.insert($0.hash).inserted }
        if let since { commits = commits.filter { $0.at >= since } }
        if let session { commits = commits.filter { $0.sessionID == session } }
        if let hash, !hash.isEmpty { commits = commits.filter { $0.hash.hasPrefix(hash) } }
        return WorkAnswer(
            commits: Array(commits.prefix(max(1, min(limit, Self.maximumLimit)))),
            scanned: files.count, complete: complete)
    }


    /// Reads whatever the transcripts gained since the last look. One pass at a time, and not more
    /// often than every few seconds: a question asked while a pass runs waits for that pass.
    private func ensureScan() -> Task<Void, Never>? {
        if let scanning { return scanning }
        if let lastScan, Date().timeIntervalSince(lastScan) < Self.rescanAfter { return nil }
        if !loaded { load() }
        let root = root
        let files = files
        let base = commands.count
        let task = Task.detached(priority: .utility) { [weak self] in
            let pass = WorkScan.pass(root: root, files: files, base: base)
            await self?.absorb(pass)
        }
        scanning = task
        return task
    }

    private func absorb(_ pass: WorkScan.Pass) {
        commands.append(contentsOf: pass.added)
        for (index, end) in pass.closed where commands.indices.contains(index) {
            commands[index].endedAt = end
        }
        files = pass.files
        passes += 1
        scanning = nil
        lastScan = Date()
        if pass.changed { save() }
    }

    private func load() {
        loaded = true
        guard let stateURL, let data = try? Data(contentsOf: stateURL),
            let saved = try? JSONCoding.decoder.decode(Saved.self, from: data),
            saved.version == Self.version
        else { return }
        (files, commands) = Self.pruned(saved, before: Date().addingTimeInterval(-Self.keeps))
    }

    /// What was saved, without what can no longer place a commit: commands older than `keeps`,
    /// and the reading of a transcript that is gone. A command's place in the list is what an
    /// open call points at, so the calls still waiting are pointed at the places that are left.
    static func pruned(_ saved: Saved, before cutoff: Date)
        -> (files: [String: FileState], commands: [CommitCommand])
    {
        var kept: [CommitCommand] = []
        var moved: [Int: Int] = [:]
        for (index, command) in saved.commands.enumerated() where command.startedAt >= cutoff {
            moved[index] = kept.count
            kept.append(command)
        }
        var files: [String: FileState] = [:]
        for (path, state) in saved.files where FileManager.default.fileExists(atPath: path) {
            var state = state
            state.open = state.open.compactMapValues { moved[$0] }
            files[path] = state
        }
        return (files, kept)
    }

    private func save() {
        guard let stateURL else { return }
        let saved = Saved(version: Self.version, files: files, commands: commands)
        guard let data = try? JSONCoding.encoder.encode(saved) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    /// Every repository a commit command was run in or pointed at.
    private func repositories(of commands: [CommitCommand]) -> [String] {
        var found = Set<String>()
        for directory in Set(commands.compactMap(\.directory)) {
            if let root = gitRoot(of: directory) { found.insert(root) }
        }
        return found.sorted()
    }

    private func gitRoot(of directory: String) -> String? {
        if let known = roots[directory] { return known }
        var isDirectory: ObjCBool = false
        let exists =
            FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory)
            && isDirectory.boolValue
        let root = exists ? Git.root(of: directory) : nil
        roots[directory] = .some(root)
        return root
    }

    /// A repository's commits, read again only when a ref moved: the answer to "what is in here"
    /// changes when something is committed, fetched or tagged, and at no other time.
    private func history(of repository: String, since: Date?) -> (WorkHistory, String) {
        let now = Date()
        if let kept = histories[repository], now.timeIntervalSince(kept.at) < Self.historyTTL {
            return (kept.history, kept.digest)
        }
        let digest = WorkHistory.digest(of: repository)
        if let kept = histories[repository], kept.digest == digest {
            histories[repository] = (now, digest, kept.history)
            return (kept.history, digest)
        }
        let history = WorkHistory.read(repository, since: since)
        histories[repository] = (now, digest, history)
        return (history, digest)
    }

    /// The join, kept until either side of it changes: a ref moved, or a conversation ran another
    /// commit. Asked twice in a row, the second answer is a lookup.
    private func placed(
        _ commits: [RepositoryCommit], among commands: [CommitCommand], in repository: String,
        digest: String
    ) -> [String: Attribution] {
        if let kept = joins[repository], kept.digest == digest, kept.commands == commands.count {
            return kept.placed
        }
        let placed = WorkJoin.place(
            commits, among: commands, in: repository, rootOf: { self.gitRoot(of: $0) })
        joins[repository] = (digest, commands.count, placed)
        return placed
    }

    /// The commit commands of conversations the bridge keeps itself: an agent that is not Claude
    /// Code writes no transcript, so its tool calls are read from the store. A message carries one
    /// time for everything in it, so these are only ever placed by subject.
    static func commands(in sessions: [Session]) -> [CommitCommand] {
        var found: [CommitCommand] = []
        for session in sessions {
            for message in session.messages {
                for part in message.parts {
                    guard case .tool(let call) = part, WorkScan.isCommit(call.input) else {
                        continue
                    }
                    found.append(
                        CommitCommand(
                            session: session.id, startedAt: message.createdAt,
                            endedAt: message.createdAt.addingTimeInterval(openWindow),
                            directory: session.directory, folded: WorkScan.fold(call.input)))
                }
            }
        }
        return found
    }
}

/// Waiting for a pass over the transcripts, but never longer than a question can wait.
///
/// A task group cannot do this: leaving one waits for every child, and a child awaiting another
/// task's value does not end when it is cancelled, so the group would wait for the whole pass
/// whatever the limit said. The pass goes on either way; only the asker stops waiting.
enum PassWait {
    private final class Latch: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?

        func arm(_ continuation: CheckedContinuation<Void, Never>) {
            lock.withLock { self.continuation = continuation }
        }

        func open() {
            let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume()
        }
    }

    static func wait(for pass: Task<Void, Never>, atMost seconds: TimeInterval) async {
        let latch = Latch()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            latch.arm(continuation)
            Task {
                await pass.value
                latch.open()
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                latch.open()
            }
        }
    }
}

/// Reading commit commands out of transcripts.
enum WorkScan {
    struct Pass: Sendable {
        var files: [String: WorkLedger.FileState]
        /// Where this pass's first command will sit in the ledger, which is what an open
        /// command's index is measured from.
        let base: Int
        var added: [CommitCommand] = []
        /// Commands from an earlier pass whose answer arrived in this one, by index, with when.
        var closed: [(Int, Date)] = []
        /// Something worth writing down happened: a command, an answer, or a transcript nobody
        /// had seen. A transcript that only grew is read again from where it was, which costs
        /// nothing a restart would notice.
        var changed = false
    }

    /// As much of a command as is kept. A commit message sits near the front of the command that
    /// makes it, and a command that goes on for pages after it has said everything needed.
    static let foldLimit = 3000

    /// Reads what every transcript gained since `files` was written.
    ///
    /// A machine that has been used holds gigabytes of transcript and nearly none of it is a
    /// commit, so a line is only decoded when its bytes say `commit` beside a shell call; the rest
    /// is passed over at the speed memory can be read.
    static func pass(root: URL, files: [String: WorkLedger.FileState], base: Int) -> Pass {
        var pass = Pass(files: files, base: base)
        for transcript in transcripts(under: root) {
            let path = transcript.url.path
            var state = files[path] ?? WorkLedger.FileState(offset: 0, open: [:])
            let size = transcript.size
            if size < state.offset { state = WorkLedger.FileState(offset: 0, open: [:]) }
            guard size > state.offset || files[path] == nil else { continue }
            if files[path] == nil { pass.changed = true }
            if size > state.offset,
                let data = try? Data(contentsOf: transcript.url, options: .mappedIfSafe)
            {
                read(data, from: state.offset, session: transcript.session, state: &state, into: &pass)
            }
            pass.files[path] = state
        }
        return pass
    }

    private static func read(
        _ data: Data, from offset: Int, session: String, state: inout WorkLedger.FileState,
        into pass: inout Pass
    ) {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let start = raw.baseAddress else { return }
            var cursor = offset
            while cursor < raw.count {
                guard
                    let newline = memchr(start + cursor, 0x0a, raw.count - cursor)
                else { break }
                let length = start.distance(to: UnsafeRawPointer(newline)) - cursor
                let line = UnsafeRawBufferPointer(start: start + cursor, count: length)
                cursor += length + 1
                state.offset = cursor
                if !state.open.isEmpty, contains(line, "tool_result") {
                    close(line, state: &state, into: &pass)
                }
                guard contains(line, "commit"), contains(line, "tool_use") else { continue }
                open(line, session: session, state: &state, into: &pass)
            }
        }
    }

    private static func open(
        _ line: UnsafeRawBufferPointer, session: String, state: inout WorkLedger.FileState,
        into pass: inout Pass
    ) {
        guard
            let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
            let message = object["message"] as? [String: Any],
            let blocks = message["content"] as? [[String: Any]],
            let at = (object["timestamp"] as? String).flatMap(TranscriptParser.parseTimestamp)
        else { return }
        for block in blocks where block["type"] as? String == "tool_use" {
            guard let input = block["input"] as? [String: Any],
                let command = input["command"] as? String, isCommit(command)
            else { continue }
            if let id = block["id"] as? String { state.open[id] = pass.base + pass.added.count }
            pass.changed = true
            pass.added.append(
                CommitCommand(
                    session: session, startedAt: at, endedAt: nil,
                    directory: object["cwd"] as? String, folded: fold(command)))
        }
    }

    /// Seats an answer on the command it answers. A command opened in this same pass sits in
    /// `added`; one opened in an earlier pass is in the ledger already and is closed there.
    private static func close(
        _ line: UnsafeRawBufferPointer, state: inout WorkLedger.FileState, into pass: inout Pass
    ) {
        for (id, index) in state.open where contains(line, id) {
            state.open[id] = nil
            pass.changed = true
            guard let at = timestamp(in: line) else { continue }
            let local = index - pass.base
            if pass.added.indices.contains(local) {
                pass.added[local].endedAt = at
            } else {
                pass.closed.append((index, at))
            }
        }
    }

    /// The line's own time, read from its bytes: a tool's answer can be megabytes of output, and
    /// decoding all of it to learn when it arrived is the one cost here that would be felt.
    static func timestamp(in line: UnsafeRawBufferPointer) -> Date? {
        let key = "\"timestamp\":\""
        guard let base = line.baseAddress, let found = offset(of: key, in: line) else { return nil }
        let start = found + key.utf8.count
        guard start < line.count,
            let quote = memchr(base + start, 0x22, min(40, line.count - start))
        else { return nil }
        let length = (base + start).distance(to: UnsafeRawPointer(quote))
        let text = String(
            decoding: UnsafeRawBufferPointer(start: base + start, count: length), as: UTF8.self)
        return TranscriptParser.parseTimestamp(text)
    }

    static func contains(_ line: UnsafeRawBufferPointer, _ word: String) -> Bool {
        offset(of: word, in: line) != nil
    }

    static func offset(of word: String, in line: UnsafeRawBufferPointer) -> Int? {
        var word = word
        return word.withUTF8 { offset(of: UnsafeRawBufferPointer($0), in: line) }
    }

    /// Where a run of bytes first occurs in another, by the two calls every C library has: the
    /// next place the first byte stands, then a comparison there. `memmem` would say it in one,
    /// and the library a release is linked against statically does not offer it.
    static func offset(of needle: UnsafeRawBufferPointer, in haystack: UnsafeRawBufferPointer) -> Int? {
        guard let hay = haystack.baseAddress, let word = needle.baseAddress, needle.count > 0,
            haystack.count >= needle.count
        else { return nil }
        let first = Int32(word.load(as: UInt8.self))
        let last = haystack.count - needle.count
        var from = 0
        while from <= last {
            guard let hit = memchr(hay + from, first, last - from + 1) else { return nil }
            let at = hay.distance(to: UnsafeRawPointer(hit))
            if memcmp(hit, word, needle.count) == 0 { return at }
            from = at + 1
        }
        return nil
    }

    /// A shell command that commits: `git`, then `commit` as a word of its own before the command
    /// ends. `git log --grep commit` is a question about commits and makes none, and neither does
    /// `git commit-tree` typed by hand, so the word has to stand alone as git's verb.
    static func isCommit(_ command: String) -> Bool {
        var rest = Substring(command)
        while let git = rest.range(of: "git") {
            let before = git.lowerBound > rest.startIndex
                ? rest[rest.index(before: git.lowerBound)] : " "
            rest = rest[git.upperBound...]
            guard !before.isLetter, !before.isNumber, rest.first?.isWhitespace == true else {
                continue
            }
            var words = rest.prefix(while: { !"|;&\n".contains($0) })
                .split(whereSeparator: \.isWhitespace)[...]
            while let word = words.first {
                if word == "-C" || word == "-c" || word == "--git-dir" || word == "--work-tree" {
                    words = words.dropFirst(2)
                } else if word.hasPrefix("-") {
                    words = words.dropFirst()
                } else {
                    break
                }
            }
            if words.first == "commit" { return true }
        }
        return false
    }

    /// Letters and digits, lowercased, nothing else. A subject reaches a shell wrapped in quotes,
    /// escapes and here-documents, and all of that is punctuation: folded, the subject is in the
    /// command exactly when the command wrote it.
    static func fold(_ text: String) -> String {
        var folded = [UInt8]()
        folded.reserveCapacity(min(text.utf8.count, foldLimit))
        for byte in text.utf8 {
            if folded.count >= foldLimit { break }
            switch byte {
            case 48...57, 97...122: folded.append(byte)
            case 65...90: folded.append(byte + 32)
            default: continue
            }
        }
        return String(decoding: folded, as: UTF8.self)
    }

    /// Whether folded text holds a folded key, at the speed bytes can be compared: a join asks
    /// this of every command near every commit, and a string search that walks characters makes
    /// a repository with a month of history take a minute to answer.
    static func says(_ folded: String, _ key: String) -> Bool {
        var haystack = folded
        var needle = key
        return haystack.withUTF8 { text in
            needle.withUTF8 { word in
                offset(of: UnsafeRawBufferPointer(word), in: UnsafeRawBufferPointer(text)) != nil
            }
        }
    }

    struct Transcript {
        let url: URL
        let session: String
        let modifiedAt: Date
        let size: Int
    }

    /// Every transcript, newest first, a subagent's filed under the conversation that sent it: a
    /// subagent is never a chat of its own, so what it committed is its conversation's work.
    ///
    /// Read with `readdir` and `stat` rather than Foundation's resource values: on Linux those
    /// cost a second for the four thousand transcripts of a machine that has been used, against
    /// twenty milliseconds, and a pass runs every few seconds while anyone is asking.
    static func transcripts(under root: URL) -> [Transcript] {
        var found: [Transcript] = []
        for project in entries(of: root.path) where project.facts.isDirectory {
            for entry in entries(of: project.path) {
                let name = (entry.name as NSString).deletingPathExtension
                guard UUID(uuidString: name) != nil else { continue }
                if entry.facts.isDirectory {
                    collect(under: entry.path, session: name, into: &found, depth: 0)
                } else if entry.name.hasSuffix(".jsonl") {
                    found.append(transcript(entry, session: name))
                }
            }
        }
        return found.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    private static func collect(
        under path: String, session: String, into found: inout [Transcript], depth: Int
    ) {
        guard depth < 6 else { return }
        for entry in entries(of: path) {
            if entry.facts.isDirectory {
                collect(under: entry.path, session: session, into: &found, depth: depth + 1)
            } else if entry.name.hasSuffix(".jsonl") {
                found.append(transcript(entry, session: session))
            }
        }
    }

    private static func transcript(_ entry: Entry, session: String) -> Transcript {
        Transcript(
            url: URL(fileURLWithPath: entry.path), session: session,
            modifiedAt: entry.facts.modified, size: entry.facts.size)
    }

    struct Facts {
        let modified: Date
        let size: Int
        let isDirectory: Bool
    }

    private struct Entry {
        let name: String
        let path: String
        let facts: Facts
    }

    static func facts(_ path: String) -> Facts? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
            let time = info.st_mtimespec
        #else
            let time = info.st_mtim
        #endif
        return Facts(
            modified: Date(
                timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000),
            size: Int(info.st_size), isDirectory: (info.st_mode & S_IFMT) == S_IFDIR)
    }

    /// A directory's entries with their facts, hidden ones left out.
    private static func entries(of path: String) -> [Entry] {
        guard let directory = opendir(path) else { return [] }
        defer { closedir(directory) }
        var found: [Entry] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard !name.hasPrefix(".") else { continue }
            let full = path + "/" + name
            guard let facts = facts(full) else { continue }
            found.append(Entry(name: name, path: full, facts: facts))
        }
        return found
    }
}

/// One commit as the repository records it.
struct RepositoryCommit: Sendable, Equatable {
    var hash: String
    var short: String
    var subject: String
    var authoredAt: Date
    var committedAt: Date
    var paths: [String] = []
}

/// What a repository holds that the ledger joins against: its recent commits, which of them no
/// remote has, and the tag each one shipped in.
struct WorkHistory: Sendable, Equatable {
    var commits: [RepositoryCommit] = []
    var hasRemote = false
    var unpushed: Set<String> = []
    var releases: [String: String] = [:]

    static let commitLimit = 4000

    /// Changes whenever a ref does, and only then: the head, every branch, every remote branch and
    /// every tag, as one line each.
    static func digest(of root: String) -> String {
        Shell.run(
            "git", ["for-each-ref", "--format=%(objectname) %(refname)"], cwd: root, timeout: 15)
            + Shell.run("git", ["rev-parse", "HEAD"], cwd: root, timeout: 10)
    }

    /// Paths are read by name and a rename is left as a removal and an addition: finding renames
    /// compares every removed file with every added one, which on a repository with large files
    /// turns a twentieth of a second into half a minute, to tell a reader nothing they search by.
    ///
    /// - Parameter since: nothing older is read. A commit can only be placed with a command this
    ///   machine still has the transcript of.
    static func read(_ root: String, since: Date? = nil) -> WorkHistory {
        var history = WorkHistory()
        var arguments = [
            "log", "--branches", "--remotes", "--tags", "HEAD", "--no-color",
            "-n", "\(commitLimit)", "--name-only", "--no-renames", "-z",
            "--format=\(record)%H\(unit)%h\(unit)%at\(unit)%ct\(unit)%s\(unit)",
        ]
        if let since { arguments.append("--since=\(Int(since.timeIntervalSince1970))") }
        history.commits = parse(Shell.data("git", arguments, cwd: root, timeout: 60))
        history.hasRemote =
            Shell.run("git", ["remote"], cwd: root, timeout: 10).trimmedOrNil() != nil
        if history.hasRemote {
            history.unpushed = Set(
                Shell.run(
                    "git",
                    ["rev-list", "--branches", "HEAD", "--not", "--remotes", "-n", "\(commitLimit)"],
                    cwd: root, timeout: 30
                ).split(separator: "\n").map(String.init))
        }
        history.releases = releases(
            Shell.run(
                "git",
                [
                    "log", "HEAD", "--topo-order", "--no-color", "-n", "\(commitLimit)",
                    "--decorate-refs=refs/tags", "--format=%H\(unit)%D",
                ], cwd: root, timeout: 30))
        return history
    }

    private static let record = "\u{1e}"
    private static let unit = "\u{1f}"

    /// `--name-only -z` after a format: each commit is its header, then its paths with a NUL
    /// after each.
    static func parse(_ data: Data) -> [RepositoryCommit] {
        var commits: [RepositoryCommit] = []
        for entry in String(decoding: data, as: UTF8.self).components(separatedBy: record) {
            let fields = entry.components(separatedBy: unit)
            guard fields.count >= 6, fields[0].count >= 7,
                let authored = TimeInterval(fields[2]), let committed = TimeInterval(fields[3])
            else { continue }
            var commit = RepositoryCommit(
                hash: fields[0], short: fields[1], subject: fields[4],
                authoredAt: Date(timeIntervalSince1970: authored),
                committedAt: Date(timeIntervalSince1970: committed))
            commit.paths = fields[5...].joined(separator: unit).components(separatedBy: "\0")
                .map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }
            commits.append(commit)
        }
        return commits
    }

    /// The tag each commit shipped in: walking back from the head, the last tag passed is the
    /// nearest one that holds everything after it.
    static func releases(_ log: String) -> [String: String] {
        var releases: [String: String] = [:]
        var current: String?
        for line in log.split(separator: "\n") {
            let fields = line.components(separatedBy: unit)
            guard let hash = fields.first, !hash.isEmpty else { continue }
            if fields.count > 1,
                let tag = fields[1].split(separator: ",").lazy
                    .map({ $0.trimmingCharacters(in: .whitespaces) })
                    .first(where: { $0.hasPrefix("tag: ") })
            {
                current = String(tag.dropFirst(5))
            }
            if let current { releases[hash] = current }
        }
        return releases
    }
}

/// Placing a repository's commits with the conversations that made them.
enum WorkJoin {
    /// How much of a subject is looked for in a command, folded. Long enough that two commits do
    /// not share it by accident, short enough to survive a message a shell wrapped.
    static let keyLength = 48
    /// A subject shorter than this, folded, says too little to place a commit by on its own.
    static let shortestKey = 12

    /// - Parameter commands: sorted by when they started.
    static func place(
        _ commits: [RepositoryCommit], among commands: [CommitCommand], in root: String,
        rootOf: (String) -> String?
    ) -> [String: WorkLedger.Attribution] {
        guard !commands.isEmpty else { return [:] }
        let starts = commands.map(\.startedAt)
        var placed: [String: WorkLedger.Attribution] = [:]
        for commit in commits {
            let key = String(WorkScan.fold(commit.subject).prefix(keyLength))
            let named = key.count >= shortestKey
            let moments = [commit.authoredAt, commit.committedAt]
            let near = window(
                starts, from: moments.min()!.addingTimeInterval(-WorkLedger.subjectReach),
                to: moments.max()!.addingTimeInterval(WorkLedger.subjectReach))
            let timed = near.filter { index in moments.contains { ran(commands[index], at: $0) } }
            if named {
                let says = { (index: Int) in WorkScan.says(commands[index].folded, key) }
                if let index = timed.first(where: says) ?? near.last(where: says) {
                    placed[commit.hash] = .init(session: commands[index].session, sure: true)
                    continue
                }
            }
            let here = Set(
                timed.filter { commands[$0].directory.flatMap(rootOf) == root }
                    .map { commands[$0].session })
            if here.count == 1, let session = here.first {
                placed[commit.hash] = .init(session: session, sure: false)
            }
        }
        return placed
    }

    /// The commands that started between two moments, as indices: the list is sorted, so the ends
    /// are found by halving rather than by reading every command for every commit.
    private static func window(_ starts: [Date], from: Date, to: Date) -> Range<Int> {
        func firstIndex(notBefore date: Date) -> Int {
            var low = 0
            var high = starts.count
            while low < high {
                let middle = (low + high) / 2
                if starts[middle] < date { low = middle + 1 } else { high = middle }
            }
            return low
        }
        let lower = firstIndex(notBefore: from)
        return lower..<max(lower, firstIndex(notBefore: to.addingTimeInterval(0.001)))
    }

    private static func ran(_ command: CommitCommand, at moment: Date) -> Bool {
        let end = command.endedAt ?? command.startedAt.addingTimeInterval(WorkLedger.openWindow)
        return moment >= command.startedAt.addingTimeInterval(-WorkLedger.slack)
            && moment <= end.addingTimeInterval(WorkLedger.slack)
    }
}
