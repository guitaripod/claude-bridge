import Foundation
import Testing

@testable import tailscode_server

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

private func command(
    _ session: String, _ text: String, at start: TimeInterval, for length: TimeInterval = 4,
    in directory: String? = "/repo"
) -> CommitCommand {
    CommitCommand(
        session: session, startedAt: epoch.addingTimeInterval(start),
        endedAt: epoch.addingTimeInterval(start + length), directory: directory,
        folded: WorkScan.fold(text))
}

private func commit(
    _ hash: String, _ subject: String, at authored: TimeInterval, committed: TimeInterval? = nil
) -> RepositoryCommit {
    RepositoryCommit(
        hash: hash, short: String(hash.prefix(8)), subject: subject,
        authoredAt: epoch.addingTimeInterval(authored),
        committedAt: epoch.addingTimeInterval(committed ?? authored))
}

private func place(_ commits: [RepositoryCommit], _ commands: [CommitCommand])
    -> [String: WorkLedger.Attribution]
{
    WorkJoin.place(
        commits, among: commands.sorted { $0.startedAt < $1.startedAt }, in: "/repo",
        rootOf: { $0 })
}

@Suite("A shell command that commits is told from one that only says the word")
struct WorkCommitCommandTests {
    @Test("git commit in any of the forms an agent types it")
    func commits() {
        #expect(WorkScan.isCommit("git commit -q -m \"Fix the pill\""))
        #expect(WorkScan.isCommit("cd /repo && git add a.swift && git commit -m 'x' -- a.swift"))
        #expect(WorkScan.isCommit("git -C /repo commit --amend --no-edit"))
        #expect(WorkScan.isCommit("git -c user.name=x commit -F - <<'EOF'\nSubject\nEOF"))
        #expect(WorkScan.isCommit("git status;git  commit -m y"))
    }

    @Test("a question about commits, or another tool's verb, makes none")
    func notCommits() {
        #expect(!WorkScan.isCommit("git log --grep commit"))
        #expect(!WorkScan.isCommit("git show HEAD # the last commit"))
        #expect(!WorkScan.isCommit("legit commit -m x"))
        #expect(!WorkScan.isCommit("git commit-tree abc"))
        #expect(!WorkScan.isCommit("gitk commit"))
    }

    @Test("folding keeps letters and digits, so quoting never hides a subject")
    func folding() {
        let subject = "Take a party slot through the provider it names, and say \"which\" one"
        let typed = "git commit -q -m \"Take a party slot through the provider it names, and say \\\"which\\\" one\""
        #expect(WorkScan.says(WorkScan.fold(typed), String(WorkScan.fold(subject).prefix(48))))
        #expect(WorkScan.fold("A-b_C 1.2") == "abc12")
        #expect(WorkScan.fold(String(repeating: "a", count: 9000)).count == WorkScan.foldLimit)
        #expect(!WorkScan.says("abc", ""))
        #expect(WorkScan.says("aab", "ab") && WorkScan.says("xxabc", "abc") && !WorkScan.says("ab", "abc"))
        #expect(WorkScan.says("aaaaab", "aab") && !WorkScan.says("aaaaa", "aab"))
    }
}

@Suite("A commit is placed with the conversation that made it")
struct WorkJoinTests {
    @Test("the conversation whose command names the subject, when it ran")
    func subjectAndTime() {
        let placed = place(
            [commit("aaaaaaaa1", "Fix the model pill wrapping on a narrow phone", at: 102)],
            [
                command("one", "git commit -m 'Fix the model pill wrapping on a narrow phone'", at: 100),
                command("two", "git commit -m 'Count a turn once per revision of its steps'", at: 101),
            ])
        #expect(placed["aaaaaaaa1"] == .init(session: "one", sure: true))
    }

    @Test("a rebase moves the commit's time; the subject still places it")
    func rebased() {
        let placed = place(
            [commit("bbbbbbbb1", "Hold a chat at 120 Hz while it scrolls", at: 5000, committed: 9000)],
            [
                command("far", "git commit -q -m \"Hold a chat at 120 Hz while it scrolls\"", at: 40_000),
                command("other", "git commit -m 'Something else entirely, said at length'", at: 9000),
            ])
        #expect(placed["bbbbbbbb1"] == .init(session: "far", sure: true))
    }

    @Test("no command names it: the only conversation committing there at that second, and said so")
    func timeAlone() {
        let placed = place(
            [commit("cccccccc1", "wip", at: 202)],
            [command("solo", "git commit -F /tmp/message.txt", at: 200)])
        #expect(placed["cccccccc1"] == .init(session: "solo", sure: false))
    }

    @Test("two conversations committing in the same second with no subject to tell them apart place nothing")
    func ambiguous() {
        let placed = place(
            [commit("dddddddd1", "wip", at: 302)],
            [
                command("one", "git commit -F /tmp/a.txt", at: 300),
                command("two", "git commit -F /tmp/b.txt", at: 301),
            ])
        #expect(placed["dddddddd1"] == nil)
    }

    @Test("a commit made when nobody here was committing is nobody's")
    func nobody() {
        let placed = place(
            [commit("eeeeeeee1", "Merge remote-tracking branch 'origin/master'", at: 900_000)],
            [command("one", "git commit -m 'Fix the pill wrapping on a narrow phone'", at: 100)])
        #expect(placed.isEmpty)
    }

    @Test("a command run in another repository is not placed here by its time")
    func otherRepository() {
        let placed = place(
            [commit("ffffffff1", "wip", at: 402)],
            [command("elsewhere", "git commit -F /tmp/a.txt", at: 400, in: "/other")])
        #expect(placed.isEmpty)
    }
}

@Suite("What a repository says about its commits")
struct WorkHistoryTests {
    @Test("a name-only log is read into commits with their paths")
    func parse() {
        let unit = "\u{1f}"
        let record = "\u{1e}"
        let log =
            "\(record)aaaaaaaaaaaa\(unit)aaaaaaaa\(unit)1800000100\(unit)1800000200\(unit)Fix: a subject\(unit)\0\nSources/A.swift\0docs/b c.md\0"
            + "\(record)bbbbbbbbbbbb\(unit)bbbbbbbb\(unit)1800000000\(unit)1800000000\(unit)Second\(unit)\0\n"
        let commits = WorkHistory.parse(Data(log.utf8))
        #expect(commits.count == 2)
        #expect(commits[0].subject == "Fix: a subject")
        #expect(commits[0].paths == ["Sources/A.swift", "docs/b c.md"])
        #expect(commits[0].authoredAt == Date(timeIntervalSince1970: 1_800_000_100))
        #expect(commits[0].committedAt == Date(timeIntervalSince1970: 1_800_000_200))
        #expect(commits[1].paths.isEmpty)
    }

    @Test("a commit shipped in the nearest tag above it; one above every tag shipped in none")
    func releases() {
        let unit = "\u{1f}"
        let log = [
            "h5\(unit)", "h4\(unit)tag: v1.2, tag: nightly", "h3\(unit)", "h2\(unit)tag: v1.1",
            "h1\(unit)",
        ].joined(separator: "\n")
        let releases = WorkHistory.releases(log)
        #expect(releases["h5"] == nil)
        #expect(releases["h4"] == "v1.2")
        #expect(releases["h3"] == "v1.2")
        #expect(releases["h2"] == "v1.1")
        #expect(releases["h1"] == "v1.1")
    }
}

@Suite("The ledger reads transcripts and a real repository")
struct WorkLedgerEndToEndTests {
    private func scratch(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("work-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func line(_ object: [String: Any]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)! + "\n"
    }

    private func stamp(_ date: Date) -> String {
        date.formatted(TranscriptParser.fractionalTimestamp)
    }

    private func use(_ id: String, _ text: String, at date: Date, cwd: String) -> String {
        line([
            "type": "assistant", "cwd": cwd, "timestamp": stamp(date),
            "message": [
                "content": [
                    ["type": "tool_use", "id": id, "name": "Bash", "input": ["command": text]]
                ]
            ],
        ])
    }

    private func result(_ id: String, at date: Date, cwd: String) -> String {
        line([
            "type": "user", "cwd": cwd, "timestamp": stamp(date),
            "message": ["content": [["type": "tool_result", "tool_use_id": id, "content": ""]]],
        ])
    }

    private func git(_ arguments: [String], in repository: URL, at date: Date? = nil) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = repository
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_AUTHOR_NAME"] = "t"
        environment["GIT_AUTHOR_EMAIL"] = "t@example.com"
        environment["GIT_COMMITTER_NAME"] = "t"
        environment["GIT_COMMITTER_EMAIL"] = "t@example.com"
        if let date {
            let seconds = "\(Int(date.timeIntervalSince1970)) +0000"
            environment["GIT_AUTHOR_DATE"] = seconds
            environment["GIT_COMMITTER_DATE"] = seconds
        }
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    @Test("a commit made quietly is found with its conversation, its paths and its tag; a later one arrives on the next look")
    func endToEnd() async throws {
        let projects = try scratch("projects")
        let repository = try scratch("repo")
        let state = try scratch("state").appendingPathComponent("work-ledger.json")
        let root = repository.resolvingSymlinksInPath().path
        git(["init", "-q", "-b", "master"], in: repository)
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        try "one".write(
            to: repository.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        git(["add", "a.swift"], in: repository)
        git(["commit", "-q", "-m", "Fix the pill wrapping on a narrow phone: \"quoted\""], in: repository, at: first)
        git(["tag", "v1.0"], in: repository)

        let session = UUID().uuidString
        let project = projects.appendingPathComponent("-repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let transcript = project.appendingPathComponent("\(session).jsonl")
        try (use(
            "toolu_1",
            "cd \(root) && git commit -q -m \"Fix the pill wrapping on a narrow phone: \\\"quoted\\\"\" -- a.swift",
            at: first.addingTimeInterval(-1), cwd: root)
            + result("toolu_1", at: first.addingTimeInterval(1), cwd: root)
            + use("toolu_2", "git log --grep commit", at: first.addingTimeInterval(5), cwd: root))
            .write(to: transcript, atomically: true, encoding: .utf8)

        let ledger = WorkLedger(root: projects, stateURL: state)
        let name: @Sendable (String) async -> (id: String, title: String, directory: String?)? = {
            (id: $0, title: "The pill", directory: root)
        }
        let answer = await ledger.answer(
            since: nil, limit: 50, session: nil, hash: nil, agents: [], published: name)
        #expect(answer.complete)
        #expect(answer.commits.count == 1)
        let found = try #require(answer.commits.first)
        #expect(found.sessionID == session)
        #expect(found.title == "The pill")
        #expect(found.paths == ["a.swift"])
        #expect(found.files == 1)
        #expect(found.release == "v1.0")
        #expect(found.pushed == nil)
        #expect(found.sure)
        #expect(found.root == root)

        let saved = try JSONCoding.decoder.decode(
            WorkLedger.Saved.self, from: Data(contentsOf: state))
        #expect(saved.commands.count == 1)
        #expect(saved.commands[0].endedAt != nil)

        let second = first.addingTimeInterval(20_000)
        try "two".write(
            to: repository.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        git(["add", "b.swift"], in: repository)
        git(["commit", "-q", "-m", "Count a turn once per revision of its steps"], in: repository, at: second)
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(
            contentsOf: Data(
                use(
                    "toolu_3", "git commit -q -m 'Count a turn once per revision of its steps'",
                    at: second.addingTimeInterval(-1), cwd: root
                ).utf8))
        try handle.close()

        let reopened = WorkLedger(root: projects, stateURL: state)
        let later = await reopened.answer(
            since: nil, limit: 50, session: nil, hash: nil, agents: [], published: name)
        #expect(later.commits.map(\.subject) == [
            "Count a turn once per revision of its steps",
            "Fix the pill wrapping on a narrow phone: \"quoted\"",
        ])
        #expect(later.commits[0].release == nil)

        let one = await reopened.answer(
            since: nil, limit: 50, session: nil, hash: String(found.hash.prefix(7)), agents: [],
            published: name)
        #expect(one.commits.map(\.hash) == [found.hash])
        let hidden = await reopened.answer(
            since: nil, limit: 50, session: nil, hash: nil, agents: [], published: { _ in nil })
        #expect(hidden.commits.isEmpty)
        let recent = await reopened.answer(
            since: second.addingTimeInterval(-60), limit: 50, session: nil, hash: nil, agents: [],
            published: name)
        #expect(recent.commits.count == 1)
    }

    @Test("what is kept forgets commands past their time and transcripts that are gone, and an open call still points at its command")
    func pruning() throws {
        let here = try scratch("kept").appendingPathComponent("a.jsonl")
        try "".write(to: here, atomically: true, encoding: .utf8)
        let saved = WorkLedger.Saved(
            version: WorkLedger.version,
            files: [
                here.path: .init(offset: 10, open: ["old": 0, "new": 1]),
                "/nowhere/gone.jsonl": .init(offset: 5, open: [:]),
            ],
            commands: [
                command("s", "git commit -m old", at: -400 * 86_400),
                command("s", "git commit -m new", at: 0),
            ])
        let kept = WorkLedger.pruned(saved, before: epoch.addingTimeInterval(-86_400))
        #expect(kept.commands.count == 1)
        #expect(kept.files.keys.sorted() == [here.path])
        #expect(kept.files[here.path]?.open == ["new": 0])
        #expect(kept.files[here.path]?.offset == 10)
    }

    @Test("an agent the bridge keeps itself is read from the store, and placed by subject only")
    func agentConversations() {
        let message = Message(
            id: "m", role: .assistant,
            parts: [
                .tool(
                    ToolCall(
                        id: "t", name: "shell",
                        input: "{\"command\":\"git commit -m 'Teach the wall a new trick today'\"}",
                        output: nil, status: .completed)),
                .tool(ToolCall(id: "u", name: "shell", input: "ls", output: nil, status: .completed)),
            ], createdAt: epoch)
        let session = Session(
            id: "agent-1", title: "Wall", directory: "/repo", claudeSessionID: nil, model: "x",
            effort: "high", createdAt: epoch, updatedAt: epoch, messages: [message],
            lastCostUSD: nil, lastTokens: nil, pendingFork: nil)
        let commands = WorkLedger.commands(in: [session])
        #expect(commands.count == 1)
        let placed = place([commit("abababab1", "Teach the wall a new trick today", at: 30)], commands)
        #expect(placed["abababab1"] == .init(session: "agent-1", sure: true))
    }
}
