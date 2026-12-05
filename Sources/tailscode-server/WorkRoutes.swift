import Foundation
import Hummingbird

/// The commits this machine's conversations made.
///
/// `GET /work` answers ``WorkAnswer``: every commit a conversation here is known to have made,
/// newest first, each with the conversation beside it, whether a remote has it and the tag it
/// shipped in. `since` (seconds since 1970 or an ISO 8601 date) and `limit` bound it, `session`
/// keeps one conversation's commits and `hash` asks who made one commit, by any prefix of it.
/// Read-only like every git route here, and it writes nothing into a repository to know the
/// answer. The route, its query keys and the answer's keys are read by every installed app:
/// added to, never renamed.
func registerWorkRoutes(
    _ router: Router<BridgeRequestContext>, ledger: WorkLedger, store: SessionStore,
    index: TranscriptIndex, observer: ObserverLoop
) {
    router.get("work") { request, _ in
        let parameters = request.uri.queryParameters
        let since = parameters.get("since").flatMap { WorkQuery.date(String($0)) }
        let limit = parameters.get("limit").flatMap { Int($0) } ?? WorkLedger.defaultLimit
        let names = await WorkQuery.names(store: store, index: index, observer: observer)
        return jsonResponse(
            await ledger.answer(
                since: since, limit: limit, session: parameters.get("session").map { String($0) },
                hash: parameters.get("hash").map { String($0) },
                agents: await store.agentConversations(),
                published: { transcript in
                    let id = await store.sessionID(forClaudeID: transcript) ?? transcript
                    guard let summary = names[id] else { return nil }
                    return (id, summary.title, summary.directory)
                }))
    }
}

enum WorkQuery {
    static func date(_ raw: String) -> Date? {
        if let seconds = TimeInterval(raw) { return Date(timeIntervalSince1970: seconds) }
        return TranscriptParser.parseTimestamp(raw)
    }

    /// Every conversation a client can open, by the id it opens it with. A commit whose
    /// conversation is not among them was made by a chat since deleted, and a result nobody can
    /// open is not offered.
    static func names(
        store: SessionStore, index: TranscriptIndex, observer: ObserverLoop
    ) async -> [String: SessionSummary] {
        var summaries = await observer.summariesSnapshot()
        if summaries.isEmpty {
            let (claimed, hidden) = await store.excludedTranscriptIDs()
            summaries =
                await store.list(
                    activeClaudeIDs: [], transcriptDates: [:], agents: [:], settings: [:],
                    lastWords: [:]) + index.list(excluding: claimed, hidden: hidden)
        }
        return Dictionary(summaries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
}
