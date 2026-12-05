import Foundation

/// How an agent winds a conversation back, for the agents that can. Named by the agent's recipe.
enum AgentRewindStyle: String, Sendable, Codable {
    /// opencode's own HTTP API, asked through `opencode api --standalone`: one short-lived
    /// process per question, reading and writing the same store its ACP process does.
    case opencodeAPI
}

/// What the bridge asks of opencode's own API, which says what ACP has no word for: winding a
/// conversation back, the name a conversation goes by, and which sessions are a subagent's.
///
/// opencode snapshots the files a turn changes and can stage a revert to any of the person's
/// messages: the files go back, the messages from there on stay in its store, and its next
/// prompt drops them. None of that is said over ACP, so it is asked of `opencode api`, which
/// answers a request against a private server of its own and exits. The ACP process a
/// conversation runs in reads the same store and honours a revert staged this way.
struct OpencodeAPI: AgentRewinder, AgentTitler, AgentFamily {
    /// How one question is put to opencode: a request, answered with a status and a body.
    typealias Ask = @Sendable (_ method: String, _ path: String, _ body: Data?) async -> Answer?

    struct Answer: Sendable, Equatable {
        var succeeded: Bool
        var body: Data
    }

    let ask: Ask

    init(ask: @escaping Ask) {
        self.ask = ask
    }

    /// The rewinder for the copy of opencode at `executable`, run the way its agent is.
    init(executable: String, prefix: [String], environment: [String: String]) {
        self.init { method, path, body in
            var arguments = prefix + ["api", "--standalone", method, path]
            if let body { arguments += ["--data", String(decoding: body, as: UTF8.self)] }
            return await Self.run(executable, arguments, environment: environment)
        }
    }

    static let pageSize = 50
    static let listPageSize = 1000
    /// Pages read looking for a message before giving up: far more than a conversation's newest
    /// stretch needs, and a bound on a store that never says it ended.
    static let pageLimit = 200

    func isAvailable() async -> Bool {
        guard let answer = await ask("GET", "/api/session?limit=1", nil), answer.succeeded else { return false }
        return (try? JSONDecoder().decode(Envelope<[Unread]>.self, from: answer.body)) != nil
    }

    func prompts(in sessionID: String, since: Date) async throws -> [AgentPrompt] {
        var found: [AgentPrompt] = []
        var cursor: String?
        for _ in 0..<Self.pageLimit {
            let page = try await page(of: sessionID, after: cursor)
            let records = page.data
            found += records.compactMap(\.prompt)
            let oldest = records.compactMap(\.time?.created).min().map(Self.date)
            guard !records.isEmpty, let next = page.cursor?.next, (oldest ?? .distantFuture) >= since
            else { break }
            cursor = next
        }
        return found.filter { $0.createdAt >= since }.sorted { $0.createdAt < $1.createdAt }
    }

    func rewind(_ sessionID: String, to messageID: String) async throws -> [SessionRevert.File] {
        let body = try JSONEncoder().encode(["messageID": messageID])
        let staged: Envelope<Revert> = try await answer(
            "POST", "/api/session/\(sessionID)/revert/stage", body)
        return Self.files(staged.data)
    }

    func restore(_ sessionID: String) async throws {
        _ = try await said("DELETE", "/api/session/\(sessionID)/revert", nil)
    }

    func retitle(_ sessionID: String, to title: String) async throws {
        _ = try await said("PATCH", "/api/session/\(sessionID)", try JSONEncoder().encode(["title": title]))
    }

    /// Every session opencode started for a subagent, and what each of its sessions runs on. Its
    /// list is read to the end: a page that brings nothing is the end, whatever cursor came with it.
    func record() async throws -> AgentRecord {
        var found = AgentRecord()
        var cursor: String?
        for _ in 0..<Self.pageLimit {
            var query = URLComponents()
            query.queryItems =
                [URLQueryItem(name: "limit", value: "\(Self.listPageSize)")]
                + (cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
            let page: Envelope<[Listed]> = try await answer(
                "GET", "/api/session?\(query.percentEncodedQuery ?? "")", nil)
            found.children += page.data.compactMap(\.child)
            for listed in page.data {
                if let setting = listed.setting { found.settings[listed.id] = setting }
            }
            guard !page.data.isEmpty, let next = page.cursor?.next else { break }
            cursor = next
        }
        return found
    }

    func standing(in sessionID: String) async throws -> String? {
        let session: Envelope<Session> = try await answer("GET", "/api/session/\(sessionID)", nil)
        return session.data.revert?.messageID
    }

    private func page(of sessionID: String, after cursor: String?) async throws -> Envelope<[Record]> {
        var query = URLComponents()
        query.queryItems =
            [URLQueryItem(name: "limit", value: "\(Self.pageSize)")]
            + (cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
        return try await answer(
            "GET", "/api/session/\(sessionID)/message?\(query.percentEncodedQuery ?? "")", nil)
    }

    private func answer<T: Decodable>(_ method: String, _ path: String, _ body: Data?) async throws -> T {
        let data = try await said(method, path, body)
        guard let value = try? JSONDecoder().decode(T.self, from: data) else {
            throw AgentRewindFailure(words: "opencode answered in a way this bridge does not read.")
        }
        return value
    }

    private func said(_ method: String, _ path: String, _ body: Data?) async throws -> Data {
        guard let answer = await ask(method, path, body) else {
            throw AgentRewindFailure(words: "opencode did not answer.")
        }
        guard answer.succeeded else { throw AgentRewindFailure(words: Self.refusal(answer.body)) }
        return answer.body
    }

    /// What opencode said when it refused, which it says as an object with a `message`.
    static func refusal(_ body: Data) -> String {
        if let refusal = try? JSONDecoder().decode(Refusal.self, from: body), let words = refusal.message,
            !words.isEmpty
        {
            return "opencode: \(words)"
        }
        return "opencode refused."
    }

    static func files(_ revert: Revert) -> [SessionRevert.File] {
        (revert.files ?? []).map { file in
            SessionRevert.File(
                path: file.file,
                change: file.status.flatMap { SessionRevert.File.changes.contains($0) ? $0 : nil } ?? "modified",
                additions: file.additions ?? 0, deletions: file.deletions ?? 0, patch: file.patch)
        }
    }

    static func date(_ milliseconds: Double) -> Date {
        Date(timeIntervalSince1970: milliseconds / 1000)
    }

    struct Envelope<T: Decodable>: Decodable {
        var data: T
        var cursor: Cursor?
    }

    struct Cursor: Decodable {
        var next: String?
    }

    /// A record whose contents are not looked at.
    struct Unread: Decodable {}

    struct Record: Decodable {
        struct Time: Decodable {
            var created: Double?
        }

        var id: String
        var type: String?
        var text: String?
        var time: Time?

        var prompt: AgentPrompt? {
            guard type == "user", let created = time?.created else { return nil }
            return AgentPrompt(id: id, text: text ?? "", createdAt: OpencodeAPI.date(created))
        }
    }

    struct Session: Decodable {
        var revert: Revert?
    }

    /// A session as opencode lists it, of which its place in a family and what it runs on are read.
    struct Listed: Decodable {
        struct Time: Decodable {
            var created: Double?
        }

        struct Model: Decodable {
            var id: String?
            var providerID: String?
            var variant: String?
        }

        var id: String
        var parentID: String?
        var agent: String?
        var time: Time?
        var model: Model?

        /// The model spelled the way opencode names it over ACP, provider first, and the variant
        /// the session is set to. Nil for a session that has not run on anything yet.
        var setting: AgentSetting? {
            guard let name = model?.id, !name.isEmpty else { return nil }
            let provider = model?.providerID.flatMap { $0.isEmpty ? nil : $0 }
            let variant = model?.variant.flatMap { $0.isEmpty ? nil : $0 }
            return AgentSetting(model: provider.map { "\($0)/\(name)" } ?? name, effort: variant)
        }

        var child: AgentChild? {
            guard let parentID, !parentID.isEmpty else { return nil }
            return AgentChild(
                id: id, parent: parentID, kind: agent, startedAt: time?.created.map(OpencodeAPI.date))
        }
    }

    struct Revert: Decodable {
        struct File: Decodable {
            var file: String
            var status: String?
            var additions: Int?
            var deletions: Int?
            var patch: String?
        }

        var messageID: String
        var files: [File]?
    }

    private struct Refusal: Decodable {
        var message: String?
    }

    static let timeout: TimeInterval = 60

    /// Runs one `opencode api` request to its end and answers what it printed. Nil when it
    /// could not be started or was still going at the deadline, which ends it.
    private static func run(
        _ executable: String, _ arguments: [String], environment: [String: String]
    ) async -> Answer? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
                process.standardInput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                let started = try? Spawning.serialized {
                    let output = Pipe()
                    process.standardOutput = output
                    try process.runAllowingBusyExecutable()
                    return output
                }
                guard let output = started else {
                    continuation.resume(returning: nil)
                    return
                }
                let overdue = DispatchWorkItem {
                    process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: overdue)
                let body = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let ranOut = overdue.isCancelled == false && process.terminationReason == .uncaughtSignal
                overdue.cancel()
                continuation.resume(
                    returning: ranOut ? nil : Answer(succeeded: process.terminationStatus == 0, body: body))
            }
        }
    }
}
