import Foundation

/// A conversation's history as its agent replays it for `session/load`, folded into the messages
/// a client reads. The replay is the same `session/update`s a live turn sends, so each of the
/// agent's turns goes through the same ``AcpTranslator`` and ``Assembler`` a live one does and
/// comes out in the same shape: what the person said as a user message, and everything the agent
/// did before they spoke again as one assistant message.
///
/// Messages are named after the agent's own message ids, so reading the same history twice names
/// every message the same and a client holding the first reading recognises the second.
struct AcpReplay {
    struct Outcome: Sendable, Equatable {
        var messages: [Message] = []
        /// The title the agent gave the conversation while replaying it, when it said one.
        var title: String?
    }

    /// Keeps an attachment the person sent and answers where it now is; nil when it cannot be kept.
    typealias AttachmentKeeper = (_ mime: String, _ data: Data) -> FileRef?

    private let sessionID: String
    private let fallbackDate: Date
    private let keep: AttachmentKeeper
    private var outcome = Outcome()
    private var user: (id: String, parts: [Part], text: String)?
    private var turn: (id: String, assembler: Assembler, translator: AcpTranslator)?
    private var minted = 0

    init(sessionID: String, at date: Date, keeping keep: @escaping AttachmentKeeper = { _, _ in nil }) {
        self.sessionID = sessionID
        fallbackDate = date
        self.keep = keep
    }

    static func fold(
        _ updates: [Data], sessionID: String, at date: Date,
        keeping keep: @escaping AttachmentKeeper = { _, _ in nil }
    ) -> Outcome {
        var replay = AcpReplay(sessionID: sessionID, at: date, keeping: keep)
        for update in updates { replay.take(update) }
        return replay.finish()
    }

    mutating func take(_ data: Data) {
        guard let params = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let update = params["update"] as? [String: Any],
            let kind = update["sessionUpdate"] as? String
        else { return }
        switch kind {
        case "user_message_chunk":
            closeTurn()
            takeUserChunk(update)
        case "session_info_update":
            let title = (update["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let title, !title.isEmpty { outcome.title = title }
        case "agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update", "plan":
            closeUser()
            takeAgentUpdate(params, update)
        default:
            break
        }
    }

    mutating func finish() -> Outcome {
        closeUser()
        closeTurn()
        return outcome
    }

    private mutating func takeUserChunk(_ update: [String: Any]) {
        let id = (update["messageId"] as? String) ?? user?.id ?? mintID("u")
        if let open = user, open.id != id { closeUser() }
        var open = user ?? (id, [], "")
        let content = update["content"] as? [String: Any] ?? [:]
        switch content["type"] as? String {
        case "text":
            open.text += content["text"] as? String ?? ""
        case "image":
            if let mime = content["mimeType"] as? String,
                let data = (content["data"] as? String).flatMap({ Data(base64Encoded: $0) }),
                let file = keep(mime, data)
            {
                open.parts.append(.file(file))
            }
        case "resource_link":
            if let name = (content["name"] as? String) ?? (content["uri"] as? String) {
                open.text += open.text.isEmpty ? "@\(name)" : " @\(name)"
            }
        default:
            break
        }
        user = open
    }

    private mutating func closeUser() {
        guard let open = user else { return }
        user = nil
        let text = open.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !open.parts.isEmpty else { return }
        outcome.messages.append(
            Message(
                id: open.id, role: .user, parts: open.parts + [.text(text)],
                createdAt: date(of: open.id)))
    }

    private mutating func takeAgentUpdate(_ params: [String: Any], _ update: [String: Any]) {
        var open = turn ?? {
            let id = Self.messageID(update) ?? mintID("a")
            return (id, Assembler(messageID: id), AcpTranslator())
        }()
        for case .object(let object) in open.translator.translate(params) {
            open.assembler.ingest(object, emit: { _ in })
        }
        turn = open
    }

    private mutating func closeTurn() {
        guard var open = turn else { return }
        turn = nil
        for case .object(let object) in open.translator.closeOpenCalls() {
            open.assembler.ingest(object, emit: { _ in })
        }
        let at = date(of: open.id)
        for var message in open.assembler.finalMessages() {
            message.createdAt = at
            if message.parts == [.text("")] { continue }
            outcome.messages.append(message)
        }
    }

    /// The agent's id for the message an update belongs to. opencode files a message's thinking
    /// under the message's id with a suffix (`msg_…:reasoning:0`), which is the same message.
    private static func messageID(_ update: [String: Any]) -> String? {
        guard let raw = update["messageId"] as? String, !raw.isEmpty else { return nil }
        return raw.split(separator: ":", maxSplits: 1).first.map(String.init) ?? raw
    }

    private mutating func mintID(_ role: String) -> String {
        minted += 1
        return "\(sessionID)#\(role)\(minted)"
    }

    private func date(of messageID: String) -> Date {
        let known = outcome.messages.last?.createdAt
        let read = Self.opencodeDate(ofMessage: messageID, near: fallbackDate)
        let date = read ?? known ?? fallbackDate
        guard let known, date < known else { return date }
        return known
    }

    /// When opencode wrote a message, read from the message's id. opencode names a message
    /// `msg_` and twelve hex digits holding the low bits of the time in milliseconds and a
    /// counter, so the id says when within the 2.2 years around a date already known: here the
    /// conversation's last change, which no message of it is later than. Nil for an id of any
    /// other shape.
    static func opencodeDate(ofMessage id: String, near reference: Date) -> Date? {
        guard id.hasPrefix("msg_") else { return nil }
        let digits = id.dropFirst(4).prefix(12)
        guard digits.count == 12, let stamp = UInt64(digits, radix: 16) else { return nil }
        let span: UInt64 = 1 << 36
        let low = stamp >> 12
        let latest = UInt64(max(0, reference.timeIntervalSince1970 * 1000)) + 60_000
        guard latest >= low else { return nil }
        let milliseconds = low + ((latest - low) / span) * span
        return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }
}
