import Foundation

/// A conversation with an agent wound back to one of the person's messages, with the way back
/// still open.
///
/// That message and everything after it are set aside and the files the agent changed since are
/// put back as they were, but only provisionally: the messages stay in the transcript this bridge
/// serves and in the agent's own store, and a restore brings both back. The person's next
/// message makes it final, on the agent's side because the agent drops what was set aside the
/// moment it is prompted again, and here in the same breath.
struct SessionRevert: Codable, Sendable, Equatable {
    /// One file the revert put back.
    struct File: Codable, Sendable, Equatable {
        var path: String
        /// What the revert did to the file: `deleted` for one the agent had added, `added` for
        /// one it had deleted, `modified` for one it had edited.
        var change: String
        var additions: Int
        var deletions: Int
        /// The revert's own diff for the file, where the agent gave one.
        var patch: String?

        static let changes: Set<String> = ["added", "modified", "deleted"]
    }

    /// The first message set aside, under the id this bridge serves it by.
    var messageID: String
    var files: [File]
    /// The agent's own id for that message, which is how a revert made final or undone
    /// somewhere else is told apart from one still standing.
    var agentMessageID: String?
}

/// Something the person said to an agent, as the agent's own store holds it.
struct AgentPrompt: Sendable, Equatable {
    var id: String
    var text: String
    var createdAt: Date
}

/// Why an agent could not wind a conversation back, in words fit to show.
struct AgentRewindFailure: Error, Equatable {
    var words: String
}

/// What an agent that keeps snapshots of the files it changes lends the bridge: winding one of
/// its conversations back to something the person said, and undoing that.
///
/// ACP has no word for it, so each agent that can is asked in its own way (``OpencodeAPI``),
/// chosen by the agent's recipe (``AgentRewindStyle``). The bridge only ever asks between turns.
protocol AgentRewinder: Sendable {
    /// Whether this copy of the agent answers at all: an older one lacks the command.
    func isAvailable() async -> Bool
    /// What the person said in a conversation from `since` on, oldest first.
    func prompts(in sessionID: String, since: Date) async throws -> [AgentPrompt]
    /// Sets aside `messageID` and everything after it, and answers the files it put back.
    func rewind(_ sessionID: String, to messageID: String) async throws -> [SessionRevert.File]
    /// Undoes the revert standing on the conversation.
    func restore(_ sessionID: String) async throws
    /// The message the conversation stands wound back to, nil when no revert stands.
    func standing(in sessionID: String) async throws -> String?
}

/// What an agent that names its own conversations lends the bridge: writing the name a person
/// gave one where the agent keeps its own, so the agent's own screens say it too.
protocol AgentTitler: Sendable {
    func retitle(_ sessionID: String, to title: String) async throws
}

/// A session an agent started for a subagent, as the agent's own record names it.
struct AgentChild: Sendable, Equatable {
    var id: String
    /// The session that started it.
    var parent: String
    /// The kind of subagent, as the agent names it (`general`, `explore`).
    var kind: String?
    var startedAt: Date?
}

/// What a session runs on, as the agent's own record says it.
struct AgentSetting: Sendable, Equatable {
    /// The model, named as the agent names it where it offers its models (`opencode-go/kimi-k2`).
    var model: String?
    /// The thinking level, in the agent's own word for it.
    var effort: String?
}

/// What an agent's own record says of the sessions it lists, beyond what its list says over ACP.
struct AgentRecord: Sendable, Equatable {
    /// The sessions it started for subagents.
    var children: [AgentChild] = []
    /// What each session runs on, by the session's id.
    var settings: [String: AgentSetting] = [:]
}

/// What an agent that keeps a record of its own sessions lends the bridge. Which of the sessions
/// it lists it started for a subagent: to the agent each is a conversation like any other; to a
/// person it is what one of their conversations did, so it is kept off their list and read under
/// the conversation that started it. And what each session runs on, which no list over ACP says,
/// so a conversation nobody has opened here is still listed with its model.
protocol AgentFamily: Sendable {
    func record() async throws -> AgentRecord
}

extension AgentFamily {
    func children() async throws -> [AgentChild] { try await record().children }
}

/// Finds, in an agent's own record, the message of the person's that this bridge holds under a
/// name of its own.
///
/// A conversation read from the agent wears the agent's ids, and the message is found by name.
/// One that ran through this bridge wears ids minted here, so it is found by when it was said
/// and what it said: the bridge records a message, then hands it to the agent, which records it
/// a moment later and before the person's next one is recorded here.
enum AgentPromptMatch {
    /// How much earlier than the bridge's own stamp the agent's may read: this bridge stores
    /// its stamps to the second.
    static let earlySlack: TimeInterval = 1
    static let lateSlack: TimeInterval = 1

    /// From when the agent's record has to be read to find the message at `index`.
    static func readFrom(_ messages: [Message], at index: Int) -> Date {
        messages[index].createdAt.addingTimeInterval(-earlySlack)
    }

    /// The agent's id for the message at `index`, or nil when its record holds none that is
    /// surely that message: a message that never reached the agent (an answer to a question
    /// card, a turn refused before it began) has no revert point of its own.
    static func agentID(for index: Int, in messages: [Message], among prompts: [AgentPrompt]) -> String? {
        let message = messages[index]
        if prompts.contains(where: { $0.id == message.id }) { return message.id }
        guard message.answers == nil, message.notice == nil else { return nil }
        let earliest = message.createdAt.addingTimeInterval(-earlySlack)
        let latest = messages[(index + 1)...].first { $0.role == .user }?
            .createdAt.addingTimeInterval(lateSlack)
        let words = text(of: message)
        return prompts.first { prompt in
            guard prompt.createdAt >= earliest else { return false }
            if let latest, prompt.createdAt >= latest { return false }
            return says(prompt.text, words)
        }?.id
    }

    static func text(of message: Message) -> String {
        message.parts.compactMap { part -> String? in
            if case .text(let value) = part { return value }
            return nil
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether what the agent was handed is what the person sent. The bridge puts its own words
    /// around theirs (where attached files are, a brief of the conversation so far), so theirs
    /// are looked for inside it; a message that was only files matches on its time alone.
    private static func says(_ handed: String, _ words: String) -> Bool {
        words.isEmpty || handed.contains(words)
    }
}
