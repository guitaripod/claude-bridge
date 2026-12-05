import Foundation

/// An agent on this machine whose own conversations the bridge shows.
struct HostedAgent: Sendable, Equatable {
    var id: String
    var name: String
    var version: String? = nil
}

/// The conversations the agents on this machine hold themselves: every chat somebody had with
/// opencode or Oh My Pi in a terminal, in another app or through this bridge, as the agent lists
/// them over ACP (`session/list`) and replays them (`session/load`).
///
/// This is to an agent what ``TranscriptIndex`` is to Claude Code: the bridge does not own these
/// conversations, it finds them. A conversation keeps the id its agent gave it, so a pin, a
/// bookmark or a last look made against that id anywhere still names it here. Listing is cheap
/// (opencode answers 572 conversations in 70 ms), so the newest page is read every couple of
/// seconds while anybody is looking and the whole list every few minutes; a transcript is read
/// only when somebody opens it, and read again only when the agent's copy has moved.
actor AgentConversations {
    struct Row: Sendable, Equatable {
        var id: String
        var agent: String
        var agentName: String
        var directory: String?
        var title: String?
        var updatedAt: Date
        /// What the conversation runs on, as far as anything said: its library when it listed
        /// the conversation, the agent's own record, or its history the last time it was read.
        var setting: AgentSetting? = nil
    }

    /// What an agent's own record says of its sessions, by session.
    private struct Family {
        var children: [String: AgentChild] = [:]
        var settings: [String: AgentSetting] = [:]
    }

    /// A session an agent started for a subagent of a conversation: listed by the agent like a
    /// conversation, shown to a person under the conversation that started it.
    struct Subagent: Sendable, Equatable {
        var row: Row
        var parent: String
        var kind: String?
        var startedAt: Date?
    }

    /// A conversation's history read from its agent, and the date of the copy that was read.
    struct History: Sendable, Equatable {
        var row: Row
        var messages: [Message]
        var title: String?
        /// The model the agent has the conversation set to, when it said.
        var model: String?
        /// The thinking level it has the conversation set to, when it said.
        var effort: String? = nil

        /// What the conversation runs on: what its row was listed with, and where that is
        /// silent, what the agent said when this history was read.
        var setting: AgentSetting {
            AgentSetting(model: row.setting?.model ?? model, effort: row.setting?.effort ?? effort)
        }
    }

    private let agents: AgentService
    private let workdir: String
    private let attachments: URL
    private var rows: [String: Row] = [:]
    private var subagents: [String: Subagent] = [:]
    private var familySource: (@Sendable (_ agent: String) async -> (any AgentFamily)?)?
    private var libraries: [String: any AgentLibrary] = [:]
    /// The agent each library was made for, as it was last seen hosted.
    private var librarians: [String: HostedAgent] = [:]
    private var failedAt: [String: Date] = [:]
    private var walkedAt: [String: Date] = [:]
    private var listedAt: [String: Date] = [:]
    private var lastInterest = Date.distantPast
    private var histories: [String: History] = [:]
    private var historyOrder: [String] = []
    private var onChange: (@Sendable () -> Void)?
    /// How many open streams belong to apps that show these conversations.
    private var listeners = 0
    /// Names for the conversations their agent left unnamed, by id: what the person first said
    /// in each, kept on disk from the first time the conversation is opened.
    private var names: [String: String]
    private let namesURL: URL
    /// What an earlier server kept about each agent's conversations, as its library last said.
    private var inherited: [String: AgentInheritance] = [:]
    private var onInheritedMarks: (@Sendable ([String: SessionMarks]) async -> Void)?

    /// How long after somebody last asked for the list the newest page keeps being read.
    static let interestWindow: TimeInterval = 90
    static let walkEvery: TimeInterval = 300
    static let readEvery: TimeInterval = 2
    static let retryAfter: TimeInterval = 60
    static let pageLimit = 400
    static let historiesKept = 12
    /// How long after a subagent's session last changed it still reads as at work, while its
    /// conversation's turn runs.
    static let subagentQuiet: TimeInterval = 30
    static let untitled = "Untitled chat"

    init(agents: AgentService, workdir: String, stateDirectory: URL) {
        self.agents = agents
        self.workdir = workdir
        attachments = stateDirectory.appendingPathComponent("attachments", isDirectory: true)
        namesURL = stateDirectory.appendingPathComponent("agent-titles.json")
        names =
            (try? Data(contentsOf: namesURL)).flatMap {
                try? JSONDecoder().decode([String: String].self, from: $0)
            } ?? [:]
    }

    func observe(_ change: @escaping @Sendable () -> Void) { onChange = change }

    /// Answers which of an agent's sessions are a subagent's, in place of the agent's own
    /// record, for a test.
    func use(family source: @escaping @Sendable (_ agent: String) async -> (any AgentFamily)?) {
        familySource = source
    }

    /// Hands over the marks an earlier server kept for an agent's conversations, each time a
    /// listing finds that they moved.
    func observeInheritedMarks(_ take: @escaping @Sendable ([String: SessionMarks]) async -> Void) {
        onInheritedMarks = take
    }

    /// The conversation each id an earlier server listed for this agent is, for an app that
    /// kept something of its own under the old id. The agent is listed first when it has not
    /// been since the bridge started.
    func formerIDs(of agent: String) async -> [String: String] {
        if inherited[agent] == nil, let hosted = await agents.hostedAgents().first(where: { $0.id == agent }) {
            if await list(hosted, whole: true) { onChange?() }
        }
        return inherited[agent]?.formerIDs ?? [:]
    }

    /// An app that shows these conversations opened or closed its stream. While one is open
    /// the list is kept fresh, as it is for a while after a request for it.
    func streamOpened() {
        listeners += 1
        lastInterest = Date()
    }

    func streamClosed() {
        listeners = max(0, listeners - 1)
        lastInterest = Date()
    }

    /// Whether the agent branches a session of its own (`session/fork`), as far as it has said.
    func forks(_ agent: String) async -> Bool { await agents.forksSessions(agent) }

    /// Somebody is looking at the list, so it is kept fresh for a while.
    func noteInterest() { lastInterest = Date() }

    /// Looks once a second at whether a reading is due, which costs nothing when none is. Only
    /// while an app that shows these conversations is looking: the newest page every couple of
    /// seconds, and a whole walk when one is owed. With nobody looking nothing is read and the
    /// agents' processes are let go, so a machine whose apps never ask runs no agent for this.
    func run() async {
        var lastRead = Date.distantPast
        while !Task.isCancelled {
            if listeners > 0 { lastInterest = Date() }
            if isWatched {
                if Date().timeIntervalSince(lastRead) >= Self.readEvery {
                    await refresh(newestOnly: true)
                    lastRead = Date()
                }
            } else {
                await rest()
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private var isWatched: Bool { Date().timeIntervalSince(lastInterest) < Self.interestWindow }

    // MARK: - Reading

    func row(_ id: String) -> Row? { rows[id] }

    /// The conversation's row as its agent lists it right now, for somebody about to read the
    /// conversation: the agent's newest page is read first unless it was a moment ago.
    func currentRow(_ id: String) async -> Row? {
        guard let agent = rows[id].flatMap({ librarians[$0.agent] }) else { return nil }
        lastInterest = Date()
        if Date().timeIntervalSince(listedAt[agent.id] ?? .distantPast) > 1 {
            if await list(agent, whole: false) { onChange?() }
        }
        return rows[id]
    }

    /// When each listed conversation last changed, by id, as its agent says.
    func dates() -> [String: Date] { rows.mapValues(\.updatedAt) }

    /// The listed conversations nothing in the store already stands for.
    func summaries(excluding claimed: Set<String>, hidden: Set<String>) -> [SessionSummary] {
        rows.values.compactMap { row in
            guard !claimed.contains(row.id), !hidden.contains(row.id) else { return nil }
            return Self.summary(row, named: names[row.id])
        }
    }

    static func summary(_ row: Row, named name: String? = nil) -> SessionSummary {
        SessionSummary(
            id: row.id, title: row.title ?? name ?? Self.untitled, directory: row.directory,
            model: "\(row.agent)/\(row.setting?.model ?? AgentService.defaultModelID)",
            effort: row.setting?.effort ?? "",
            createdAt: row.updatedAt, updatedAt: row.updatedAt, agent: row.agent,
            agentName: row.agentName, imported: true)
    }

    /// The conversation as a session a client can read: its row, and its history read from the
    /// agent unless the copy already held is the agent's current one.
    func conversation(_ id: String) async -> Session? {
        guard await currentRow(id) != nil, let history = await history(of: id) else { return nil }
        return Self.session(history)
    }

    static func session(_ history: History) -> Session {
        let row = history.row
        let setting = history.setting
        var session = Session(
            id: row.id, title: history.title ?? row.title ?? Self.untitled,
            directory: row.directory, claudeSessionID: nil,
            model: "\(row.agent)/\(setting.model ?? AgentService.defaultModelID)",
            effort: setting.effort ?? "",
            createdAt: history.messages.first?.createdAt ?? row.updatedAt, updatedAt: row.updatedAt,
            messages: history.messages, lastCostUSD: nil, lastTokens: nil, pendingFork: nil)
        session.agent = row.agent
        session.agentName = row.agentName
        session.agentSessionID = row.id
        session.agentTitled = true
        session.autoTitled = true
        session.imported = true
        session.agentSyncedAt = row.updatedAt
        return session
    }

    /// A conversation's history, read from where its agent keeps it, unless the copy already
    /// held is the agent's current one.
    func history(of id: String) async -> History? {
        guard let row = rows[id] else { return nil }
        if let held = histories[id], held.row.updatedAt >= row.updatedAt { return held }
        guard let transcript = await libraries[row.agent]?.transcript(of: row) else { return nil }
        let current = keepSetting(of: transcript, for: rows[id] ?? row)
        let title = transcript.title ?? current.title ?? name(current, from: transcript.messages)
        let history = History(
            row: current, messages: transcript.messages, title: title, model: transcript.model,
            effort: transcript.effort)
        remember(history)
        return history
    }

    /// Keeps what a reading said the conversation runs on with its row, where nothing listed
    /// the row with that: the list then names the model a conversation was opened on, as the
    /// opened conversation does. Answers the row as it stands.
    private func keepSetting(of transcript: AgentTranscript, for row: Row) -> Row {
        guard rows[row.id] != nil, transcript.model != nil || transcript.effort != nil else { return row }
        var kept = row
        kept.setting = AgentSetting(
            model: row.setting?.model ?? transcript.model, effort: row.setting?.effort ?? transcript.effort)
        guard kept != row else { return row }
        rows[row.id] = kept
        onChange?()
        return kept
    }

    private func remember(_ history: History) {
        let id = history.row.id
        histories[id] = history
        historyOrder.removeAll { $0 == id }
        historyOrder.append(id)
        while historyOrder.count > Self.historiesKept {
            histories[historyOrder.removeFirst()] = nil
        }
    }

    /// The name of a conversation its agent left unnamed: the one already kept, or one made from
    /// what the person first said in it and kept from here on. Nil when they said nothing yet.
    private func name(_ row: Row, from messages: [Message]) -> String? {
        if let kept = names[row.id] { return kept }
        let opening = messages.first { $0.role == .user }?.parts.compactMap { part -> String? in
            guard case .text(let text) = part else { return nil }
            return text
        }.joined(separator: "\n")
        let made = SessionStore.deriveTitle(opening ?? "", fallback: "")
        guard !made.isEmpty else { return nil }
        names[row.id] = made
        saveNames()
        onChange?()
        return made
    }

    private func saveNames() {
        guard let data = try? JSONEncoder().encode(names) else { return }
        try? data.write(to: namesURL, options: .atomic)
    }

    private func dropName(_ id: String) {
        guard names.removeValue(forKey: id) != nil else { return }
        saveNames()
    }

    /// The agent's own id for the session a conversation of its goes on in.
    func sessionToResume(_ id: String, agent: String) async -> String {
        if libraries[agent] == nil, let hosted = await agents.hostedAgents().first(where: { $0.id == agent }) {
            _ = library(for: hosted)
        }
        return await libraries[agent]?.sessionToResume(id) ?? id
    }

    // MARK: - Changing

    /// Deletes a conversation from its agent's own store. False when the agent cannot, in which
    /// case the caller hides it instead.
    func delete(_ id: String) async -> Bool {
        guard let row = rows[id], await libraries[row.agent]?.delete(id) == true else { return false }
        forget(id)
        return true
    }

    /// Takes a conversation off the list at once, for one the store has just deleted.
    func forget(_ id: String) {
        guard rows.removeValue(forKey: id) != nil else { return }
        histories[id] = nil
        historyOrder.removeAll { $0 == id }
        dropName(id)
        onChange?()
    }

    // MARK: - Listing

    /// Reads what the agents list. The newest page is where anything that changed is, so a pass
    /// stops at the first page that told it nothing new; a whole walk, which is also what notices
    /// a conversation deleted elsewhere, is taken when one is due.
    func refresh(newestOnly: Bool) async {
        let hosted = await agents.hostedAgents()
        let known = Set(hosted.map(\.id))
        var changed = false
        for (id, row) in rows where !known.contains(row.agent) {
            rows[id] = nil
            histories[id] = nil
            changed = true
        }
        for (id, held) in subagents where !known.contains(held.row.agent) { subagents[id] = nil }
        for id in libraries.keys where !known.contains(id) {
            librarians[id] = nil
            inherited[id] = nil
            await libraries.removeValue(forKey: id)?.rest()
        }
        for agent in hosted {
            let due = walkedAt[agent.id].map { Date().timeIntervalSince($0) > Self.walkEvery } ?? true
            if await list(agent, whole: due || !newestOnly) { changed = true }
        }
        if changed { onChange?() }
    }

    private func list(_ agent: HostedAgent, whole: Bool) async -> Bool {
        if let failed = failedAt[agent.id], Date().timeIntervalSince(failed) < Self.retryAfter {
            return false
        }
        let library = library(for: agent)
        var changed = false
        var seen: Set<String> = []
        var cursor: String?
        var pages = 0
        var complete = false
        var family: Family? = whole ? await record(of: agent) : nil
        do {
            repeat {
                let page = try await library.page(after: cursor)
                if family == nil, page.rows.contains(where: { isUnplaced($0.id) }) {
                    family = await record(of: agent)
                }
                var news = false
                for listed in page.rows {
                    seen.insert(listed.id)
                    let said = family?.settings[listed.id]
                    if take(listed, from: agent, child: family?.children[listed.id], setting: said) {
                        news = true
                    }
                }
                if news { changed = true }
                cursor = page.nextCursor
                pages += 1
                if cursor == nil { complete = true }
                if !whole, !news { break }
            } while cursor != nil && pages < Self.pageLimit
        } catch {
            failedAt[agent.id] = Date()
            return changed
        }
        failedAt[agent.id] = nil
        listedAt[agent.id] = Date()
        await inherit(from: library, of: agent)
        guard whole || complete else { return changed }
        walkedAt[agent.id] = Date()
        guard complete else { return changed }
        for (id, row) in rows where row.agent == agent.id && !seen.contains(id) {
            rows[id] = nil
            histories[id] = nil
            dropName(id)
            changed = true
        }
        for (id, held) in subagents where held.row.agent == agent.id && !seen.contains(id) {
            subagents[id] = nil
        }
        return changed
    }

    /// A listed session nobody has placed yet, as a person's conversation or as a subagent's.
    private func isUnplaced(_ id: String) -> Bool { rows[id] == nil && subagents[id] == nil }

    /// What the agent's own record says of its sessions: which it started for subagents, and
    /// what each runs on. Empty for an agent that keeps no such record, and when it could not be
    /// asked: a session is then a conversation, as it was before anybody asked, and runs on
    /// whatever was last heard of it.
    private func record(of agent: HostedAgent) async -> Family {
        let family: (any AgentFamily)?
        if let familySource {
            family = await familySource(agent.id)
        } else {
            family = await agents.rewinder(for: agent.id) as? any AgentFamily
        }
        let record = (try? await family?.record()) ?? AgentRecord()
        return Family(
            children: Dictionary(record.children.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            settings: record.settings)
    }

    /// Keeps what the library says an earlier server knew, and hands on the marks when they
    /// are news.
    private func inherit(from library: any AgentLibrary, of agent: HostedAgent) async {
        let said = await library.inheritance()
        let before = inherited[agent.id]
        inherited[agent.id] = said
        guard said.marks != (before?.marks ?? [:]) else { return }
        await onInheritedMarks?(said.marks)
    }

    /// Records one listed conversation and answers whether that told the bridge anything. A
    /// conversation the agent dates no change for keeps the date it was first seen with.
    /// A session the agent started for a subagent is kept apart, and taken off the list when it
    /// stood there before the agent's record was read. What it runs on is what its library
    /// listed it with, else what the agent's record says, else what was last heard of it: a look
    /// at the newest page reads no record, and must not forget what the last one said.
    private func take(
        _ listed: AgentSessionRow, from agent: HostedAgent, child: AgentChild?, setting: AgentSetting?
    ) -> Bool {
        if let directory = listed.directory, Self.same(directory, agents.probePath) { return false }
        let held = rows[listed.id] ?? subagents[listed.id]?.row
        let row = Row(
            id: listed.id, agent: agent.id, agentName: agent.name, directory: listed.directory,
            title: listed.title, updatedAt: listed.updatedAt ?? held?.updatedAt ?? Date(),
            setting: listed.setting ?? setting ?? held?.setting)
        if let child {
            subagents[listed.id] = Subagent(
                row: row, parent: child.parent, kind: child.kind, startedAt: child.startedAt)
            guard rows.removeValue(forKey: listed.id) != nil else { return false }
            histories[listed.id] = nil
            dropName(listed.id)
            return true
        }
        if var known = subagents[listed.id] {
            known.row = row
            subagents[listed.id] = known
            return false
        }
        guard rows[listed.id] != row else { return false }
        rows[listed.id] = row
        return true
    }

    // MARK: - Subagents

    /// What a conversation's agent started under it, newest first. One reads as at work while
    /// the conversation's turn runs and its session changed a moment ago.
    func subagents(of id: String, running: Bool, now: Date = Date()) -> [SubagentSummary] {
        lastInterest = now
        return subagents.values.filter { $0.parent == id }
            .sorted { $0.row.updatedAt > $1.row.updatedAt }
            .map { held in
                let active = running && now.timeIntervalSince(held.row.updatedAt) < Self.subagentQuiet
                return SubagentSummary(
                    id: held.row.id, title: held.row.title ?? "Agent", agentType: held.kind,
                    updatedAt: held.row.updatedAt, active: active, completed: !active,
                    startedAt: held.startedAt)
            }
    }

    /// What a subagent of a conversation did, read from its agent the way a conversation is.
    func subagentMessages(_ id: String, of parent: String) async -> [Message]? {
        guard let held = subagents[id], held.parent == parent else { return nil }
        lastInterest = Date()
        return await libraries[held.row.agent]?.transcript(of: held.row)?.messages
    }

    /// Whether two spellings name one directory, whatever links stand in either.
    private static func same(_ left: String, _ right: String) -> Bool {
        left == right
            || URL(fileURLWithPath: left).resolvingSymlinksInPath().path
                == URL(fileURLWithPath: right).resolvingSymlinksInPath().path
    }

    // MARK: - Libraries

    /// The library an agent's conversations are read from, made anew when the agent is another
    /// version than the one the library was made for: what a version cannot do, the next may.
    private func library(for agent: HostedAgent) -> any AgentLibrary {
        if let held = libraries[agent.id], librarians[agent.id] == agent { return held }
        if let old = libraries[agent.id] { Task { await old.rest() } }
        let made = agents.library(for: agent, workdir: workdir, attachments: attachments)
        libraries[agent.id] = made
        librarians[agent.id] = agent
        return made
    }

    private func rest() async {
        for library in libraries.values { await library.rest() }
    }

    func shutdown() async { await rest() }
}
