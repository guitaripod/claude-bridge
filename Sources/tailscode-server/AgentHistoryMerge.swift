import Foundation

/// Brings the transcript this bridge holds of an agent's conversation up to the agent's own copy,
/// read again because somebody continued it elsewhere.
///
/// A transcript that was only ever read from the agent is replaced by the new reading: the
/// messages carry the agent's ids, so every one a client already holds keeps its name. A
/// transcript with turns that ran through this bridge is not rewritten, because the bridge's own
/// record of those turns says more than the agent's (what the person typed rather than what the
/// agent was handed, the files they attached, where a turn was stopped). There the last thing the
/// person said here is found in the agent's copy, and only what follows it is added.
enum AgentHistoryMerge {
    /// The transcript after the agent's copy was taken in, or nil when that copy says nothing
    /// the held one does not.
    static func merged(held: [Message], read: [Message]) -> [Message]? {
        guard !read.isEmpty else { return nil }
        guard !held.isEmpty else { return read }
        let readIDs = Set(read.map(\.id))
        if held.allSatisfy({ readIDs.contains($0.id) }) {
            return read == held ? nil : read
        }
        guard let tail = tail(of: read, after: held), !tail.isEmpty else { return nil }
        return held + tail
    }

    /// What the agent's copy holds after the last thing the person said here. That message is
    /// found by its words, counted from the start, so the same words said twice ("continue")
    /// name the right one.
    private static func tail(of read: [Message], after held: [Message]) -> [Message]? {
        guard let anchor = held.lastIndex(where: isPrompt) else { return nil }
        let words = text(of: held[anchor])
        let occurrence = held[...anchor].filter { isPrompt($0) && text(of: $0) == words }.count
        var seen = 0
        var found: Int?
        for (index, message) in read.enumerated() where isPrompt(message) && says(message, words) {
            seen += 1
            if seen == occurrence {
                found = index
                break
            }
        }
        guard let found else { return nil }
        let after = read[(found + 1)...]
        let nextPrompt = after.firstIndex(where: { $0.role == .user }) ?? after.endIndex
        let answered = held[(anchor + 1)...].contains { $0.role == .assistant }
        return answered ? Array(after[nextPrompt...]) : Array(after)
    }

    private static func isPrompt(_ message: Message) -> Bool {
        message.role == .user && message.notice == nil && !text(of: message).isEmpty
    }

    private static func text(of message: Message) -> String {
        message.parts.compactMap { part -> String? in
            if case .text(let value) = part { return value }
            return nil
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the agent's message is the one the person sent here. The agent was handed the
    /// person's words with the bridge's own additions around them (where attached files are,
    /// or a brief of the conversation before it), so the words are looked for at either end.
    private static func says(_ message: Message, _ words: String) -> Bool {
        let handed = text(of: message)
        return handed == words || handed.hasPrefix(words) || handed.hasSuffix(words)
    }
}
