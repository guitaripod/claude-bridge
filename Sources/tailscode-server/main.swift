import Foundation
import Hummingbird
import TerminalHost

func env(_ key: String, _ fallback: String) -> String {
    ProcessInfo.processInfo.environment[key].flatMap { $0.isEmpty ? nil : $0 } ?? fallback
}

/// Refuses to start when the server would hand out an unauthenticated bypass-permissions Claude:
/// in that configuration any client that can reach the port can run arbitrary commands as this user.
/// A tailnet gate that answered at startup counts as authentication — every peer it does not
/// recognise is refused — so a password is one of two ways to lock the door, not the only one.
func enforceFailClosedStartup(password: String, permissionMode: String, tailnetGate: Bool) {
    guard password.isEmpty, !tailnetGate, permissionMode == "bypassPermissions" else { return }
    FileHandle.standardError.write(
        Data(
            """
            tailscode-server: refusing to start.

            BRIDGE_PASSWORD is empty, tailscaled did not answer, and
            BRIDGE_PERMISSION=bypassPermissions (the default). In this mode Claude runs with
            --dangerously-skip-permissions, so any client that can reach this server can
            execute arbitrary shell commands as this user, with no authentication.

            Fix one of:
              1. Set BRIDGE_PASSWORD to a secret. Clients authenticate with HTTP Basic auth
                 (username "claude").
              2. Run this machine on a tailnet: peers signed in as the same Tailscale user
                 are admitted by identity (BRIDGE_TAILNET_AUTH, default same-user).
              3. Set BRIDGE_PERMISSION=default so Claude keeps its normal permission prompts.

            """.utf8))
    exit(1)
}

/// Notices external sessions going idle even when no SSE subscriber is attached
/// (the watcher's in-tail idle detection only runs while someone is streaming):
/// sweeps transcript activity and, on the active-to-idle edge, triggers the
/// coalesced silent usage push.
func startExternalIdleSweep(index: TranscriptIndex, store: SessionStore) {
    Task {
        var wasActive = false
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(20))
            let active = await index.anyActivity(within: 30)
            if wasActive, !active {
                await store.devicePusher.noteExternalIdle()
            }
            wasActive = active
        }
    }
}

if BridgeVersion.isVersionRequest(CommandLine.arguments) {
    print(BridgeVersion.versionLine())
    exit(0)
}

if PairingCommand.isRequest(CommandLine.arguments) {
    let outcome = PairingCommand.run(
        arguments: Array(CommandLine.arguments.dropFirst(2)), context: .live)
    FileHandle.standardOutput.write(Data(outcome.stdout.utf8))
    FileHandle.standardError.write(Data(outcome.stderr.utf8))
    exit(outcome.status)
}

if InstallMoveCommand.isRequest(CommandLine.arguments) {
    exit(await InstallMoveCommand.run(home: FileManager.default.homeDirectoryForCurrentUser.path))
}

if let unknown = BridgeVersion.unknownCommand(CommandLine.arguments) {
    FileHandle.standardError.write(
        Data("\(ServerIdentity.program): unknown command \"\(unknown)\". Started with no arguments it serves; --version prints the version; pair prints the link and code for the app; rename-install moves an install made as \(ServerIdentity.Former.program) to this name.\n".utf8))
    exit(2)
}

// A prompt written to a CLI that has just exited must come back as an error, not take the bridge
// down with it.
signal(SIGPIPE, SIG_IGN)

let home = FileManager.default.homeDirectoryForCurrentUser.path
await InstallMoveHandOver.atStartup(home: home)
let port = Int(env("BRIDGE_PORT", "4098")) ?? 4098
let bindAddress = env("BRIDGE_BIND", "127.0.0.1")
let password = env("BRIDGE_PASSWORD", "")
let workdir = env("BRIDGE_WORKDIR", "\(home)/agentapi-workdir")
let claudePath = env("BRIDGE_CLAUDE", "\(home)/.local/bin/claude")
let machineDefaults = MachineDefaults(
    modelOverride: ProcessInfo.processInfo.environment["BRIDGE_MODEL"].flatMap {
        $0.isEmpty ? nil : $0
    },
    effortOverride: ProcessInfo.processInfo.environment["BRIDGE_EFFORT"].flatMap {
        $0.isEmpty ? nil : $0
    },
    home: home)
let storeURL = URL(fileURLWithPath: env("BRIDGE_STORE", "\(ServerIdentity.homeFolder(home: home))/sessions.json"))
let permissionMode = env("BRIDGE_PERMISSION", "bypassPermissions")
let projectsDir = env("BRIDGE_PROJECTS", "\(home)/.claude/projects")

let tailnetPolicy = TailnetPolicy.parse(ProcessInfo.processInfo.environment["BRIDGE_TAILNET_AUTH"])
let tailscaleCLI = TailnetGate.locateCLI(override: env("BRIDGE_TAILSCALE", ""))
let tailnetReady = TailnetGate.probe(policy: tailnetPolicy, cli: tailscaleCLI)
enforceFailClosedStartup(
    password: password, permissionMode: permissionMode, tailnetGate: tailnetReady)

/// Read before anything can rewrite it. The stamp names the build that produced *this* process, and
/// an update landing later replaces the file — so a lazy first read halfway through the day would
/// hand back the version of a binary nobody has started yet, which is the one thing it exists to
/// prevent saying.
_ = BridgeVersion.running

/// Stamped now, for the same reason. A static is set the first time something reads it, and the
/// first thing to read this one used to be the first update check — two minutes after launch, or
/// whenever a client asked. A build landing within a minute after that looked no newer than the
/// process, so the bridge refused the restart it owed, saying it already ran the build in its
/// checkout.
_ = UpdateService.processStarted

try? FileManager.default.createDirectory(
    at: URL(fileURLWithPath: workdir), withIntermediateDirectories: true)

let apnsKeyPath = env("BRIDGE_APNS_KEY", "")
let apnsClient: APNSClient? = {
    guard !apnsKeyPath.isEmpty,
        let pem = try? String(contentsOfFile: apnsKeyPath, encoding: .utf8)
    else { return nil }
    return APNSClient(config: APNSClient.Config(
        keyPEM: pem,
        keyID: env("BRIDGE_APNS_KEY_ID", ""),
        teamID: env("BRIDGE_APNS_TEAM_ID", ""),
        topic: env("BRIDGE_APNS_TOPIC", "com.guitaripod.tailscode.push-type.liveactivity")))
}()

let desks = DeskRegistry()
let store = SessionStore(
    runner: ClaudeRunner(
        claudePath: claudePath, workdir: workdir, permissionMode: permissionMode,
        appendsClientNote: env("BRIDGE_CLIENT_NOTE", "1") != "0"),
    defaults: machineDefaults, storeURL: storeURL,
    projectsDir: projectsDir,
    pusher: LiveActivityPusher(
        client: apnsClient,
        activitiesURL: storeURL.deletingLastPathComponent()
            .appendingPathComponent("live-activities.json"),
        desks: desks),
    devicePusher: DevicePusher(
        client: apnsClient,
        devicesURL: storeURL.deletingLastPathComponent().appendingPathComponent("devices.json"),
        desks: desks),
    autoResumeDefault: env("BRIDGE_AUTO_RESUME", "0") == "1",
    processTTL: Double(env("BRIDGE_PROCESS_TTL", "1800")) ?? 1800,
    processPool: Int(env("BRIDGE_PROCESS_POOL", "4")) ?? 4,
    launchTimeout: Double(env("BRIDGE_LAUNCH_TIMEOUT", "300")) ?? 300,
    turnSilenceTTL: Double(env("BRIDGE_TURN_SILENCE_TTL", "7200")) ?? 7200,
    stallWindow: Double(env("BRIDGE_STALL_WINDOW", "600")) ?? 600)
await store.startReaper()

let router = Router(context: BridgeRequestContext.self)
let tailnetGate: TailnetGate? =
    tailnetPolicy == .off || tailscaleCLI == nil
    ? nil : TailnetGate(policy: tailnetPolicy, cli: tailscaleCLI)
let fileTickets = FileTickets()
if !password.isEmpty || tailnetGate != nil {
    router.middlewares.add(
        AccessMiddleware(password: password, gate: tailnetGate, tickets: fileTickets))
}
router.middlewares.add(AnswerCompression<BridgeRequestContext>())
let index = TranscriptIndex(
    root: URL(fileURLWithPath: projectsDir), defaults: machineDefaults,
    owners: { ProcessProbe.sessionsServedByLiveCLIs() })
let watcher = TranscriptWatcher(index: index, store: store)
let hub = Hub()
await store.attach(index: index)
await store.installHubTap { id, event in
    Task { await hub.publish(.session(id: id, event: event)) }
}
let observer = ObserverLoop(index: index, store: store, hub: hub)
Task { await observer.run() }
Task { await hub.runHeartbeats() }
// Before anything is served: decide what became of every turn that was open when this process last
// stopped. A client that connects first would otherwise be told a cut-off conversation is idle.
let journaled = await store.journaledSessions()
await store.recoverJournaledTurns()
await store.pusher.restore(journaled: journaled)
Task { await store.pusher.runClock(inFlight: { await store.sessionsInFlight() }) }
let updater = UpdateService(stateDirectory: storeURL.deletingLastPathComponent())
var terminalPolicy = TerminalHall.Policy()
terminalPolicy.secrets = ["BRIDGE_PASSWORD", "BRIDGE_APNS_KEY", "BRIDGE_APNS_KEY_ID", "BRIDGE_APNS_TEAM_ID"]
let terminalHall = TerminalHall(policy: terminalPolicy)
let auth = AuthService(claudePath: claudePath, workdir: workdir)
let permissions = MachinePermissionService(home: home)
// What a restart would destroy, and what has to reach disk before one. Composed here because no
// single part of the bridge knows all of it, and answered as one value so the ticker that decides
// to restart and the barrier that performs it can never disagree.
await updater.attach(
    quiet: {
        MachineQuiet.read(
            turns: await store.turnsInFlight(
                activeClaudeIDs: await index.activeIDs(within: TranscriptIndex.activityWindow)),
            signingIn: await auth.isSigningIn(),
            swept: await observer.hasSwept,
            commands: terminalHall.busyCount())
    },
    settle: { await store.flush() })
await updater.resume()
await updater.startAutomation()
let stateDirectory = storeURL.deletingLastPathComponent()
let agentService = AgentService(home: home, stateDirectory: stateDirectory)
await agentService.observe {
    Task {
        await store.noteStandIn(await agentService.standInModel())
        await hub.publish(.machine(topic: "agents"))
    }
}
await store.attach(agents: agentService)
await store.noteStandIn(await agentService.standInModel())
let agentConversations = AgentConversations(
    agents: agentService, workdir: workdir, stateDirectory: stateDirectory)
await store.resolveAgentSessions { [agentConversations] id, agent in
    await agentConversations.sessionToResume(id, agent: agent)
}
await agentConversations.observeInheritedMarks { marks in await store.inheritMarks(marks) }
await observer.attach(conversations: agentConversations)
Task { await agentConversations.run() }
let scheduler = Scheduler(
    url: stateDirectory.appendingPathComponent("schedules.json"), store: store)
await scheduler.start()
registerMachineRoutes(
    router, agents: agentService, conversations: agentConversations, scheduler: scheduler)
let formerServers = FormerServerDesk.machine(home: home)
let formerRetirement = FormerServerRetirement(
    desk: formerServers, pulse: .machine(desk: formerServers),
    file: stateDirectory.appendingPathComponent("former-servers.json")
) { agent in
    await agentService.report().agents.contains { $0.id == agent && $0.added && $0.state == "ready" }
}
await formerRetirement.resume()
registerFormerServerRoutes(
    router, retirement: formerRetirement, pairing: FormerPairing(password: password, desk: formerServers))
let expertStore = ExpertStore(
    root: stateDirectory.appendingPathComponent("experts"), store: store, claudePath: claudePath)
await expertStore.observe { Task { await hub.publish(.machine(topic: "experts")) } }
await expertStore.observeGuardFlips { expert, item, _ in
    await store.devicePusher.pushGuardFlip(expertID: expert.id, expertName: expert.name, guardName: item.name)
}
await store.observeTurnEnds { id, note in
    await scheduler.turnEnded(id, note)
    await expertStore.turnEnded(id)
}
await expertStore.watches { id in await scheduler.watches(of: id) }
await store.attach(briefs: { session, expert in await expertStore.briefFor(session: session, expertID: expert) })
await scheduler.observe {
    Task {
        await hub.publish(.machine(topic: "schedules"))
        await hub.publish(.machine(topic: "experts"))
    }
}
await expertStore.start()
registerExpertRoutes(router, experts: expertStore)
registerTerminalRoutes(router, hall: terminalHall) { id in
    if let directory = await store.get(id)?.directory { return directory }
    return await index.session(id)?.directory
}
let editLedger = EditLedger(root: URL(fileURLWithPath: projectsDir))
Task { await editLedger.warm() }
registerRoutes(
    router, store: store, index: index, watcher: watcher, updater: updater, auth: auth,
    permissions: permissions, hub: hub, observer: observer, defaults: machineDefaults, hasAuth: !password.isEmpty || tailnetGate != nil,
    projectsDir: projectsDir, tickets: fileTickets, edits: editLedger,
    conversations: agentConversations,
    waitMax: Double(env("BRIDGE_WAIT_MAX", "10800")) ?? 10800)
let workLedger = WorkLedger(
    root: URL(fileURLWithPath: projectsDir),
    stateURL: storeURL.deletingLastPathComponent().appendingPathComponent("work-ledger.json"))
registerWorkRoutes(router, ledger: workLedger, store: store, index: index, observer: observer)
Task { await workLedger.warm() }
startExternalIdleSweep(index: index, store: store)
await store.devicePusher.setNewsCheck { id, kind, since in
    await store.stillNews(id, kind: kind, since: since)
}
registerDeskRoutes(
    router, desks: desks, devices: store.devicePusher, cards: store.pusher,
    hasAuth: !password.isEmpty || tailnetGate != nil,
    waitMax: Double(env("BRIDGE_WAIT_MAX", "10800")) ?? 10800)
startHeldSweep(devices: store.devicePusher)

let app = Application(
    router: router,
    configuration: .init(address: .hostname(bindAddress, port: port), serverName: ServerIdentity.program))

print("\(ServerIdentity.program) listening on \(bindAddress):\(port) — workdir \(workdir), claude \(claudePath)")
do {
    try await app.runService()
    await store.shutdownProcesses()
    await store.flush()
} catch {
    await store.shutdownProcesses()
    await store.flush()
    throw error
}
