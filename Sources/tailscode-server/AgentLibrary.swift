import Foundation

/// One conversation as its agent lists it.
struct AgentSessionRow: Sendable, Equatable {
    var id: String
    var directory: String?
    var title: String?
    var updatedAt: Date?
    /// What the conversation runs on, for a library that knows without opening it.
    var setting: AgentSetting? = nil
}

struct AgentSessionPage: Sendable, Equatable {
    var rows: [AgentSessionRow] = []
    var nextCursor: String?
}

/// One reading of a conversation an agent holds.
struct AgentTranscript: Sendable, Equatable {
    var messages: [Message]
    /// The name the conversation carries where it was read, when it carries one.
    var title: String?
    /// The model the agent has the conversation set to, when it said.
    var model: String?
    /// The thinking level it has the conversation set to, when it said.
    var effort: String? = nil
}

/// What a server that hosted an agent before this bridge did kept about the agent's
/// conversations, in the ids they go by here.
struct AgentInheritance: Sendable, Equatable {
    /// The person's marks, by conversation.
    var marks: [String: SessionMarks] = [:]
    /// The conversation each id that server listed is.
    var formerIDs: [String: String] = [:]
}

/// Where the conversations an agent holds are read from. Most agents are asked over ACP
/// (``AcpLibrary``); one whose own files say more than it does over ACP is read from those
/// (``OmpLibrary``). Either way the bridge only finds these conversations, it does not own them.
protocol AgentLibrary: Sendable {
    /// One page of what the agent holds, newest first. Throws when the agent could not be asked.
    func page(after cursor: String?) async throws -> AgentSessionPage
    func transcript(of row: AgentConversations.Row) async -> AgentTranscript?
    /// Deletes a conversation from the agent's own store. False when this library cannot.
    func delete(_ id: String) async -> Bool
    /// Lets go of whatever was started to read with, once nobody is looking.
    func rest() async
    /// The agent's own id for the session a conversation goes on in, which is the conversation's
    /// id unless the agent moved the conversation to another session since.
    func sessionToResume(_ id: String) async -> String
    /// What an earlier server kept about these conversations, as of the last page read. Empty
    /// for an agent this bridge was the first to host.
    func inheritance() async -> AgentInheritance
}

extension AgentLibrary {
    func sessionToResume(_ id: String) async -> String { id }
    func inheritance() async -> AgentInheritance { AgentInheritance() }
}
