import Foundation

/// An agent's conversations as the agent itself answers for them over ACP: listed with
/// `session/list` and replayed with `session/load`, through one process of the agent that is
/// started on first use and let go when nobody is looking.
actor AcpLibrary: AgentLibrary {
    private let agent: HostedAgent
    private let agents: AgentService
    private let workdir: String
    private let attachments: URL
    private var connection: AcpConnection?
    private var opening: Task<AcpConnection?, Never>?
    /// The agent version that said it keeps no list this bridge can read: asked again once the
    /// agent is another version.
    private var unlisted: String?
    private var reading: Task<Void, Never>?

    init(agent: HostedAgent, agents: AgentService, workdir: String, attachments: URL) {
        self.agent = agent
        self.agents = agents
        self.workdir = workdir
        self.attachments = attachments
    }

    func page(after cursor: String?) async throws -> AgentSessionPage {
        if keepsNoList { return AgentSessionPage() }
        guard let connection = await connected() else {
            if keepsNoList { return AgentSessionPage() }
            throw AcpFailure.notRunning
        }
        do {
            return try await connection.listSessions(cursor: cursor)
        } catch {
            await rest()
            throw error
        }
    }

    /// One reading at a time: the replay arrives on the agent's one line, and two at once would
    /// be told apart by nothing.
    func transcript(of row: AgentConversations.Row) async -> AgentTranscript? {
        let previous = reading
        let work = Task { () -> AgentTranscript? in
            _ = await previous?.value
            return await self.replay(row)
        }
        reading = Task { _ = await work.value }
        return await work.value
    }

    private func replay(_ row: AgentConversations.Row) async -> AgentTranscript? {
        guard let connection = await connected() else { return nil }
        do {
            let replay = try await connection.history(
                sessionID: row.id, directory: row.directory ?? workdir,
                signingInWith: await agents.unattendedSignIn(agent.id))
            if await connection.facts.closesSessions { await connection.closeSession(row.id) }
            let directory = attachments.appendingPathComponent(
                SessionStore.safeFileComponent(row.id), isDirectory: true)
            let outcome = AcpReplay.fold(replay.updates, sessionID: row.id, at: row.updatedAt) { mime, data in
                Self.keepAttachment(mime: mime, data: data, in: directory, session: row.id)
            }
            return AgentTranscript(
                messages: outcome.messages, title: outcome.title, model: replay.facts.currentModel,
                effort: replay.facts.currentEffort)
        } catch {
            return nil
        }
    }

    func delete(_ id: String) async -> Bool {
        guard let connection = await connected(), await connection.facts.deletesSessions else {
            return false
        }
        return (try? await connection.delete(sessionID: id)) != nil
    }

    func rest() async {
        guard let connection else { return }
        self.connection = nil
        await connection.close()
    }

    private var keepsNoList: Bool {
        guard let unlisted else { return false }
        return unlisted == (agent.version ?? unlisted)
    }

    /// The agent process the list and the histories are read through, started and greeted on
    /// first use. Nil for an agent that will not start, and for one that keeps no list.
    private func connected() async -> AcpConnection? {
        if let connection {
            if await connection.isRunning { return connection }
            self.connection = nil
        }
        if keepsNoList { return nil }
        if let opening { return await opening.value }
        let work = Task { await self.open() }
        opening = work
        let opened = await work.value
        opening = nil
        return opened
    }

    private func open() async -> AcpConnection? {
        guard let launch = await agents.launch(for: agent.id, directory: workdir) else { return nil }
        let connection = AcpConnection(launch: launch)
        do {
            try await connection.start()
            let facts = try await connection.initialize()
            guard facts.listsSessions, facts.loadSession else {
                unlisted = agent.version ?? facts.version ?? ""
                await connection.close()
                return nil
            }
            unlisted = nil
            self.connection = connection
            return connection
        } catch {
            await connection.close()
            return nil
        }
    }

    /// Writes a picture the person sent, under the conversation's attachments and named for its
    /// own bytes, so reading the same history again keeps one copy.
    private static func keepAttachment(mime: String, data: Data, in directory: URL, session: String)
        -> FileRef?
    {
        guard !data.isEmpty else { return nil }
        let kind = mime.split(separator: "/").last.map(String.init) ?? "bin"
        let name = "replay-\(AgentChecksum.sha256(of: data).prefix(16)).\(kind)"
        let url = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard (try? data.write(to: url)) != nil else { return nil }
        }
        return FileRef(
            path: url.path, mime: mime, filename: name,
            url: "/attachments/\(SessionStore.safeFileComponent(session))/\(name)")
    }
}
