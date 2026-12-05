import Foundation

/// What this bridge has taken over from omp-bridge (``OmpBridgeLedger``), said in the ids
/// Oh My Pi's conversations go by here. A conversation keeps the id Oh My Pi gave it, as every
/// agent's does, so what omp-bridge knew under an id of its own is carried across to that one:
/// the name, whether the person deleted it, and which conversation each of omp-bridge's ids
/// was. Kept in the bridge's own state from the first reading on, so it outlives omp-bridge
/// and its files.
struct OmpTakeover: Codable, Sendable, Equatable {
    struct Name: Codable, Sendable, Equatable {
        var title: String
        /// Whether a person chose it, which puts it above a name Oh My Pi gave the session.
        var chosen: Bool
    }

    /// Which conversation each of Oh My Pi's sessions and each of its transcripts belongs to.
    struct Shelf: Sendable, Equatable {
        var bySession: [String: String] = [:]
        var byFile: [String: String] = [:]
    }

    /// The conversation each chat of omp-bridge's is, by the id omp-bridge listed it under.
    var formerIDs: [String: String] = [:]
    var names: [String: Name] = [:]
    /// The conversations a person deleted in omp-bridge. Oh My Pi deletes nothing, so their
    /// transcripts are still on its shelf.
    var hidden: Set<String> = []

    /// Takes in what the ledger says of the conversations on the shelf. A chat omp-bridge still
    /// lists is never hidden, whatever its list of deleted ones says, and of two chats that are
    /// one conversation the one that moved last names it.
    mutating func take(_ ledger: OmpBridgeLedger, on shelf: Shelf) {
        var listed: [String: OmpBridgeLedger.Chat] = [:]
        for chat in ledger.chats {
            guard let conversation = Self.conversation(of: chat, on: shelf) else { continue }
            if chat.id != conversation { formerIDs[chat.id] = conversation }
            if let held = listed[conversation], held.updatedAt >= chat.updatedAt { continue }
            listed[conversation] = chat
        }
        for (conversation, chat) in listed where !chat.title.isEmpty {
            names[conversation] = Name(title: chat.title, chosen: chat.titleChosen)
        }
        for id in ledger.hidden {
            guard let conversation = shelf.bySession[id] ?? formerIDs[id] else { continue }
            hidden.insert(conversation)
        }
        hidden.subtract(listed.keys)
    }

    /// The marks the ledger holds, by the conversation each is for. Two entries for one
    /// conversation are one, each mark going to its later decision.
    func marks(in ledger: OmpBridgeLedger, on shelf: Shelf) -> [String: SessionMarks] {
        var found: [String: SessionMarks] = [:]
        for (id, marks) in ledger.marks {
            guard let conversation = formerIDs[id] ?? shelf.bySession[id] else { continue }
            found[conversation] = found[conversation]?.merging(marks) ?? marks
        }
        return found
    }

    private static func conversation(of chat: OmpBridgeLedger.Chat, on shelf: Shelf) -> String? {
        chat.file.flatMap { shelf.byFile[$0] } ?? chat.session.flatMap { shelf.bySession[$0] }
    }

    static func load(from url: URL) -> OmpTakeover {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(OmpTakeover.self, from: $0) }
            ?? OmpTakeover()
    }

    func write(to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
