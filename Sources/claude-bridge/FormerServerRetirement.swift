import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// What a server on this machine answered to one question.
struct FormerServerAnswer: Sendable {
    var status: Int
    var body: Data
}

/// Asks a former server, in its own words, whether a turn is running on it.
///
/// omp-bridge says whether its machine is quiet with its update status. opencode 2 lists every
/// session with something in flight in one map; opencode 1 keeps that map per project, so each
/// project it knows is asked. A server that does not answer, refuses, or answers what the bridge
/// cannot read counts as quiet: only a turn the server itself reports holds a retirement back.
struct FormerServerPulse: Sendable {
    var desk: FormerServerDesk
    /// Sends one request to a server on this machine, nil when nothing answered in time.
    var ask: @Sendable (URLRequest) async -> FormerServerAnswer?

    static func machine(desk: FormerServerDesk) -> FormerServerPulse {
        FormerServerPulse(desk: desk) { request in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = Self.patience
            configuration.timeoutIntervalForResource = Self.patience
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            guard let (body, response) = try? await session.data(for: request),
                let status = (response as? HTTPURLResponse)?.statusCode
            else { return nil }
            return FormerServerAnswer(status: status, body: body)
        }
    }

    func isBusy(_ server: FormerServer) async -> Bool {
        switch server.door.speaks {
        case .ompBridge: return await ompBridgeIsBusy(server)
        case .opencode: return await opencodeIsBusy(server)
        }
    }

    /// The address a server is asked at: the one it was told to listen on, this machine itself
    /// where it listens on every address.
    func address(of server: FormerServer) -> String {
        let bound = server.door.bindKey.flatMap { desk.setting($0, of: server) } ?? ""
        let host = ["", "0.0.0.0", "::", "*"].contains(bound) ? "127.0.0.1" : bound
        let port = desk.setting(server.door.portKey, of: server).flatMap { Int($0) } ?? server.door.port
        return "http://\(host.contains(":") ? "[\(host)]" : host):\(port)"
    }

    private func ompBridgeIsBusy(_ server: FormerServer) async -> Bool {
        guard let status = await object(at: "/update", of: server),
            let busy = status["busy"] as? [String: Any], let quiet = busy["quiet"] as? Bool
        else { return false }
        return !quiet
    }

    private func opencodeIsBusy(_ server: FormerServer) async -> Bool {
        if let active = await object(at: "/api/session/active", of: server),
            let sessions = active["data"] as? [String: Any]
        {
            return Self.holdsATurn(sessions)
        }
        guard let answer = await get("/project", of: server), answer.status == 200,
            let projects = try? JSONSerialization.jsonObject(with: answer.body) as? [[String: Any]]
        else { return false }
        var asked: Set<String> = []
        for worktree in projects.compactMap({ $0["worktree"] as? String }) where asked.insert(worktree).inserted {
            if let sessions = await object(at: "/session/status", directory: worktree, of: server),
                Self.holdsATurn(sessions)
            {
                return true
            }
        }
        return false
    }

    /// Whether a map of session to status, as either opencode writes it, names a session in the
    /// middle of a turn.
    static func holdsATurn(_ sessions: [String: Any]) -> Bool {
        sessions.values.contains { status in
            guard let type = (status as? [String: Any])?["type"] as? String else { return false }
            return ["running", "busy", "retry"].contains(type)
        }
    }

    private func object(at path: String, directory: String? = nil, of server: FormerServer) async -> [String: Any]? {
        guard let answer = await get(path, directory: directory, of: server), answer.status == 200 else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: answer.body) as? [String: Any]
    }

    private func get(_ path: String, directory: String? = nil, of server: FormerServer) async -> FormerServerAnswer? {
        var text = address(of: server) + path
        if let directory, let named = directory.addingPercentEncoding(withAllowedCharacters: Self.plain) {
            text += "?directory=\(named)"
        }
        guard let url = URL(string: text) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: Self.patience)
        if let password = desk.password(of: server) {
            let proof = Data("\(server.door.user):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(proof)", forHTTPHeaderField: "Authorization")
        }
        return await ask(request)
    }

    private static let patience: TimeInterval = 5
    private static let plain = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
}

/// Turns a former server off once nothing is running on it.
///
/// Stopping a server ends the turn it is in the middle of, and a turn started from a device
/// still on the old app may be running at the very moment another device moves. So a server that
/// says it is busy is left up and asked again until it is quiet, by the bridge itself: no device
/// has to come back. What is waiting is kept in a file, so a restart of the bridge carries on,
/// and is let go after a week of never finding the server quiet.
actor FormerServerRetirement {
    private let desk: FormerServerDesk
    private let pulse: FormerServerPulse
    private let file: URL
    private let pause: Duration
    private let now: @Sendable () -> Date
    private let hosts: @Sendable (String) async -> Bool
    private let servers: [FormerServer]
    private var waiting: [String: Date]
    private var watch: Task<Void, Never>?

    /// - Parameter hosts: whether this bridge hosts that agent ready. While it does not, the
    ///   agent's own server is the only one the machine has and stays.
    init(
        desk: FormerServerDesk, pulse: FormerServerPulse, file: URL, pause: Duration = .seconds(20),
        servers: [FormerServer] = FormerServer.all, now: @escaping @Sendable () -> Date = { Date() },
        hosts: @escaping @Sendable (String) async -> Bool
    ) {
        self.desk = desk
        self.pulse = pulse
        self.file = file
        self.pause = pause
        self.now = now
        self.hosts = hosts
        self.servers = servers
        waiting = (try? JSONDecoder().decode([String: Date].self, from: Data(contentsOf: file))) ?? [:]
    }

    /// Picks up what was waiting when the bridge last stopped.
    func resume() {
        if !waiting.isEmpty { startWatching() }
    }

    func report() async -> [FormerServerReport] {
        let desk = desk
        let read = await Task.detached { desk.report() }.value
        return read.map { row in
            row.state == .running && waiting[row.agent] != nil
                ? FormerServerReport(agent: row.agent, state: .busy) : row
        }
    }

    /// Turns the server off, or remembers to as soon as its turn is over. Nil while this bridge
    /// does not host the agent, which leaves everything as it is.
    func retire(_ server: FormerServer) async -> FormerServerReport? {
        guard await hosts(server.agent) else { return nil }
        let desk = desk
        let state = await Task.detached { desk.state(of: server) }.value
        guard state == .running else {
            forget(server.agent)
            return FormerServerReport(agent: server.agent, state: state)
        }
        if await pulse.isBusy(server) {
            remember(server.agent)
            return FormerServerReport(agent: server.agent, state: .busy)
        }
        let report = await Task.detached { desk.retire(server) }.value
        if waiting[server.agent] != nil { Self.log("\(server.agent)'s old server went quiet and is turned off") }
        forget(server.agent)
        return report
    }

    var isWaiting: Bool { !waiting.isEmpty }

    private func remember(_ agent: String) {
        if waiting[agent] == nil {
            waiting[agent] = now()
            save()
            Self.log("\(agent)'s old server is in the middle of a turn; it is turned off once quiet")
        }
        startWatching()
    }

    private func forget(_ agent: String) {
        guard waiting.removeValue(forKey: agent) != nil else { return }
        save()
    }

    private func startWatching() {
        guard watch == nil else { return }
        watch = Task { [weak self] in await self?.askUntilQuiet() }
    }

    private func askUntilQuiet() async {
        while !waiting.isEmpty {
            try? await Task.sleep(for: pause)
            if Task.isCancelled { break }
            for (agent, since) in waiting.sorted(by: { $0.key < $1.key }) {
                guard let server = servers.first(where: { $0.agent == agent }), now().timeIntervalSince(since) < Self.patience else {
                    forget(agent)
                    continue
                }
                _ = await retire(server)
            }
        }
        watch = nil
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(waiting) else { return }
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("[former-servers] \(message)\n".utf8))
    }

    static let patience: TimeInterval = 7 * 86400
}
