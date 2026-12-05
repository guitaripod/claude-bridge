import Foundation

/// Thread-safe fan-out of ``BridgeEvent``s to any number of subscribed SSE clients for one session.
final class Broadcaster: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<BridgeEvent>.Continuation] = [:]
    /// Every event published to this session also flows into the bridge-wide hub, where it gets
    /// a sequence number. Installed at creation; the per-session stream is unchanged.
    var tap: (@Sendable (BridgeEvent) -> Void)?

    var hasSubscribers: Bool {
        lock.withLock { !continuations.isEmpty }
    }

    /// A subscriber that stops reading — a phone that slept, a tunnel that hung — used to hold
    /// every frame of the turn it is missing, unbounded, for as long as the connection stayed
    /// nominally open: one wedged client could pin the whole of a long turn's deltas in memory.
    /// The buffer is bounded to the newest `backlog` frames instead. A client far enough behind
    /// to lose frames has already lost the thread and refetches the turn whole, which every
    /// client does anyway when a stream goes stale.
    static let backlog = 2_048

    func subscribe() -> (id: UUID, stream: AsyncStream<BridgeEvent>) {
        let id = UUID()
        let stream = AsyncStream<BridgeEvent>(bufferingPolicy: .bufferingNewest(Self.backlog)) {
            continuation in
            lock.withLock { continuations[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock { _ = self?.continuations.removeValue(forKey: id) }
            }
        }
        return (id, stream)
    }

    func send(_ event: BridgeEvent) {
        let targets = lock.withLock { Array(continuations.values) }
        for continuation in targets { continuation.yield(event) }
        tap?(event)
    }

    /// Ends one subscriber's stream. An SSE response otherwise never completes,
    /// so a graceful shutdown waits on it forever: the process ignores SIGTERM,
    /// survives its own restart, and a second bridge ends up sharing the store.
    func close(_ id: UUID) {
        let continuation = lock.withLock { continuations.removeValue(forKey: id) }
        continuation?.finish()
    }
}

actor SessionStore {
    private var sessions: [String: Session] = [:]
    private var order: [String] = []
    private var broadcasters: [String: Broadcaster] = [:]
    private var hubTap: (@Sendable (String, BridgeEvent) -> Void)?
    private let runner: ClaudeRunner
    private let defaults: MachineDefaults
    private let storeURL: URL
    private let writer: StoreWriter
    private let projectsDir: String
    let pusher: LiveActivityPusher
    let cardFeed = CardFeed()
    let devicePusher: DevicePusher
    private var hiddenTranscripts: Set<String>
    private var standInModel: String?
    private var marks: MarksLedger
    private var marksDirty = false
    /// Counted, not a set: a `--fork-session` turn resumes its parent's Claude id, so parent and
    /// fork can legitimately hold the same key at once and whichever finishes first must not
    /// declare the other's turn over.
    private var runnerTurnClaudeIDs: [String: Int] = [:]
    /// Sessions with a turn this bridge is running, and the prompts waiting behind them. Two
    /// clients on one session are the normal case, so a second prompt queues rather than starting
    /// a second `claude -p --resume` against the same transcript in the same working directory.
    private var inFlight: Set<String> = []
    /// Conversations with a title call out, so a second turn ending meanwhile does not send
    /// another look at the same messages.
    private var titlingInFlight: Set<String> = []
    /// Conversations whose history this process has already tried to split into chapters, so a
    /// failed split is not asked again every time the chat is read.
    private var backfillTried: Set<String> = []
    private var pendingPrompts: [String: [QueuedPrompt]] = [:]
    /// The messages people queued behind a running turn, per session, in arrival order. Held here
    /// rather than on each device so every client of the conversation sees and can change the
    /// same queue; the journal keeps it across a restart.
    private var sharedQueues: [String: [HeldQueueItem]] = [:]
    /// Sessions whose queue is not draining: a Stop ended the running turn, or a restart brought
    /// the queue back and nobody has said to carry on. Cleared by a new message, an enqueue or a
    /// resume.
    private var pausedQueues: Set<String> = []
    /// The newest ids of queue items that left the queue for a turn, so a retried enqueue does not
    /// run twice and a cancel can tell "already started" from "already gone".
    private var startedQueueIDs: [String: [String]] = [:]
    /// Sessions whose queue came back from the journal at boot, announced once the hub is wired.
    private var restoredQueueIDs: [String] = []
    /// How many turns in a row this bridge has started on its own to finish background work the
    /// previous turn left running. Reset by any prompt a person sends, so the cap only ever counts
    /// unattended continuations.
    private var autoContinues: [String: Int] = [:]
    /// How far each workflow run had got the last time this bridge picked it up, per session. A
    /// run stays orphaned on disk forever once it is abandoned, so a run that has not moved since
    /// it was last continued is left alone — while a long one that keeps advancing keeps being
    /// continued, which is the whole point.
    private var handledOrphans: [String: [String: Int]] = [:]
    /// Sessions asleep until the account has quota again, and when that is.
    private var cooldowns: [String: Date] = [:]
    /// Every stretch of work the pushes wait to see the end of, and the generation of the settle
    /// check each is owed, so a check overtaken by a newer one does nothing.
    private var work = WorkSpans()
    private var settleChecks: [String: Int] = [:]
    /// The same two facts — what is running, what is waiting — written where they survive the
    /// process. Everything above this line is lost the moment the machine stops, which is exactly
    /// when it matters most.
    private var journal: TurnJournal
    private let journalURL: URL
    /// A turn stopped by `abortTurn`, or one that reported an error before it closed — the same two
    /// facts a Live Activity card keeps, tracked here too because a session nobody has ever opened
    /// a card for has no card to ask. Set when a turn opens, consumed by ``lastEndings`` when it
    /// closes.
    private var stoppedTurns: Set<String> = []
    private var failedTurns: Set<String> = []
    private var failedMessages: [String: String] = [:]
    /// What `/sessions/:id/wait` answers once a session is idle, recorded at the same choke points
    /// that settle a Live Activity card. Transient like the rest of this turn-scoped bookkeeping —
    /// a restart loses it, exactly as it loses ``autoContinues`` and everything else above.
    private var lastEndings: [String: LastTurnEnding] = [:]
    /// The wait between attempts each open turn is in, if any — so a client that opens the chat in
    /// the middle of one reads it off the fetch instead of waiting for the next attempt to fail.
    private var retryWaits: [String: RetryWait] = [:]

    private struct QueuedPrompt {
        let prompt: String
        let displayPrompt: String
        let model: String?
        let effort: String?

        var record: QueuedRecord {
            QueuedRecord(
                prompt: prompt, displayPrompt: displayPrompt, model: model, effort: effort)
        }

        init(prompt: String, displayPrompt: String, model: String?, effort: String?) {
            self.prompt = prompt
            self.displayPrompt = displayPrompt
            self.model = model
            self.effort = effort
        }

        init(_ record: QueuedRecord) {
            prompt = record.prompt
            displayPrompt = record.displayPrompt
            model = record.model
            effort = record.effort
        }
    }

    /// What ``send(_:request:)`` did with a prompt. Both outcomes are accepted (202): a client
    /// treats any non-2xx as message-lost and hands the text back to the composer, so refusing a
    /// queued prompt would eat it.
    enum SendOutcome: Sendable, Equatable {
        case started
        case queued(position: Int)
        case unknownSession
    }
    /// Attached after construction (the index is built from the same config, but later), so a
    /// finished turn can report *why* it ended when a goal drove it.
    private weak var index: TranscriptIndex?

    func attach(agents: AgentService) { agentService = agents }

    /// Told what the first ready agent would run, each time the agents change.
    func noteStandIn(_ model: String?) { standInModel = model }

    /// Whether Claude Code is on this machine. Asked each time: somebody may install it while
    /// the bridge runs.
    var hasClaude: Bool { FileManager.default.isExecutableFile(atPath: runner.claudePath) }

    /// The model a conversation that names none runs: what this machine's own Claude would, and
    /// on a machine without Claude Code the first ready agent's, so a chat started there works
    /// instead of failing on a program that is not installed.
    func modelForNewChats() -> String {
        if !hasClaude, let standInModel { return standInModel }
        return defaults.model()
    }

    /// The effort that goes with ``modelForNewChats()``. A hosted agent keeps its own.
    private func effortForNewChats() -> String {
        if !hasClaude, standInModel != nil { return "" }
        return defaults.effort()
    }

    func observeTurnEnds(_ observer: @escaping @Sendable (String, TurnEndNote) async -> Void) {
        turnEndObserver = observer
    }

    func attach(index: TranscriptIndex) {
        self.index = index
    }

    /// Whether an interrupted turn continues on its own when the session has no opinion of its own.
    /// A machine that is left running work unattended wants this; a machine somebody is sitting in
    /// front of does not, which is why it is a decision and not a behaviour.
    private let autoResumeDefault: Bool

    /// The long-lived CLI behind each conversation, and the turn each one currently has open. A
    /// process outlives its turns so the work a turn leaves running in the background outlives it
    /// too; it is let go once it has been idle for ``processTTL`` with nothing running.
    private var processes: [String: ClaudeProcess] = [:]
    /// The ACP agents this machine runs besides Claude, attached after construction.
    private var agentService: AgentService?
    /// One agent process per conversation with an agent, kept between turns like Claude's.
    private var agentConnections: [String: AcpConnection] = [:]
    private var agentSessionFacts: [String: AcpSessionFacts] = [:]
    private var agentTranslators: [String: AcpTranslator] = [:]
    /// The model and level each agent connection was last set to, so a turn changes them only
    /// when the person did.
    private var agentChoices: [String: AgentChoice] = [:]
    /// The last reading each agent gave of its session's window.
    private var agentWindows: [String: AgentWindow] = [:]
    /// When each agent conversation's last turn here ended, for the short while its agent is
    /// still writing that turn down.
    private var agentTurnClosedAt: [String: Date] = [:]
    /// Names given to a hosted agent's conversation while a turn ran, owed to the agent.
    private var namesOwed: [String: String] = [:]
    /// The turn each agent's open prompt is feeding, by when that turn began. An agent that asks
    /// the person something stays inside one prompt across the turn that asked and the turn the
    /// answer starts, so the prompt's end closes whichever of them it is feeding and no other.
    private var agentPromptTurns: [String: Date] = [:]
    /// Turns waiting for the agent's open prompt to end before they send one of their own.
    private var agentPromptWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    /// The question each agent is waiting on, asked on a card its turn ended with.
    private var agentQuestions: [String: HeldQuestion] = [:]
    /// What each agent's open turn is waiting on the person's leave for.
    private var agentPermissions: [String: [HeldPermission]] = [:]
    /// Conversations last written to by an app that shows permission cards.
    private var showsPermissionCards: Set<String> = []
    /// Told when a turn ends, with the session and how it ended: the scheduler's ear.
    private var turnEndObserver: (@Sendable (String, TurnEndNote) async -> Void)?
    /// The brief an expert's conversation starts every process with, asked of the expert store.
    private var briefProvider: (@Sendable (String, String) async -> String?)?
    private var openTurns: [String: OpenTurn] = [:]
    private let processTTL: TimeInterval
    /// How many idle processes are kept at once. Each is a whole CLI in memory; past this the
    /// least recently used goes, whatever its keep.
    private let processPool: Int
    /// How long an interrupted turn is given to close before its process is ended outright — a
    /// tool that will not die under the CLI's own interrupt is not one to wait on forever.
    private let abortGrace: TimeInterval
    /// How long a turn whose process has never written a line is given before the launch is called
    /// failed. A CLI that is going to speak speaks in seconds; one that never does is wedged on
    /// startup — loading a transcript it cannot load, or waiting on something nobody will answer —
    /// and the turn it holds open would otherwise never close.
    private let launchTimeout: TimeInterval
    /// How long an open turn may go without a single line from its process before the process is
    /// ended and the turn closed. Generous on purpose: one foreground tool call can run for a very
    /// long time without the CLI saying anything, and ending a turn that is merely slow is worse
    /// than leaving a wedged one a while longer.
    private let turnSilenceTTL: TimeInterval
    /// How long a background shell past its budget must show no CPU time and no output before
    /// the bridge ends it. Zero leaves stuck shells to the person, reported but running.
    private let stallWindow: TimeInterval

    private struct OpenTurn {
        var assembler: Assembler
        let startedAt: Date
        let turnClaudeID: String
        let resume: String?
        var reportedSessionID: String?
    }

    init(
        runner: ClaudeRunner, defaults: MachineDefaults, storeURL: URL,
        projectsDir: String = "", pusher: LiveActivityPusher = LiveActivityPusher(client: nil),
        devicePusher: DevicePusher = DevicePusher(client: nil, devicesURL: nil),
        autoResumeDefault: Bool = false, processTTL: TimeInterval = 1800, processPool: Int = 4,
        abortGrace: TimeInterval = 10, launchTimeout: TimeInterval = 300,
        turnSilenceTTL: TimeInterval = 7200, stallWindow: TimeInterval = ClaudeProcess.stallWindow
    ) {
        self.autoResumeDefault = autoResumeDefault
        self.stallWindow = stallWindow
        self.processTTL = processTTL
        self.processPool = max(1, processPool)
        self.abortGrace = abortGrace
        self.launchTimeout = launchTimeout
        self.turnSilenceTTL = turnSilenceTTL
        self.pusher = pusher
        self.devicePusher = devicePusher
        self.runner = runner
        self.defaults = defaults
        self.storeURL = storeURL
        writer = StoreWriter(url: storeURL)
        self.projectsDir = projectsDir
        journalURL = TurnJournal.url(besides: storeURL)
        journal = TurnJournal.load(from: journalURL)
        hiddenTranscripts = Self.loadHidden(from: Self.hiddenURL(for: storeURL))
        marks = MarksLedger.load(
            from: Self.marksURL(for: storeURL), legacySaved: Self.savedURL(for: storeURL))
        let stored = Self.loadStored(from: storeURL)
        for session in stored {
            sessions[session.id] = session
            order.append(session.id)
        }
        writer.noteLoaded(stored)
        let restored = Self.restoredQueues(journal: &journal, sessions: sessions)
        sharedQueues = restored.items
        pausedQueues = Set(restored.ids)
        restoredQueueIDs = restored.ids
        if restored.rewritten { journal.write(to: journalURL) }
    }

    /// Brings the journaled queues back, all of them paused: after a restart or a crash nothing
    /// runs unattended, and the clients offer Resume. A queue whose session is gone is dropped.
    private static func restoredQueues(
        journal: inout TurnJournal, sessions: [String: Session]
    ) -> (items: [String: [HeldQueueItem]], ids: [String], rewritten: Bool) {
        var items: [String: [HeldQueueItem]] = [:]
        var changed = false
        for (id, queue) in journal.queues.sorted(by: { $0.key < $1.key }) {
            guard sessions[id] != nil, !queue.items.isEmpty else {
                journal.queues[id] = nil
                changed = true
                continue
            }
            items[id] = queue.items
            if !queue.paused {
                journal.queues[id]?.paused = true
                changed = true
            }
        }
        return (items, items.keys.sorted(), changed)
    }

    func list(
        activeClaudeIDs: Set<String> = [], transcriptDates: [String: Date] = [:],
        agents: [String: AgentActivity] = [:], settings: [String: TranscriptSettings] = [:],
        lastWords: [String: String] = [:], agentDates: [String: Date] = [:]
    ) -> [SessionSummary] {
        order.compactMap { id -> SessionSummary? in
            guard let session = sessions[id] else { return nil }
            var summary = session.summary
            let claudeID = session.claudeSessionID ?? session.id
            // A turn this bridge is running IS liveness, regardless of transcript recency: a
            // single tool can run quietly for ten minutes, and the row must not flicker to idle
            // while the process the bridge spawned is still working.
            summary.active = activeClaudeIDs.contains(claudeID)
                || inFlight.contains(id)
                || (runnerTurnClaudeIDs[claudeID] ?? 0) > 0
            // The record says what the session was created with; the transcript says what
            // answered last. A `/model` typed into a terminal only exists in the transcript.
            if let observed = settings[claudeID] {
                if let model = observed.model { summary.model = model }
                summary.effort = Self.reconciledEffort(
                    stored: summary.effort, observed: observed.effort)
            }
            if let working = agents[claudeID] {
                summary.agents = working.count
                summary.agentTask = working.task
            }
            if let fresh = transcriptDates[claudeID], fresh > summary.updatedAt {
                summary.updatedAt = fresh
            }
            if let agentID = session.agentSessionID, let moved = agentDates[agentID],
                agentCopyMoved(session, to: moved)
            {
                summary.updatedAt = moved
            }
            if let interruption = session.interruption, !interruption.isResumed {
                summary.interrupted = true
            }
            if (autoContinues[id] ?? 0) > 0, summary.active == true {
                summary.resuming = true
            }
            if summary.turnOpen != true, let work = carriedWork[id] {
                summary.backgroundTasks = work.tasks
                summary.backgroundTask = work.task
                summary.backgroundSince = work.since
                summary.backgroundStalled = work.stalled
            }
            summary.lastWords = summary.active == true ? nil : lastWords[claudeID]
            return summary
        }
        .sorted { $0.updatedAt > $1.updatedAt }
    }

    func get(_ id: String) -> Session? { sessions[id] }

    /// The conversations with ACP agents, whose only transcript is this store.
    func agentConversations() -> [Session] { sessions.values.filter { $0.agent != nil } }

    // MARK: - An agent's own copy

    /// How far the agent's date may sit past the bridge's before its copy counts as moved. A
    /// conversation from before the bridge kept the date is given a minute: its agent stamped
    /// its own bookkeeping after the last turn here, and that is not somebody else writing.
    private static let agentCopySlack: TimeInterval = 1
    private static let agentCopyGrandfatherSlack: TimeInterval = 60
    /// How long after a turn here the agent's bookkeeping (a title, a summary) is still taken
    /// for the end of that turn.
    private static let agentSettleWindow: TimeInterval = 15

    /// Whether the agent's copy of a conversation was written by somebody else since this bridge
    /// last read it: continued in the agent's own terminal, or by an app that reaches the agent
    /// directly. Never while a turn runs here, since that turn is what is moving it.
    func agentCopyMoved(_ session: Session, to date: Date) -> Bool {
        guard session.agent != nil, !inFlight.contains(session.id), agentQuestions[session.id] == nil else {
            return false
        }
        guard let synced = session.agentSyncedAt else {
            return date.timeIntervalSince(session.updatedAt) > Self.agentCopyGrandfatherSlack
        }
        return date.timeIntervalSince(synced) > Self.agentCopySlack
    }

    func agentCopyMoved(_ id: String, to date: Date) -> Bool {
        sessions[id].map { agentCopyMoved($0, to: date) } ?? false
    }

    /// Takes the dates the agents list for their conversations. A date stamped just after a turn
    /// here ended is that turn settling in the agent's own store, and is recorded as read.
    func noteAgentDates(_ dates: [String: Date], now: Date = Date()) {
        guard !agentTurnClosedAt.isEmpty else { return }
        var absorbed = false
        for (id, closed) in agentTurnClosedAt {
            guard now.timeIntervalSince(closed) <= Self.agentSettleWindow else {
                agentTurnClosedAt[id] = nil
                continue
            }
            guard let agentID = sessions[id]?.agentSessionID, let date = dates[agentID],
                date > (sessions[id]?.agentSyncedAt ?? .distantPast),
                date.timeIntervalSince(closed) <= Self.agentSettleWindow
            else { continue }
            sessions[id]?.agentSyncedAt = date
            absorbed = true
        }
        if absorbed { persist() }
    }

    /// Brings a conversation up to its agent's copy: what was said elsewhere is added after what
    /// this bridge holds, and nothing it holds is rewritten. Answers whether anything was new.
    @discardableResult
    func mergeAgentHistory(_ id: String, _ history: AgentConversations.History) -> Bool {
        guard var session = sessions[id], session.agent != nil, !inFlight.contains(id),
            agentQuestions[id] == nil
        else { return false }
        let date = history.row.updatedAt
        session.agentSyncedAt = max(date, session.agentSyncedAt ?? .distantPast)
        guard let merged = AgentHistoryMerge.merged(held: session.messages, read: history.messages)
        else {
            sessions[id] = session
            persist()
            return false
        }
        let known = Dictionary(session.messages.map { ($0.id, $0) }) { first, _ in first }
        session.messages = merged
        session.updatedAt = max(session.updatedAt, date)
        if session.customTitle != true, let title = history.title ?? history.row.title,
            session.title != title
        {
            session.title = title
            session.agentTitled = true
        }
        sessions[id] = session
        persist()
        let broadcaster = broadcaster(for: id)
        for message in merged where known[message.id] != message {
            broadcaster.send(.messageUpserted(message))
        }
        return true
    }

    // MARK: - Winding a conversation back

    enum RevertOutcome: Sendable, Equatable {
        case reverted(SessionRevert)
        case restored
        case unknownSession
        /// A turn holds the conversation, or another revert is under way: asked again in a
        /// moment, it may go through.
        case busy
        case refused(String)
    }

    static let cannotRevert = "This conversation's agent cannot wind it back."
    static let revertNeedsAnswer = "The agent is waiting on an answer. Answer or dismiss its question first."
    static let revertNotAPrompt = "A conversation is wound back to one of your own messages."
    static let revertNotHeld =
        "The agent holds no record of that message, so it cannot be wound back to. Pick the message before or after it."

    /// Conversations whose agent is being asked to wind them back, or to undo that, right now.
    /// A message sent meanwhile waits in the queue and starts once the agent has answered.
    private var rewinding: Set<String> = []

    /// Answers what winds an agent's conversations back, in place of asking the agents on the
    /// machine.
    private var rewinderSource: (@Sendable (_ agent: String) async -> (any AgentRewinder)?)?

    func windBack(with source: @escaping @Sendable (_ agent: String) async -> (any AgentRewinder)?) {
        rewinderSource = source
    }

    private func rewinder(for agent: String) async -> (any AgentRewinder)? {
        if let rewinderSource { return await rewinderSource(agent) }
        return await agentService?.rewinder(for: agent)
    }

    /// Whether the conversation's agent can wind it back.
    func canRevert(_ session: Session) async -> Bool {
        guard let agent = session.agent else { return false }
        return await rewinder(for: agent) != nil
    }

    /// Whether a message for the conversation waits its turn and does not start now.
    private func holdsMessages(_ id: String) -> Bool {
        inFlight.contains(id) || rewinding.contains(id)
    }

    /// Winds a conversation back to one of the person's messages: it and everything after it
    /// are set aside, and the agent puts the files it changed since back as they were. Nothing
    /// is dropped yet. A second revert further back replaces the first.
    func revert(_ id: String, to messageID: String) async -> RevertOutcome {
        guard let agent = sessions[id]?.agent else {
            return sessions[id] == nil ? .unknownSession : .refused(Self.cannotRevert)
        }
        guard let rewinder = await rewinder(for: agent) else { return .refused(Self.cannotRevert) }
        guard let session = sessions[id] else { return .unknownSession }
        guard let agentSession = session.agentSessionID else { return .refused(Self.cannotRevert) }
        guard !holdsMessages(id) else { return .busy }
        guard agentQuestions[id] == nil else { return .refused(Self.revertNeedsAnswer) }
        guard let index = session.messages.firstIndex(where: { $0.id == messageID }),
            session.messages[index].role == .user
        else { return .refused(Self.revertNotAPrompt) }
        rewinding.insert(id)
        defer { endRewind(id) }
        do {
            let prompts = try await rewinder.prompts(
                in: agentSession, since: AgentPromptMatch.readFrom(session.messages, at: index))
            guard
                let agentMessage = AgentPromptMatch.agentID(
                    for: index, in: session.messages, among: prompts)
            else { return .refused(Self.revertNotHeld) }
            let files = try await rewinder.rewind(agentSession, to: agentMessage)
            let revert = SessionRevert(messageID: messageID, files: files, agentMessageID: agentMessage)
            guard standRevert(id, revert) else { return .unknownSession }
            return .reverted(revert)
        } catch let failure as AgentRewindFailure {
            return .refused(failure.words)
        } catch {
            return .refused(String(describing: error))
        }
    }

    /// Undoes the standing revert: what it set aside is in effect again and the files are as
    /// the agent left them. A conversation with none standing is already there.
    func restoreRevert(_ id: String) async -> RevertOutcome {
        guard let session = sessions[id] else { return .unknownSession }
        guard session.revert != nil else { return .restored }
        guard let agent = session.agent, let agentSession = session.agentSessionID,
            let rewinder = await rewinder(for: agent)
        else { return .refused(Self.cannotRevert) }
        guard !holdsMessages(id) else { return .busy }
        rewinding.insert(id)
        defer { endRewind(id) }
        do {
            try await rewinder.restore(agentSession)
            standRevert(id, nil)
            return .restored
        } catch let failure as AgentRewindFailure {
            return .refused(failure.words)
        } catch {
            return .refused(String(describing: error))
        }
    }

    /// Records what the agent just did to the conversation and tells every client. The agent
    /// stamped its copy in doing it, which is this bridge's own doing and nobody else's.
    @discardableResult
    private func standRevert(_ id: String, _ revert: SessionRevert?) -> Bool {
        guard let session = sessions[id],
            revert.map({ standing in session.messages.contains { $0.id == standing.messageID } }) ?? true
        else { return false }
        sessions[id]?.revert = revert
        sessions[id]?.agentSyncedAt = Date()
        persist()
        broadcaster(for: id).send(.revert(revert))
        return true
    }

    private func endRewind(_ id: String) {
        rewinding.remove(id)
        drainQueueIfIdle(id)
    }

    /// Makes the standing revert final here, as the agent makes it final in its own store the
    /// moment it is prompted again: what was set aside leaves the transcript, and every client
    /// is told from which message on.
    private func commitRevert(_ id: String) {
        guard var session = sessions[id], let revert = session.revert else { return }
        session.revert = nil
        if let boundary = session.messages.firstIndex(where: { $0.id == revert.messageID }) {
            session.messages.removeSubrange(boundary...)
        }
        let rechaptered = ChapterBook.cut(&session)
        sessions[id] = session
        persist()
        broadcaster(for: id).send(.revertCommitted(messageID: revert.messageID))
        if rechaptered { publishChapters(id) }
    }

    /// Brings a revert standing here in line with the agent's own word on it, for a
    /// conversation somebody went on with in the agent's own terminal: a message sent there
    /// made the revert final, and an undo there brought everything back. Either way the agent
    /// no longer holds it, and whether it still holds the message says which it was.
    func followAgentRevert(_ id: String) async {
        guard let session = sessions[id], let revert = session.revert, let agent = session.agent,
            let agentSession = session.agentSessionID, let agentMessage = revert.agentMessageID,
            let index = session.messages.firstIndex(where: { $0.id == revert.messageID }),
            !holdsMessages(id), let rewinder = await rewinder(for: agent)
        else { return }
        let undone: Bool
        do {
            guard try await rewinder.standing(in: agentSession) == nil else { return }
            undone = try await rewinder.prompts(
                in: agentSession, since: AgentPromptMatch.readFrom(session.messages, at: index)
            ).contains { $0.id == agentMessage }
        } catch {
            return
        }
        guard sessions[id]?.revert == revert, !holdsMessages(id) else { return }
        if undone {
            sessions[id]?.revert = nil
            persist()
            broadcaster(for: id).send(.revert(nil))
        } else {
            commitRevert(id)
        }
    }

    /// The agent's own copies a conversation stands for, so deleting it here can delete them
    /// there too and they do not come back as conversations found in the agent's list.
    func agentCopies(of id: String) -> [String] {
        guard let session = sessions[id], session.agent != nil else { return [] }
        var copies = [session.agentSessionID].compactMap { $0 }
        if session.imported == true, !copies.contains(session.id) { copies.append(session.id) }
        return copies
    }

    /// The conversations bookmarked on this machine.
    func saved() -> Set<String> { marks.savedIDs }

    /// Records what a person decided about a conversation. Kept beside the store rather than
    /// inside a session record so a transcript the bridge has only discovered can be marked
    /// without being adopted into a store that would then own its title. The bookmark is also
    /// written where a downgraded bridge reads it.
    @discardableResult
    func applyMarks(_ id: String, _ change: MarkChange, updatedAt: Date?, now: Date = Date())
        -> Bool
    {
        let bookmarked = marks.savedIDs
        guard marks.apply(change, to: id, updatedAt: updatedAt, now: now) else { return false }
        persistMarks(bookmarkedBefore: bookmarked)
        return true
    }

    /// Takes in the marks a server that hosted an agent before this bridge kept for the agent's
    /// conversations. Each mark goes to its later decision, so this is safe to repeat for as
    /// long as that server is still written to.
    func inheritMarks(_ inherited: [String: SessionMarks], now: Date = Date()) {
        let bookmarked = marks.savedIDs
        guard marks.merge(inherited, now: now) else { return }
        persistMarks(bookmarkedBefore: bookmarked)
    }

    /// The read marks held for conversations by id, whoever hosts them.
    func readMarks(of ids: [String], now: Date = Date()) -> [String: Date] {
        let (found, moved) = marks.readMarks(of: ids, now: now)
        if moved { marksDirty = true }
        return found
    }

    /// The same rows, each carrying what the person decided about it. Applied to the whole
    /// listing rather than inside ``list(activeClaudeIDs:transcriptDates:agents:settings:lastWords:)``,
    /// because half of a listing is transcripts the store has never adopted.
    func stampingMarks(_ summaries: [SessionSummary], now: Date = Date()) -> [SessionSummary] {
        if marks.noteListed(summaries.map(\.id), now: now) { marksDirty = true }
        return summaries.map { marks.stamping($0, now: now) }
    }

    /// Forgets the marks of conversations nothing has listed for a month, and writes down the
    /// sightings that kept the others alive.
    func pruneMarks(listed: Set<String>, now: Date = Date()) {
        let dropped = marks.prune(listed: listed, now: now)
        if dropped || marksDirty { persistMarks() }
    }

    /// Claude session ids already represented by a stored session, plus transcripts the user
    /// deleted — both are excluded from transcript discovery.
    func excludedTranscriptIDs() -> (claimed: Set<String>, hidden: Set<String>) {
        var claimed = Set(sessions.keys)
        for session in sessions.values {
            if let claudeID = session.claudeSessionID { claimed.insert(claudeID) }
            if let priors = session.priorClaudeSessionIDs { claimed.formUnion(priors) }
            if let agentID = session.agentSessionID { claimed.insert(agentID) }
        }
        return (claimed, hiddenTranscripts)
    }

    /// Materializes a discovered transcript as a stored session so it can be resumed, forked,
    /// or cleared. The session keeps the Claude session id as its own id, so client-held ids
    /// stay valid across adoption.
    func adopt(_ session: Session) -> Session {
        if let existing = sessions[session.id] { return existing }
        sessions[session.id] = session
        order.insert(session.id, at: 0)
        persistNow()
        return session
    }

    func hideTranscript(_ id: String) {
        hiddenTranscripts.insert(id)
        persistHidden()
    }

    func create(_ request: CreateRequest, features: [String]? = nil) -> Session {
        let now = Date()
        var session = Session(
            id: UUID().uuidString,
            title: request.title ?? "New chat",
            directory: Self.normalizedDirectory(request.directory),
            claudeSessionID: nil,
            model: request.model ?? modelForNewChats(),
            effort: request.effort ?? (request.model == nil ? effortForNewChats() : defaults.effort()),
            createdAt: now, updatedAt: now, messages: [], lastCostUSD: nil, lastTokens: nil,
            pendingFork: nil)
        session.clientFeatures = features
        sessions[session.id] = session
        order.insert(session.id, at: 0)
        persistNow()
        return session
    }

    /// Branches a session: a new session seeded with the source's history and resumable id, flagged
    /// to run its first turn with `--fork-session` so Claude diverges instead of mutating the parent.
    func fork(_ id: String) -> Session? {
        guard let source = sessions[id] else { return nil }
        let now = Date()
        var session = Session(
            id: UUID().uuidString,
            title: "Fork of \(source.title)",
            directory: source.directory,
            claudeSessionID: source.claudeSessionID,
            model: source.model,
            effort: source.effort,
            createdAt: now, updatedAt: now,
            messages: source.messages,
            lastCostUSD: source.lastCostUSD, lastTokens: source.lastTokens,
            pendingFork: source.claudeSessionID != nil ? true : nil,
            chapters: ChapterBook.forked(source.chapters, title: "Fork of \(source.title)"),
            chaptersRevision: source.chaptersRevision)
        session.agent = source.agent
        session.agentName = source.agentName
        session.agentForkOf = source.agent == nil ? nil : source.agentSessionID
        sessions[session.id] = session
        order.insert(session.id, at: 0)
        persistNow()
        return session
    }

    func rename(_ id: String, title: String) -> Bool {
        guard var session = sessions[id] else { return false }
        let prior = session.title
        session.title = title
        session.customTitle = true
        let rechaptered = ChapterBook.renamed(&session, to: title, by: .person, priorTitle: prior)
        sessions[id] = session
        persistNow()
        if rechaptered { publishChapters(id) }
        toCard { await $0.retitle(sessionID: id, title: title) }
        writeNameBack(id, title)
        return true
    }

    /// Writes the name a person gave a hosted agent's conversation where the agent keeps its
    /// own, for an agent that names its conversations (``AgentTitler``). The name here stands
    /// whatever the agent answers, so it is asked once and not waited on; asked while a turn
    /// runs it would race the agent's own naming of the conversation, so it waits for the turn.
    private func writeNameBack(_ id: String, _ title: String) {
        guard let agent = sessions[id]?.agent, let theirs = sessions[id]?.agentSessionID else { return }
        guard openTurns[id] == nil else {
            namesOwed[id] = title
            return
        }
        namesOwed[id] = nil
        Task { [weak self] in
            guard let titler = await self?.rewinder(for: agent) as? any AgentTitler else { return }
            try? await titler.retitle(theirs, to: title)
        }
    }

    /// A turn ended: a name given while it ran is written back now.
    private func writeOwedName(_ id: String) {
        guard let title = namesOwed[id] else { return }
        writeNameBack(id, title)
    }

    /// The agent's own session a hosted agent's conversation goes on in and whether its turn
    /// runs, for reading what the agent started under it. Nil for Claude Code's own.
    func agentSession(of id: String) -> (session: String, running: Bool)? {
        guard let session = sessions[id], session.agent != nil, let theirs = session.agentSessionID
        else { return nil }
        return (theirs, openTurns[id] != nil)
    }

    /// Every conversation with a turn this bridge is holding a slot for, running or queued.
    func sessionsInFlight() -> Set<String> { inFlight }

    /// Every conversation the journal says had a turn open when this process last stopped.
    func journaledSessions() -> Set<String> { Set(journal.turns.keys) }

    /// Deletes a conversation and settles a turn it still had open, after the conversation is
    /// gone so nothing is saved, titled or continued for it: the process is dropped before its
    /// exit can close that turn, so the turn used to stay open for good, and the machine read as
    /// busy, keeping a waiting update from ever restarting it.
    func delete(_ id: String) {
        pendingPrompts[id] = nil
        discardQueue(id)
        namesOwed[id] = nil
        sessions[id] = nil
        closeTurn(id, fallback: nil)
        inFlight.remove(id)
        removeAttachments(of: id)
        order.removeAll { $0 == id }
        broadcasters[id] = nil
        dropProcess(id)
        dropAgentConnection(id)
        agentWindows[id] = nil
        persistNow()
        forgetMarks(id)
    }

    /// A deleted conversation's uploads go with it: they were kept beyond the conversation, and
    /// served to anyone asking for the old path, for as long as the machine lived.
    private func removeAttachments(of id: String) {
        let dir = storeURL.deletingLastPathComponent()
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent(Self.safeFileComponent(id), isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    /// A deleted conversation takes its queue, and the files kept for it, with it.
    private func discardQueue(_ id: String) {
        for held in sharedQueues.removeValue(forKey: id) ?? [] { removeFiles(of: held) }
        pausedQueues.remove(id)
        startedQueueIDs[id] = nil
        guard journal.queues.removeValue(forKey: id) != nil else { return }
        journal.write(to: journalURL)
    }

    /// A deleted conversation takes its marks with it, the bookmark file included.
    private func forgetMarks(_ id: String) {
        let bookmarked = marks.savedIDs
        guard marks.remove(id) else { return }
        persistMarks(bookmarkedBefore: bookmarked)
    }

    /// Every transcript id a session has owned — its current and prior Claude
    /// ids, plus its own id when that is itself a transcript. Deleting a session
    /// hides all of them so a rotated or compacted transcript can't resurface as
    /// a "discovered" card once its owner is gone.
    func ownedTranscriptIDs(_ id: String) -> Set<String> {
        var ids: Set<String> = [id]
        if let session = sessions[id] {
            if let claude = session.claudeSessionID { ids.insert(claude) }
            if let priors = session.priorClaudeSessionIDs { ids.formUnion(priors) }
        }
        return ids
    }

    /// Resets a session to a fresh Claude conversation (drops history and the resumable id).
    func clear(_ id: String) {
        guard var session = sessions[id] else { return }
        dropProcess(id)
        dropAgentConnection(id)
        session.agentSessionID = nil
        session.revert = nil
        session.messages = []
        session.claudeSessionID = nil
        session.priorClaudeSessionIDs = nil
        session.autoTitled = nil
        session.titledAtTurn = nil
        let hadChapters = session.chapters != nil
        session.chapters = nil
        session.updatedAt = Date()
        sessions[id] = session
        persistNow()
        if hadChapters { publishChapters(id) }
    }

    /// The store session whose conversation lives in the given CLI transcript, if any — the id
    /// clients address; a discovered transcript is addressed by its own id.
    func sessionID(forClaudeID claudeID: String) -> String? {
        if sessions[claudeID] != nil { return claudeID }
        for (id, session) in sessions {
            if session.claudeSessionID == claudeID { return id }
            if session.priorClaudeSessionIDs?.contains(claudeID) == true { return id }
        }
        return nil
    }

    /// Wires every per-session broadcaster (existing and future) into the bridge-wide hub.
    func installHubTap(_ tap: @escaping @Sendable (String, BridgeEvent) -> Void) {
        hubTap = tap
        for (id, caster) in broadcasters {
            caster.tap = { event in tap(id, event) }
        }
    }

    /// The transcript's account of a session's messages, wearing the names this bridge published
    /// for them.
    ///
    /// The sweep and the tail exist to surface a turn run somewhere else — an interactive `claude`
    /// in a terminal — and they read it off disk, where every message wears the CLI's own name.
    /// A turn this bridge ran is on that same disk, and the moment its suppression lapses the
    /// sweep hands the client the answer it has just finished watching arrive, under a name the
    /// client has never seen: a second copy of the same words, standing until the next transcript
    /// read replaces the lot. Named as published, the same event is an update of the message that
    /// is already there.
    func namedAsPublished(_ folded: [Message], in sessionID: String) -> [Message] {
        guard let stored = sessions[sessionID]?.messages, !stored.isEmpty else { return folded }
        return Self.named(folded, asPublishedIn: stored)
    }

    func broadcaster(for id: String) -> Broadcaster {
        if let existing = broadcasters[id] { return existing }
        let created = Broadcaster()
        if let hubTap {
            created.tap = { event in hubTap(id, event) }
        }
        broadcasters[id] = created
        return created
    }

    /// Runs a Claude turn for a prompt typed now, or, when a turn is already running, queues it
    /// for every client to see. A message that starts a turn is recorded and broadcast at once; a
    /// queued one is not part of the conversation until it starts, so a client shows it in the
    /// queue and nowhere else. Both outcomes are accepted (202): a client treats any non-2xx as
    /// message-lost and hands the text back to the composer.
    @discardableResult
    func send(_ id: String, request: SendRequest, features: [String]? = nil) -> SendOutcome {
        autoContinues[id] = 0
        cooldowns[id] = nil
        guard sessions[id] != nil else { return .unknownSession }
        if let features, sessions[id]?.claudeSessionID == nil, sessions[id]?.clientFeatures == nil {
            sessions[id]?.clientFeatures = features
        }
        if let features {
            if features.contains(Self.clientFeaturePermissions) {
                showsPermissionCards.insert(id)
            } else {
                showsPermissionCards.remove(id)
            }
        }
        chooseMode(id, request)
        if pausedQueues.remove(id) != nil { publishQueue(id) }
        guard holdsMessages(id) else {
            let upload = storeAttachments(for: request, sessionID: id)
            return accept(
                id, display: request.text, runnerPrompt: upload.prompt, files: upload.files,
                model: request.model, effort: request.effort)
        }
        let stored = keepAttachments(request.attachments ?? [], sessionID: id)
        sharedQueues[id, default: []].append(
            Self.held(
                id: UUID().uuidString, text: request.text,
                kind: request.text.hasPrefix("/") ? QueuedItem.commandKind : QueuedItem.promptKind,
                model: request.model, effort: request.effort, stored: stored))
        publishQueue(id)
        return .queued(position: (pendingPrompts[id]?.count ?? 0) + (sharedQueues[id]?.count ?? 0))
    }

    /// The way of working a message asks an agent's conversation to go on in. It is the
    /// conversation's from then on, for this message and every one after it, queued ones too.
    private func chooseMode(_ id: String, _ request: SendRequest) {
        guard let mode = request.mode, !mode.isEmpty, sessions[id]?.mode != mode else { return }
        let withAgent = sessions[id]?.agent != nil || request.model.flatMap(Self.agentID(inModel:)) != nil
        guard withAgent else { return }
        sessions[id]?.mode = mode
        persist()
    }

    /// One prompt, in the two forms a turn needs it: what the person sees in their own transcript,
    /// and what the CLI is actually handed. They diverge whenever the bridge has to say something
    /// to the model that nobody typed — attachment paths, and the briefing that picks an
    /// interrupted turn back up — and conflating them puts machine-written prose in the
    /// conversation under someone else's name.
    @discardableResult
    private func accept(
        _ id: String, display: String, runnerPrompt: String, files: [FileRef],
        model: String?, effort: String?
    ) -> SendOutcome {
        guard recordUserMessage(id, display: display, files: files) else {
            return .unknownSession
        }
        let queued = QueuedPrompt(
            prompt: runnerPrompt, displayPrompt: display, model: model, effort: effort)
        guard !inFlight.contains(id) else {
            pendingPrompts[id, default: []].append(queued)
            journal.turns[id]?.queued.append(queued.record)
            journal.write(to: journalURL)
            return .queued(position: pendingPrompts[id]?.count ?? 1)
        }
        inFlight.insert(id)
        startTurn(id, queued)
        return .started
    }

    /// Puts the user's words in the conversation and on the wire. A client drops its optimistic
    /// echo by user-message count, so the message exists the moment its turn is accepted or, for
    /// a queued one, the moment it starts.
    private func recordUserMessage(_ id: String, display: String, files: [FileRef]) -> Bool {
        commitRevert(id)
        guard var session = sessions[id] else { return false }
        let userMessage = Message(
            id: UUID().uuidString, role: .user,
            parts: files.map { Part.file($0) } + [.text(display)], createdAt: Date())
        session.messages.append(userMessage)
        let prior = session.title
        if session.title == "New chat"
            || (session.customTitle != true && session.messages.count <= 1)
        {
            session.title = Self.deriveTitle(display, fallback: session.title)
        }
        let rechaptered = ChapterBook.recorded(&session, message: userMessage, priorTitle: prior)
        session.updatedAt = Date()
        sessions[id] = session
        moveToFront(id)
        persist()
        broadcaster(for: id).send(.messageUpserted(userMessage))
        if rechaptered { publishChapters(id) }
        return true
    }

    /// Launches one `claude -p` for a prompt whose turn slot this session already holds.
    private func startTurn(_ id: String, _ queued: QueuedPrompt) {
        guard var session = sessions[id] else {
            inFlight.remove(id)
            return
        }
        if let model = queued.model, session.agent == nil || Self.agentID(inModel: model) != nil {
            session.model = model
        }
        if let effort = queued.effort { session.effort = effort }
        sessions[id] = session

        if let agent = session.agent ?? Self.agentID(inModel: session.model) {
            startAgentTurn(id, agent: agent, queued: queued)
            return
        }

        let resume = session.claudeSessionID
        let model = session.model.isEmpty ? defaults.model() : session.model
        let requestedEffort = session.effort.isEmpty ? defaults.effort() : session.effort
        let text = queued.prompt
        let ultracode = requestedEffort == Self.ultracodeEffort || Self.invokesUltracode(text)
        let effort =
            requestedEffort == Self.ultracodeEffort ? Self.ultracodeRunsAs : requestedEffort
        let fork = session.pendingFork == true
        let directory = session.directory

        let turnClaudeID = resume ?? id
        retainRunnerTurn(turnClaudeID)
        journal.turns[id] = TurnRecord(
            turnID: UUID().uuidString, sessionID: id, claudeSessionID: resume,
            prompt: text, displayPrompt: queued.displayPrompt, model: model, effort: effort,
            fork: fork, directory: directory, startedAt: Date(), pid: nil,
            queued: (pendingPrompts[id] ?? []).map(\.record))
        journal.write(to: journalURL)
        let launch = ClaudeLaunch(
            resume: resume, fork: fork, directory: directory ?? runner.workdir,
            ultracode: ultracode, mediaByPath: Self.showsMediaByPath(session))
        // The turn is open from here, before anything is awaited: the row is live and the empty
        // answer is on the wire before the CLI has said a word, exactly as the one-process-per-
        // turn runner did — and a line the process writes in the meantime finds a turn to land
        // in rather than opening one of its own beside this one.
        let messageID = UUID().uuidString
        stoppedTurns.remove(id)
        failedTurns.remove(id)
        failedMessages[id] = nil
        openTurns[id] = OpenTurn(
            assembler: Assembler(messageID: messageID), startedAt: Date(),
            turnClaudeID: turnClaudeID, resume: resume, reportedSessionID: resume)
        publish(id, .status("running"))
        publish(
            id,
            .messageUpserted(
                Message(id: messageID, role: .assistant, parts: [.text("")], createdAt: Date())))
        toCard { await $0.noteTurn(sessionID: id, ultracode: ultracode) }
        Task {
            await self.launchTurn(
                id, prompt: text, launch: launch, model: model, effort: effort)
        }
    }

    /// Hands the prompt to the conversation's process — the one already there when it can take
    /// the turn, a fresh one otherwise. A process that was replaced or reaped between being
    /// picked and being written to is not the one that will close this turn, so the prompt goes
    /// again on a fresh one, once; a process that merely died keeps the turn until its exit
    /// closes it, because lines may still be arriving.
    private func launchTurn(
        _ id: String, prompt: String, launch: ClaudeLaunch, model: String, effort: String,
        retrying: Bool = false
    ) async {
        guard openTurns[id] != nil else { return }
        let launch = await withBrief(launch, for: id)
        let process: ClaudeProcess
        do {
            process = try await self.process(for: id, launch: launch, model: model, effort: effort)
        } catch {
            publish(id, .error("Failed to launch Claude: \(error.localizedDescription)"))
            closeTurn(id, fallback: "⚠️ Could not start Claude.")
            return
        }
        let pid = await process.pid
        processPIDs[id] = (ObjectIdentifier(process), pid)
        guard !stoppedTurns.contains(id) else {
            closeTurn(id, fallback: nil)
            return
        }
        registerTurnProcess(id, pid: pid)
        do {
            try await process.send(prompt)
        } catch {
            guard processes[id] === process else {
                guard !retrying else {
                    closeTurn(id, fallback: "⚠️ Could not start Claude.")
                    return
                }
                await launchTurn(
                    id, prompt: prompt, launch: launch, model: model, effort: effort,
                    retrying: true)
                return
            }
            if await process.isRunning { await process.terminate() }
        }
    }

    /// The conversation's process, kept when it can take this turn and replaced when it cannot.
    /// A model is changed in place and an effort level too; a process that refuses either, or
    /// that is on a different transcript or directory, or has exited, is let go for a new one.
    ///
    /// Whatever the outgoing process was carrying goes with it. Its own last word — the `nil` its
    /// exit sends — arrives after the map has moved on and is refused as a line from nobody, and
    /// the process taking its place reports only what changes from an empty set, so a count left
    /// standing here is a count nothing can ever take down.
    /// Whether the app that began a conversation shows the files its replies name.
    static func showsMediaByPath(_ session: Session) -> Bool {
        session.clientFeatures?.contains(clientFeatureMediaByPath) == true
    }

    static let clientFeatureMediaByPath = "media-by-path"
    /// What an app says when it draws a card for an agent asking leave to run a tool and can
    /// answer it. A turn sent by an app that does not is given that leave by the bridge, as
    /// every turn was before there were cards.
    static let clientFeaturePermissions = "permissions"

    private func process(
        for id: String, launch: ClaudeLaunch, model: String, effort: String
    ) async throws -> ClaudeProcess {
        if let existing = processes[id] {
            if await existing.serves(launch) {
                var kept = true
                if await existing.model != model { kept = await existing.setModel(model) }
                if kept, await existing.effort != effort { kept = await existing.setEffort(effort) }
                if kept { return existing }
            }
            if processes[id] === existing {
                processes[id] = nil
                setBackgroundWork(id, nil)
            }
            await existing.close()
        }
        if let registered = processes[id] { return registered }
        let process = ClaudeProcess(
            claudePath: runner.claudePath, permissionMode: runner.permissionMode,
            clientNote: runner.appendsClientNote, launch: launch, model: model, effort: effort,
            sink: { [weak self] process, line in await self?.ingest(id, from: process, line: line) },
            onExit: { [weak self] process in await self?.processExited(id, process) },
            onTasksChanged: { [weak self] process, work in
                await self?.noteBackgroundWork(id, from: process, work)
            })
        // Registered before it starts: a fast process speaks before `start()` returns, and a line
        // from a process the store does not know is a line from nobody.
        processes[id] = process
        do {
            try await process.start()
        } catch {
            if processes[id] === process { processes[id] = nil }
            throw error
        }
        return process
    }

    /// Hands one change to the conversation's Live Activity behind every change already handed
    /// over, so a card always hears a turn end before it hears the next one begin.
    private func toCard(_ step: @escaping @Sendable (LiveActivityPusher) async -> Void) {
        let pusher = self.pusher
        cardFeed.send { await step(pusher) }
    }

    /// One event of a turn, on the wire and in the mirror. What the runner's emit closure used to
    /// do from a detached task, done in order on the actor — so the mirror can never see a turn's
    /// final message after the turn has settled.
    private func publish(_ id: String, _ event: BridgeEvent) {
        if case .error(let message) = event {
            failedTurns.insert(id)
            failedMessages[id] = message
            if journal.turns[id] != nil {
                journal.turns[id]?.failed = true
                journal.write(to: journalURL)
            }
        }
        if case .retry(let wait) = event { retryWaits[id] = wait }
        broadcaster(for: id).send(event)
        mirrorLiveTurn(id, event)
        let now = Date()
        let title: String? = if case .status("running") = event { sessions[id]?.title } else { nil }
        toCard { await $0.noteEvent(event, sessionID: id, now: now, title: title) }
    }

    /// Every line the conversation's process writes, folded into whatever turn is open. A line
    /// that arrives with no turn open is the CLI starting one on its own — background work it was
    /// carrying between turns ended and it is dealing with the report, as the TUI would — and it
    /// is given a turn to land in rather than being dropped.
    private func ingest(_ id: String, from process: ClaudeProcess, line: String) {
        guard processes[id] === process,
            let data = line.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        fold(id, object)
    }

    /// One stream-json object folded into whatever turn is open — a Claude line, or an agent's
    /// update already translated into one.
    private func fold(_ id: String, _ object: [String: Any]) {
        if let reading = RateLimitReading(event: object, now: Date()) {
            Task { await RateLimitLedger.shared.note(reading) }
        }
        if openTurns[id] == nil {
            guard Self.opensTurn(object) else { return }
            beginUnsolicitedTurn(id)
        }
        guard var turn = openTurns[id] else { return }
        turn.assembler.ingest(
            object, emit: { self.publish(id, $0) },
            report: { toolID, outcome in self.seatBackgroundOutcome(id, toolID: toolID, outcome: outcome) })
        if let sid = turn.assembler.sessionID, sid != turn.reportedSessionID {
            turn.reportedSessionID = sid
            linkClaudeSession(id, claudeSessionID: sid)
        }
        openTurns[id] = turn
        if object["type"] as? String == "result" { closeTurn(id, fallback: nil) }
    }

    /// Which lines are a turn beginning when none is open. The CLI's own bookkeeping — a task
    /// ending, a rate-limit notice — is not; the model speaking, a tool answering, or a turn
    /// closing is.
    /// A `result` on its own is not — a slash command's zero-turn answer that outran its
    /// swallow, say — because a turn opened for it would close at once as an empty message.
    /// Nor is anything a subagent says: the CLI streams a background agent's lines, tagged with
    /// the `parent_tool_use_id` of the call that launched it, long after the parent's turn has
    /// closed, and a turn opened for them would hold the conversation busy with no `result` to
    /// close it until that agent finished.
    static func opensTurn(_ object: [String: Any]) -> Bool {
        if object["parent_tool_use_id"] is String { return false }
        switch object["type"] as? String {
        case "assistant", "stream_event":
            return true
        case "system":
            return object["subtype"] as? String == "init"
        default:
            return false
        }
    }

    static let unsolicitedDisplayPrompt = "Background work finished."

    /// A turn the CLI started by itself. The slot is taken, the row goes live and the journal
    /// records it like any other turn; what differs is only that nothing was typed to start it.
    private func beginUnsolicitedTurn(_ id: String) {
        guard let session = sessions[id] else { return }
        inFlight.insert(id)
        if let process = processes[id], let known = processPIDs[id],
            known.process == ObjectIdentifier(process)
        {
            turnProcessIDs[id] = known.pid
        }
        let turnClaudeID = session.claudeSessionID ?? id
        retainRunnerTurn(turnClaudeID)
        journal.turns[id] = TurnRecord(
            turnID: UUID().uuidString, sessionID: id, claudeSessionID: session.claudeSessionID,
            prompt: "", displayPrompt: Self.unsolicitedDisplayPrompt, model: session.model,
            effort: session.effort, fork: false, directory: session.directory, startedAt: Date(),
            pid: turnProcessIDs[id], queued: (pendingPrompts[id] ?? []).map(\.record))
        journal.write(to: journalURL)
        let messageID = UUID().uuidString
        stoppedTurns.remove(id)
        failedTurns.remove(id)
        failedMessages[id] = nil
        openTurns[id] = OpenTurn(
            assembler: Assembler(messageID: messageID), startedAt: Date(),
            turnClaudeID: turnClaudeID, resume: session.claudeSessionID,
            reportedSessionID: session.claudeSessionID)
        publish(id, .status("running"))
        publish(
            id,
            .messageUpserted(
                Message(id: messageID, role: .assistant, parts: [.text("")], createdAt: Date())))
    }

    /// The turn is over — the CLI closed it, or the process went. What was assembled is the
    /// answer, whole or cut short, and the store settles it the way it always has.
    private func closeTurn(_ id: String, fallback: String?) {
        guard var turn = openTurns.removeValue(forKey: id) else { return }
        if retryWaits[id] != nil { publish(id, .retry(nil)) }
        turn.assembler.closeOpenCompaction(
            stopped: stoppedTurns.contains(id), emit: { self.publish(id, $0) })
        var messages = turn.assembler.finalMessages()
        if let fallback, messages.count == 1, Self.isBlank(messages[0]) {
            messages[0] = Message(
                id: messages[0].id, role: .assistant, parts: [.text(fallback)],
                createdAt: messages[0].createdAt)
        }
        for message in messages { publish(id, .messageUpserted(message)) }
        finishTurn(
            id,
            outcome: ClaudeRunner.Outcome(
                messages: messages, claudeSessionID: turn.assembler.sessionID ?? turn.resume,
                costUSD: turn.assembler.costUSD, tokens: turn.assembler.tokens,
                didCompact: turn.assembler.didCompact),
            turnClaudeID: turn.turnClaudeID, startedAt: turn.startedAt)
    }

    private static func isBlank(_ message: Message) -> Bool {
        message.parts.allSatisfy { part in
            if case .text(let text) = part {
                return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }
    }

    /// The conversation's process ended. A turn it had open is closed with what it had produced;
    /// the next prompt starts a fresh process on the same transcript.
    private func processExited(_ id: String, _ process: ClaudeProcess) {
        // A process that was replaced, reaped or dropped is not the one the open turn is on; its
        // exit is its own business and must not close a turn that has just started elsewhere.
        guard processes[id] === process else { return }
        processes[id] = nil
        setBackgroundWork(id, nil)
        guard openTurns[id] != nil else { return }
        closeTurn(id, fallback: nil)
    }

    /// Background work the conversation's process is carrying, as last reported — mirrored here
    /// so a listing, which cannot wait on every process, reads it off the store, and so a change
    /// goes out on the stream the moment the CLI says so rather than on the next sweep.
    private var carriedWork: [String: BackgroundWork] = [:]

    /// When the last of the work a process carried on each transcript ended, by Claude session id.
    private var lastWorkEnd: [String: Date] = [:]

    func backgroundWork(for id: String) -> BackgroundWork? { carriedWork[id] }

    func lastEnding(_ id: String) -> LastTurnEnding? { lastEndings[id] }

    func retryWait(for id: String) -> RetryWait? { retryWaits[id] }

    /// What fills a conversation's window, asked of its CLI: the process already holding the
    /// conversation, or one started on its transcript to answer, which stays for the next turn as
    /// any process does until the reaper lets it go. A conversation with an agent other than Claude,
    /// or with no transcript yet, has nothing a CLI could measure.
    func contextUsage(_ id: String) async -> ContextUsageReport? {
        guard let session = sessions[id] else { return nil }
        guard session.agent == nil else { return agentContextUsage(id, session) }
        let process: ClaudeProcess
        if let live = processes[id], await live.isRunning {
            process = live
        } else {
            guard let resume = session.claudeSessionID else { return nil }
            let model = session.model.isEmpty ? defaults.model() : session.model
            let requested = session.effort.isEmpty ? defaults.effort() : session.effort
            let effort = requested == Self.ultracodeEffort ? Self.ultracodeRunsAs : requested
            let launch = await withBrief(
                ClaudeLaunch(
                    resume: resume, fork: false, directory: session.directory ?? runner.workdir,
                    ultracode: requested == Self.ultracodeEffort,
                    mediaByPath: Self.showsMediaByPath(session)),
                for: id)
            guard let started = try? await self.process(for: id, launch: launch, model: model, effort: effort)
            else { return nil }
            process = started
        }
        guard let data = await process.contextUsage() else { return nil }
        return ContextUsageReport.read(data)
    }

    /// An agent's window as the agent last counted it: how much is used and how much is free.
    /// An agent says nothing of what the used part is made of.
    private func agentContextUsage(_ id: String, _ session: Session) -> ContextUsageReport? {
        guard let window = agentWindows[id], window.size > 0 else { return nil }
        return ContextUsageReport(
            model: Self.agentModel(inModel: session.model), totalTokens: window.used,
            maxTokens: window.size, autoCompactAt: nil,
            categories: [
                .init(id: "conversation", name: "Conversation", tokens: window.used, kind: "used"),
                .init(id: "free", name: "Free space", tokens: max(0, window.size - window.used), kind: "free"),
            ],
            messages: nil, memoryFiles: [], measuredAt: window.measuredAt)
    }

    private func noteBackgroundWork(_ id: String, from process: ClaudeProcess, _ work: BackgroundWork?) {
        guard processes[id] === process else { return }
        setBackgroundWork(id, work)
    }

    private func setBackgroundWork(_ id: String, _ carried: BackgroundWork?) {
        guard carriedWork[id] != carried else { return }
        if carried == nil, carriedWork[id] != nil {
            lastWorkEnd[sessions[id]?.claudeSessionID ?? id] = Date()
        }
        carriedWork[id] = carried
        publish(id, .background(carried))
        guard carried == nil, work.spans[id]?.ending != nil else { return }
        work.workStopped(id, at: Date())
        scheduleSettleCheck(id)
    }

    /// Whether anything for the conversation is still going: a turn open or held, a prompt
    /// waiting to start one, background work the process carries, or a wait for quota that ends
    /// in another turn. A question or an approval is not work going on; it is waiting on someone.
    func isWorking(_ id: String) -> Bool {
        openTurns[id] != nil || inFlight.contains(id) || !(pendingPrompts[id]?.isEmpty ?? true)
            || (!pausedQueues.contains(id) && !(sharedQueues[id]?.isEmpty ?? true))
            || carriedWork[id] != nil || cooldowns[id].map { $0 > Date() } == true
    }

    /// Whether a notice held since `moment` while its person was at a desk is still worth sending:
    /// nobody read the conversation since, it is not working again (its next ending will speak for
    /// itself), and a question is still the last thing it said.
    func stillNews(_ id: String, kind: NoticePush.Kind, since moment: Date) -> Bool {
        if let readAt = marks.entries[id]?.readAt, readAt >= SessionMarks.wholeSeconds(moment) {
            return false
        }
        if isWorking(id) { return false }
        guard kind == .question else { return true }
        guard let ending = lastEndings[id]?.ending else { return false }
        return ending == .question || ending == .approval
    }

    /// What a wait held for settled work is told about this conversation right now. A turn closed
    /// outside any stretch — a scheduled run that said nothing new, one adopted from a CLI that
    /// outlived a restart — is not answered with an older stretch's ending: the wait then reads
    /// that turn's own.
    func settleReading(_ id: String, now: Date = Date()) -> SettleReading {
        let reading = work.reading(id, working: isWorking(id), now: now)
        guard case .settled(let done?) = reading, let last = lastEndings[id],
            last.endedAt > done.endedAt
        else { return reading }
        return .settled(nil)
    }

    /// Looks again once the grace has run from the moment the work went quiet. A newer check
    /// replaces an older one, and one that finds the work going again does nothing: whatever stops
    /// that work schedules the next.
    private func scheduleSettleCheck(_ id: String) {
        guard let due = work.due(id) else { return }
        let generation = (settleChecks[id] ?? 0) + 1
        settleChecks[id] = generation
        let delay = max(0, due.timeIntervalSinceNow) + 0.05
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            await self?.settleCheck(id, generation: generation)
        }
    }

    private func settleCheck(_ id: String, generation: Int) {
        guard settleChecks[id] == generation else { return }
        settle(id, now: Date())
    }

    /// Closes a stretch of work that is over and pushes it to the devices that wait for that
    /// rather than for every turn: how long the whole stretch took, every tool it ran, and the
    /// last turn's own words.
    private func settle(_ id: String, now: Date) {
        guard let (done, ending) = work.settle(id, working: isWorking(id), now: now) else { return }
        settleChecks[id] = nil
        var notice = ending.notice
        notice.notice["seconds"] = max(0, Int(done.length.rounded()))
        notice.notice["tools"] = done.tools
        let index = self.index
        Task {
            let goal = await index?.goal(for: ending.claudeID)
            await devicePusher.pushTurnEnd(
                sessionID: id, title: done.title, toolCount: done.tools, failed: done.failed,
                duration: done.length, goal: goal, notice: notice, occasion: .workSettled)
        }
    }

    /// Settles whatever went quiet without telling anything: a queue somebody emptied, a check
    /// lost with a sleeping task. Run with the reaper.
    private func settleQuietWork(now: Date) {
        for id in work.waiting { settle(id, now: now) }
    }

    /// Ends turns whose process has stopped speaking, so a wedge cannot hold a row live forever.
    ///
    /// Only three things close a turn otherwise: the CLI's own `result`, the process exiting, and
    /// somebody pressing stop. A CLI that is alive and silent satisfies none of them, and an open
    /// turn is load-bearing twice over — the session reports itself running, and the reaper skips
    /// the conversation entirely, because a process with a turn on it is not idle by definition.
    /// One wedged launch therefore leaves a row live and a whole CLI resident until the bridge is
    /// restarted, which is exactly the shape of hang this exists to end.
    ///
    /// Silence is measured from the last line the process wrote *or* the last prompt written to
    /// it, so a turn's clock starts when the turn does. A process that has never spoken at all is
    /// held to a much shorter limit: it has not begun the turn, so there is no long tool call to
    /// be patient about.
    private func endWedgedTurns(now: Date = Date()) async {
        for id in Array(openTurns.keys) {
            guard let process = processes[id], await process.isRunning else { continue }
            let limit = await process.hasSpoken ? turnSilenceTTL : launchTimeout
            guard await process.quietFor(limit, now: now) else { continue }
            guard openTurns[id] != nil, processes[id] === process else { continue }
            publish(id, .error("Claude stopped responding; the turn was ended."))
            closeTurn(id, fallback: "⚠️ Claude stopped responding — the turn was ended.")
            dropProcess(id)
        }
    }

    /// Ends idle processes that have outlived their keep. A process with background work still
    /// running is not idle whatever its stdin has heard lately.
    ///
    /// Every reading here is taken across an await, and a turn can open on a process between the
    /// reading and the decision — so the decision is checked again on the same actor step it is
    /// carried out, and a process a turn has since claimed is left exactly where it is.
    func reapIdleProcesses(now: Date = Date()) async {
        settleQuietWork(now: now)
        await reapIdleAgents(now: now)
        await endWedgedTurns(now: now)
        var idle: [(id: String, process: ClaudeProcess, lastActivityAt: Date)] = []
        for (id, process) in processes where openTurns[id] == nil {
            guard await process.isRunning else {
                if processes[id] === process, openTurns[id] == nil {
                    processes[id] = nil
                    setBackgroundWork(id, nil)
                }
                continue
            }
            await endStalledShells(id, on: process, now: now)
            if await process.retireVanishedShellTasks(now: now) {
                noteBackgroundWork(id, from: process, await process.backgroundWork)
            }
            guard await process.liveTasks.isEmpty else { continue }
            idle.append((id, process, await process.lastActivityAt))
        }
        idle.sort { $0.lastActivityAt < $1.lastActivityAt }
        for (index, entry) in idle.enumerated() {
            let overKeep = now.timeIntervalSince(entry.lastActivityAt) > processTTL
            let overPool = idle.count - index > processPool
            guard overKeep || overPool else { continue }
            guard openTurns[entry.id] == nil, processes[entry.id] === entry.process else { continue }
            processes[entry.id] = nil
            await entry.process.close()
        }
    }

    /// Reads the process's shells against the machine, ends the ones found stuck, and says so
    /// in the chat — the row settles, the CLI is free to be reaped, and the person learns what
    /// was ended and why rather than watching a badge vanish.
    private func endStalledShells(_ id: String, on process: ClaudeProcess, now: Date) async {
        let stalled = await process.assessStalls(now: now, window: max(stallWindow, 1))
        if stallWindow > 0, !stalled.isEmpty {
            var ended: [ClaudeProcess.StalledShell] = []
            for shell in stalled where await process.end([shell], reason: Self.stallReason(shell)) > 0 {
                ended.append(shell)
            }
            if !ended.isEmpty { note(id, Self.stallNotice(ended)) }
        }
        noteBackgroundWork(id, from: process, await process.backgroundWork)
    }

    /// Ends every piece of background work the conversation's process is carrying, at a person's
    /// request — a shell, an agent, a workflow alike, because the CLI ends its own work by name
    /// and only a task it will not answer for has to be hunted in the process table. Refused,
    /// with the reason, when there is nothing this can end: a turn is open and its stop is the
    /// other button, no process is resident, nothing is running, or the CLI would not end it.
    func stopBackgroundWork(_ id: String) async -> (ended: Int, refusal: String?) {
        guard openTurns[id] == nil else {
            return (0, "A turn is running — stop the turn instead.")
        }
        guard let process = processes[id], await process.isRunning else {
            return (0, "Nothing is running for this chat on the bridge.")
        }
        guard await process.backgroundWork != nil else {
            return (0, "Nothing is running in the background.")
        }
        let stopped = await process.stopAllTasks(reason: Self.stopReason)
        noteBackgroundWork(id, from: process, await process.backgroundWork)
        guard !stopped.isEmpty else {
            return (0, "Claude did not answer the stop; this chat's background work is still running.")
        }
        note(id, Self.stopNotice(stopped))
        return (stopped.count, nil)
    }

    /// A line of the bridge's own in the conversation, in the voice the wedged-turn notice
    /// already uses. The person reads it in the chat; the model does not — what the model reads
    /// is written into the task's output file, which is where the harness sends it.
    private func note(_ id: String, _ text: String) {
        guard sessions[id] != nil else { return }
        let message = Message(
            id: UUID().uuidString, role: .assistant, parts: [.text(text)], createdAt: Date())
        sessions[id]?.messages.append(message)
        sessions[id]?.updatedAt = Date()
        broadcaster(for: id).send(.messageUpserted(message))
        persist()
    }

    static func stallReason(_ shell: ClaudeProcess.StalledShell) -> String {
        "[\(ServerIdentity.program)] Ended this command: it ran \(Self.clock(shell.ranFor)) — past the "
            + "\(Self.clock(shell.budget)) it was given — and spent no CPU time and wrote no output "
            + "for \(Self.clock(shell.silentFor)), so it was blocked (most often on stdin, when a "
            + "command that reads input is run with no file). Do not run it again as it was; if "
            + "it must not read input, add `< /dev/null`."
    }

    static let stopReason =
        "[\(ServerIdentity.program)] Ended this command: a person stopped the chat's background work from the app."

    static func stallNotice(_ shells: [ClaudeProcess.StalledShell]) -> String {
        let lines = shells.map { shell -> String in
            let name = shell.description ?? shell.command
            return "⏹ Ended a stuck shell after \(Self.clock(shell.ranFor)) — no output and no CPU time "
                + "for \(Self.clock(shell.silentFor)) past its \(Self.clock(shell.budget)) budget: "
                + "`\(Self.oneLine(name))`"
        }
        return lines.joined(separator: "\n")
    }

    static func stopNotice(_ tasks: [ClaudeProcess.StoppedTask]) -> String {
        let lines = tasks.map { task -> String in
            let name = task.description.map { "`\(Self.oneLine($0))`" } ?? "a background task"
            return "⏹ Stopped background work after \(Self.clock(task.ranFor)): \(name)"
        }
        return lines.joined(separator: "\n")
    }

    private static func oneLine(_ text: String) -> String {
        let first = text.split(separator: "\n", omittingEmptySubsequences: true).first
            .map(String.init) ?? text
        return first.count > 120 ? String(first.prefix(117)) + "…" : first
    }

    /// `2m`, `1h 19m`, `3d 2h` — the coarse clock a person reads a duration at.
    static func clock(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded()))
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return minutes % 60 == 0 ? "\(hours)h" : "\(hours)h \(minutes % 60)m" }
        let days = hours / 24
        return hours % 24 == 0 ? "\(days)d" : "\(days)d \(hours % 24)h"
    }

    /// How many conversations have a live process right now.
    func liveProcessCount() async -> Int {
        var count = 0
        for (_, process) in processes where await process.isRunning { count += 1 }
        return count
    }

    func startReaper() {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await self?.reapIdleProcesses()
            }
        }
    }

    /// Every process, ended gently. The way out at shutdown: a bridge that leaves its children
    /// behind leaves conversations nothing can reach.
    func shutdownProcesses() async {
        let running = processes
        processes = [:]
        for (_, process) in running { await process.close() }
        let agents = agentConnections
        agentConnections = [:]
        for (_, connection) in agents { await connection.close() }
    }

    private func dropProcess(_ id: String) {
        guard let process = processes.removeValue(forKey: id) else { return }
        setBackgroundWork(id, nil)
        Task { await process.close() }
    }

    private func retainRunnerTurn(_ claudeSessionID: String) {
        runnerTurnClaudeIDs[claudeSessionID, default: 0] += 1
    }

    private func releaseRunnerTurn(_ claudeSessionID: String) {
        guard let count = runnerTurnClaudeIDs[claudeSessionID] else { return }
        if count <= 1 {
            runnerTurnClaudeIDs[claudeSessionID] = nil
        } else {
            runnerTurnClaudeIDs[claudeSessionID] = count - 1
        }
    }

    /// Writes uploaded attachments to disk and appends their paths to the
    /// prompt so headless Claude reads them with the Read tool (which renders
    /// images natively — real vision input without touching the CLI's input
    /// format). The stored user message keeps the clean original text plus a
    /// file part per attachment, so a client can render what it sent — and can
    /// still render it after a reload, on another device, from the bytes the
    /// bridge kept. Only the runner sees the augmented prompt.
    private func storeAttachments(
        for request: SendRequest, sessionID: String
    ) -> (prompt: String, files: [FileRef]) {
        let files = keepAttachments(request.attachments ?? [], sessionID: sessionID).map(\.file)
        return (Self.prompt(request.text, files: files), files)
    }

    /// An attachment the bridge wrote to disk, and how many bytes it holds.
    private struct StoredAttachment {
        let file: FileRef
        let size: Int
    }

    /// Writes uploaded attachments under the session's attachments directory. A file somebody
    /// queued is protected from pruning for as long as its item waits.
    private func keepAttachments(
        _ attachments: [SendAttachment], sessionID: String
    ) -> [StoredAttachment] {
        guard !attachments.isEmpty else { return [] }
        let session = Self.safeFileComponent(sessionID)
        let dir = storeURL.deletingLastPathComponent()
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent(session, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var stored: [StoredAttachment] = []
        for attachment in attachments {
            guard let data = Data(base64Encoded: attachment.dataBase64), !data.isEmpty else {
                continue
            }
            let name = "\(UUID().uuidString.prefix(8))-\(Self.attachmentName(attachment))"
            let url = dir.appendingPathComponent(name)
            guard (try? data.write(to: url)) != nil else { continue }
            stored.append(
                StoredAttachment(
                    file: FileRef(
                        path: url.path, mime: attachment.mime,
                        filename: attachment.filename ?? name,
                        url: "/attachments/\(session)/\(name)"),
                    size: data.count))
        }
        let waiting = Set((sharedQueues[sessionID] ?? []).flatMap { $0.files.map(\.path) })
        Self.pruneAttachments(in: dir, keeping: waiting.union(stored.map(\.file.path)))
        return stored
    }

    /// The prompt the CLI is handed: the words, then where each attached file is so the Read tool
    /// can open it.
    private static func prompt(_ text: String, files: [FileRef]) -> String {
        guard !files.isEmpty else { return text }
        let references = files.map { file -> String in
            let kind = file.mime.hasPrefix("image/") ? "image" : "file"
            return "Attached \(kind) (use the Read tool to view it): \(file.path)"
        }
        return text + "\n\n" + references.joined(separator: "\n")
    }

    /// Absolute path of a stored attachment, or nil if the name escapes the
    /// session's own directory — the only paths this bridge will hand back.
    nonisolated func attachmentURL(session: String, name: String) -> URL? {
        let root = storeURL.deletingLastPathComponent()
            .appendingPathComponent("attachments", isDirectory: true)
            .resolvingSymlinksInPath()
        let file = root
            .appendingPathComponent(Self.safeFileComponent(session), isDirectory: true)
            .appendingPathComponent(Self.safeFileComponent(name))
            .resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/") else { return nil }
        return file
    }

    private static func attachmentName(_ attachment: SendAttachment) -> String {
        if let filename = attachment.filename {
            let base = safeFileComponent((filename as NSString).lastPathComponent)
            if !base.isEmpty { return String(base.suffix(64)) }
        }
        let ext = extensionForMime[attachment.mime] ?? "bin"
        return "attachment.\(ext)"
    }

    private static let extensionForMime: [String: String] = [
        "image/jpeg": "jpg", "image/png": "png", "image/heic": "heic", "image/gif": "gif",
        "image/webp": "webp", "application/pdf": "pdf", "text/plain": "txt",
    ]

    static func safeFileComponent(_ raw: String) -> String {
        String(
            raw.map {
                $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." ? $0 : "_"
            })
    }

    /// Keeps a session's attachment directory bounded: oldest files beyond the
    /// cap are deleted (they were only needed for the turn that referenced them).
    private static func pruneAttachments(in dir: URL, cap: Int = 32, keeping: Set<String> = []) {
        guard
            let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        guard files.count > cap else { return }
        let dated = files.map { url in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast)
        }
        let expendable = dated.filter { !keeping.contains($0.0.path) }
        for (url, _) in expendable.sorted(by: { $0.1 < $1.1 }).prefix(files.count - cap) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Partial assistant message of the in-flight turn, under the same message
    /// id the event stream uses — so a client that fetches mid-turn sees the
    /// turn so far and subsequent deltas still land on it.
    private var liveTurns: [String: Message] = [:]
    /// Turns already settled by ``finishTurn``. Mirroring runs in a detached task, so the final
    /// `messageUpserted` can arrive after the turn was persisted — without this it would re-open a
    /// live turn nothing will ever close, and every later fetch would serve the last assistant
    /// message twice.
    private var settledTurnMessageIDs: [String: String] = [:]

    /// Sessions whose open turn is a scheduled run allowed to stay quiet.
    private var quietTurns: Set<String> = []

    /// The words a quiet run is told to answer with when nothing changed, and the line the
    /// conversation keeps in their place.
    static let nothingNewWord = "NOTHING NEW"
    static let nothingNewLine = "Nothing new since the last check."

    static func saysNothingNew(_ answer: String) -> Bool {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!*_`\"'"))
        return trimmed.count <= nothingNewWord.count + 12
            && trimmed.uppercased().hasPrefix(nothingNewWord)
    }

    /// A scheduled run that had nothing to say: its answer becomes one plain line, the
    /// conversation is marked read on this machine's clock, and nothing is pushed.
    private func settleQuietly(_ id: String, messages: [Message]) {
        guard var session = sessions[id],
            let last = messages.last(where: { $0.role == .assistant }),
            let index = session.messages.firstIndex(where: { $0.id == last.id })
        else { return }
        let quietMessage = Message(
            id: last.id, role: .assistant, parts: [.text(Self.nothingNewLine)],
            createdAt: last.createdAt)
        session.messages[index] = quietMessage
        sessions[id] = session
        persist()
        publish(id, .messageUpserted(quietMessage))
        let now = Date()
        _ = applyMarks(id, MarkChange(read: .seen, at: now), updatedAt: session.updatedAt, now: now)
    }

    /// Sends a scheduled run's prompt. The words the person wrote are what the conversation
    /// keeps; a note to the model — stay quiet when nothing changed — rides only in what the
    /// agent is handed, the way attachment paths do.
    func sendScheduled(_ id: String, text: String, model: String?, effort: String?, quiet: Bool)
        -> SendOutcome
    {
        guard sessions[id] != nil else { return .unknownSession }
        autoContinues[id] = 0
        if pausedQueues.remove(id) != nil { publishQueue(id) }
        let runner = quiet ? text + Self.quietNote : text
        if quiet { quietTurns.insert(id) }
        return accept(id, display: text, runnerPrompt: runner, files: [], model: model, effort: effort)
    }

    static let quietNote = """


        (This message was sent by a schedule. If nothing worth telling has changed since your last \
        answer in this conversation, reply with exactly NOTHING NEW and nothing else.)
        """

    /// Makes a conversation for a schedule, titled by it and marked as its own — and, for a watch
    /// an expert keeps, as that expert's, so its runs start with the expert's brief.
    func createScheduled(
        title: String, directory: String?, model: String?, effort: String?, scheduleID: String,
        expertID: String? = nil
    ) -> Session {
        var session = create(
            CreateRequest(title: title, directory: directory, model: model, effort: effort))
        session.scheduleID = scheduleID
        session.expertID = expertID
        session.customTitle = true
        sessions[session.id] = session
        persistNow()
        return session
    }

    // MARK: - Expert tasks

    func attach(briefs: @escaping @Sendable (String, String) async -> String?) {
        briefProvider = briefs
    }

    /// The launch with the expert's brief added, for a conversation that is an expert's task.
    private func withBrief(_ launch: ClaudeLaunch, for id: String) async -> ClaudeLaunch {
        guard launch.appendix == nil, let expert = sessions[id]?.expertID, let provider = briefProvider else {
            return launch
        }
        var briefed = launch
        briefed.appendix = await provider(id, expert)
        return briefed
    }

    /// Makes the conversation an expert's task runs in. Titled by its first words like any chat,
    /// unless the person named it.
    func createExpertTask(expertID: String, title: String?, directory: String?, model: String?, effort: String?)
        -> Session
    {
        var session = create(CreateRequest(title: title, directory: directory, model: model, effort: effort))
        session.expertID = expertID
        if title != nil { session.customTitle = true }
        sessions[session.id] = session
        persistNow()
        return session
    }

    func sendExpertTask(_ id: String, text: String, model: String?, effort: String?) -> SendOutcome {
        guard sessions[id] != nil else { return .unknownSession }
        return accept(id, display: text, runnerPrompt: text, files: [], model: model, effort: effort)
    }

    func summary(_ id: String) -> SessionSummary? {
        guard sessions[id] != nil else { return nil }
        return list().first { $0.id == id }
    }

    /// Every conversation that is a task of `expertID`, newest first.
    func expertTasks(_ expertID: String) -> [ExpertTaskInfo] {
        sessions.values.filter { $0.expertID == expertID }
            .map(taskInfo)
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func expertTask(_ id: String) -> ExpertTaskInfo? {
        guard let session = sessions[id], session.expertID != nil else { return nil }
        return taskInfo(session)
    }

    /// What a draft is made from: any conversation this bridge holds, expert or not.
    func draftSource(_ id: String) -> ExpertTaskInfo? {
        guard let session = sessions[id] else { return nil }
        return taskInfo(session)
    }

    private func taskInfo(_ session: Session) -> ExpertTaskInfo {
        ExpertTaskInfo(
            sessionID: session.id, expertID: session.expertID ?? "", title: session.title,
            updatedAt: session.updatedAt, active: isWorking(session.id),
            claudeSessionID: session.claudeSessionID, directory: session.directory ?? runner.workdir,
            model: session.model, userTurns: session.messages.filter { $0.role == .user }.count)
    }

    /// The conversation whose process tree holds one of `pids`: the process the bridge started for
    /// it, or anything that process started.
    func sessionHolding(pids: [Int32]) async -> BenchHolder? {
        var owners: [Int32: String] = [:]
        for (id, process) in processes { owners[await process.pid] = id }
        for (id, pid) in turnProcessIDs { owners[pid] = id }
        guard !owners.isEmpty else { return nil }
        let table = ProcessTree.parents()
        for pid in pids {
            for ancestor in ProcessTree.ancestors(of: pid, in: table) {
                if let id = owners[ancestor] {
                    return BenchHolder(sessionID: id, title: sessions[id]?.title, pid: pid)
                }
            }
        }
        return nil
    }

    // MARK: - Agent turns

    /// The agent a model names: the part before the first slash. Claude's own model names never
    /// carry one, so any model that does belongs to an ACP agent.
    static func agentID(inModel model: String) -> String? {
        guard let slash = model.firstIndex(of: "/"), slash != model.startIndex else { return nil }
        return String(model[..<slash])
    }

    static func agentModel(inModel model: String) -> String? {
        guard let slash = model.firstIndex(of: "/") else { return nil }
        let rest = String(model[model.index(after: slash)...])
        return rest.isEmpty || rest == AgentService.defaultModelID ? nil : rest
    }

    /// Opens a turn with an agent: the same slot, journal, live row and empty answer a Claude turn
    /// gets, then the agent is reached in the background.
    private func startAgentTurn(_ id: String, agent: String, queued: QueuedPrompt) {
        guard var session = sessions[id] else {
            inFlight.remove(id)
            return
        }
        if session.agent == nil {
            guard session.claudeSessionID == nil else {
                refuseTurn(
                    id,
                    "This conversation is with Claude Code. Carry it to the agent to go on there.")
                return
            }
            session.agent = agent
            sessions[id] = session
            persist()
        } else if let named = Self.agentID(inModel: session.model), named != session.agent {
            refuseTurn(
                id,
                "This conversation is with \(session.agentName ?? session.agent ?? "another agent"). Carry it to go on with another.")
            return
        }
        retainRunnerTurn(id)
        journal.turns[id] = TurnRecord(
            turnID: UUID().uuidString, sessionID: id, claudeSessionID: nil,
            prompt: queued.prompt, displayPrompt: queued.displayPrompt, model: session.model,
            effort: session.effort, fork: false, directory: session.directory, startedAt: Date(),
            pid: nil, queued: (pendingPrompts[id] ?? []).map(\.record))
        journal.write(to: journalURL)
        let messageID = UUID().uuidString
        stoppedTurns.remove(id)
        failedTurns.remove(id)
        failedMessages[id] = nil
        let began = Date()
        openTurns[id] = OpenTurn(
            assembler: Assembler(messageID: messageID), startedAt: began,
            turnClaudeID: id, resume: nil, reportedSessionID: nil)
        let question = agentQuestions.removeValue(forKey: id)
        if let question {
            markAnswer(id, to: question.callID)
        } else {
            agentTranslators[id] = AcpTranslator()
        }
        publish(id, .status("running"))
        publish(
            id,
            .messageUpserted(
                Message(id: messageID, role: .assistant, parts: [.text("")], createdAt: Date())))
        let turn = AgentTurn(
            agent: agent, began: began, prompt: queued.prompt, said: queued.displayPrompt,
            model: Self.agentModel(inModel: session.model),
            effort: session.effort.isEmpty ? nil : session.effort, mode: session.mode)
        Task { await self.runAgentTurn(id, turn, answering: question) }
    }

    /// One turn with an agent, as the task that runs it is handed it.
    private struct AgentTurn: Sendable {
        var agent: String
        var began: Date
        /// What the agent is handed, and what the person typed.
        var prompt: String
        var said: String
        var model: String?
        var effort: String?
        var mode: String?
    }

    private struct AgentWindow {
        var used: Int
        var size: Int
        var measuredAt: Date
    }

    /// What this bridge last set on a conversation's agent session, so a turn only sets what
    /// changed since.
    private struct AgentChoice {
        var model: String?
        var effort: String?
        var mode: String?
    }

    /// A turn refused before it began: said in the conversation, and the slot handed on.
    private func refuseTurn(_ id: String, _ reason: String) {
        let messageID = UUID().uuidString
        openTurns[id] = OpenTurn(
            assembler: Assembler(messageID: messageID), startedAt: Date(), turnClaudeID: id,
            resume: nil, reportedSessionID: nil)
        retainRunnerTurn(id)
        publish(id, .status("running"))
        fold(id, ["type": "result", "is_error": true, "result": reason])
    }

    private func runAgentTurn(_ id: String, _ turn: AgentTurn, answering question: HeldQuestion?) async {
        guard openTurns[id] != nil else { return }
        if let question, await answerAgentQuestion(id, question, turn: turn) { return }
        guard openTurns[id]?.startedAt == turn.began else { return }
        let agent = turn.agent
        let model = turn.model
        let effort = turn.effort
        let prompt = turn.prompt
        do {
            let connection = try await agentConnection(for: id, agent: agent)
            guard var facts = agentSessionFacts[id] else { throw AcpFailure.notRunning }
            var choice = agentChoices[id] ?? AgentChoice()
            if let model, model != (choice.model ?? facts.currentModel), !facts.models.isEmpty {
                if let changed = try? await connection.setModel(model, facts: facts) {
                    facts = changed
                    choice.effort = nil
                }
                choice.model = model
            }
            if let effort,
                let level = AcpSessionFacts.nearestEffort(effort, in: facts.efforts.map(\.id)),
                level != (choice.effort ?? facts.currentEffort)
            {
                if let changed = try? await connection.setEffort(level, facts: facts) { facts = changed }
                choice.effort = level
            }
            if let mode = turn.mode, mode != (choice.mode ?? facts.currentMode) {
                if facts.modes.contains(where: { $0.id == mode }) {
                    if let changed = try? await connection.setMode(mode, facts: facts) { facts = changed }
                    choice.mode = mode
                } else {
                    forgetUnknownMode(id, mode, staysIn: choice.mode ?? facts.currentMode)
                }
            }
            agentChoices[id] = choice
            if agentConnections[id] === connection { agentSessionFacts[id] = facts }
            let text = agentPrompt(id, prompt)
            agentPromptTurns[id] = turn.began
            let stop = try await connection.prompt(text)
            agentPromptEnded(id, connection, stopReason: stop, failure: nil)
        } catch {
            let connection = agentConnections[id]
            var words = (error as? AcpFailure)?.description ?? String(describing: error)
            if (error as? AcpFailure)?.isAuthRequired == true {
                let name = sessions[id]?.agentName ?? agent
                await agentService?.noteSignedOut(agent, failure: words)
                words = Self.signedOutWords(name)
            }
            agentPromptEnded(id, connection, stopReason: "end_turn", failure: words)
        }
    }

    /// A way of working the agent does not offer was asked for: the conversation stays in the
    /// one it is in, and says so.
    private func forgetUnknownMode(_ id: String, _ mode: String, staysIn current: String?) {
        guard sessions[id]?.mode == mode else { return }
        sessions[id]?.mode = current
        persist()
    }

    /// The agent's prompt is over. It closes the turn it was feeding: the one that sent it, or,
    /// when the agent asked the person something on the way, the turn their answer started. A
    /// turn waiting to send a prompt of its own is let through, and one it was not feeding is
    /// left alone.
    private func agentPromptEnded(
        _ id: String, _ connection: AcpConnection?, stopReason: String, failure: String?
    ) {
        let fed = agentPromptTurns.removeValue(forKey: id)
        let waiter = agentPromptWaiters.removeValue(forKey: id)
        defer { waiter?.resume() }
        if let question = agentQuestions[id], question.connection === connection {
            agentQuestions[id] = nil
            sayWhatFollowedUnanswered(id, question, stopReason: stopReason, failure: failure)
            return
        }
        guard waiter == nil, fed == nil || openTurns[id]?.startedAt == fed else { return }
        finishAgentTurn(id, connection, stopReason: stopReason, failure: failure)
    }

    /// What a turn says when its agent turned out to be signed out, in place of the agent's own
    /// "Authentication required": where the sign-in is, and that the message was not answered.
    static func signedOutWords(_ name: String) -> String {
        "\(name) is signed out on this machine. Sign in to it from the machine's Agents list, then send this again."
    }

    /// The conversation's agent process, started and greeted, with its session open: picked back
    /// up when the agent can, otherwise begun again and handed a brief of what came before.
    private func agentConnection(for id: String, agent: String) async throws -> AcpConnection {
        if let existing = agentConnections[id] {
            if await existing.isRunning, await existing.sessionID != nil { return existing }
            if agentConnections[id] === existing {
                agentConnections[id] = nil
                agentSessionFacts[id] = nil
            }
            Task { await existing.close() }
        }
        guard let service = agentService else {
            throw AcpFailure.rpc(code: -32603, message: "This bridge runs no agents.", detail: nil)
        }
        guard let session = sessions[id] else { throw AcpFailure.notRunning }
        let directory = session.directory ?? runner.workdir
        guard let launch = await service.launch(for: agent, directory: directory) else {
            throw AcpFailure.rpc(
                code: -32603, message: "\(await service.displayName(agent)) is not on this machine any more.",
                detail: nil)
        }
        let name = await service.displayName(agent)
        if sessions[id]?.agentName != name {
            sessions[id]?.agentName = name
            persist()
        }
        let connection = AcpConnection(
            launch: launch,
            onUpdate: { [weak self] connection, data in
                await self?.agentUpdate(id, connection, data)
            },
            onExit: { [weak self] connection in await self?.agentExited(id, connection) },
            onAsk: { [weak self] connection, ask in
                guard let self else { return await connection.turnDown(ask) }
                await self.agentAsked(id, connection, ask)
            },
            onWithdrawn: { [weak self] connection, ask in
                await self?.agentWithdrew(id, connection, ask)
            })
        agentConnections[id] = connection
        agentChoices[id] = nil
        do {
            agentSessionFacts[id] = try await openAgentSession(
                id, on: connection, directory: directory,
                signingInWith: await service.unattendedSignIn(agent))
        } catch {
            if agentConnections[id] === connection { agentConnections[id] = nil }
            await connection.close()
            throw error
        }
        return connection
    }

    /// Starts the agent and opens the conversation's session on it: the one it had, picked back
    /// up, or a new one when the agent no longer has it, which then owes the agent a brief. An
    /// agent that asks to be signed in is refusing both, so that answer is passed on as it is
    /// rather than read as a lost conversation.
    private func openAgentSession(
        _ id: String, on connection: AcpConnection, directory: String, signingInWith method: String?
    ) async throws -> AcpSessionFacts {
        try await connection.start()
        _ = try await connection.initialize()
        if let prior = sessions[id]?.agentSessionID {
            do {
                return try await connection.reopen(
                    sessionID: await agentSessionToResume(id, prior), directory: directory,
                    signingInWith: method)
            } catch let failure as AcpFailure where failure.isAuthRequired {
                throw failure
            } catch {
                needsBrief.insert(id)
            }
        } else if let source = sessions[id]?.agentForkOf {
            if let branch = await branchAgentSession(id, of: source, on: connection, directory: directory) {
                return branch
            }
            needsBrief.insert(id)
        }
        let note = sessions[id].flatMap {
            ClientNote.forAgent(enabled: runner.appendsClientNote, mediaByPath: Self.showsMediaByPath($0))
        }
        let facts = try await connection.newSession(
            directory: directory, signingInWith: method, note: note)
        sessions[id]?.agentSessionID = facts.sessionID
        persist()
        return facts
    }

    /// Branches the agent's own session for a fork made here, so the fork carries on with
    /// everything the agent remembers of the original. Nil when the agent cannot branch, which
    /// leaves the fork to begin a session of its own with a brief.
    private func branchAgentSession(
        _ id: String, of source: String, on connection: AcpConnection, directory: String
    ) async -> AcpSessionFacts? {
        guard await connection.facts.forksSessions,
            let branch = try? await connection.fork(
                sessionID: await agentSessionToResume(id, source), directory: directory)
        else { return nil }
        sessions[id]?.agentSessionID = branch.sessionID
        sessions[id]?.agentForkOf = nil
        persist()
        return branch
    }

    /// Conversations whose agent could not pick its session back up, owed a brief on their next
    /// turn.
    private var needsBrief: Set<String> = []

    /// Answers the agent's own id for the session one of its conversations goes on in.
    private var agentSessionResolver: (@Sendable (_ id: String, _ agent: String) async -> String)?

    func resolveAgentSessions(with resolver: @escaping @Sendable (_ id: String, _ agent: String) async -> String) {
        agentSessionResolver = resolver
    }

    private func agentSessionToResume(_ id: String, _ agentSession: String) async -> String {
        guard let agent = sessions[id]?.agent, let agentSessionResolver else { return agentSession }
        return await agentSessionResolver(agentSession, agent)
    }

    /// What the agent is handed for a turn: the prompt, preceded — once, when the agent lost the
    /// conversation — by a plain account of it from the bridge's own transcript.
    private func agentPrompt(_ id: String, _ prompt: String) -> String {
        guard needsBrief.remove(id) != nil, let session = sessions[id] else { return prompt }
        var lines: [String] = []
        for message in session.messages.dropLast() {
            let text = message.parts.compactMap { part -> String? in
                if case .text(let value) = part { return value }
                return nil
            }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, message.role != .system else { continue }
            lines.append("\(message.role == .user ? "User" : "You"): \(text)")
        }
        guard !lines.isEmpty else { return prompt }
        var brief = lines.joined(separator: "\n\n")
        if brief.count > 24_000 { brief = "…" + String(brief.suffix(24_000)) }
        return """
            This conversation began before you were restarted. What was said so far:

            \(brief)

            Carry on from there. The new message:

            \(prompt)
            """
    }

    private func agentUpdate(_ id: String, _ connection: AcpConnection, _ data: Data) {
        guard agentConnections[id] === connection else { return }
        let params = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let params, noteSessionNews(id, params) { return }
        if openTurns[id] == nil, agentQuestions[id]?.connection === connection {
            if agentQuestions[id]?.missed.count ?? 0 < HeldQuestion.missedLimit {
                agentQuestions[id]?.missed.append(data)
            }
            return
        }
        guard openTurns[id] != nil, let params else { return }
        var translator = agentTranslators[id] ?? AcpTranslator()
        let outputs = translator.translate(params)
        agentTranslators[id] = translator
        for output in outputs {
            switch output {
            case .object(let object):
                fold(id, object)
            case .title(let title):
                guard var session = sessions[id], session.customTitle != true, session.title != title
                else { continue }
                let prior = session.title
                session.title = title
                session.autoTitled = true
                session.agentTitled = true
                let rechaptered = ChapterBook.renamed(
                    &session, to: title, by: .agent, priorTitle: prior)
                sessions[id] = session
                persist()
                if rechaptered { publishChapters(id) }
            }
        }
    }

    /// What an agent says about its session rather than in its answer, with or without a turn
    /// open: the commands it takes, and the way of working it moved to (a plan approved moves
    /// opencode from `plan` to `build`). True when the update was that and nothing else.
    private func noteSessionNews(_ id: String, _ params: [String: Any]) -> Bool {
        if let commands = AgentCommand.listed(in: params) {
            if let agent = sessions[id]?.agent, let service = agentService {
                Task { await service.noteCommands(agent, commands) }
            }
            return true
        }
        if let usage = AcpTranslator.usage(in: params) {
            noteAgentUsage(id, used: usage.used, size: usage.size, costUSD: usage.costUSD)
            return true
        }
        guard let mode = AcpConnection.modeMoved(in: params) else { return false }
        agentSessionFacts[id]?.currentMode = mode
        agentChoices[id]?.mode = mode
        if sessions[id]?.mode != mode {
            sessions[id]?.mode = mode
            persist()
        }
        return true
    }

    /// How full an agent's window is, by the agent's own count, and what its session has cost so
    /// far. Kept for the context reading and written on the conversation at once, since an
    /// agent may say it after its turn has closed.
    private func noteAgentUsage(_ id: String, used: Int, size: Int, costUSD: Double?) {
        agentWindows[id] = AgentWindow(used: used, size: size, measuredAt: Date())
        guard sessions[id]?.lastTokens != used || (costUSD != nil && sessions[id]?.lastCostUSD != costUSD)
        else { return }
        sessions[id]?.lastTokens = used
        if let costUSD, costUSD > 0 { sessions[id]?.lastCostUSD = costUSD }
        persist()
    }

    /// Settles the agent's turn. Folding its result closes it, and closing it starts the next
    /// queued message at once, so only the turn this was called for is closed again here, never
    /// the one that has just taken its place.
    private func finishAgentTurn(
        _ id: String, _ connection: AcpConnection?, stopReason: String, failure: String?
    ) {
        guard let started = openTurns[id]?.startedAt else { return }
        if let connection, agentConnections[id] !== connection, failure == nil { return }
        dropAgentPermissions(id)
        var translator = agentTranslators.removeValue(forKey: id) ?? AcpTranslator()
        if stopReason != "cancelled" {
            for case .object(let object) in translator.closeOpenCalls() { fold(id, object) }
        }
        fold(id, translator.result(stopReason: stopReason, failure: failure))
        if openTurns[id]?.startedAt == started { closeTurn(id, fallback: nil) }
        let now = Date()
        sessions[id]?.agentSyncedAt = now
        agentTurnClosedAt[id] = now
        writeOwedName(id)
    }

    // MARK: - What an agent asks of the person

    /// A form an agent is waiting on, asked on a question card. The turn that asked it ended on
    /// that card, the way a Claude turn ends on a question, while the agent itself is still
    /// inside the same prompt; the person's next message is the answer and starts the turn that
    /// prompt goes on in.
    private struct HeldQuestion {
        static let missedLimit = 2_000

        var ask: AcpAsk.ID
        var connection: AcpConnection
        var form: AgentForm
        var callID: String
        /// What the agent sent while no turn was open to take it.
        var missed: [Data] = []
    }

    /// Leave an agent is waiting on, shown on a card while its turn stays open.
    private struct HeldPermission {
        var ask: AcpAsk.ID
        var connection: AcpConnection
        var card: PermissionAsk
        /// The agent's own option for each answer the card can give.
        var options: [String: String]
    }

    static let questionDismissed = "The question was dismissed."

    private func agentAsked(_ id: String, _ connection: AcpConnection, _ ask: AcpAsk) async {
        guard agentConnections[id] === connection, openTurns[id] != nil else {
            await connection.turnDown(ask)
            return
        }
        if ask.method == AcpAsk.form {
            await agentAskedQuestion(id, connection, ask)
        } else {
            await agentAskedPermission(id, connection, ask)
        }
    }

    /// Puts the agent's form on a question card and ends the turn on it. The answer is the
    /// person's next message, as it is for a question Claude asks, so the card, the notice and
    /// the Live Activity every client already has for a question are the ones this gets.
    private func agentAskedQuestion(_ id: String, _ connection: AcpConnection, _ ask: AcpAsk) async {
        let params = ask.params
        guard let form = AgentForm.read(params, raw: ask.raw) else {
            await connection.turnDown(ask)
            return
        }
        var translator = agentTranslators[id] ?? AcpTranslator()
        let card = translator.ask(form, toolCallID: params["toolCallId"] as? String)
        agentTranslators[id] = translator
        for case .object(let object) in card.outputs { fold(id, object) }
        agentQuestions[id] = HeldQuestion(
            ask: ask.id, connection: connection, form: card.form, callID: card.call)
        fold(id, ["type": "result", "is_error": false])
    }

    /// Names the person's newest message as the answer to a question card, so it is never taken
    /// for a prompt of its own when the conversation is compared with the agent's copy.
    private func markAnswer(_ id: String, to callID: String) {
        guard var session = sessions[id],
            let index = session.messages.lastIndex(where: { $0.role == .user })
        else { return }
        session.messages[index].answers = callID
        sessions[id] = session
        persist()
    }

    /// Hands the agent the answer to what it asked, in the turn the answer started. True when
    /// the agent's open prompt now goes on in this turn. False when this turn owes the agent a
    /// prompt of its own: the agent is gone or has stopped asking, or the message was no answer,
    /// in which case the question is dismissed and its prompt waited out first.
    private func answerAgentQuestion(_ id: String, _ question: HeldQuestion, turn: AgentTurn) async -> Bool {
        let connection = question.connection
        guard agentConnections[id] === connection, await connection.isRunning,
            agentPromptTurns[id] != nil, openTurns[id]?.startedAt == turn.began
        else {
            agentTranslators[id] = AcpTranslator()
            return false
        }
        for update in question.missed { agentUpdate(id, connection, update) }
        guard let answer = question.form.answer(in: turn.said) else {
            seatAnswer(id, callID: question.callID, output: Self.questionDismissed, failed: true)
            await connection.respond(to: question.ask, result: ["action": "cancel"])
            if agentPromptTurns[id] != nil {
                await withCheckedContinuation { agentPromptWaiters[id] = $0 }
            }
            return false
        }
        seatAnswer(id, callID: question.callID, output: answer.recorded, failed: false)
        agentPromptTurns[id] = turn.began
        await connection.respond(to: question.ask, result: ["action": "accept", "content": answer.json])
        return true
    }

    /// Writes the answer onto the card that asked, in whichever stored message holds it, so the
    /// card reads as the decision it took and the agent's own later word on that call is not said
    /// again.
    private func seatAnswer(_ id: String, callID: String, output: String, failed: Bool) {
        agentTranslators[id]?.answered(callID)
        guard var session = sessions[id] else { return }
        for messageIndex in session.messages.indices.reversed() {
            guard
                let partIndex = session.messages[messageIndex].parts.firstIndex(where: { part in
                    if case .tool(let call) = part { return call.id == callID }
                    return false
                }), case .tool(var call) = session.messages[messageIndex].parts[partIndex]
            else { continue }
            call.output = output
            call.status = failed ? .error : .completed
            session.messages[messageIndex].parts[partIndex] = .tool(call)
            sessions[id] = session
            persist()
            broadcaster(for: id).send(.toolUpserted(messageID: session.messages[messageIndex].id, call))
            return
        }
    }

    /// The agent's prompt ended while its question was still on the card: it stopped waiting and
    /// went on, or gave up. What it said meanwhile had no turn to land in, so it gets one now,
    /// a turn nobody typed, and the card stops asking.
    private func sayWhatFollowedUnanswered(
        _ id: String, _ question: HeldQuestion, stopReason: String, failure: String?
    ) {
        seatAnswer(id, callID: question.callID, output: Self.questionDismissed, failed: true)
        guard !question.missed.isEmpty, !inFlight.contains(id), let session = sessions[id] else {
            agentTranslators[id] = nil
            return
        }
        inFlight.insert(id)
        retainRunnerTurn(id)
        journal.turns[id] = TurnRecord(
            turnID: UUID().uuidString, sessionID: id, claudeSessionID: nil,
            prompt: "", displayPrompt: Self.unsolicitedDisplayPrompt, model: session.model,
            effort: session.effort, fork: false, directory: session.directory, startedAt: Date(),
            pid: nil, queued: (pendingPrompts[id] ?? []).map(\.record))
        journal.write(to: journalURL)
        let messageID = UUID().uuidString
        openTurns[id] = OpenTurn(
            assembler: Assembler(messageID: messageID), startedAt: Date(),
            turnClaudeID: id, resume: nil, reportedSessionID: nil)
        publish(id, .status("running"))
        publish(
            id,
            .messageUpserted(
                Message(id: messageID, role: .assistant, parts: [.text("")], createdAt: Date())))
        for update in question.missed { agentUpdate(id, question.connection, update) }
        finishAgentTurn(id, question.connection, stopReason: stopReason, failure: failure)
    }

    /// Holds the agent's request for leave on a card, for a turn sent by an app that shows one
    /// and an agent whose asking the bridge passes on. Any other is given leave at once, which is
    /// how the bridge has always run its agents.
    private func agentAskedPermission(_ id: String, _ connection: AcpConnection, _ ask: AcpAsk) async {
        let agent = sessions[id]?.agent ?? ""
        let passesOn = await agentService?.passesOnPermissions(agent) ?? false
        let said = ask.params["toolCall"] as? [String: Any] ?? [:]
        guard passesOn, showsPermissionCards.contains(id), agentConnections[id] === connection,
            openTurns[id] != nil,
            let held = Self.heldPermission(ask, call: agentTranslators[id]?.call(said) ?? said, on: connection)
        else {
            await connection.allow(ask)
            return
        }
        agentPermissions[id, default: []].append(held)
        publishPermissions(id)
        let name = sessions[id]?.agentName ?? agent
        let title = sessions[id]?.title ?? ""
        let pusher = devicePusher
        Task { await pusher.pushPermission(sessionID: id, title: title, agent: name, ask: held.card) }
    }

    /// The card for a permission request, and the agent's option behind each answer it can give.
    private static func heldPermission(
        _ ask: AcpAsk, call: [String: Any], on connection: AcpConnection
    ) -> HeldPermission? {
        let offered = ask.params["options"] as? [[String: Any]] ?? []
        var options: [String: String] = [:]
        for (decision, kinds) in [("once", ["allow_once"]), ("always", ["allow_always"]), ("reject", ["reject_once", "reject_always"])] {
            let option = kinds.lazy.compactMap { kind in offered.first { $0["kind"] as? String == kind } }.first
            if let optionID = option?["optionId"] as? String { options[decision] = optionID }
        }
        guard !options.isEmpty else { return nil }
        let (tool, input) = AcpTranslator.named(call)
        let words = ["command", "file_path", "url", "query", "pattern", "description"].lazy
            .compactMap { input[$0] as? String }.first { !$0.isEmpty }
        let title = words ?? (call["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tool
        return HeldPermission(
            ask: ask.id, connection: connection,
            card: PermissionAsk(
                id: UUID().uuidString, title: String(title.prefix(2_000)), tool: tool,
                toolCallID: call["toolCallId"] as? String,
                offers: PermissionAsk.decisions.filter { options[$0] != nil }, askedAt: Date()),
            options: options)
    }

    func heldPermissions(_ id: String) -> [PermissionAsk] {
        (agentPermissions[id] ?? []).map(\.card)
    }

    /// The requests for leave a conversation holds, on the wire and on its Live Activity, which
    /// says the turn needs the person for as long as one is held.
    private func publishPermissions(_ id: String) {
        let asks = heldPermissions(id)
        broadcaster(for: id).send(.permissions(asks))
        let now = Date()
        toCard { await $0.noteEvent(.permissions(asks), sessionID: id, now: now) }
    }

    enum PermissionOutcome: Equatable {
        case answered
        case unknownSession
        case unknownAsk
        case unknownDecision
    }

    /// Gives a held request its answer: the agent's own option for it, or the nearest it offered
    /// (an agent with no standing yes takes `always` as this once).
    func answerPermission(_ id: String, ask askID: String, decision: String) async -> PermissionOutcome {
        guard sessions[id] != nil else { return .unknownSession }
        guard PermissionAsk.decisions.contains(decision) else { return .unknownDecision }
        guard let index = agentPermissions[id]?.firstIndex(where: { $0.card.id == askID }),
            let held = agentPermissions[id]?.remove(at: index)
        else { return .unknownAsk }
        publishPermissions(id)
        let fallbacks = ["once": ["once", "always"], "always": ["always", "once"], "reject": ["reject"]]
        let option = (fallbacks[decision] ?? []).lazy.compactMap { held.options[$0] }.first
        if let option {
            await held.connection.respond(
                to: held.ask, result: ["outcome": ["outcome": "selected", "optionId": option]])
        } else {
            await held.connection.respond(to: held.ask, result: ["outcome": ["outcome": "cancelled"]])
        }
        return .answered
    }

    /// The agent took back something it had asked before anybody answered.
    private func agentWithdrew(_ id: String, _ connection: AcpConnection, _ ask: AcpAsk.ID) {
        guard let index = agentPermissions[id]?.firstIndex(where: { $0.ask == ask && $0.connection === connection })
        else { return }
        agentPermissions[id]?.remove(at: index)
        publishPermissions(id)
    }

    /// Nothing is asked once a turn is over: what was still on a card is taken off it.
    private func dropAgentPermissions(_ id: String) {
        guard agentPermissions.removeValue(forKey: id)?.isEmpty == false else { return }
        publishPermissions(id)
    }

    private func endAgentTurnIfStillStopping(
        _ id: String, _ connection: AcpConnection, turnStartedAt stopped: Date?
    ) async {
        guard let open = openTurns[id], open.startedAt == stopped, agentConnections[id] === connection
        else { return }
        agentConnections[id] = nil
        await connection.terminate()
        finishAgentTurn(id, nil, stopReason: "cancelled", failure: nil)
    }

    private func agentExited(_ id: String, _ connection: AcpConnection) async {
        guard agentConnections[id] === connection else { return }
        agentConnections[id] = nil
        agentSessionFacts[id] = nil
        agentQuestions[id] = nil
        guard openTurns[id] != nil else { return }
        let tail = await connection.stderrTail()
        finishAgentTurn(
            id, nil, stopReason: "end_turn",
            failure: tail.isEmpty ? "The agent exited in the middle of the turn." : tail)
    }

    private func dropAgentConnection(_ id: String) {
        agentSessionFacts[id] = nil
        agentTranslators[id] = nil
        agentChoices[id] = nil
        agentQuestions[id] = nil
        dropAgentPermissions(id)
        guard let connection = agentConnections.removeValue(forKey: id) else { return }
        Task { await connection.close() }
    }

    /// Ends agent processes nobody is waiting on: one that exited, one idle past its keep, and,
    /// among agents that can pick a conversation back up, the longest idle beyond the number of
    /// processes the machine keeps warm. An agent that cannot reopen a session keeps its process
    /// for the whole keep, since ending it costs the agent its memory of the conversation.
    private func reapIdleAgents(now: Date) async {
        var idle: [(id: String, connection: AcpConnection, lastActivityAt: Date, reopens: Bool)] = []
        for (id, connection) in agentConnections where openTurns[id] == nil {
            guard await connection.isRunning else {
                if openTurns[id] == nil, agentConnections[id] === connection { dropAgentConnection(id) }
                continue
            }
            let facts = await connection.facts
            idle.append(
                (id, connection, await connection.lastActivityAt, facts.resumeSession || facts.loadSession))
        }
        idle.sort { $0.lastActivityAt < $1.lastActivityAt }
        let spare = idle.count { $0.reopens } - processPool
        var ended = 0
        for entry in idle {
            let overKeep = now.timeIntervalSince(entry.lastActivityAt) > processTTL
            let overPool = entry.reopens && ended < spare && agentQuestions[entry.id] == nil
            guard overKeep || overPool else { continue }
            guard openTurns[entry.id] == nil, agentConnections[entry.id] === entry.connection else { continue }
            if entry.reopens { ended += 1 }
            dropAgentConnection(entry.id)
        }
    }

    func liveTurnMessage(_ id: String) -> Message? { liveTurns[id] }

    private func mirrorLiveTurn(_ id: String, _ event: BridgeEvent) {
        switch event {
        case .messageUpserted(let message) where message.role == .assistant:
            guard settledTurnMessageIDs[id] != message.id else { return }
            liveTurns[id] = message
        case .partTextDelta(let messageID, let delta):
            guard var message = liveTurns[id], message.id == messageID else { return }
            if case .text(let existing) = message.parts.last {
                message.parts[message.parts.count - 1] = .text(existing + delta)
            } else {
                message.parts.append(.text(delta))
            }
            liveTurns[id] = message
        case .toolUpserted(let messageID, let tool):
            guard var message = liveTurns[id], message.id == messageID else { return }
            let index = message.parts.firstIndex { part in
                if case .tool(let call) = part { return call.id == tool.id }
                return false
            }
            if let index {
                message.parts[index] = .tool(tool)
            } else {
                message.parts.append(.tool(tool))
            }
            liveTurns[id] = message
        default:
            break
        }
    }

    /// The end of background work, seated on the stored call that started it.
    ///
    /// The report arrives in the middle of some later turn, so the call it names is nearly always
    /// in a message this store persisted turns ago — which is why the runner cannot finish the job
    /// on its own and hands the outcome here. A report for a call this bridge never saw matches
    /// nothing and is dropped; the same report twice writes the same value twice.
    ///
    /// It goes back out as ``BridgeEvent/toolUpserted(messageID:_:)`` rather than a case of its
    /// own: by the time the message is found there *is* a message id and a whole call to send, and
    /// every client already knows how to seat one. A new case would say the same thing in a word
    /// no client speaks yet.
    private func seatBackgroundOutcome(
        _ id: String, toolID: String, outcome: BackgroundOutcome
    ) {
        guard var session = sessions[id] else { return }
        for messageIndex in session.messages.indices {
            guard
                let partIndex = session.messages[messageIndex].parts.firstIndex(where: { part in
                    if case .tool(let call) = part { return call.id == toolID }
                    return false
                }), case .tool(var call) = session.messages[messageIndex].parts[partIndex]
            else { continue }
            call.background = outcome
            session.messages[messageIndex].parts[partIndex] = .tool(call)
            sessions[id] = session
            persist()
            broadcaster(for: id).send(
                .toolUpserted(messageID: session.messages[messageIndex].id, call))
            return
        }
    }

    private var turnProcessIDs: [String: Int32] = [:]
    /// The process id of each conversation's process, kept across its turns: a turn the CLI starts
    /// by itself is on that process from its first line, and Stop reads the turn's process id to
    /// know the prompt has reached it.
    private var processPIDs: [String: (process: ObjectIdentifier, pid: Int32)] = [:]

    private func registerTurnProcess(_ id: String, pid: Int32) {
        turnProcessIDs[id] = pid
        guard journal.turns[id] != nil else { return }
        journal.turns[id]?.pid = pid
        journal.write(to: journalURL)
    }

    /// Links the real Claude session id onto a stored session as soon as the runner reports it
    /// (the stream's `init` event), so the session's own live transcript counts as claimed for the
    /// whole first turn instead of surfacing as a second, effort-less "discovered" card alongside it.
    /// Handles mid-conversation id rotation (compaction/resume mints a fresh transcript id): the
    /// superseded id is retained via ``setClaudeSessionID(_:on:)`` so its transcript stays claimed.
    private func linkClaudeSession(_ id: String, claudeSessionID sid: String) {
        if journal.turns[id]?.claudeSessionID != sid, journal.turns[id] != nil {
            journal.turns[id]?.claudeSessionID = sid
            journal.write(to: journalURL)
        }
        guard var session = sessions[id], session.claudeSessionID != sid else { return }
        let supersededTurnID = session.claudeSessionID ?? id
        if let held = runnerTurnClaudeIDs.removeValue(forKey: supersededTurnID) {
            runnerTurnClaudeIDs[sid, default: 0] += held
        }
        setClaudeSessionID(sid, on: &session)
        sessions[id] = session
        persist()
    }

    /// Repoints a session at a new resumable Claude id, preserving any id it
    /// replaces so the superseded (rotated/compacted) transcript stays claimed
    /// and never resurfaces as a duplicate discovered session.
    private func setClaudeSessionID(_ new: String?, on session: inout Session) {
        if let old = session.claudeSessionID, old != new {
            var priors = session.priorClaudeSessionIDs ?? []
            if !priors.contains(old) { priors.append(old) }
            session.priorClaudeSessionIDs = priors
        }
        session.claudeSessionID = new
    }

    /// Stops a turn this bridge is running by terminating its claude process and pauses the queue
    /// behind it; the runner's stream ends and the partial turn is persisted normally. Stop means
    /// stop: leaving the queue to drain would start a fresh turn the moment the one the user just
    /// killed ended, but what people queued is theirs to cancel, so the items stay until a new
    /// message, an enqueue or a resume lets the queue run again.
    ///
    /// The turn is interrupted the way the TUI's Escape does it, which keeps the process and the
    /// background work it carries; a process that does not answer the interrupt is terminated. A
    /// stop that lands before the turn's prompt was handed to the CLI, while it is still starting,
    /// is not sent to it: the launch sees the stop before it hands the prompt over and closes the
    /// turn instead. The interrupt used to fail on a process not yet running, or reach the CLI
    /// ahead of the prompt, and the prompt then ran to its end.
    func abortTurn(_ id: String) -> (stopped: Bool, discarded: Int, paused: Bool) {
        let discarded = pendingPrompts.removeValue(forKey: id)?.count ?? 0
        let stopping = openTurns[id] != nil || isAdoptedTurn(id)
        let paused = (stopping || !(sharedQueues[id] ?? []).isEmpty) && pauseQueue(id)
        if journal.turns[id] != nil {
            journal.turns[id]?.queued = []
            if stopping { journal.turns[id]?.stopped = true }
            journal.write(to: journalURL)
        }
        guard stopping else { return (false, discarded, paused) }
        let stoppedTurn = openTurns[id]?.startedAt
        stoppedTurns.insert(id)
        let now = Date()
        toCard { await $0.noteStopped(sessionID: id, now: now) }
        if let connection = agentConnections[id] {
            agentTranslators[id]?.stopping = true
            let grace = abortGrace
            Task { [weak self] in
                await connection.cancel()
                try? await Task.sleep(for: .seconds(grace))
                await self?.endAgentTurnIfStillStopping(id, connection, turnStartedAt: stoppedTurn)
            }
            return (true, discarded, paused)
        }
        guard let process = processes[id] else {
            guard let pid = turnProcessIDs[id] else { return (false, discarded, paused) }
            kill(pid, SIGTERM)
            return (true, discarded, paused)
        }
        guard turnProcessIDs[id] != nil else { return (true, discarded, paused) }
        let grace = abortGrace
        Task { [weak self] in
            guard await process.interrupt() else {
                await process.terminate()
                return
            }
            try? await Task.sleep(for: .seconds(grace))
            await self?.endIfStillStopping(id, process, turnStartedAt: stoppedTurn)
        }
        return (true, discarded, paused)
    }

    /// A turn a CLI kept running across a restart of the bridge, adopted rather than opened here:
    /// it has no open turn of its own, only the process id it runs as, which Stop ends.
    private func isAdoptedTurn(_ id: String) -> Bool {
        openTurns[id] == nil && inFlight.contains(id) && turnProcessIDs[id] != nil
    }

    /// An interrupt the CLI accepted and then never closed the turn for — a tool it could not
    /// kill — is finished the hard way, so a stop that was pressed is a stop that happens. Only the
    /// turn that was stopped: one the person sent after the stop closed it runs on the same process
    /// and was killed by this timer ten seconds in.
    private func endIfStillStopping(
        _ id: String, _ process: ClaudeProcess, turnStartedAt stopped: Date?
    ) async {
        guard let open = openTurns[id], open.startedAt == stopped, processes[id] === process
        else { return }
        await process.terminate()
    }

    /// What a client draws: the items waiting, in arrival order, and whether draining is held back.
    func queueSnapshot(_ id: String) -> QueueSnapshot {
        QueueSnapshot(queue: (sharedQueues[id] ?? []).map(\.item), paused: pausedQueues.contains(id))
    }

    /// The snapshot a new subscriber is greeted with, or `nil` when there is nothing to say.
    func queueGreeting(_ id: String) -> QueueSnapshot? {
        let snapshot = queueSnapshot(id)
        return snapshot.queue.isEmpty && !snapshot.paused ? nil : snapshot
    }

    /// Tells the subscribers of every queue that came back from the journal that it is there, and
    /// paused. Run once the hub is wired, so the bridge-wide stream hears it too.
    private func announceRestoredQueues() {
        let restored = restoredQueueIDs
        restoredQueueIDs = []
        for id in restored { broadcaster(for: id).send(.queue(queueSnapshot(id))) }
    }

    /// Writes the session's queue to the journal and tells every client what it now holds.
    private func publishQueue(_ id: String) {
        if let items = sharedQueues[id], !items.isEmpty {
            journal.queues[id] = PersistedQueue(items: items, paused: pausedQueues.contains(id))
        } else {
            journal.queues[id] = nil
        }
        journal.write(to: journalURL)
        broadcaster(for: id).send(.queue(queueSnapshot(id)))
    }

    /// Holds the queue back. True when this call is what paused it.
    private func pauseQueue(_ id: String) -> Bool {
        guard pausedQueues.insert(id).inserted else { return false }
        publishQueue(id)
        return true
    }

    private static let startedMemory = 64

    private func rememberStarted(_ id: String, _ itemID: String) {
        var recent = startedQueueIDs[id] ?? []
        recent.append(itemID)
        startedQueueIDs[id] = Array(recent.suffix(Self.startedMemory))
    }

    private static func held(
        id: String, text: String, kind: String, model: String?, effort: String?,
        stored: [StoredAttachment]
    ) -> HeldQueueItem {
        HeldQueueItem(
            item: QueuedItem(
                id: id, text: text, kind: kind, model: model, effort: effort,
                attachments: stored.map {
                    QueueAttachment(
                        mime: $0.file.mime, filename: $0.file.filename ?? "", size: $0.size)
                },
                createdAt: Date()),
            files: stored.map(\.file))
    }

    private func removeFiles(of held: HeldQueueItem) {
        for file in held.files { try? FileManager.default.removeItem(atPath: file.path) }
    }

    /// Takes the first item off the queue, if the queue has one.
    private func popQueueHead(_ id: String) -> HeldQueueItem? {
        guard var queue = sharedQueues[id], !queue.isEmpty else { return nil }
        let head = queue.removeFirst()
        sharedQueues[id] = queue.isEmpty ? nil : queue
        publishQueue(id)
        return head
    }

    /// Starts a turn for an item that has left the queue. This is the moment its user message
    /// exists: the transcript only ever holds what has been sent to the model.
    private func startQueued(_ id: String, _ held: HeldQueueItem) {
        rememberStarted(id, held.item.id)
        guard recordUserMessage(id, display: held.item.text, files: held.files) else {
            inFlight.remove(id)
            return
        }
        inFlight.insert(id)
        startTurn(
            id,
            QueuedPrompt(
                prompt: Self.prompt(held.item.text, files: held.files).trimmingCharacters(
                    in: .whitespacesAndNewlines),
                displayPrompt: held.item.text, model: held.item.model, effort: held.item.effort))
    }

    /// Starts the head of the queue when nothing is running and nothing holds the queue back.
    private func drainQueueIfIdle(_ id: String) {
        guard !holdsMessages(id), !pausedQueues.contains(id), sessions[id] != nil,
            let head = popQueueHead(id)
        else { return }
        startQueued(id, head)
    }

    /// Queues a message behind the running turn, or starts it at once when nothing is running.
    /// Idempotent on the client's id: an item already queued, or one that already started, is
    /// answered with the current snapshot and changes nothing.
    func enqueue(_ id: String, request: EnqueueRequest) -> EnqueueOutcome {
        guard sessions[id] != nil else { return .unknownSession }
        let itemID = request.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !itemID.isEmpty else { return .invalid("An item needs an id.") }
        let kind = request.kind ?? QueuedItem.promptKind
        guard kind == QueuedItem.promptKind || kind == QueuedItem.commandKind else {
            return .invalid("kind is prompt or command.")
        }
        if (sharedQueues[id] ?? []).contains(where: { $0.item.id == itemID }) {
            return .accepted(started: false, snapshot: queueSnapshot(id))
        }
        if startedQueueIDs[id]?.contains(itemID) == true {
            return .accepted(started: true, snapshot: queueSnapshot(id))
        }
        let attachments = request.attachments ?? []
        guard !request.text.isEmpty || !attachments.isEmpty else {
            return .invalid("An item needs text or an attachment.")
        }
        autoContinues[id] = 0
        cooldowns[id] = nil
        let held = Self.held(
            id: itemID, text: request.text, kind: kind, model: request.model,
            effort: request.effort, stored: keepAttachments(attachments, sessionID: id))
        let wasPaused = pausedQueues.remove(id) != nil
        if !holdsMessages(id), (sharedQueues[id] ?? []).isEmpty {
            if wasPaused { publishQueue(id) }
            startQueued(id, held)
            return .accepted(started: true, snapshot: queueSnapshot(id))
        }
        sharedQueues[id, default: []].append(held)
        publishQueue(id)
        drainQueueIfIdle(id)
        return .accepted(started: false, snapshot: queueSnapshot(id))
    }

    /// Changes a queued item's words, model or effort. An item that has started, or is gone, can
    /// no longer be changed.
    func editQueued(_ id: String, itemID: String, request: EditQueuedRequest) -> QueueChangeOutcome {
        guard sessions[id] != nil else { return .unknownSession }
        guard var queue = sharedQueues[id], let index = queue.firstIndex(where: { $0.item.id == itemID })
        else { return .alreadyStarted }
        if let text = request.text { queue[index].item.text = text }
        if let model = request.model { queue[index].item.model = model.isEmpty ? nil : model }
        if let effort = request.effort { queue[index].item.effort = effort.isEmpty ? nil : effort }
        sharedQueues[id] = queue
        publishQueue(id)
        return .changed(queueSnapshot(id))
    }

    /// Takes an item out of the queue. Cancelling what is already gone is fine, so a retry is
    /// safe; cancelling what has started is not.
    func cancelQueued(_ id: String, itemID: String) -> QueueChangeOutcome {
        guard sessions[id] != nil else { return .unknownSession }
        guard var queue = sharedQueues[id], let index = queue.firstIndex(where: { $0.item.id == itemID })
        else {
            return startedQueueIDs[id]?.contains(itemID) == true
                ? .alreadyStarted : .changed(queueSnapshot(id))
        }
        removeFiles(of: queue.remove(at: index))
        sharedQueues[id] = queue.isEmpty ? nil : queue
        publishQueue(id)
        return .changed(queueSnapshot(id))
    }

    /// Lets a held queue run again, starting its head when the session is idle.
    func resumeQueue(_ id: String) -> QueueChangeOutcome {
        guard sessions[id] != nil else { return .unknownSession }
        if pausedQueues.remove(id) != nil { publishQueue(id) }
        drainQueueIfIdle(id)
        return .changed(queueSnapshot(id))
    }

    /// True while this bridge holds a turn slot for the session — including a prompt still waiting
    /// in its queue, which is why `/clear` consults it rather than the process table.
    func hasQueuedOrRunningTurn(_ id: String) -> Bool {
        inFlight.contains(id)
    }

    /// How many conversations have work in flight on this machine, counting a turn this bridge is
    /// running and a transcript somebody is growing in a terminal as one thing each.
    ///
    /// The two facts have to be unioned rather than picked between: a bridge-run turn whose single
    /// tool has been quiet for four minutes is invisible on disk, and a `claude` somebody started at
    /// the desk is invisible in here. A restart ends both.
    ///
    /// Background work a process is still carrying between turns counts too: nothing is being
    /// answered, but a restart would kill it all the same.
    func turnsInFlight(activeClaudeIDs: Set<String>) async -> Int {
        var busy = Set<String>()
        for id in inFlight { busy.insert(sessions[id]?.claudeSessionID ?? id) }
        for (id, process) in processes where await !process.liveTasks.isEmpty {
            busy.insert(sessions[id]?.claudeSessionID ?? id)
        }
        return busy.union(activeClaudeIDs).count
    }

    func hasRunnerTurnInFlight(claudeSessionID: String) -> Bool {
        runnerTurnClaudeIDs[claudeSessionID] != nil
    }

    /// True while this bridge's own runner is (or was, within the window)
    /// writing the session's transcript — used to tell our own transcript
    /// residue apart from an external process working in the session.
    func recentRunnerActivity(claudeSessionID: String, within seconds: TimeInterval) -> Bool {
        if runnerTurnClaudeIDs[claudeSessionID] != nil { return true }
        guard let finished = lastRunnerFinish[claudeSessionID] else { return false }
        return Date().timeIntervalSince(finished) < seconds
    }

    /// Whether a process this bridge holds carries background work on the transcript, or let the
    /// last of it go within the window. The agents and workflows such work runs write the
    /// transcript's sidecars long after the turn that started them closed, and those writes are
    /// this bridge's own; the transcript itself stays quiet until the CLI takes up the work's
    /// report in a turn of its own.
    func carriesWork(claudeSessionID: String, within seconds: TimeInterval) -> Bool {
        let carrying = carriedWork.keys.contains { id in
            (sessions[id]?.claudeSessionID ?? id) == claudeSessionID
        }
        if carrying { return true }
        guard let ended = lastWorkEnd[claudeSessionID] else { return false }
        return Date().timeIntervalSince(ended) < seconds
    }

    private var lastRunnerFinish: [String: Date] = [:]

    /// Backfills a compacted turn's seam with the summary from the transcript. The runner's seam
    /// carries the numbers the CLI streamed, so it renders the moment it happens; the summary is
    /// in the boundary record alone, which the CLI flushes around the time the turn ends.
    private func fillCompaction(
        _ id: String, messageID: String, claudeSessionID: String?
    ) async {
        guard let claudeSessionID, let index else { return }
        for attempt in 0..<Self.compactionFillAttempts {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(700)) }
            guard let path = await index.path(for: claudeSessionID),
                let compaction = Compaction.lastRecorded(atPath: path), compaction.summary != nil
            else { continue }
            guard var session = sessions[id],
                let messageIndex = session.messages.firstIndex(where: { $0.id == messageID }),
                let partIndex = session.messages[messageIndex].parts.firstIndex(where: { part in
                    if case .compaction = part { return true }
                    return false
                })
            else { return }
            session.messages[messageIndex].parts[partIndex] = .compaction(compaction)
            sessions[id] = session
            persist()
            broadcaster(for: id).send(.messageUpserted(session.messages[messageIndex]))
            return
        }
    }

    /// The boundary record lands in the transcript around the time the turn ends, not before it.
    private static let compactionFillAttempts = 6

    private func finishTurn(
        _ id: String, outcome: ClaudeRunner.Outcome, turnClaudeID: String, startedAt: Date
    ) {
        let turnDuration = Date().timeIntervalSince(startedAt)
        turnProcessIDs[id] = nil
        clearJournal(id)
        liveTurns[id] = nil
        settledTurnMessageIDs[id] = outcome.messages.last { $0.role == .assistant }?.id
            ?? outcome.messages.last?.id
        releaseRunnerTurn(turnClaudeID)
        lastRunnerFinish[turnClaudeID] = Date()
        if let newID = outcome.claudeSessionID, newID != turnClaudeID {
            releaseRunnerTurn(newID)
            lastRunnerFinish[newID] = Date()
        }
        let answer = outcome.messages.map(Self.plainText).joined(separator: "\n")
        defer {
            queueBackgroundContinuation(id, answer: answer)
            advanceQueue(id)
        }
        guard var session = sessions[id] else { return }
        for message in outcome.messages {
            if let existing = session.messages.firstIndex(where: { $0.id == message.id }) {
                session.messages[existing] = message
            } else {
                session.messages.append(message)
            }
        }
        setClaudeSessionID(outcome.claudeSessionID, on: &session)
        session.pendingFork = nil
        // A resumed turn that reaches its end is the interruption over. Clearing it only here — and
        // never when the resume is merely sent — means a bridge that dies again mid-resume comes
        // back still knowing the work was cut off.
        if session.interruption?.isResumed == true {
            session.interruption = nil
            broadcaster(for: id).send(.interrupted(nil))
        }
        if let cost = outcome.costUSD { session.lastCostUSD = cost }
        if let tokens = outcome.tokens { session.lastTokens = tokens }
        session.updatedAt = Date()
        sessions[id] = session
        moveToFront(id)
        persist()
        maybeAutoTitle(id)
        if outcome.didCompact, let seam = outcome.messages.last(where: Self.isSeam) {
            let claudeID = session.claudeSessionID
            Task { await self.fillCompaction(id, messageID: seam.id, claudeSessionID: claudeID) }
        }
        let toolCount = outcome.messages.flatMap(\.parts).count { part in
            if case .tool = part { return true }
            return false
        }
        let title = session.title
        let claudeID = session.claudeSessionID ?? id
        let index = self.index
        let ending = Self.ending(of: outcome.messages)
        let now = Date()
        let failureText = failedMessages.removeValue(forKey: id)
        let wasStopped = stoppedTurns.contains(id)
        let wasFailed = failedTurns.contains(id)
        let settled = CardDetail.settled(
            ending: ending, stopped: stoppedTurns.remove(id) != nil,
            failed: failedTurns.remove(id) != nil)
        let quiet = quietTurns.remove(id) != nil && !wasFailed && !wasStopped
            && Self.saysNothingNew(answer)
        if let observer = turnEndObserver {
            let note = TurnEndNote(
                answer: answer, failure: wasFailed ? (failureText ?? "") : nil, stopped: wasStopped,
                quiet: quiet)
            Task { await observer(id, note) }
        }
        if quiet {
            settleQuietly(id, messages: outcome.messages)
            work.workStopped(id, at: now)
            scheduleSettleCheck(id)
            return
        }
        let waitEnding = TurnWaitEnding(settled: settled)
        lastEndings[id] = LastTurnEnding(
            ending: waitEnding, title: title, toolCount: toolCount, duration: turnDuration,
            lastMessageID: outcome.messages.last?.id, endedAt: now)
        let notice = NoticePush.additions(
            sessionID: id, messages: outcome.messages, settled: settled,
            duration: turnDuration, toolCount: toolCount,
            prompt: NoticePush.lastUserPrompt(in: session.messages),
            server: NoticePush.serverName, errorText: failureText)
        noteEnding(
            id, began: startedAt, tools: toolCount,
            ending: PendingEnding(
                title: title, claudeID: claudeID, failed: notice.kind == .failed,
                ending: waitEnding, endedAt: now, lastMessageID: outcome.messages.last?.id,
                notice: notice))
        toCard {
            await $0.endTurn(
                sessionID: id, toolCount: toolCount, ending: ending, title: title, now: now)
        }
        Task {
            let goal = await index?.goal(for: claudeID)
            await devicePusher.pushTurnEnd(
                sessionID: id, title: title, toolCount: toolCount, failed: wasFailed,
                duration: turnDuration, goal: goal, notice: notice, occasion: .turnClosed)
        }
    }

    /// Files a closed turn under the stretch of work it belongs to. A turn that stopped to ask
    /// the person something ends the stretch there, because the answer is theirs to give; any
    /// other ending waits for the work to settle before the devices that want that hear of it.
    private func noteEnding(_ id: String, began: Date, tools: Int, ending: PendingEnding) {
        guard ending.notice.kind != .question else {
            work.waitsOnPerson(id)
            settleChecks[id] = nil
            return
        }
        work.turnEnded(id, began: began, tools: tools, ending: ending)
        scheduleSettleCheck(id)
    }

    /// Queues one more turn when the one that just ended left background work running.
    ///
    /// A headless `claude -p` is one process per turn, so a workflow or a background command still
    /// going when the turn's answer lands is killed with the process. The harness records the
    /// orphans and picks them up on the next prompt — which, without this, has to be a person
    /// noticing a session that looks finished and typing something. Sending that prompt here is
    /// what makes an unattended run actually unattended. It queues rather than starts: the turn
    /// slot is still held at this point and ``advanceQueue`` runs immediately after.
    private func queueBackgroundContinuation(_ id: String, answer: String = "") {
        guard pendingPrompts[id]?.isEmpty ?? true else { return }
        guard pausedQueues.contains(id) || (sharedQueues[id] ?? []).isEmpty else { return }
        guard let session = sessions[id] else { return }
        guard session.interruption == nil else { return }
        let attempts = autoContinues[id] ?? 0
        guard attempts < AutoContinue.limit else { return }
        if let lifts = Cooldown.resetsAt(answer) {
            waitOutCooldown(id, until: lifts)
            return
        }
        // A process that is still there carries its own background work and will start a turn
        // for it when it ends; the orphans this scan finds are only orphans once nothing is
        // running them.
        guard processes[id] == nil else {
            autoContinues[id] = 0
            return
        }
        let pending = BackgroundScan.pending(
            claudeSessionID: session.claudeSessionID,
            directory: session.directory ?? runner.workdir)
        let fresh = pending.workflows.filter { handledOrphans[id]?[$0.id] != $0.progress }
        guard !fresh.isEmpty else {
            autoContinues[id] = 0
            return
        }
        for run in fresh { handledOrphans[id, default: [:]][run.id] = run.progress }
        autoContinues[id] = attempts + 1
        let pendingFresh = PendingBackground(workflows: fresh)
        let message = Message(
            id: UUID().uuidString, role: .user,
            parts: [.text(pendingFresh.reason + " Picking it back up.")], createdAt: Date())
        sessions[id]?.messages.append(message)
        broadcaster(for: id).send(.messageUpserted(message))
        pendingPrompts[id, default: []].append(
            QueuedPrompt(
                prompt: AutoContinue.prompt, displayPrompt: pendingFresh.reason + " Picking it back up.",
                model: nil, effort: nil))
    }

    /// Sleeps until the account has quota again, then picks the work back up.
    ///
    /// A turn that ends on the session limit has not failed at anything except timing, and the
    /// refusal says when the limit lifts. Queueing a continuation immediately would spend the
    /// whole cap discovering the limit is still there, so the wait is the fix; a person sending
    /// anything in the meantime takes the session back and this lets go of it.
    private func waitOutCooldown(_ id: String, until moment: Date) {
        guard cooldowns[id] == nil else { return }
        let generation = (autoContinues[id] ?? 0)
        cooldowns[id] = moment
        let notice = Cooldown.notice(moment)
        let message = Message(
            id: UUID().uuidString, role: .user, parts: [.text(notice)], createdAt: Date())
        sessions[id]?.messages.append(message)
        broadcaster(for: id).send(.messageUpserted(message))
        Task { [weak self] in
            let delay = max(0, moment.timeIntervalSinceNow + Cooldown.margin)
            try? await Task.sleep(for: .seconds(delay))
            await self?.cooldownLifted(id, generation: generation)
        }
    }

    private func cooldownLifted(_ id: String, generation: Int) {
        guard cooldowns[id] != nil, (autoContinues[id] ?? 0) == generation else { return }
        cooldowns[id] = nil
        guard !inFlight.contains(id), sessions[id] != nil else { return }
        autoContinues[id] = generation + 1
        inFlight.insert(id)
        startTurn(
            id,
            QueuedPrompt(
                prompt: AutoContinue.prompt, displayPrompt: AutoContinue.prompt, model: nil,
                effort: nil))
    }

    /// Starts whatever queued behind the turn that just ended, or gives the session's turn slot
    /// back. The session goes idle here rather than in ``ClaudeRunner``: the runner only knows its
    /// own process ended, and announcing idle with a prompt still queued drains every client's
    /// local queue into turns nobody asked for.
    private func advanceQueue(_ id: String) {
        if var queue = pendingPrompts[id], !queue.isEmpty {
            let next = queue.removeFirst()
            pendingPrompts[id] = queue.isEmpty ? nil : queue
            startTurn(id, next)
            return
        }
        pendingPrompts[id] = nil
        if !pausedQueues.contains(id), let head = popQueueHead(id) {
            startQueued(id, head)
            return
        }
        inFlight.remove(id)
        clearJournal(id)
        broadcaster(for: id).send(.status("idle"))
    }

    private func clearJournal(_ id: String) {
        guard journal.turns.removeValue(forKey: id) != nil else { return }
        journal.write(to: journalURL)
    }

    /// What a resume did with the briefing it composed.
    ///
    /// "Already picked up" is its own answer rather than a shade of "nothing to pick up": a client
    /// whose card raced the resume — a second press, or a card drawn before the broadcast landed —
    /// is not out of luck, it is out of date, and the two want opposite things done about the card.
    enum ResumeOutcome: Sendable, Equatable {
        case started
        case queued(position: Int)
        case alreadyResumed(Interruption)
        case noInterruption
        case unknownSession
    }

    /// What letting an interruption go found to let go of.
    enum DismissOutcome: Sendable, Equatable {
        case dismissed
        case noInterruption
        case unknownSession
    }

    /// The first thing this bridge does on the way back up: decide what became of every turn it had
    /// open when it stopped.
    ///
    /// The transcript is the authority, not the journal and not the process table — a turn that
    /// closed on disk finished, whether or not anything was alive to watch it, and a turn that
    /// never closed did not. Three outcomes, and every one of them says something: the answer is
    /// taken back out of the transcript and the queue behind it drains; or the child outlived us
    /// and is still working, in which case it is watched to its end rather than declared lost; or
    /// the work was cut off, which is a state with a name, a record of how far it got, and an offer
    /// to continue. What there is no longer is a fourth outcome where a conversation simply sits
    /// there looking finished.
    func recoverJournaledTurns() async {
        announceRestoredQueues()
        guard !journal.turns.isEmpty else { return }
        let bootedAt = MachineUptime.bootedAt()
        let records = journal.turns.values.sorted { $0.startedAt < $1.startedAt }
        for record in records {
            guard sessions[record.sessionID] != nil else {
                clearJournal(record.sessionID)
                continue
            }
            let claudeID = record.claudeSessionID ?? record.sessionID
            let path = await index?.path(for: claudeID)
            switch TurnRecovery.verdict(
                for: record, transcriptPath: path, bootedAt: bootedAt)
            {
            case .completed:
                await settleFromTranscript(record)
            case .stillRunning(let pid):
                adoptRunningTurn(record, pid: pid)
            case .interrupted:
                markInterrupted(record, transcriptPath: path)
            }
        }
    }

    /// Takes a finished turn back out of the transcript the CLI wrote while nothing was listening,
    /// then drains whatever was queued behind it. Those prompts were accepted and never started —
    /// nothing about them is half-done — so running them is what the session was already promised.
    /// Takes down a card whose resumed turn ended somewhere other than ``finishTurn``.
    ///
    /// A turn picked back up can finish while this bridge is not the thing watching it — the
    /// process outlived a restart, or the transcript closed and recovery read the answer off disk.
    /// Those paths clear the journal and the turn slot but used to leave the resumed record
    /// standing, so the card came back after the work it described was already over and every
    /// press of it was refused. The record is the promise that a decision is still owed; once the
    /// decision has been carried out, however the turn ended, the promise is kept.
    private func settleResumedInterruption(_ id: String) {
        guard sessions[id]?.interruption?.isResumed == true else { return }
        sessions[id]?.interruption = nil
        persist()
        broadcaster(for: id).send(.interrupted(nil))
    }

    private func settleFromTranscript(_ record: TurnRecord) async {
        let id = record.sessionID
        let claudeID = record.claudeSessionID ?? id
        if let fresh = await index?.session(claudeID), !fresh.messages.isEmpty,
            var session = sessions[id]
        {
            session.messages = Self.named(fresh.messages, asPublishedIn: session.messages)
            if session.claudeSessionID == nil { session.claudeSessionID = claudeID }
            session.pendingFork = nil
            session.updatedAt = Date()
            sessions[id] = session
            moveToFront(id)
            persist()
            if let last = session.messages.last(where: { $0.role == .assistant }) {
                broadcaster(for: id).send(.messageUpserted(last))
            }
        }
        turnProcessIDs[id] = nil
        liveTurns[id] = nil
        clearJournal(id)
        settleResumedInterruption(id)
        if let session = sessions[id] {
            let answer = Array(session.messages.reversed().prefix { $0.role != .user }.reversed())
            let ending = Self.ending(of: answer)
            let title = session.title
            let now = Date()
            let toolCount = answer.flatMap(\.parts).count { part in
                if case .tool = part { return true }
                return false
            }
            let waitEnding = TurnWaitEnding(
                settled: CardDetail.settled(
                    ending: ending, stopped: record.stopped ?? false, failed: record.failed ?? false))
            lastEndings[id] = LastTurnEnding(
                ending: waitEnding, title: title, toolCount: toolCount,
                duration: now.timeIntervalSince(record.startedAt), lastMessageID: answer.last?.id,
                endedAt: now)
            toCard {
                await $0.endTurn(
                    sessionID: id, toolCount: nil, ending: ending, title: title, now: now)
            }
        }
        let owed = record.queued.map(QueuedPrompt.init)
        guard let first = owed.first else {
            inFlight.remove(id)
            drainQueueIfIdle(id)
            if !inFlight.contains(id) { broadcaster(for: id).send(.status("idle")) }
            return
        }
        inFlight.insert(id)
        pendingPrompts[id] = Array(owed.dropFirst())
        startTurn(id, first)
    }

    /// A claude that outlived the bridge. Its stdout died with us — the events of this turn are
    /// gone — but the work is not, and killing it to tidy up would throw away minutes of somebody's
    /// machine. The session says it is running, and the transcript is watched until the turn closes
    /// or the process goes.
    private func adoptRunningTurn(_ record: TurnRecord, pid: Int32) {
        let id = record.sessionID
        let claudeID = record.claudeSessionID ?? id
        inFlight.insert(id)
        turnProcessIDs[id] = pid
        retainRunnerTurn(claudeID)
        broadcaster(for: id).send(.status("running"))
        Task { await self.watchAdopted(record, pid: pid, claudeID: claudeID) }
    }

    /// How long an adopted turn is given before it is called interrupted regardless. Generous: a
    /// single overnight run is a real thing people do, and the process check ends the wait the
    /// moment it is actually over.
    private static let adoptedTurnDeadline: TimeInterval = 12 * 3_600

    private func watchAdopted(_ record: TurnRecord, pid: Int32, claudeID: String) async {
        let deadline = Date().addingTimeInterval(Self.adoptedTurnDeadline)
        while Date() < deadline {
            try? await Task.sleep(for: .seconds(5))
            let path = await index?.path(for: claudeID)
            if let path, TranscriptParser.isTurnClosed(atPath: path) {
                releaseRunnerTurn(claudeID)
                lastRunnerFinish[claudeID] = Date()
                await settleFromTranscript(record)
                return
            }
            guard ProcessProbe.isLiveClaude(pid) else {
                releaseRunnerTurn(claudeID)
                lastRunnerFinish[claudeID] = Date()
                let settled = await index?.path(for: claudeID)
                if let settled, TranscriptParser.isTurnClosed(atPath: settled) {
                    await settleFromTranscript(record)
                } else {
                    markInterrupted(record, transcriptPath: settled)
                }
                return
            }
        }
        releaseRunnerTurn(claudeID)
        markInterrupted(record, transcriptPath: await index?.path(for: claudeID))
    }

    private func markInterrupted(_ record: TurnRecord, transcriptPath: String?) {
        let id = record.sessionID
        let interruption = Interruption(
            turnID: record.turnID, prompt: record.displayPrompt, startedAt: record.startedAt,
            detectedAt: Date(), claudeSessionID: record.claudeSessionID,
            progress: TurnRecovery.progress(
                transcriptPath: transcriptPath, since: record.startedAt),
            queued: record.queued.map(\.displayPrompt), resumedAt: nil)
        turnProcessIDs[id] = nil
        liveTurns[id] = nil
        inFlight.remove(id)
        pendingPrompts[id] = nil
        clearJournal(id)
        guard var session = sessions[id] else { return }
        session.interruption = interruption
        session.updatedAt = Date()
        sessions[id] = session
        persist()
        let caster = broadcaster(for: id)
        caster.send(.interrupted(interruption))
        caster.send(.status("idle"))
        drainQueueIfIdle(id)
        let title = session.title
        let tools = interruption.progress.toolCount
        let duration = interruption.detectedAt.timeIntervalSince(interruption.startedAt)
        let now = Date()
        lastEndings[id] = LastTurnEnding(
            ending: .interrupted, title: title, toolCount: tools, duration: duration,
            lastMessageID: nil, endedAt: now)
        let notice = NoticePush.additions(
            sessionID: id, messages: [], settled: .interrupted, duration: duration,
            toolCount: tools, prompt: interruption.prompt,
            server: NoticePush.serverName)
        noteEnding(
            id, began: interruption.startedAt, tools: tools,
            ending: PendingEnding(
                title: title, claudeID: record.claudeSessionID ?? id, failed: true,
                ending: .interrupted, endedAt: now, lastMessageID: nil, notice: notice))
        toCard {
            await $0.endTurn(
                sessionID: id, toolCount: tools, ending: .interrupted, title: title, now: now)
        }
        Task {
            await devicePusher.pushTurnEnd(
                sessionID: id, title: title, toolCount: tools, failed: true,
                duration: duration, goal: nil, notice: notice, occasion: .turnClosed)
        }
        guard session.autoResume ?? autoResumeDefault else { return }
        resumeInterrupted(id)
    }

    func interruption(_ id: String) -> Interruption? { sessions[id]?.interruption }

    /// Picks an interrupted turn back up.
    ///
    /// The prompt that goes out is a briefing, not the original words: the conversation is resumed
    /// so the model still has its own context, but what it does *not* have is any idea that it was
    /// cut off, or which of the things it started actually landed on disk. Re-sending the original
    /// would be a blind retry of work that may be half-done — the one outcome worth engineering
    /// against. What the person sees in their transcript is one line, because nobody typed the rest.
    @discardableResult
    func resumeInterrupted(_ id: String) -> ResumeOutcome {
        guard var session = sessions[id] else { return .unknownSession }
        guard var interruption = session.interruption else { return .noInterruption }
        guard !interruption.isResumed else { return .alreadyResumed(interruption) }
        interruption.resumedAt = Date()
        session.interruption = interruption
        sessions[id] = session
        persist()
        broadcaster(for: id).send(.interrupted(interruption))
        let outcome = accept(
            id, display: Self.resumeDisplayText,
            runnerPrompt: ResumeBrief.compose(interruption), files: [],
            model: nil, effort: nil)
        switch outcome {
        case .started: return .started
        case .queued(let position): return .queued(position: position)
        case .unknownSession: return .unknownSession
        }
    }

    static let resumeDisplayText = "Continue the turn that was interrupted."

    /// Lets go of an interruption without continuing it — the work is no longer wanted, or was
    /// done by hand. The record goes; the transcript keeps whatever actually happened.
    @discardableResult
    func dismissInterruption(_ id: String) -> DismissOutcome {
        guard var session = sessions[id] else { return .unknownSession }
        guard session.interruption != nil else { return .noInterruption }
        session.interruption = nil
        sessions[id] = session
        persist()
        broadcaster(for: id).send(.interrupted(nil))
        return .dismissed
    }

    @discardableResult
    func setAutoResume(_ id: String, enabled: Bool) -> Bool {
        guard var session = sessions[id] else { return false }
        session.autoResume = enabled
        sessions[id] = session
        persist()
        return true
    }

    /// After the first completed turn (and after /clear), replace the prompt-derived title with a
    /// short model-written one, then every few messages look again at whether the topic has moved,
    /// renaming the chat and opening a chapter where it did. A person's rename pins the title but
    /// not the chapters: the topic can still move under a name the person chose, so the looks go
    /// on and only the chapters follow them. A schedule's conversation and one its agent names
    /// itself are never looked at. One look per conversation is out at a time.
    private func maybeAutoTitle(_ id: String) {
        guard let session = sessions[id], session.scheduleID == nil, session.agentTitled != true,
            !titlingInFlight.contains(id),
            let user = session.messages.last(where: { $0.role == .user })
                .map(Self.plainText), !user.isEmpty,
            let assistant = session.messages.last(where: { $0.role == .assistant })
                .map(Self.plainText), !assistant.isEmpty
        else { return }
        let turn = session.messages.filter { $0.role == .user }.count
        let binary = runner.claudePath
        let projects = projectsDir
        if session.customTitle != true, session.autoTitled != true {
            let opening = ChapterBook.opening(of: session)
            let first = opening?.user ?? user
            let firstAnswer = opening?.answer ?? assistant
            let anchor = opening?.id ?? session.messages.last(where: { $0.role == .user })?.id
            titlingInFlight.insert(id)
            Task.detached { [weak self] in
                let title = await Titler.title(
                    binary: binary, projectsDir: projects, user: first, assistant: firstAnswer)
                await self?.applyAutoTitle(id, title: title, turn: turn, anchor: anchor)
            }
        } else if Self.retitleDue(turn: turn, titledAt: session.titledAtTurn) {
            let current = session.chapters?.last?.title ?? session.title
            let shown = ChapterBook.recent(
                session.messages, since: session.titledAtTurn, through: turn)
            guard !shown.isEmpty else { return }
            let texts = shown.map { ChapterBook.text(of: $0.message) }
            let ids = shown.map(\.message.id)
            titlingInFlight.insert(id)
            Task.detached { [weak self] in
                let verdict = await Titler.revised(
                    binary: binary, projectsDir: projects, current: current,
                    prompts: texts, assistant: assistant)
                await self?.applyRevision(id, verdict: verdict, shown: ids, turn: turn)
            }
        }
    }

    static let retitleEvery = 3

    /// Whether enough of the person's messages have gone by since the title was last written or
    /// confirmed to ask again. A title the bridge wrote before it counted turns is asked about at
    /// the next turn that makes it due.
    static func retitleDue(turn: Int, titledAt: Int?) -> Bool {
        turn - (titledAt ?? 0) >= retitleEvery
    }

    /// Lands the first model title, unless the conversation it was written for is gone — cleared
    /// while the call ran — or someone else named it meanwhile.
    private func applyAutoTitle(_ id: String, title: String?, turn: Int, anchor: String?) {
        titlingInFlight.remove(id)
        guard let title, var session = sessions[id], session.customTitle != true,
            session.agentTitled != true,
            anchor.map({ anchor in session.messages.contains { $0.id == anchor } }) ?? true
        else { return }
        let prior = session.title
        let changed = prior != title
        session.title = title
        session.autoTitled = true
        session.titledAtTurn = max(session.titledAtTurn ?? 0, turn)
        let rechaptered = ChapterBook.renamed(&session, to: title, by: .model, priorTitle: prior)
        sessions[id] = session
        persist()
        if rechaptered { publishChapters(id) }
        guard changed else { return }
        toCard { await $0.retitle(sessionID: id, title: title) }
    }

    /// Lands a look at the title. A failed look stamps nothing, so the next turn asks again; a KEEP
    /// stamps when the title was last looked at; a rename renames the current chapter, never one
    /// the person named; a move opens a chapter at the message the look named and sums up the one
    /// it closed. Under a title the person pinned only the chapters change. A look whose messages
    /// a clear took away, or that an older look overtook, is dropped.
    private func applyRevision(_ id: String, verdict: Titler.Verdict, shown: [String], turn: Int) {
        titlingInFlight.remove(id)
        guard var session = sessions[id], session.scheduleID == nil, session.agentTitled != true,
            let newest = shown.last, session.messages.contains(where: { $0.id == newest }),
            turn >= (session.titledAtTurn ?? 0)
        else { return }
        let pinned = session.customTitle == true
        switch verdict {
        case .failed:
            return
        case .kept:
            session.titledAtTurn = turn
            sessions[id] = session
            persist()
        case .renamed(let title):
            session.titledAtTurn = turn
            guard session.chapters?.last?.namedBy != .person else {
                sessions[id] = session
                persist()
                return
            }
            let prior = session.chapters?.last?.title ?? session.title
            let retitled = !pinned && session.title != title
            if !pinned { session.title = title }
            let rechaptered = ChapterBook.renamed(&session, to: title, by: .model, priorTitle: prior)
            sessions[id] = session
            persist()
            if rechaptered { publishChapters(id) }
            if retitled {
                toCard { await $0.retitle(sessionID: id, title: title) }
            }
        case .moved(let title, let start):
            session.titledAtTurn = turn
            guard shown.indices.contains(start - 1),
                let boundary = session.messages.first(where: { $0.id == shown[start - 1] })
            else {
                sessions[id] = session
                persist()
                return
            }
            let prior = session.chapters?.last?.title ?? session.title
            let retitled = !pinned && session.title != title
            if !pinned { session.title = title }
            let closed = ChapterBook.opened(&session, title: title, at: boundary, priorTitle: prior)
            if closed == nil, session.chapters?.last?.namedBy != .person {
                ChapterBook.renamed(&session, to: title, by: .model, priorTitle: prior)
            }
            sessions[id] = session
            publishChapters(id)
            if retitled {
                toCard { await $0.retitle(sessionID: id, title: title) }
            }
            if let closed { sumUp(id, closed: closed) }
        }
    }

    /// Writes the closed chapter's one-sentence gist in the background and puts it on the chapter
    /// it was written for. A failed call leaves the chapter without one; nothing retries.
    private func sumUp(_ id: String, closed index: Int) {
        guard let session = sessions[id], let chapter = session.chapters?[index],
            let input = ChapterBook.gistInput(session, closed: index)
        else { return }
        let binary = runner.claudePath
        let projects = projectsDir
        Task.detached { [weak self] in
            guard let gist = await Titler.gist(
                binary: binary, projectsDir: projects, title: chapter.title,
                prompts: input.prompts, answer: input.answer)
            else { return }
            await self?.applyGist(id, chapter: chapter, gist: gist)
        }
    }

    private func applyGist(_ id: String, chapter: Chapter, gist: String) {
        guard var session = sessions[id], ChapterBook.summed(&session, chapter: chapter, gist: gist)
        else { return }
        sessions[id] = session
        publishChapters(id)
    }

    /// Splits a conversation older than chapters into them, once, the first time it is read with
    /// enough history: the person's messages go to the titler, the chapters come back with what
    /// each closed one came to, and every client watching is handed them. A conversation that
    /// gains chapters of its own meanwhile keeps those.
    func backfillChaptersIfNeeded(_ id: String) {
        guard !backfillTried.contains(id), !titlingInFlight.contains(id),
            let session = sessions[id], session.chapters?.isEmpty ?? true,
            session.scheduleID == nil
        else { return }
        let shown = ChapterBook.backfillPrompts(session.messages)
        guard shown.count >= ChapterBook.backfillFloor else { return }
        backfillTried.insert(id)
        titlingInFlight.insert(id)
        let binary = runner.claudePath
        let projects = projectsDir
        let current = session.title
        let texts = shown.map { ChapterBook.text(of: $0.message) }
        Task.detached { [weak self] in
            let segments = await Titler.segments(
                binary: binary, projectsDir: projects, current: current, prompts: texts)
            await self?.applyBackfill(id, segments: segments, shown: shown)
        }
    }

    private func applyBackfill(
        _ id: String, segments: [Titler.Segment]?, shown: [(turn: Int, message: Message)]
    ) {
        titlingInFlight.remove(id)
        guard let segments, var session = sessions[id],
            let chapters = ChapterBook.backfilled(session, segments: segments, shown: shown)
        else { return }
        session.chapters = chapters
        sessions[id] = session
        publishChapters(id)
    }

    /// The conversation's chapters changed: the change is counted, written down at once, and every
    /// client watching is handed the whole list with its count.
    private func publishChapters(_ id: String) {
        guard var session = sessions[id] else { return }
        let revision = (session.chaptersRevision ?? 0) + 1
        session.chaptersRevision = revision
        sessions[id] = session
        persistNow()
        broadcaster(for: id).send(.chapters(session.chapters ?? [], revision: revision))
    }

    /// How a turn's own messages say it ended: on a question it is still waiting to have answered
    /// — the newest `AskUserQuestion` call has no result, which is exactly how the app reads a
    /// question out of a transcript — with nothing at all, or simply finished.
    static func ending(of messages: [Message]) -> TurnEnding {
        let answers = messages.filter { $0.role == .assistant }
        for message in answers.reversed() {
            for part in message.parts.reversed() {
                guard case .tool(let call) = part,
                    call.name.caseInsensitiveCompare("AskUserQuestion") == .orderedSame
                else { continue }
                if call.status == .running { return .question }
                return .finished
            }
        }
        return !answers.isEmpty && answers.allSatisfy(isBlank) ? .answerless : .finished
    }

    private static func plainText(_ message: Message) -> String {
        message.parts.compactMap { part in
            if case .text(let value) = part { return value }
            return nil
        }.joined(separator: "\n")
    }

    private func moveToFront(_ id: String) {
        order.removeAll { $0 == id }
        order.insert(id, at: 0)
    }

    /// The CLI's own "ultracode" prompt keyword never fires in print mode — it only trusts
    /// interactive human input — so the bridge honours it instead: a prompt that says the word
    /// opts that one turn into workflow orchestration, exactly as it would in a terminal.
    static func invokesUltracode(_ prompt: String) -> Bool {
        prompt.range(of: #"(?i)\bultracode\b"#, options: .regularExpression) != nil
    }

    /// The effort a session is reported at, given what it is recorded as and what its transcript
    /// last answered at. Ultracode is a mode the CLI has no name for — it runs as `xhigh` plus a
    /// settings flag — so the transcript can only ever *confirm* it, never contradict it: an
    /// observed `xhigh` against a session recorded as ultracode is the same turn described in the
    /// only vocabulary the transcript has, and overwriting it there is what made a chat started in
    /// ultracode open as plain xhigh on another client. Any other observed level was chosen after
    /// the fact — `/effort` in a terminal — and wins.
    static func reconciledEffort(stored: String, observed: String?) -> String {
        guard let observed, !observed.isEmpty else { return stored }
        if stored == ultracodeEffort && observed == ultracodeRunsAs { return stored }
        return observed
    }

    static let ultracodeEffort = "ultracode"
    static let ultracodeRunsAs = "xhigh"

    /// A readable list title from a raw prompt: the first real line (slash
    /// commands and markup skipped), whitespace collapsed, cut at a word
    /// boundary, sentence-cased. The LLM titler replaces this after the
    /// first turn; this keeps the list sane in the meantime.
    static func deriveTitle(_ text: String, fallback: String = "New chat") -> String {
        let cleaned = text.replacingOccurrences(
            of: "<[^>]{1,80}>", with: " ", options: .regularExpression)
        let line = cleaned
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("/") }
        guard var title = line else { return fallback }
        title = title.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        if title.count > 48 {
            let prefix = String(title.prefix(48))
            if let space = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: space) > 24 {
                title = String(prefix[..<space]) + "…"
            } else {
                title = prefix + "…"
            }
        }
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: " .,:;–—-"))
        guard !title.isEmpty else { return fallback }
        return title.prefix(1).uppercased() + title.dropFirst()
    }

    private static func savedURL(for storeURL: URL) -> URL {
        storeURL.deletingLastPathComponent().appendingPathComponent("saved.json")
    }

    private static func marksURL(for storeURL: URL) -> URL {
        storeURL.deletingLastPathComponent().appendingPathComponent("marks.json")
    }

    /// Writes the ledger, and the older bookmark file beside it when the set of bookmarks moved.
    private func persistMarks(bookmarkedBefore: Set<String>? = nil) {
        marksDirty = false
        marks.write(to: Self.marksURL(for: storeURL))
        if let bookmarkedBefore, marks.savedIDs != bookmarkedBefore {
            marks.writeLegacySaved(to: Self.savedURL(for: storeURL))
        }
    }

    private static func hiddenURL(for storeURL: URL) -> URL {
        storeURL.deletingLastPathComponent().appendingPathComponent("hidden.json")
    }

    private static func loadHidden(from url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url),
            let ids = try? JSONCoding.decoder.decode([String].self, from: data)
        else { return [] }
        return Set(ids)
    }

    private func persistHidden() {
        let url = Self.hiddenURL(for: storeURL)
        guard let data = try? JSONCoding.encoder.encode(hiddenTranscripts.sorted()) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private static func loadStored(from url: URL) -> [Session] {
        guard let stored = StoreWriter.load(from: url) else { return [] }
        return stored.map { session in
            var healed = session
            healed.messages = dedupedByID(session.messages).map(seamAsSystem)
            return healed
        }
    }

    /// A seam an earlier bridge stored as the assistant's answer, moved to the role the transcript
    /// gives it — so the fold's copy pairs with it instead of standing beside it.
    private static func seamAsSystem(_ message: Message) -> Message {
        guard message.role == .assistant, isSeam(message) else { return message }
        var moved = message
        moved.role = .system
        return moved
    }

    /// A concurrent-turn race once persisted the same assembled message twice;
    /// heal any such duplicates on load, keeping the newest occurrence in place.
    /// The transcript's account of a conversation, wearing the names this bridge already published
    /// for it.
    ///
    /// A conversation has two records and they mint ids differently: a turn this bridge ran gives
    /// every message a store-minted id and streams it under that name, while the fold reads the
    /// CLI's own JSONL and takes each id from the line's uuid. Serving the fold's set wholesale
    /// therefore renames every message in the chat — the same words, a different name — and a
    /// client's identity for a message is its id. One that has just watched an answer arrive finds
    /// nothing in the new account by that name, keeps the copy it is holding as well, and shows the
    /// answer twice until some later read happens to agree with the one before it.
    ///
    /// So the transcript is authoritative about the conversation and the store about what each
    /// message is called. The two are walked together, and a disagreement is a gap rather than an
    /// ending: the fold routinely holds what the store never saw — a compaction seam, a turn typed
    /// into a terminal, an interrupted call the CLI re-wrote — and the store holds partials the
    /// fold has not caught up with. Stopping at the first such message used to hand every message
    /// after it back under the fold's names, which is how a finished answer arrived a second time
    /// at the end of nearly every turn in any conversation long enough to have one gap in it.
    ///
    /// A folded message the store's next message does not match looks ahead in the store for the
    /// message it is, but only on evidence that cannot be a coincidence — a tool call's own id, or
    /// words long enough to be an answer — because a wrong pairing renames a different message,
    /// which is worse than the duplicate it was avoiding. A folded message nothing matches keeps
    /// its own name: it is the only one there is.
    static func named(_ folded: [Message], asPublishedIn stored: [Message]) -> [Message] {
        var folded = folded
        var next = 0
        var settled = -1
        for index in folded.indices where next < stored.count {
            if folded[index].role == stored[next].role, pair(folded[index], stored[next], .inStep) {
                folded[index].id = stored[next].id
                next += 1
                settled = index
                continue
            }
            let horizon = min(stored.count, next + 1 + lookahead)
            guard next + 1 < horizon,
                let match = (next + 1..<horizon).first(where: {
                    stored[$0].role == folded[index].role && pair(folded[index], stored[$0], .anchor)
                })
            else { continue }
            folded[index].id = stored[match].id
            // What sits between the last settled pair and this anchor is a gap on at least one
            // side, and the messages just before an anchor are the ones most likely to be the same
            // on both — the prompt that asked for the answer the anchor is. Walking back from the
            // anchor recovers them on the evidence a pinned neighbour lends, which a short prompt
            // could never supply on its own.
            var back = index - 1
            var mirror = match - 1
            while back > settled, mirror >= next, folded[back].role == stored[mirror].role,
                pair(folded[back], stored[mirror], .backfill)
            {
                folded[back].id = stored[mirror].id
                back -= 1
                mirror -= 1
            }
            next = match + 1
            settled = index
        }
        return folded
    }

    /// How much a pairing has to prove. In step, two messages are the same unless they visibly
    /// differ; across a gap, only on evidence that cannot be a coincidence; and walking back from
    /// an anchor, on agreeing words of any length, because the anchor already pinned the place.
    private enum Evidence { case inStep, anchor, backfill }

    /// How far past a gap the store is searched for the message the fold is holding.
    private static let lookahead = 64

    /// The shortest run of words that identifies a message on its own.
    private static let anchorLength = 24

    /// Whether two accounts can be the same message. In step, the old rule holds: one of them says
    /// nothing, or one's words are how the other's begin — a partial the store recorded is an
    /// opening of the finished answer on disk, and a message of nothing but tool calls has no words
    /// on either side. Across a gap the bar is identity rather than compatibility: a shared tool
    /// call id, or agreeing words long enough to be an answer. Either way, two messages whose tool
    /// calls share no id are two different messages.
    private static func pair(_ folded: Message, _ stored: Message, _ evidence: Evidence) -> Bool {
        switch (seam(of: folded), seam(of: stored)) {
        case (nil, nil):
            break
        case (let left?, let right?):
            return evidence != .anchor
                || (left.tokensBefore != nil && left.tokensBefore == right.tokensBefore)
        default:
            return false
        }
        let leftTools = toolIDs(of: folded)
        let rightTools = toolIDs(of: stored)
        if !leftTools.isEmpty, !rightTools.isEmpty {
            return !leftTools.isDisjoint(with: rightTools)
        }
        let left = words(of: folded)
        let right = words(of: stored)
        if left.isEmpty || right.isEmpty { return evidence == .inStep }
        let agree = left.hasPrefix(right) || right.hasPrefix(left)
        return agree && (evidence != .anchor || min(left.count, right.count) >= anchorLength)
    }

    /// A compaction seam is the same seam on both sides or nothing at all: in step it is the one
    /// message a wordless pairing can never mistake, and across a gap only the numbers it carries
    /// identify it. A seam is never a message with words, whatever the words say — the old rule
    /// took a wordless stored seam for whatever answer the fold held next, and renamed it.
    private static func seam(of message: Message) -> Compaction? {
        guard message.parts.count == 1, case .compaction(let value) = message.parts[0] else {
            return nil
        }
        return value
    }

    private static func isSeam(_ message: Message) -> Bool { seam(of: message) != nil }

    private static func toolIDs(of message: Message) -> Set<String> {
        Set(message.parts.compactMap { part in
            if case .tool(let call) = part { return call.id }
            return nil
        })
    }

    private static func words(of message: Message) -> String {
        message.parts.reduce(into: "") { text, part in
            if case .text(let value) = part { text += value }
        }
    }

    private static func dedupedByID(_ messages: [Message]) -> [Message] {
        var lastIndexByID: [String: Int] = [:]
        for (index, message) in messages.enumerated() { lastIndexByID[message.id] = index }
        guard lastIndexByID.count != messages.count else { return messages }
        return messages.enumerated().compactMap { index, message in
            lastIndexByID[message.id] == index ? message : nil
        }
    }

    /// Expands `~`, requires an existing absolute path; falls back to the
    /// global workdir (nil) rather than letting the claude process die on a
    /// bad cwd.
    private static func normalizedDirectory(_ raw: String?) -> String? {
        guard var path = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty
        else { return nil }
        if path.hasPrefix("~") {
            path = NSString(string: path).expandingTildeInPath
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return nil }
        return path
    }

    /// Marks the store dirty and lets one write cover the burst.
    ///
    /// The store is every message of every session in one file — tens of megabytes on a machine
    /// that has been running a while — and one turn rewrites it several times as it lands:
    /// accepting the prompt, closing the turn, titling it, settling it against the transcript.
    /// The cost of finishing a turn therefore scaled with every conversation the machine had ever
    /// held. What settles here is only the *content* of a turn, which the CLI's own transcript is
    /// the real record of and `recoverJournaledTurns` rebuilds from; anything that changes which
    /// sessions exist writes on the spot through ``persistNow``, because that is the fact another
    /// reader of this file — a restart, a second process — cannot reconstruct.
    private func persist() {
        pendingWrite = true
        guard persistTask == nil else { return }
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.settleSeconds))
            await self?.writeIfDirty()
        }
    }

    private static let settleSeconds = 2.0
    private var storeGeneration = 0
    /// A write was handed off the actor since the last one made on it, and may not have landed.
    private var writeInFlight = false
    private var pendingWrite = false
    private var persistTask: Task<Void, Never>?

    private func writeIfDirty() {
        persistTask = nil
        guard pendingWrite else { return }
        pendingWrite = false
        let (snapshot, generation) = storeSnapshot()
        let writer = self.writer
        writeInFlight = true
        Task.detached(priority: .utility) { writer.write(snapshot, generation: generation) }
    }

    /// The store on disk before this call returns: a session created, adopted, forked, renamed,
    /// deleted or cleared is a fact the next reader of the file cannot infer from anywhere else.
    private func persistNow() {
        pendingWrite = true
        flush()
    }

    /// Everything owed, written on the spot. Also the way out at shutdown, so a write still running
    /// off the actor is waited for and superseded here: a process that exits under it keeps the
    /// file it had, which would be the store from before the last settle.
    func flush() {
        persistTask?.cancel()
        persistTask = nil
        guard pendingWrite || writeInFlight else { return }
        pendingWrite = false
        writeInFlight = false
        writeNow()
    }

    private func writeNow() {
        let (snapshot, generation) = storeSnapshot()
        writer.write(snapshot, generation: generation)
    }

    /// The sessions as they stand, numbered so that a write of an older snapshot that finishes
    /// late never replaces a newer one on disk.
    private func storeSnapshot() -> ([Session], Int) {
        storeGeneration += 1
        return (order.compactMap { sessions[$0] }, storeGeneration)
    }
}

enum JSONCoding {
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    /// The same encoding with its keys in one order. A validated answer is tagged by the digest of
    /// its bytes, and Foundation is free to write an object's keys in a different order each time,
    /// which would give one unchanged transcript a new tag on every read.
    static let stableEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}

/// How a turn ended, as the scheduler reads it.
struct TurnEndNote: Sendable, Equatable {
    var answer: String
    /// The error the turn reported, when it failed.
    var failure: String?
    var stopped: Bool
    /// A scheduled run that answered it had nothing new.
    var quiet: Bool
}
