import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import ServiceLifecycle

/// Enough of a type map to make attachments render inline in a client; the
/// bytes are whatever the client uploaded, so anything unrecognized is opaque.
private func mimeType(forExtension ext: String) -> String {
    switch ext.lowercased() {
    case "jpg", "jpeg": return "image/jpeg"
    case "png": return "image/png"
    case "gif": return "image/gif"
    case "heic": return "image/heic"
    case "heif": return "image/heif"
    case "webp": return "image/webp"
    case "avif": return "image/avif"
    case "bmp": return "image/bmp"
    case "tif", "tiff": return "image/tiff"
    case "mp4": return "video/mp4"
    case "m4v": return "video/x-m4v"
    case "mov": return "video/quicktime"
    case "webm": return "video/webm"
    case "mkv": return "video/x-matroska"
    case "mp3": return "audio/mpeg"
    case "m4a": return "audio/mp4"
    case "aac": return "audio/aac"
    case "wav": return "audio/wav"
    case "flac": return "audio/flac"
    case "ogg", "oga", "opus": return "audio/ogg"
    case "pdf": return "application/pdf"
    case "txt", "log", "md": return "text/plain; charset=utf-8"
    case "json": return "application/json"
    default: return "application/octet-stream"
    }
}

func jsonResponse<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok) -> Response {
    let data = (try? JSONCoding.encoder.encode(value)) ?? Data("{}".utf8)
    var buffer = ByteBuffer()
    buffer.writeBytes(data)
    var headers = HTTPFields()
    headers[.contentType] = "application/json"
    return Response(status: status, headers: headers, body: .init(byteBuffer: buffer))
}

/// An answer the client may already hold (see ``Validation``): tagged, and a 304 with no body when
/// the request carries that tag.
private func validatedJSONResponse<T: Encodable>(_ value: T, request: Request) -> Response {
    guard let data = try? JSONCoding.stableEncoder.encode(value) else { return jsonResponse(value) }
    var headers = HTTPFields()
    headers[.cacheControl] = "no-cache"
    switch Validation.reply(body: data, ifNoneMatch: request.headers[.ifNoneMatch]) {
    case .unchanged(let tag):
        headers[.eTag] = tag
        return Response(status: .notModified, headers: headers)
    case .full(let body, let tag):
        headers[.eTag] = tag
        headers[.contentType] = "application/json"
        var buffer = ByteBuffer()
        buffer.writeBytes(body)
        return Response(status: .ok, headers: headers, body: .init(byteBuffer: buffer))
    }
}

/// A prompt the bridge accepted, and whether it is running now or waiting behind a turn already
/// in flight — a client that sent it while another client's turn was running needs to be able to
/// say so rather than showing it as sent-and-ignored.
private struct SendAccepted: Encodable {
    let ok = true
    let queued: Bool
    let position: Int?
}

/// A press on an interrupted turn that the server would not carry out.
///
/// The sentence is for the person and the `reason` is for the client: a conflict proves the card
/// is out of date, and what to do about it differs by reason — nothing interrupted means the card
/// goes, already resumed means the card stays and starts saying the work is going again. The
/// interruption the server actually holds travels with the refusal, `null` included, so no client
/// has to guess or ask twice about the state it was just told it had wrong.
struct InterruptionRefused: Encodable {
    static let nothingInterrupted = "nothing_interrupted"
    static let alreadyResumed = "already_resumed"
    static let unknownSession = "unknown_session"

    let error: String
    let reason: String
    let interruption: Interruption?

    private enum CodingKeys: String, CodingKey {
        case error, reason, interruption
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(error, forKey: .error)
        try container.encode(reason, forKey: .reason)
        try container.encode(interruption, forKey: .interruption)
    }
}

/// An accepted press, carrying the record it just stamped so a client can draw "picking it back
/// up" from the answer it already has rather than from a race between a refetch and a broadcast.
struct ResumeAccepted: Encodable {
    let ok = true
    let queued: Bool
    let position: Int?
    let interruption: Interruption?
}

private struct AbortResult: Encodable {
    let ok = true
    let stopped: Bool
    let discarded: Int
    let paused: Bool
}

private func rawResponse(
    _ data: Data, mime: String?, cacheControl: String = "private, max-age=60"
) -> Response {
    var headers = HTTPFields()
    headers[.contentType] = mime
    headers[.cacheControl] = cacheControl
    var buffer = ByteBufferAllocator().buffer(capacity: data.count)
    buffer.writeBytes(data)
    return Response(status: .ok, headers: headers, body: .init(byteBuffer: buffer))
}

/// A file streamed off disk in chunks rather than held whole in memory twice. A phone asking for
/// a screenshot used to cost the bridge two copies of it — one read, one buffer — for as long as
/// the write took; this costs one chunk.
private func fileResponse(
    path: String, size: Int, mime: String?, cacheControl: String = "private, max-age=60",
    range: ByteRange = .whole
) -> Response {
    var headers = HTTPFields()
    headers[.contentType] = mime
    headers[.cacheControl] = cacheControl
    headers[.acceptRanges] = "bytes"
    let lower: Int
    let length: Int
    let status: HTTPResponse.Status
    switch range {
    case .whole:
        (lower, length, status) = (0, size, .ok)
    case .part(let first, let last):
        (lower, length, status) = (first, last - first + 1, .partialContent)
        headers[.contentRange] = "bytes \(first)-\(last)/\(size)"
    case .unsatisfiable:
        headers[.contentRange] = "bytes */\(size)"
        return Response(status: .rangeNotSatisfiable, headers: headers)
    }
    headers[.contentLength] = String(length)
    let stream = ResponseBody { writer in
        guard let handle = FileHandle(forReadingAtPath: path) else {
            try await writer.finish(nil)
            return
        }
        defer { try? handle.close() }
        if lower > 0 { try handle.seek(toOffset: UInt64(lower)) }
        var remaining = length
        while remaining > 0, let chunk = try handle.read(upToCount: min(512 * 1024, remaining)),
            !chunk.isEmpty
        {
            var buffer = ByteBufferAllocator().buffer(capacity: chunk.count)
            buffer.writeBytes(chunk)
            try await writer.write(buffer)
            remaining -= chunk.count
        }
        try await writer.finish(nil)
    }
    return Response(status: status, headers: headers, body: stream)
}

func decodeBody<T: Decodable>(
    _ type: T.Type, _ request: Request, limit: Int = 1 << 20
) async throws -> T {
    let buffer = try await request.body.collect(upTo: limit)
    return try JSONCoding.decoder.decode(T.self, from: Data(buffer.readableBytesView))
}

private func isValidDeviceToken(_ token: String) -> Bool {
    !token.isEmpty && token.count <= 200 && token.allSatisfy(\.isHexDigit)
}

struct BridgeStatus: Encodable {
    let agent: String
    let model: String
    let version: String
    let authenticated: Bool
    /// What let this very request in — the password, the caller's tailnet identity, or nothing.
    let access: AccessGrant?
    /// Protocol 2: this bridge serves `GET /stream` — one sequenced, replayable event stream.
    let proto: Int
    let epoch: String
    /// Protocol version of `GET /sessions/:id/wait`, so a client can tell "too old to have this
    /// route" from "session not found" rather than guessing from a 404. 2 holds a wait asked for
    /// `until=settled` until the work is over, not merely the turn.
    let turnWait: Int
    /// Protocol version of the per-conversation marks — saved, pinned, archived, last look — so a
    /// client can tell a bridge that holds them from one that cannot without a listing. 2 also
    /// keeps the last look at conversations other agents on this machine hold (`POST
    /// /marks/lookup`, and a patch's `updatedAt`).
    let marks: Int
    /// Protocol version of the shared queue (messages queued behind a running turn are held here,
    /// not on the device that queued them), so a client can tell a bridge that holds one from an
    /// older bridge, whose queue only the sending device knows.
    let queue: Int
    /// Protocol version of the ACP agents this bridge hosts besides Claude (`/agents`).
    var agents = 1
    /// Protocol version of the desks this bridge keeps (`/presence`): who is at a computer, and
    /// the notices held for the phones that asked to stay quiet while they are.
    var presence = 1
    /// Protocol version of the schedules this machine keeps and asks (`/schedules`).
    var schedules = 1
    /// Protocol version of the experts this machine keeps (`/experts`): roles whose tasks start
    /// with a brief, end with a debrief, and carry a notebook, a bench and guards.
    var experts = 1
    /// Protocol version of the session read's sidecar: `GET /sessions/:id` answers the goal, the
    /// cut-off turn and the provider wait as the whole word on each, so a client refreshing a
    /// conversation asks for none of them separately.
    var detail = 1
    /// Protocol version of chapters: a session read carries `chapters` and `chaptersRevision`,
    /// and the session stream a `chapters` frame whenever they change.
    var chapters = 1
    /// Protocol version of the terminals this bridge holds for its clients (`/terminals`): a shell
    /// on this machine that outlives the client that opened it.
    var terminals = 1
    /// Protocol version of the agents' own conversations: the chats opencode or Oh My Pi hold
    /// themselves are listed and opened here under the ids those agents gave them, for a client
    /// that asks (`X-Client-Features: agent-sessions`).
    var agentSessions = 1
    /// Protocol version of permission cards: an agent's request for leave to run a tool is held
    /// for a client that says it shows such cards (`X-Client-Features: permissions`), listed on
    /// the session and its stream as `permissions`, and answered at
    /// `POST /sessions/:id/permissions/:ask`.
    var permissions = 1
    /// Protocol version of the former servers (`/former-servers`): this bridge says what the
    /// services of `opencode serve` and omp-bridge are doing on its machine, turns one off once
    /// its agent's chats are here, and hands its password to a device that proves it held a
    /// former server's (`POST /pairing/former`).
    var formerServers = 1
    /// Whether Claude Code is on this machine. Where it is not, `model` names what the first
    /// ready agent runs, and a client offers none of Claude's models and asks for no sign-in.
    /// A bridge that does not say is one that takes Claude Code to be there.
    var claudeInstalled = true
}

/// The answer to a permission card: `once`, `always` or `reject`.
struct PermissionAnswer: Decodable {
    var decision: String
}

struct AuthCodeRequest: Decodable {
    let code: String
}

struct AutoUpdateRequest: Decodable {
    let enabled: Bool
}

func registerRoutes(
    _ router: Router<BridgeRequestContext>, store: SessionStore, index: TranscriptIndex,
    watcher: TranscriptWatcher, updater: UpdateService, auth: AuthService,
    permissions: MachinePermissionService, hub: Hub,
    observer: ObserverLoop, defaults: MachineDefaults, hasAuth: Bool, projectsDir: String,
    tickets: FileTickets, edits: EditLedger? = nil, conversations: AgentConversations? = nil,
    waitMax: TimeInterval = 10800
) {
    @Sendable func adoptIfNeeded(_ id: String) async {
        guard await store.get(id) == nil else { return }
        if let discovered = await index.session(id) {
            _ = await store.adopt(discovered)
        } else if let found = await conversations?.conversation(id) {
            _ = await store.adopt(found)
        }
    }

    /// Whether the app asking shows the agents' own conversations. One that also reaches an
    /// agent directly already lists them from there, and is not shown each a second time.
    @Sendable func showsAgentSessions(_ request: Request) -> Bool {
        clientFeatures(request)?.contains(clientFeatureAgentSessions) == true
    }

    /// A stored conversation with an agent, brought up to the agent's own copy when somebody
    /// continued it elsewhere since this bridge last read it.
    @Sendable func caughtUp(_ session: Session) async -> Session {
        guard let conversations, let agentID = session.agentSessionID,
            let row = await conversations.currentRow(agentID),
            await store.agentCopyMoved(session.id, to: row.updatedAt)
        else { return session }
        await store.followAgentRevert(session.id)
        if let history = await conversations.history(of: agentID) {
            await store.mergeAgentHistory(session.id, history)
        }
        return await store.get(session.id) ?? session
    }

    /// What a request to wind a conversation back, or to undo that, is answered with.
    @Sendable func revertResponse(_ outcome: SessionStore.RevertOutcome) -> Response {
        switch outcome {
        case .reverted(let revert): return jsonResponse(revert)
        case .restored: return jsonResponse(["ok": true])
        case .unknownSession: return jsonResponse(["error": "not found"], status: .notFound)
        case .busy:
            return jsonResponse(
                ["error": "This conversation has a turn running. Stop it first."], status: .conflict)
        case .refused(let words): return jsonResponse(["error": words], status: .unprocessableContent)
        }
    }

    router.get("health") { _, _ in "ok" }

    router.get("status") { _, context in
        jsonResponse(
            BridgeStatus(
                agent: "claude", model: await store.modelForNewChats(),
                version: BridgeVersion.describe(source: BridgeVersion.sourceDirectory()),
                authenticated: await auth.status().loggedIn,
                access: context.access,
                proto: 2, epoch: await hub.epoch, turnWait: 2, marks: 2, queue: 1,
                claudeInstalled: await store.hasClaude))
    }

    /// One sequenced stream of everything: session deltas, list rows, agents, statuses. Every
    /// frame carries `id: <seq>` under the hello's epoch; a client reconnecting with
    /// `Last-Event-ID` (or `?since=epoch:seq`) replays what it missed, or is told `reset` when
    /// that window is gone. Heartbeats every 10 s make silence distinguishable from death.
    router.get("stream") { request, _ in
        var sinceEpoch: String?
        var sinceSeq: UInt64?
        let sinceParam = request.uri.queryParameters.get("since").map { String($0) }
        let cursor =
            request.headers[.init("Last-Event-ID")!].flatMap { $0.isEmpty ? nil : $0 }
            ?? sinceParam
        if let cursor {
            let parts = cursor.split(separator: ":", maxSplits: 1)
            if parts.count == 2, let seq = UInt64(parts[1]) {
                sinceEpoch = String(parts[0])
                sinceSeq = seq
            }
        }
        let attachment = await hub.attach(sinceEpoch: sinceEpoch, sinceSeq: sinceSeq)
        let agentSessions = showsAgentSessions(request)
        let epoch = await hub.epoch
        let oldest = await hub.oldestReplayableSeq

        let body = ResponseBody { writer in
            func writeFrame(seq: UInt64?, event: String, json: Data) async throws {
                var buffer = ByteBuffer()
                if let seq { buffer.writeString("id: \(epoch):\(seq)\n") }
                buffer.writeString("event: \(event)\ndata: ")
                buffer.writeBytes(json)
                buffer.writeString("\n\n")
                try await writer.write(buffer)
            }
            func encode<Value: Encodable>(_ value: Value) -> Data {
                (try? JSONCoding.encoder.encode(value)) ?? Data("{}".utf8)
            }
            /// Sends a position in the log with nothing at it, for a frame this app is not shown.
            /// The position still goes out: a client reads a missing one as a hole in the log
            /// and re-reads everything it shows.
            func writeSkipped(seq: UInt64) async throws {
                try await writeFrame(seq: seq, event: "skip", json: Data("{}".utf8))
            }
            func writeHub(_ frame: HubFrame) async throws {
                switch frame.event {
                case .session(let id, let event):
                    let payload = SessionFramePayload(session: id, event: event)
                    try await writeFrame(seq: frame.seq, event: "session", json: encode(payload))
                case .listUpsert(let summary) where summary.imported == true && !agentSessions:
                    try await writeSkipped(seq: frame.seq)
                case .listUpsert(let summary):
                    try await writeFrame(seq: frame.seq, event: "list.upsert", json: encode(summary))
                case .listRemove(let id):
                    try await writeFrame(
                        seq: frame.seq, event: "list.remove", json: encode(["id": id]))
                case .agents(let sessionID, let agents):
                    let payload = AgentsFramePayload(session: sessionID, agents: agents)
                    try await writeFrame(seq: frame.seq, event: "agents", json: encode(payload))
                case .machine(let topic):
                    try await writeFrame(seq: frame.seq, event: "machine", json: encode(["topic": topic]))
                case .heartbeat(let seq):
                    try await writeFrame(
                        seq: nil, event: "heartbeat", json: encode(Heartbeat(seq: seq, t: Date())))
                }
            }

            if agentSessions { await conversations?.streamOpened() }
            do {
                let hello = StreamHello(
                    proto: 2, epoch: epoch, seq: attachment.headSeq, oldestSeq: oldest,
                    heartbeat: 10, reset: attachment.tooOld)
                try await writeFrame(seq: attachment.headSeq, event: "hello", json: encode(hello))
                for frame in attachment.replay { try await writeHub(frame) }

                try await withGracefulShutdownHandler {
                    for await frame in attachment.stream {
                        try await writeHub(frame)
                    }
                } onGracefulShutdown: {
                    Task { await hub.detach(attachment.id) }
                }
            } catch {
                await hub.detach(attachment.id)
                if agentSessions { await conversations?.streamClosed() }
                throw error
            }
            await hub.detach(attachment.id)
            if agentSessions { await conversations?.streamClosed() }
            try await writer.finish(nil)
        }
        var headers = HTTPFields()
        headers[.contentType] = "text/event-stream"
        headers[.cacheControl] = "no-cache"
        return Response(status: .ok, headers: headers, body: body)
    }

    /// Whether the CLI behind this bridge is signed in, and the sign-in in progress if there is
    /// one. A logged-out CLI answers turns with prose instead of failing, so a client has to be
    /// able to ask.
    router.get("auth") { _, _ in
        jsonResponse(await auth.status(refreshing: true))
    }

    /// Starts `claude auth login` on this machine and answers with the URL it printed. The user
    /// opens that on the phone, signs in, and sends the code back to `/auth/code`.
    router.post("auth/login") { _, _ in
        do {
            return jsonResponse(try await auth.beginLogin())
        } catch let error as AuthError {
            return jsonResponse(["error": error.message], status: .badGateway)
        }
    }

    router.post("auth/code") { request, _ in
        guard let body = try? await decodeBody(AuthCodeRequest.self, request) else {
            return jsonResponse(["error": "code required"], status: .badRequest)
        }
        do {
            return jsonResponse(try await auth.submit(code: body.code))
        } catch let error as AuthError {
            return jsonResponse(["error": error.message], status: .badRequest)
        }
    }

    router.post("auth/cancel") { _, _ in
        await auth.cancel()
        return jsonResponse(["ok": true])
    }

    /// What version this bridge runs, whether a newer one exists, and what happened to the last
    /// update — so a client can offer the update rather than leaving a phone user to ssh in.
    /// What the operating system lets this bridge touch, read without ever raising a prompt. A
    /// client shows it where the server is explained and walks a person through the one grant a
    /// Mac needs before an agent can work in their folders unattended.
    router.get("permissions") { _, _ in
        jsonResponse(await permissions.status())
    }

    /// Opens the grant's pane in System Settings on this machine, with the bridge shown in Finder
    /// beside it. The switch itself is the person's to flip; nothing can flip it for them.
    router.post("permissions/request") { request, _ in
        guard let body = try? await decodeBody(PermissionRequest.self, request) else {
            return jsonResponse(["error": "id required"], status: .badRequest)
        }
        do {
            return jsonResponse(try await permissions.request(body.id))
        } catch let error as MachinePermissionError {
            return jsonResponse(["error": error.message], status: .badRequest)
        }
    }

    router.get("update") { request, _ in
        let check = request.uri.queryParameters.get("check")
        return jsonResponse(
            await updater.status(refreshing: check != "false", fetchingNow: check == "now"))
    }

    /// Runs the update. Answers immediately with the status to poll: the work outlives this
    /// process, which the restart at the end of it takes down.
    router.post("update") { _, _ in
        let (accepted, status) = await updater.start()
        return jsonResponse(status, status: accepted ? .accepted : .conflict)
    }

    /// Loads a build that is already on disk. No fetch, no rebuild — the bridge waits for the
    /// machine to go quiet and then exits, and its supervisor brings it back on the new binary.
    /// Refused outright without a supervisor: nothing would start it again.
    router.post("update/restart") { _, _ in
        let (accepted, status) = await updater.restart()
        return jsonResponse(status, status: accepted ? .accepted : .conflict)
    }

    /// Starts over with or without a newer build waiting, because a bridge reads its config, models
    /// and plugins once and a restart is the only way back to a change made since. It waits for the
    /// machine to go quiet exactly as a restart onto a new build does, so no turn is taken with it.
    router.post("restart") { _, _ in
        let (accepted, status) = await updater.restart(anyway: true)
        return jsonResponse(status, status: accepted ? .accepted : .conflict)
    }

    /// Whether this machine keeps itself current on its own. The setting belongs to the machine
    /// rather than to whichever device last asked, so every client reads back the same answer.
    router.post("update/auto") { request, _ in
        guard let body = try? await decodeBody(AutoUpdateRequest.self, request) else {
            return jsonResponse(
                ["error": "Say whether to update on its own: {\"enabled\": true}"], status: .badRequest)
        }
        return jsonResponse(await updater.setAutomation(enabled: body.enabled))
    }

    router.get("usage") { _, _ in
        jsonResponse(await ClaudeUsage.snapshot())
    }

    router.get("usage/grok") { _, _ in
        jsonResponse(await GrokUsage.snapshot())
    }

    router.get("usage/opencode") { _, _ in
        jsonResponse(await OpenCodeGoUsage.snapshot())
    }

    router.get("sessions") { request, _ in
        let agentSessions = showsAgentSessions(request)
        if agentSessions { await conversations?.noteInterest() }
        // The observer already computed this within the last second; recomputing per request
        // is what made the route take fifteen seconds under a live turn.
        let warm = await observer.summariesSnapshot()
        if !warm.isEmpty {
            return validatedJSONResponse(
                agentSessions ? warm : warm.filter { $0.imported != true }, request: request)
        }
        let active = await index.activeIDs(within: TranscriptIndex.activityWindow)
        let dates = await index.transcriptDates()
        let agents = await index.agentActivity()
        let settings = await index.transcriptSettings()
        let words = await index.transcriptLastWords()
        let stored = await store.list(
            activeClaudeIDs: active, transcriptDates: dates, agents: agents, settings: settings,
            lastWords: words, agentDates: await conversations?.dates() ?? [:])
        let (claimed, hidden) = await store.excludedTranscriptIDs()
        let discovered = await index.list(excluding: claimed, hidden: hidden)
        let found = await conversations?.summaries(excluding: claimed, hidden: hidden) ?? []
        return validatedJSONResponse(
            await store.stampingMarks(stored + discovered + found)
                .filter { agentSessions || $0.imported != true }
                .sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) },
            request: request)
    }

    router.post("sessions") { request, _ in
        let body = try? await decodeBody(CreateRequest.self, request)
        return jsonResponse(
            await store.create(
                body ?? CreateRequest(title: nil, model: nil, effort: nil),
                features: clientFeatures(request)))
    }

    /// Search across every conversation this machine has had. A chat list can only match titles,
    /// so without this everything actually said stops being findable the moment it scrolls off.
    /// Bounded from the inside: it fans out over the transcript directory, which is gigabytes on a
    /// machine that has been used, and reports honestly when it ran out of time rather than letting
    /// an absence read as an answer.
    router.get("search") { request, _ in
        let query = request.uri.queryParameters.get("q").map { String($0) } ?? ""
        let limit =
            request.uri.queryParameters.get("limit").flatMap { Int($0) }
            ?? TranscriptSearch.defaultLimit
        let root = URL(fileURLWithPath: projectsDir)
        let bounded = max(1, min(limit, 200))
        var response = await TranscriptSearch.run(root: root, query: query, limit: bounded)
        let agents = TranscriptSearch.search(conversations: await store.agentConversations(), query: query)
        if !agents.isEmpty {
            response.hits = Array(
                (response.hits + agents).sorted { $0.updatedAt > $1.updatedAt }.prefix(bounded))
            response.scanned += agents.count
        }
        return jsonResponse(response)
    }

    router.get("commands") { request, _ in
        let directory = request.uri.queryParameters.get("directory").map { String($0) }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return jsonResponse(CommandCatalog.all(home: home, directory: directory))
    }

    /// Whether a stored session's own turn is open, and whether anything at all is moving in it.
    /// A turn this bridge is running or holding a prompt for is open whatever the transcript says
    /// — the CLI may not have written a line yet — and otherwise the transcript decides. The
    /// wider reading is the observer's, which also counts agents still working for the chat.
    @Sendable func liveness(of session: Session) async -> (active: Bool, turnOpen: Bool) {
        var held = await store.hasQueuedOrRunningTurn(session.id)
        if !held, let claudeID = session.claudeSessionID {
            held = await store.hasRunnerTurnInFlight(claudeSessionID: claudeID)
        }
        // A turn this bridge ran and finished leaves residue the transcript cannot tell from an
        // open turn — a tool call a stop cut off — so for a while after the runner let go, the
        // bridge's own word outranks the file.
        var turnOpen = held
        if !turnOpen, let claudeID = session.claudeSessionID,
            await !store.recentRunnerActivity(
                claudeSessionID: claudeID, within: TranscriptIndex.activityWindow)
        {
            turnOpen = await index.hasOpenTurn(claudeID)
        }
        let observed = await observer.summary(for: session.id)
        return (held || turnOpen || (observed?.active ?? false), turnOpen)
    }

    /// A request answered only when this session's turn ends or needs the person — safe to hand to
    /// a background URLSession, since the wire carries no side effect and any number of these may
    /// be open on one session at once. Writes a single `\n` at once (so headers and a first byte
    /// leave the moment the connection opens), another every ten seconds while it holds, and
    /// exactly one ``TurnWait`` at the end. A client that goes away ends the hold: `Task.sleep` and
    /// the writer both throw the moment the connection is gone, the same signal `/events` reads a
    /// dead subscriber from, and there is nothing else here to leak.
    router.get("sessions/:id/wait") { request, context in
        let id = context.parameters.get("id") ?? ""
        let untilSettled = request.uri.queryParameters.get("until") == "settled"
        await adoptIfNeeded(id)
        guard await store.get(id) != nil else {
            return jsonResponse(["error": "not found"], status: .notFound)
        }
        await watcher.ensureTail(sessionID: id)

        @Sendable func reading() async -> TurnWait? {
            guard let session = await store.get(id) else {
                return TurnWaitResolution.reading(turnOpen: false, lastEnding: nil, background: nil)
            }
            let live = await liveness(of: session)
            let lastEnding = await store.lastEnding(id)
            let background = await store.backgroundWork(for: id)?.tasks
            let plain = TurnWaitResolution.reading(
                turnOpen: live.turnOpen, lastEnding: lastEnding, background: background)
            guard untilSettled else { return plain }
            return TurnWaitResolution.settled(plain, await store.settleReading(id))
        }

        let deadline = Date().addingTimeInterval(waitMax)
        let body = ResponseBody { writer in
            func send<Value: Encodable>(_ value: Value) async throws {
                let data = (try? JSONCoding.encoder.encode(value)) ?? Data("{}".utf8)
                var buffer = ByteBuffer()
                buffer.writeBytes(data)
                try await writer.write(buffer)
            }
            func heartbeat() async throws {
                var buffer = ByteBuffer()
                buffer.writeString("\n")
                try await writer.write(buffer)
            }
            try await heartbeat()
            if var resolved = await reading() {
                resolved.waited = false
                try await send(resolved)
                try await writer.finish(nil)
                return
            }
            var lastHeartbeat = Date()
            while true {
                try await Task.sleep(for: .seconds(1))
                if var resolved = await reading() {
                    resolved.waited = true
                    try await send(resolved)
                    try await writer.finish(nil)
                    return
                }
                let now = Date()
                if now >= deadline {
                    try await send(TurnWaitResolution.capped())
                    try await writer.finish(nil)
                    return
                }
                if now.timeIntervalSince(lastHeartbeat) >= 10 {
                    try await heartbeat()
                    lastHeartbeat = now
                }
            }
        }
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        return Response(status: .ok, headers: headers, body: body)
    }

    /// The bridge's record of one session in one small answer, for a client asking on a clock
    /// while its stream is quiet. What the observer computed within the last second answers the
    /// wider reading and the stamp; the turn itself is read the way `GET /sessions/:id` reads it.
    /// What fills the conversation's window, measured by its CLI. 404 is *cannot say*: an agent
    /// conversation, one with no transcript yet, or a CLI that did not answer.
    router.get("sessions/:id/context") { _, context in
        let id = context.parameters.get("id") ?? ""
        guard let report = await store.contextUsage(id) else {
            return jsonResponse(
                ["error": "This conversation's window cannot be measured here."], status: .notFound)
        }
        return jsonResponse(report)
    }

    router.get("sessions/:id/revision") { request, context in
        let id = context.parameters.get("id") ?? ""
        let agentSessions = showsAgentSessions(request)
        if let session = await store.get(id) {
            let live = await liveness(of: session)
            let observed = await observer.summary(for: id)
            if agentSessions, session.agent != nil { await conversations?.noteInterest() }
            let work = await store.backgroundWork(for: id)
            return jsonResponse(
                SessionRevision(
                    updatedAt: max(session.updatedAt, observed?.updatedAt ?? session.updatedAt),
                    active: live.active, turnOpen: live.turnOpen,
                    backgroundTasks: live.turnOpen ? nil : work?.tasks,
                    backgroundTask: live.turnOpen ? nil : work?.task,
                    backgroundSince: live.turnOpen ? nil : work?.since,
                    backgroundStalled: live.turnOpen ? nil : work?.stalled))
        }
        if let observed = await observer.summary(for: id), agentSessions || observed.imported != true {
            return jsonResponse(
                SessionRevision(
                    updatedAt: observed.updatedAt, active: observed.active ?? false,
                    turnOpen: observed.turnOpen ?? observed.active ?? false))
        }
        if await index.contains(id) {
            return jsonResponse(
                SessionRevision(
                    updatedAt: await index.updatedAt(for: id) ?? .distantPast,
                    active: await index.hasOpenTurn(id), turnOpen: await index.hasOpenTurn(id)))
        }
        if agentSessions, let row = await conversations?.row(id) {
            await conversations?.noteInterest()
            return jsonResponse(SessionRevision(updatedAt: row.updatedAt, active: false, turnOpen: false))
        }
        return jsonResponse(["error": "not found"], status: .notFound)
    }

    router.get("sessions/:id") { request, context in
        let id = context.parameters.get("id") ?? ""
        if let stored = await store.get(id) {
            var session = showsAgentSessions(request) ? await caughtUp(stored) : stored
            await store.backfillChaptersIfNeeded(id)
            let live = await liveness(of: session)
            session.active = live.active
            session.turnOpen = live.turnOpen
            let held = await store.queueSnapshot(id)
            session.queue = held.queue
            session.queuePaused = held.paused
            if !live.turnOpen, let work = await store.backgroundWork(for: id) {
                session.backgroundTasks = work.tasks
                session.backgroundTask = work.task
                session.backgroundSince = work.since
                session.backgroundStalled = work.stalled
            }
            if live.turnOpen { session.retry = await store.retryWait(for: id) }
            let asks = await store.heldPermissions(id)
            if !asks.isEmpty { session.permissions = asks }
            if await store.canRevert(session) { session.canRevert = true }
            if let partial = await store.liveTurnMessage(id) {
                session.messages.append(partial)
            } else if let claudeID = session.claudeSessionID,
                await !store.hasRunnerTurnInFlight(claudeSessionID: claudeID),
                let transcriptDate = await index.updatedAt(for: claudeID),
                transcriptDate > session.updatedAt.addingTimeInterval(2),
                let fresh = await index.session(claudeID)
            {
                session.messages = SessionStore.named(
                    fresh.messages, asPublishedIn: session.messages)
                session.updatedAt = transcriptDate
            }
            // A session with no linked transcript — every fresh chat before its first turn — has
            // nothing the index could say about it: the store id is minted here and the CLI mints
            // its own. Asking anyway queued this GET behind the sweep's fold work, which is where
            // "several seconds to open a brand-new empty chat" actually went.
            if let claudeID = session.claudeSessionID {
                if let observed = await index.transcriptSettings(for: claudeID) {
                    if let model = observed.model { session.model = model }
                    session.effort = SessionStore.reconciledEffort(
                        stored: session.effort, observed: observed.effort)
                }
                session.goal = await index.goal(for: claudeID)
            }
            return validatedJSONResponse(session, request: request)
        }
        if var discovered = await index.session(id) {
            discovered.goal = await index.goal(for: id)
            if let observed = await observer.summary(for: id) {
                discovered.active = observed.active
                discovered.turnOpen = observed.turnOpen
            } else {
                let open = await index.hasOpenTurn(id)
                discovered.active = open
                discovered.turnOpen = open
            }
            return validatedJSONResponse(discovered, request: request)
        }
        if showsAgentSessions(request), var found = await conversations?.conversation(id) {
            await conversations?.noteInterest()
            found.active = false
            found.turnOpen = false
            if await store.canRevert(found) { found.canRevert = true }
            return validatedJSONResponse(found, request: request)
        }
        return jsonResponse(["error": "not found"], status: .notFound)
    }

    router.get("files") { request, _ in
        let raw = request.uri.queryParameters.get("path").map { String($0) } ?? "."
        let root = FileManager.default.homeDirectoryForCurrentUser.path
        let path = FileBrowsing.resolve(raw, home: root)
        guard let entries = FileBrowsing.list(path) else {
            return jsonResponse(["error": "not a directory"], status: .notFound)
        }
        return jsonResponse(entries)
    }

    router.get("files/content") { request, _ in
        guard let raw = request.uri.queryParameters.get("path") else {
            return jsonResponse(["error": "path required"], status: .badRequest)
        }
        let root = FileManager.default.homeDirectoryForCurrentUser.path
        let path = FileBrowsing.resolve(String(raw), home: root)
        guard let content = FileBrowsing.content(path) else {
            return jsonResponse(["error": "not readable"], status: .notFound)
        }
        return jsonResponse(FileContent(path: path, content: content))
    }

    /// Bytes of a file the agent worked with, so an image it looked at renders
    /// in the client that cannot reach the host's disk. Same reach as
    /// `/files/content`, which already serves any path this user can read.
    ///
    /// A picture outlives its file: agents write screenshots to `/tmp` and clean
    /// them up, and the conversation still has to show what it was talking
    /// about, so a missing file falls back to the copy the transcript kept for
    /// that tool call. Disk wins when both exist — it holds the picture at full
    /// size, while the transcript keeps the downscaled one the model was sent.
    ///
    /// A player streams: a request that carries a ticket or a byte range is served whatever the
    /// file's size, a range at a time, because nothing holds more than a chunk of it. A plain read
    /// keeps the size cap, so a client that takes a whole body into memory is never handed a film,
    /// and a big picture falls back to the transcript's smaller copy.
    router.get("files/raw") { request, _ in
        let root = FileManager.default.homeDirectoryForCurrentUser.path
        let ticketed = request.uri.queryParameters.get("ticket").map { String($0) }
        let named: String
        if let ticketed {
            guard let admitted = await tickets.path(for: ticketed) else {
                return jsonResponse(["error": "ticket expired"], status: .notFound)
            }
            named = admitted
        } else if let raw = request.uri.queryParameters.get("path") {
            named = FileBrowsing.resolve(String(raw), home: root)
        } else {
            return jsonResponse(["error": "path required"], status: .badRequest)
        }
        let path = named
        let rangeHeader = request.headers[.range]
        let streaming = ticketed != nil || rangeHeader != nil
        if let size = FileBrowsing.readableSize(path, cap: streaming ? Int.max : 40 * 1024 * 1024) {
            return fileResponse(
                path: path, size: size,
                mime: mimeType(forExtension: (path as NSString).pathExtension),
                range: ByteRange.parse(rangeHeader, size: size))
        }
        if let tool = request.uri.queryParameters.get("tool"),
            let session = request.uri.queryParameters.get("session"),
            let recovered = await index.imageBytes(session: String(session), toolID: String(tool))
        {
            return rawResponse(recovered.data, mime: recovered.mime)
        }
        return jsonResponse(["error": "not readable"], status: .notFound)
    }

    /// A ticket for a player to read one file with (`FileTickets`): the URL to open, and what the
    /// file is, so a client can say how big a video is before anything plays.
    router.post("files/ticket") { request, _ in
        guard let body = try? await decodeBody(FileTicketRequest.self, request), !body.path.isEmpty
        else {
            return jsonResponse(["error": "path required"], status: .badRequest)
        }
        let root = FileManager.default.homeDirectoryForCurrentUser.path
        var path = FileBrowsing.resolve(body.path, home: root)
        guard var size = FileBrowsing.readableSize(path, cap: Int.max) else {
            return jsonResponse(["error": "not readable"], status: .notFound)
        }
        if body.playable == "apple", !MediaConvert.playsOnApple(path) {
            do {
                path = try await MediaConvert.shared.playableCopy(of: path, size: size)
                size = FileBrowsing.readableSize(path, cap: Int.max) ?? size
            } catch MediaConvert.Failure.noConverter {
                return jsonResponse(
                    ["error": "cannot convert", "reason": "ffmpeg is not installed on this machine"],
                    status: .unprocessableContent)
            } catch {
                return jsonResponse(
                    ["error": "cannot convert", "reason": "\(error)"], status: .unprocessableContent)
            }
        }
        let ticket = await tickets.issue(path: path)
        return jsonResponse(
            FileTicketAnswer(
                url: "/files/raw?ticket=\(ticket)", size: size,
                mime: mimeType(forExtension: (path as NSString).pathExtension)))
    }

    /// Where a git question is asked from: a path the client already knows, or the working
    /// directory of a conversation, which is the only thing a phone reliably has.
    @Sendable func gitDirectory(_ request: Request) async -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if let raw = request.uri.queryParameters.get("dir"), !raw.isEmpty {
            return FileBrowsing.resolve(String(raw), home: home)
        }
        guard let session = request.uri.queryParameters.get("session") else { return nil }
        let id = String(session)
        if let directory = await store.get(id)?.directory { return directory }
        return await index.session(id)?.directory
    }

    /// What the repository behind a conversation is doing. Read-only by design: the app shows the
    /// state a change lands in — branch, upstream, what the working tree holds that no commit does
    /// — and never offers to commit, stage or push on the person's behalf from a phone.
    router.get("git") { request, _ in
        guard let directory = await gitDirectory(request) else {
            return jsonResponse(["error": "directory required"], status: .badRequest)
        }
        guard let snapshot = Git.snapshot(directory: directory) else {
            return jsonResponse(GitSnapshot(root: directory, repo: false))
        }
        guard let edits else { return jsonResponse(snapshot) }
        return jsonResponse(
            await EditOwners.stamp(
                snapshot, ledger: edits, store: store, index: index, observer: observer))
    }

    router.get("git/diff") { request, _ in
        guard let directory = await gitDirectory(request),
            let path = request.uri.queryParameters.get("path")
        else {
            return jsonResponse(["error": "path required"], status: .badRequest)
        }
        let staged = request.uri.queryParameters.get("staged") == "true"
        guard let patch = Git.patch(directory: directory, path: String(path), staged: staged)
        else {
            return jsonResponse(["error": "not a repository"], status: .notFound)
        }
        return jsonResponse(patch)
    }

    router.get("git/commit") { request, _ in
        guard let directory = await gitDirectory(request),
            let hash = request.uri.queryParameters.get("hash")
        else {
            return jsonResponse(["error": "hash required"], status: .badRequest)
        }
        guard let detail = Git.commit(directory: directory, hash: String(hash)) else {
            return jsonResponse(["error": "not found"], status: .notFound)
        }
        return jsonResponse(detail)
    }

    router.get("attachments/:session/:name") { _, context in
        let session = context.parameters.get("session") ?? ""
        let name = context.parameters.get("name") ?? ""
        guard let url = store.attachmentURL(session: session, name: name),
            let size = FileBrowsing.readableSize(url.path)
        else {
            return jsonResponse(["error": "not found"], status: .notFound)
        }
        return fileResponse(
            path: url.path, size: size, mime: mimeType(forExtension: url.pathExtension),
            cacheControl: "private, max-age=31536000, immutable")
    }

    router.post("sessions/:id/live-activity") { request, context in
        let id = context.parameters.get("id") ?? ""
        guard let body = try? await decodeBody(LiveActivityRegistration.self, request) else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        await store.pusher.register(
            body, sessionID: id, turnOpen: await store.hasQueuedOrRunningTurn(id))
        return jsonResponse(["ok": true])
    }

    router.post("push/device") { request, _ in
        guard hasAuth else {
            return jsonResponse(
                ["error": "device registration requires an authenticated bridge (BRIDGE_PASSWORD or a tailnet)"],
                status: .forbidden)
        }
        guard let body = try? await decodeBody(DeviceRegisterRequest.self, request),
            isValidDeviceToken(body.token),
            body.environment == "development" || body.environment == "production"
        else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        await store.devicePusher.register(
            token: body.token, environment: body.environment, rules: body.rules)
        if let deviceID = body.deviceID ?? body.liveActivity?.deviceID, !deviceID.isEmpty,
            deviceID.count <= DeskRegistry.textLimit
        {
            await store.pusher.noteDeskRules(deviceID: deviceID, rules: body.rules)
        }
        var startsCards = false
        if var starter = body.liveActivity, !starter.token.isEmpty, !starter.deviceID.isEmpty {
            starter.environment = body.environment
            starter.lastSeenAt = Date()
            starter.adopt(body.rules)
            await store.pusher.registerStarter(starter)
            startsCards = await store.pusher.enabled
        }
        let delivers = await store.devicePusher.delivers
        return jsonResponse(["ok": true, "delivers": delivers, "startsCards": startsCards])
    }

    router.post("push/device/unregister") { request, _ in
        guard hasAuth else {
            return jsonResponse(
                ["error": "device registration requires an authenticated bridge (BRIDGE_PASSWORD or a tailnet)"],
                status: .forbidden)
        }
        guard let body = try? await decodeBody(DeviceRegisterRequest.self, request),
            isValidDeviceToken(body.token)
        else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        await store.devicePusher.unregister(token: body.token)
        if let deviceID = body.liveActivity?.deviceID, !deviceID.isEmpty {
            await store.pusher.forgetStarter(deviceID: deviceID)
        }
        return jsonResponse(["ok": true])
    }

    router.get("sessions/:id/usage") { _, context in
        let id = context.parameters.get("id") ?? ""
        if let session = await store.get(id) {
            return jsonResponse(
                UsageSummary(costUSD: session.lastCostUSD, tokens: session.lastTokens))
        }
        if await index.contains(id) {
            return jsonResponse(UsageSummary(costUSD: nil, tokens: nil))
        }
        return jsonResponse(["error": "not found"], status: .notFound)
    }

    let analytics = AnalyticsLedger(index: index)
    router.get("analytics") { request, _ in
        let days = request.uri.queryParameters.get("days").flatMap { Int($0) } ?? 30
        return jsonResponse(await analytics.report(days: days))
    }

    router.get("sessions/:id/spend") { _, context in
        let id = context.parameters.get("id") ?? ""
        let claudeID = (await store.get(id))?.claudeSessionID ?? id
        var found = await index.path(for: claudeID)
        if found == nil { found = await index.path(for: id) }
        guard let path = found,
            let report = await SpendLedger.shared.report(transcriptPath: path)
        else {
            return jsonResponse(["error": "not found"], status: .notFound)
        }
        return jsonResponse(report)
    }

    router.patch("sessions/:id") { request, context in
        let id = context.parameters.get("id") ?? ""
        guard let body = try? await decodeBody(SessionPatch.self, request), !body.isEmpty
        else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        await store.applyMarks(
            id, body.marks, updatedAt: await observer.summary(for: id)?.updatedAt ?? body.updatedAt)
        if body.read == .seen {
            let now = Date()
            Task {
                await store.devicePusher.withdraw([id], now: now)
                await store.pusher.seen(sessionID: id, now: now)
            }
        }
        guard let title = body.cleanTitle else { return jsonResponse(["ok": true]) }
        await adoptIfNeeded(id)
        guard await store.rename(id, title: title) else {
            return jsonResponse(["error": "not found"], status: .notFound)
        }
        return jsonResponse(["ok": true])
    }

    router.post("marks/lookup") { request, _ in
        guard let body = try? await decodeBody(MarksLookup.self, request),
            body.ids.count <= MarksLookup.limit
        else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        let found = await store.readMarks(of: body.ids)
        return jsonResponse(MarksLookupAnswer(marks: found.mapValues { .init(readAt: $0) }))
    }

    /// Deletes the agent's own copies of a conversation, so they do not come back as chats
    /// found in the agent's list. One the agent cannot delete is hidden here instead.
    @Sendable func deleteAgentCopies(_ ids: [String]) async {
        guard let conversations else { return }
        for id in ids {
            if await conversations.delete(id) { continue }
            await store.hideTranscript(id)
            await conversations.forget(id)
        }
    }

    router.delete("sessions/:id") { request, context in
        let id = context.parameters.get("id") ?? ""
        let transcripts = await store.ownedTranscriptIDs(id)
        var copies = showsAgentSessions(request) ? await store.agentCopies(of: id) : []
        if await store.get(id) == nil, await conversations?.row(id) != nil { copies = [id] }
        await store.delete(id)
        for transcript in transcripts where await index.contains(transcript) {
            await store.hideTranscript(transcript)
        }
        await deleteAgentCopies(copies)
        return jsonResponse(["ok": true])
    }

    router.post("sessions/:id/clear") { request, context in
        let id = context.parameters.get("id") ?? ""
        await adoptIfNeeded(id)
        guard await !store.hasQueuedOrRunningTurn(id) else {
            return jsonResponse(
                [
                    "error":
                        "This session has a turn running. Stop it first, or fork to start clean without interrupting it."
                ],
                status: .conflict)
        }
        let copies = showsAgentSessions(request) ? await store.agentCopies(of: id) : []
        await store.clear(id)
        await deleteAgentCopies(copies)
        return jsonResponse(["ok": true])
    }

    router.post("sessions/:id/permissions/:ask") { request, context in
        let id = context.parameters.get("id") ?? ""
        let ask = context.parameters.get("ask") ?? ""
        guard let body = try? await request.decode(as: PermissionAnswer.self, context: context) else {
            return jsonResponse(["error": "Say which: once, always or reject."], status: .badRequest)
        }
        switch await store.answerPermission(id, ask: ask, decision: body.decision) {
        case .answered:
            return jsonResponse(["ok": true])
        case .unknownDecision:
            return jsonResponse(["error": "Say which: once, always or reject."], status: .badRequest)
        case .unknownSession:
            return jsonResponse(["error": "No such conversation."], status: .notFound)
        case .unknownAsk:
            return jsonResponse(["error": "Nothing is asking that any more."], status: .notFound)
        }
    }

    /// Winds a conversation with an agent that can back to one of the person's messages
    /// (`{"messageID": …}`), answered with the revert now standing; DELETE undoes it. A turn
    /// holding the conversation is `409`, which a client that just pressed Stop asks again.
    router.post("sessions/:id/revert") { request, context in
        let id = context.parameters.get("id") ?? ""
        guard let body = try? await decodeBody(RevertRequest.self, request) else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        await adoptIfNeeded(id)
        return revertResponse(await store.revert(id, to: body.messageID))
    }

    router.delete("sessions/:id/revert") { _, context in
        let id = context.parameters.get("id") ?? ""
        return revertResponse(await store.restoreRevert(id))
    }

    router.post("sessions/:id/abort") { _, context in
        let id = context.parameters.get("id") ?? ""
        let result = await store.abortTurn(id)
        if result.stopped || result.discarded > 0 || result.paused {
            return jsonResponse(
                AbortResult(
                    stopped: result.stopped, discarded: result.discarded, paused: result.paused))
        }
        return jsonResponse(
            [
                "error":
                    "Nothing to stop from here — this session is running on the server, not from this app."
            ],
            status: .conflict)
    }

    // Ends the background shells a conversation's process is carrying, from the app. Stopping a
    // turn is `abort`; this is for the work that goes on after the turn — a command the model
    // stepped back from that is never going to finish, which the machine ends on its own only
    // once it has proven the point over a whole window. A refusal says which of the reasons it
    // is, so the client can show the person the button that would have worked.
    router.post("sessions/:id/background/stop") { _, context in
        let id = context.parameters.get("id") ?? ""
        let result = await store.stopBackgroundWork(id)
        if let refusal = result.refusal {
            return jsonResponse(["error": refusal], status: .conflict)
        }
        return jsonResponse(["ended": result.ended])
    }

    // Its own route rather than a field on the session: a client asks this on every transcript
    // load, and a whole conversation is an expensive way to answer one question. A bridge too old
    // to have it 404s, which reads as "nothing was interrupted" and is the truth about that server.
    router.get("sessions/:id/interruption") { _, context in
        let id = context.parameters.get("id") ?? ""
        guard let interruption = await store.interruption(id) else {
            return jsonResponse(["interruption": Interruption?.none])
        }
        return jsonResponse(["interruption": interruption])
    }

    /// Picking an interrupted turn back up.
    ///
    /// Every answer here is one a client can act on without a second request: an accepted press
    /// carries the record it just stamped, and a refused one carries both why — as a code, so
    /// "already being picked up" is never read as "there was nothing there" — and the interruption
    /// the server actually holds, which is the state the client's card was wrong about.
    ///
    /// It answers on two paths. Shipped clients post the interruption's own
    /// (`sessions/:id/interruption/resume`); serving that alongside `sessions/:id/resume` is what
    /// keeps a card on a phone nobody is going to update today from dead-ending on a bare 404.
    @Sendable func pickBackUp(_ request: Request, _ context: BridgeRequestContext) async -> Response {
        let id = context.parameters.get("id") ?? ""
        switch await store.resumeInterrupted(id) {
        case .unknownSession:
            return jsonResponse(
                ["error": "not found", "reason": InterruptionRefused.unknownSession],
                status: .notFound)
        case .noInterruption:
            return jsonResponse(
                InterruptionRefused(
                    error: "Nothing to pick up — no turn in this session was interrupted.",
                    reason: InterruptionRefused.nothingInterrupted, interruption: nil),
                status: .conflict)
        case .alreadyResumed(let interruption):
            return jsonResponse(
                InterruptionRefused(
                    error: "That turn is already being picked back up.",
                    reason: InterruptionRefused.alreadyResumed, interruption: interruption),
                status: .conflict)
        case .started:
            return jsonResponse(
                ResumeAccepted(
                    queued: false, position: nil, interruption: await store.interruption(id)),
                status: .accepted)
        case .queued(let position):
            return jsonResponse(
                ResumeAccepted(
                    queued: true, position: position, interruption: await store.interruption(id)),
                status: .accepted)
        }
    }

    router.post("sessions/:id/resume", use: pickBackUp)
    router.post("sessions/:id/interruption/resume", use: pickBackUp)

    router.post("sessions/:id/interruption/dismiss") { _, context in
        let id = context.parameters.get("id") ?? ""
        switch await store.dismissInterruption(id) {
        case .dismissed:
            return jsonResponse(["ok": true])
        case .noInterruption:
            return jsonResponse(
                InterruptionRefused(
                    error: "Nothing to let go — no turn in this session was interrupted.",
                    reason: InterruptionRefused.nothingInterrupted, interruption: nil),
                status: .conflict)
        case .unknownSession:
            return jsonResponse(
                ["error": "not found", "reason": InterruptionRefused.unknownSession],
                status: .notFound)
        }
    }

    router.post("sessions/:id/auto-resume") { request, context in
        let id = context.parameters.get("id") ?? ""
        guard let body = try? await decodeBody(AutoResumeRequest.self, request) else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        guard await store.setAutoResume(id, enabled: body.enabled) else {
            return jsonResponse(["error": "not found"], status: .notFound)
        }
        return jsonResponse(["ok": true])
    }

    router.post("sessions/:id/fork") { request, context in
        let id = context.parameters.get("id") ?? ""
        await adoptIfNeeded(id)
        if let source = await store.get(id), let agent = source.agent {
            let branches = showsAgentSessions(request) ? await conversations?.forks(agent) == true : false
            guard branches, source.agentSessionID != nil else {
                return jsonResponse(
                    [
                        "error":
                            "A conversation with \(source.agentName ?? agent) cannot be forked. Carry it instead."
                    ],
                    status: .conflict)
            }
        }
        guard let session = await store.fork(id) else {
            return jsonResponse(["error": "not found"], status: .notFound)
        }
        return jsonResponse(session)
    }

    router.post("sessions/:id/message") { request, context in
        let id = context.parameters.get("id") ?? ""
        guard let body = try? await decodeBody(SendRequest.self, request, limit: 32 << 20) else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        await adoptIfNeeded(id)
        let claudeID = (await store.get(id))?.claudeSessionID ?? id
        if await !store.recentRunnerActivity(claudeSessionID: claudeID, within: 45),
            await index.isWriting(
                claudeID, within: 30,
                countingSidecars: !(await store.carriesWork(claudeSessionID: claudeID, within: 45)))
        {
            return jsonResponse(
                [
                    "error":
                        "This session is running on the server right now. Watch it live, or fork to reply without interrupting it."
                ],
                status: .conflict)
        }
        switch await store.send(id, request: body, features: clientFeatures(request)) {
        case .unknownSession:
            return jsonResponse(["error": "not found"], status: .notFound)
        case .started:
            return jsonResponse(SendAccepted(queued: false, position: nil), status: .accepted)
        case .queued(let position):
            return jsonResponse(SendAccepted(queued: true, position: position), status: .accepted)
        }
    }

    /// The shared queue: what people queued behind a running turn, held where every client of the
    /// conversation can see, change and cancel it. A refusal is `409 already_started`: the item
    /// left the queue for a turn, which is what the client's stale copy was wrong about.
    @Sendable func queueResponse(_ outcome: QueueChangeOutcome) -> Response {
        switch outcome {
        case .changed(let snapshot):
            return jsonResponse(snapshot)
        case .alreadyStarted:
            return jsonResponse(["error": QueueRefusal.alreadyStarted], status: .conflict)
        case .unknownSession:
            return jsonResponse(["error": "not found"], status: .notFound)
        }
    }

    router.get("sessions/:id/queue") { _, context in
        let id = context.parameters.get("id") ?? ""
        await adoptIfNeeded(id)
        guard await store.get(id) != nil else {
            return jsonResponse(["error": "not found"], status: .notFound)
        }
        return jsonResponse(await store.queueSnapshot(id))
    }

    router.post("sessions/:id/queue") { request, context in
        let id = context.parameters.get("id") ?? ""
        guard let body = try? await decodeBody(EnqueueRequest.self, request, limit: 32 << 20) else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        await adoptIfNeeded(id)
        switch await store.enqueue(id, request: body) {
        case .unknownSession:
            return jsonResponse(["error": "not found"], status: .notFound)
        case .invalid(let reason):
            return jsonResponse(["error": reason], status: .badRequest)
        case .accepted(let started, let snapshot):
            return jsonResponse(
                EnqueueAccepted(started: started, queue: snapshot.queue, paused: snapshot.paused))
        }
    }

    router.post("sessions/:id/queue/resume") { _, context in
        let id = context.parameters.get("id") ?? ""
        return queueResponse(await store.resumeQueue(id))
    }

    router.patch("sessions/:id/queue/:qid") { request, context in
        let id = context.parameters.get("id") ?? ""
        let itemID = context.parameters.get("qid") ?? ""
        guard let body = try? await decodeBody(EditQueuedRequest.self, request) else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        return queueResponse(await store.editQueued(id, itemID: itemID, request: body))
    }

    router.delete("sessions/:id/queue/:qid") { _, context in
        let id = context.parameters.get("id") ?? ""
        let itemID = context.parameters.get("qid") ?? ""
        return queueResponse(await store.cancelQueued(id, itemID: itemID))
    }

    router.get("sessions/:id/agents") { _, context in
        let id = context.parameters.get("id") ?? ""
        if let conversations, let theirs = await agentSession(of: id, store: store, conversations: conversations) {
            return jsonResponse(await conversations.subagents(of: theirs.session, running: theirs.running))
        }
        let claudeID = (await store.get(id))?.claudeSessionID ?? id
        return jsonResponse(await index.subagents(for: claudeID))
    }

    router.get("sessions/:id/agents/:agentID") { _, context in
        let id = context.parameters.get("id") ?? ""
        let agentID = context.parameters.get("agentID") ?? ""
        if let conversations, let theirs = await agentSession(of: id, store: store, conversations: conversations) {
            guard let messages = await conversations.subagentMessages(agentID, of: theirs.session) else {
                return jsonResponse(["error": "not found"], status: .notFound)
            }
            return jsonResponse(SubagentTranscript(id: agentID, messages: messages))
        }
        let claudeID = (await store.get(id))?.claudeSessionID ?? id
        guard let messages = await index.subagentMessages(sessionID: claudeID, agentID: agentID)
        else {
            return jsonResponse(["error": "not found"], status: .notFound)
        }
        return jsonResponse(SubagentTranscript(id: agentID, messages: messages))
    }

    router.get("sessions/:id/events") { _, context in
        let id = context.parameters.get("id") ?? ""
        let caster = await store.broadcaster(for: id)
        let (subscriberID, stream) = caster.subscribe()
        await watcher.ensureTail(sessionID: id)
        let claudeID = (await store.get(id))?.claudeSessionID ?? id
        let running: Bool
        if await store.hasRunnerTurnInFlight(claudeSessionID: claudeID) {
            running = true
        } else if await index.hasWorkingAgents(claudeID) {
            running = true
        } else if let path = await index.path(for: claudeID),
            TranscriptParser.isTurnClosed(atPath: path)
        {
            running = false
        } else {
            running = await index.isWriting(claudeID, within: 30)
        }
        let greeting = await store.queueGreeting(id)
        let body = ResponseBody { writer in
            func write(_ event: BridgeEvent) async throws {
                let data = (try? JSONCoding.encoder.encode(event)) ?? Data()
                var buffer = ByteBuffer()
                buffer.writeString("data: ")
                buffer.writeBytes(data)
                buffer.writeString("\n\n")
                try await writer.write(buffer)
            }
            do {
                try await write(.status(running ? "running" : "idle"))
                if let greeting { try await write(.queue(greeting)) }
                try await withGracefulShutdownHandler {
                    for await event in stream {
                        try await write(event)
                    }
                } onGracefulShutdown: {
                    caster.close(subscriberID)
                }
            } catch {
                caster.close(subscriberID)
                throw error
            }
            caster.close(subscriberID)
            try await writer.finish(nil)
        }
        var headers = HTTPFields()
        headers[.contentType] = "text/event-stream"
        headers[.cacheControl] = "no-cache"
        return Response(status: .ok, headers: headers, body: body)
    }
}

struct FileTicketRequest: Decodable {
    let path: String
    /// `apple` asks for a copy Apple's players read when the file is in a format they do not.
    let playable: String?
}

struct FileTicketAnswer: Encodable {
    let url: String
    let size: Int
    let mime: String
}

/// What the app sending a request says it can show (`X-Client-Features`, comma-separated), nil
/// for an app that says nothing.
/// The feature an app declares to be shown the agents' own conversations.
let clientFeatureAgentSessions = "agent-sessions"

/// The agent's own session behind a conversation a hosted agent runs, and whether its turn
/// runs: the one this bridge holds for it, or the conversation itself where the agent lists it
/// and nobody has opened it here.
private func agentSession(
    of id: String, store: SessionStore, conversations: AgentConversations
) async -> (session: String, running: Bool)? {
    if let held = await store.agentSession(of: id) { return held }
    return await conversations.row(id) == nil ? nil : (id, false)
}

func clientFeatures(_ request: Request) -> [String]? {
    guard let name = HTTPField.Name("X-Client-Features"), let raw = request.headers[name] else {
        return nil
    }
    let names = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    return names.isEmpty ? nil : names
}
