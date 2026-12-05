import Foundation

/// When an Oh My Pi conversation last moved and whether a turn is still open in it, read from the
/// rows that are the conversation and never from the file's date. Oh My Pi keeps its own books in
/// the same file: every process that stops signs it with a `session_exit` row, so reading a chat,
/// or restarting whatever had it open, moves the file's date without anybody having said a word,
/// and a model, level, title or credential change is a row too.
struct OmpActivity: Equatable, Sendable {
    /// The newest row that belongs to the conversation.
    var lastSaid: Date?
    /// Whether the conversation's newest row leaves the agent something to answer: a prompt, a
    /// tool call or its result, a notice handed to the model mid-run.
    var turnOpen = false
    /// Whether the process writing the transcript has said since then that it stopped.
    var engineExited = false

    /// A turn nobody will finish: left open by a process that has since stopped.
    var wasCutOff: Bool { turnOpen && engineExited }
}

/// One row of an Oh My Pi transcript, which is a JSON object a line.
private typealias OmpRow = [String: Any]

extension Dictionary where Key == String, Value == Any {
    fileprivate func text(_ key: String) -> String? { self[key] as? String }
    fileprivate func object(_ key: String) -> [String: Any]? { self[key] as? [String: Any] }
    fileprivate func number(_ key: String) -> Double? { (self[key] as? NSNumber)?.doubleValue }
    fileprivate func whole(_ key: String) -> Int? { (self[key] as? NSNumber)?.intValue }
}

enum OmpClock {
    /// The last few rows answer almost every transcript, and a tail that is one enormous tool
    /// result needs a wider look before the whole file is read.
    private static let tailWindows = [64 * 1024, 4 * 1024 * 1024, Int.max]

    static func read(atPath path: String) -> OmpActivity {
        guard let handle = FileHandle(forReadingAtPath: path) else { return OmpActivity() }
        defer { try? handle.close() }
        let size = Int((try? handle.seekToEnd()) ?? 0)
        for window in tailWindows {
            let span = min(size, window)
            guard (try? handle.seek(toOffset: UInt64(size - span))) != nil,
                let data = try? handle.read(upToCount: span)
            else { break }
            if let activity = read(tail: data, isWholeFile: span == size) { return activity }
            if span == size { break }
        }
        return OmpActivity()
    }

    /// Reads rows backwards from the end of `data` until the conversation's newest row and the
    /// turn it leaves are both known. A window that does not begin at the top of the file may
    /// begin inside a row, so nil hands that row to a wider window instead of guessing.
    static func read(tail data: Data, isWholeFile: Bool) -> OmpActivity? {
        var activity = OmpActivity()
        var end = data.endIndex
        while end > data.startIndex {
            let newline = data[data.startIndex..<end].lastIndex(of: 0x0A)
            if newline == nil, !isWholeFile { return nil }
            let start = newline.map { data.index(after: $0) } ?? data.startIndex
            let line = data[start..<end]
            end = newline ?? data.startIndex
            guard !line.isEmpty,
                let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            else { continue }
            if activity.lastSaid == nil {
                if isExit(row) {
                    activity.engineExited = true
                    continue
                }
                guard let said = stamp(of: row) else { continue }
                activity.lastSaid = said
            } else if stamp(of: row) == nil {
                continue
            }
            if let open = leavesTurnOpen(row) {
                activity.turnOpen = open
                return activity
            }
        }
        return isWholeFile ? activity : nil
    }

    /// When a row was written, if it is part of the conversation. The agent's own bookkeeping
    /// says nothing about when anyone last spoke, and neither does a row type never met before.
    static func stamp(of row: [String: Any]) -> Date? {
        guard isConversation(row) else { return nil }
        if let written = row.text("timestamp"), let date = BridgeTimestamps.date(written) { return date }
        return row.object("message")?.number("timestamp").map { Date(timeIntervalSince1970: $0 / 1000) }
    }

    private static func isConversation(_ row: [String: Any]) -> Bool {
        switch row.text("type") {
        case "message", "compaction", "branch_summary":
            return true
        case "custom_message":
            return row.text("customType") != "eval-state-context"
        case "custom":
            return row.text("customType") == "tool_execution_start"
        default:
            return false
        }
    }

    private static func isExit(_ row: [String: Any]) -> Bool {
        row.text("type") == "custom" && row.text("customType") == "session_exit"
    }

    /// Whether a conversation row leaves the agent something to answer. Nil for a compaction,
    /// which lands between turns and in the middle of one alike, so the row before it decides.
    private static func leavesTurnOpen(_ row: [String: Any]) -> Bool? {
        switch row.text("type") {
        case "message":
            guard row.object("message")?.text("role") == "assistant" else { return true }
            return row.object("message")?.text("stopReason") == "toolUse"
        case "custom_message":
            return row.text("customType") != "interrupted-thinking"
        case "custom":
            return true
        case "compaction":
            return nil
        default:
            return false
        }
    }
}

/// An Oh My Pi conversation read from the transcript the agent writes for it, without asking the
/// agent: reading leaves the file exactly as it was, every row keeps the id and the time the
/// agent gave it, and what was said before a compaction is still there, none of which a replay
/// over ACP offers (it signs the file as it closes, names each message afresh on every reading
/// and replays only what the model still carries).
enum OmpTranscript {
    /// What the top of a transcript says about the conversation, enough to list it.
    struct Opening: Equatable, Sendable {
        var sessionID: String?
        var directory: String?
        var title: String?
        var began: Date?
        var firstSaid: String?
        var model: String?
        /// The thinking level the session was last set to, in Oh My Pi's word for it.
        var thinkingLevel: String?

        /// What the session runs on, nil while the transcript has said neither.
        var setting: AgentSetting? {
            guard model != nil || thinkingLevel != nil else { return nil }
            return AgentSetting(model: model, effort: thinkingLevel)
        }

        /// The session whose conversation this file carries on. Oh My Pi moves a conversation
        /// to a new file, under a new id, when another of its processes holds the old one.
        var continues: String?
    }

    struct Reading: Equatable, Sendable {
        var opening = Opening()
        var messages: [Message] = []
        var activity = OmpActivity()
    }

    private static let openingBytes = 262_144
    private static let openingRows = 40
    private static let outputLimit = 131_072

    static func opening(atPath path: String) -> Opening? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let raw = try? handle.read(upToCount: openingBytes), !raw.isEmpty else { return nil }
        var opening = Opening()
        for line in raw.split(separator: 0x0A).prefix(openingRows) {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            else { continue }
            note(row, in: &opening)
            if opening.sessionID != nil, opening.directory != nil, opening.firstSaid != nil { break }
        }
        return opening
    }

    static func read(atPath path: String) -> Reading {
        var reading = Reading()
        guard let raw = FileManager.default.contents(atPath: path) else { return reading }
        reading.activity = OmpClock.read(tail: raw, isWholeFile: true) ?? OmpActivity()
        for line in raw.split(separator: 0x0A) {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            else { continue }
            note(row, in: &reading.opening)
            switch row.text("type") {
            case "compaction":
                reading.messages.append(seam(row))
            case "message":
                take(row, into: &reading.messages)
            default:
                break
            }
        }
        if !reading.activity.turnOpen || reading.activity.engineExited {
            closeUnansweredCalls(in: &reading.messages)
        }
        return reading
    }

    private static func note(_ row: [String: Any], in opening: inout Opening) {
        switch row.text("type") {
        case "session":
            opening.sessionID = row.text("id")
            opening.directory = row.text("cwd")
            opening.began = row.text("timestamp").flatMap(BridgeTimestamps.date)
            opening.continues = row.text("continuationOf")
            if let title = row.text("title")?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                opening.title = title
            }
        case "title", "title_change":
            if let title = row.text("title")?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                opening.title = title
            }
        case "model_change":
            if let model = row.text("model"), !model.isEmpty { opening.model = model }
        case "thinking_level_change":
            if let level = row.text("thinkingLevel"), !level.isEmpty { opening.thinkingLevel = level }
        case "message":
            guard opening.firstSaid == nil, let message = row.object("message"),
                message.text("role") == "user"
            else { return }
            let said = texts(in: message).joined(separator: "\n")
            if !said.isEmpty { opening.firstSaid = said }
        default:
            break
        }
    }

    private static func take(_ row: [String: Any], into messages: inout [Message]) {
        guard let message = row.object("message"), let role = message.text("role") else { return }
        let entry = row.text("id") ?? UUID().uuidString
        let written =
            message.number("timestamp").map { Date(timeIntervalSince1970: $0 / 1000) }
            ?? row.text("timestamp").flatMap(BridgeTimestamps.date) ?? messages.last?.createdAt ?? Date()
        switch role {
        case "user":
            let said = texts(in: message).joined(separator: "\n")
            guard !said.isEmpty else { return }
            messages.append(Message(id: "u-\(entry)", role: .user, parts: [.text(said)], createdAt: written))
        case "assistant":
            let parts = answerParts(of: message)
            let failure = failure(of: message)
            guard !parts.isEmpty || failure != nil else { return }
            let usage = message.object("usage")
            let counts = TokenCounts(
                input: usage?.whole("input") ?? 0, output: usage?.whole("output") ?? 0,
                cacheRead: usage?.whole("cacheRead") ?? 0, cacheWrite5m: usage?.whole("cacheWrite") ?? 0,
                cacheWrite1h: 0)
            var answer = Message(id: "a-\(entry)", role: .assistant, parts: parts, createdAt: written)
            answer.model = qualifiedModel(in: message)
            answer.usage = usage == nil ? nil : counts
            answer.context = usage == nil ? nil : counts
            answer.costUSD = usage?.object("cost")?.number("total")
            answer.error = failure
            messages.append(answer)
        case "toolResult":
            guard let call = message.text("toolCallId") ?? message.text("toolCallID") else { return }
            let output = String(texts(in: message).joined().prefix(outputLimit))
            let failed = message["isError"] as? Bool ?? false
            settle(call, output: output, as: failed ? .error : .completed, in: &messages)
        default:
            break
        }
    }

    private static func answerParts(of message: [String: Any]) -> [Part] {
        blocks(of: message).compactMap { block -> Part? in
            switch block.text("type") {
            case "text":
                guard let text = block.text("text"), !text.isEmpty else { return nil }
                return .text(text)
            case "thinking":
                guard let text = block.text("thinking"), !text.isEmpty else { return nil }
                return .reasoning(text)
            case "toolCall":
                guard let id = block.text("id") else { return nil }
                return .tool(
                    ToolCall(
                        id: id, name: block.text("name") ?? "", input: json(block["arguments"]),
                        status: .running))
            default:
                return nil
            }
        }
    }

    /// Seats a tool's result on the newest call still waiting for it.
    private static func settle(
        _ callID: String, output: String, as status: ToolStatus, in messages: inout [Message]
    ) {
        for index in messages.indices.reversed() {
            guard
                let at = messages[index].parts.firstIndex(where: {
                    if case .tool(let call) = $0 { return call.id == callID && call.status == .running }
                    return false
                }), case .tool(var call) = messages[index].parts[at]
            else { continue }
            call.status = status
            call.output = output
            messages[index].parts[at] = .tool(call)
            return
        }
    }

    /// A call nothing answered in a conversation nobody is running was cut off, not still going.
    private static func closeUnansweredCalls(in messages: inout [Message]) {
        for index in messages.indices {
            messages[index].parts = messages[index].parts.map { part in
                guard case .tool(var call) = part, call.status == .running else { return part }
                call.status = .stopped
                return .tool(call)
            }
        }
    }

    /// The seam a compaction leaves: the summary the model now carries in place of everything
    /// above it, and what the context measured on either side.
    private static func seam(_ row: [String: Any]) -> Message {
        let summary = row.text("summary")
        return Message(
            id: "c-\(row.text("id") ?? UUID().uuidString)", role: .assistant,
            parts: [
                .compaction(
                    Compaction(
                        trigger: nil, tokensBefore: row.whole("tokensBefore"),
                        tokensAfter: row.whole("tokensAfter"), durationMs: nil, preservedMessages: nil,
                        summary: summary?.isEmpty == true ? nil : summary))
            ],
            createdAt: row.text("timestamp").flatMap(BridgeTimestamps.date) ?? Date())
    }

    /// The model an answer names, in Oh My Pi's own `provider/id` form. The transcript stores the
    /// two halves apart, and the bare id alone is not a key any catalog answers to.
    private static func qualifiedModel(in message: [String: Any]) -> String? {
        guard let model = message.text("model"), !model.isEmpty else { return nil }
        guard let provider = message.text("provider"), !provider.isEmpty else { return model }
        return "\(provider)/\(model)"
    }

    private static func failure(of message: [String: Any]) -> String? {
        guard message.text("stopReason") == "error",
            let reason = message.text("errorMessage")?.trimmingCharacters(in: .whitespacesAndNewlines),
            !reason.isEmpty
        else { return nil }
        return reason
    }

    private static func blocks(of message: [String: Any]) -> [[String: Any]] {
        message["content"] as? [[String: Any]] ?? []
    }

    private static func texts(in message: [String: Any]) -> [String] {
        if let plain = message["content"] as? String { return plain.isEmpty ? [] : [plain] }
        return blocks(of: message).compactMap { $0.text("type") == "text" ? $0.text("text") : nil }
    }

    private static func json(_ value: Any?) -> String {
        guard let object = value as? [String: Any],
            let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            let text = String(data: data, encoding: .utf8)
        else { return "{}" }
        return text
    }
}
