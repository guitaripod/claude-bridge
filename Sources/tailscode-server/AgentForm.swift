import Foundation

/// A form an agent puts to the person in the middle of a turn (`elicitation/create`, mode `form`):
/// a few fields, each a choice among options, several of them, a yes or no, or words of the
/// person's own. Every client draws one thing for a question, the card Claude Code's
/// `AskUserQuestion` gets, and answers it with a message, so a form is read into that card's
/// questions and the message that answers the card is read back into the form's fields.
struct AgentForm: Sendable, Equatable {
    struct Option: Sendable, Equatable {
        var value: String
        var label: String
        var detail: String
    }

    enum Kind: Sendable, Equatable {
        case choice([Option], multiple: Bool)
        case words
        case flag
        case number(whole: Bool)
    }

    struct Field: Sendable, Equatable {
        var key: String
        var question: String
        var header: String
        var kind: Kind
        /// The field beside a choice that takes an answer in the person's own words.
        var otherKey: String?
    }

    /// What a message said in answer, as the form's content and as the line the card keeps.
    struct Answer: Equatable {
        var content: [String: AnyHashable]
        var recorded: String

        /// The content as an elicitation's answer carries it.
        var json: [String: Any] { content.mapValues(\.base) }
    }

    var message: String
    var fields: [Field]

    /// How the keys of a choice's own-words field are spelled: opencode adds `_custom` to the
    /// choice's key, Oh My Pi `__other` for its question tool and `_other` for a form it drew.
    private static let otherSuffixes = ["_custom", "__other", "_other"]

    static let affirmative = "Yes"
    static let negative = "No"

    /// The form an elicitation asks for, with its fields in the order the agent wrote them. `raw`
    /// is the request as it arrived: a decoded object keeps no order, and the order of the
    /// questions is the order of the keys in that text.
    static func read(_ params: [String: Any], raw: Data) -> AgentForm? {
        if let mode = params["mode"] as? String, mode != "form" { return nil }
        guard let schema = params["requestedSchema"] as? [String: Any],
            let properties = schema["properties"] as? [String: Any], !properties.isEmpty
        else { return nil }
        let message = (params["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let keys = ordered(Array(properties.keys), in: String(decoding: raw, as: UTF8.self))
        var others: [String: String] = [:]
        for key in keys where kind(of: properties[key]) == .words {
            let owner = otherSuffixes.lazy.compactMap { suffix -> String? in
                guard key.hasSuffix(suffix) else { return nil }
                let owner = String(key.dropLast(suffix.count))
                guard case .choice = kind(of: properties[owner]) else { return nil }
                return owner
            }.first
            if let owner { others[owner] = key }
        }
        let alone = keys.count - others.count == 1
        let fields: [Field] = keys.compactMap { key in
            guard !others.values.contains(key), let property = properties[key] as? [String: Any],
                let kind = kind(of: property)
            else { return nil }
            let title = (property["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = (property["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let question = [title, alone ? message : nil, detail, key].compactMap { $0 }.first { !$0.isEmpty } ?? key
            return Field(
                key: key, question: question, header: question == detail ? "" : (detail ?? ""),
                kind: kind, otherKey: others[key])
        }
        guard !fields.isEmpty else { return nil }
        return AgentForm(message: message, fields: fields)
    }

    /// The card's input, in the shape `AskUserQuestion` has.
    var card: [String: Any] {
        let questions: [[String: Any]] = fields.map { field in
            var options: [[String: Any]] = []
            var multiple = false
            switch field.kind {
            case .choice(let offered, let many):
                options = offered.map { ["label": $0.label, "description": $0.detail] }
                multiple = many
            case .flag:
                options = [Self.affirmative, Self.negative].map { ["label": $0, "description": ""] }
            case .words, .number:
                break
            }
            return [
                "question": field.question, "header": field.header, "options": options,
                "multiSelect": multiple,
            ]
        }
        return ["questions": questions]
    }

    /// The form asked as the questions a card already on screen shows, one field for each in
    /// order: the card was drawn from the agent's own tool call, so the message that answers it
    /// names its questions in the tool's words rather than the form's.
    func asking(_ questions: [String]) -> AgentForm {
        guard questions.count == fields.count else { return self }
        var form = self
        for (index, question) in questions.enumerated() where !question.isEmpty {
            form.fields[index].question = question
        }
        return form
    }

    /// What a message answers. A client answers a card with one line for each question it was
    /// given an answer to, `Answering "<question>": <picked>, <picked>`; anything else is the
    /// person's own words, which answer a form that asks one thing. Nil when the message cannot
    /// be read as an answer to this form.
    func answer(in text: String) -> Answer? {
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !said.isEmpty else { return nil }
        var picked = Self.answersByQuestion(said, questions: fields.map(\.question))
        if picked.isEmpty {
            guard fields.count == 1 else { return nil }
            picked[0] = said
        }
        var content: [String: AnyHashable] = [:]
        var pairs: [String] = []
        for (index, value) in picked.sorted(by: { $0.key < $1.key }) {
            let field = fields[index]
            guard let filled = Self.fill(field, with: value) else { return nil }
            for (key, entry) in filled { content[key] = entry }
            pairs.append("\"\(Self.quoteless(field.question))\"=\"\(Self.quoteless(value))\"")
        }
        guard !content.isEmpty else { return nil }
        return Answer(
            content: content,
            recorded: "User has answered your questions: \(pairs.joined(separator: ", ")).")
    }

    /// The answers a message carries, by the index of the question each line names.
    private static func answersByQuestion(_ text: String, questions: [String]) -> [Int: String] {
        var found: [Int: String] = [:]
        var current: Int?
        for line in text.components(separatedBy: "\n") {
            let named = questions.enumerated().first { index, question in
                found[index] == nil && line.hasPrefix("Answering \"\(question)\": ")
            }
            if let named {
                let lead = "Answering \"\(named.element)\": "
                found[named.offset] = String(line.dropFirst(lead.count))
                current = named.offset
            } else if let current {
                found[current, default: ""] += "\n" + line
            }
        }
        return found.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// One field's share of the form's content for what was said to it, or nil when the field
    /// cannot take it.
    private static func fill(_ field: Field, with said: String) -> [String: AnyHashable]? {
        switch field.kind {
        case .words:
            return [field.key: said]
        case .flag:
            switch said.lowercased() {
            case "yes", "y", "true", "allow", "ok", "okay": return [field.key: true]
            case "no", "n", "false", "deny": return [field.key: false]
            default: return nil
            }
        case .number(let whole):
            if whole, let value = Int(said) { return [field.key: value] }
            if !whole, let value = Double(said) { return [field.key: value] }
            return nil
        case .choice(let options, let multiple):
            let (chosen, rest) = choices(in: said, among: options, multiple: multiple)
            guard let rest else { return [field.key: multiple ? AnyHashable(chosen) : AnyHashable(chosen[0])] }
            guard let other = field.otherKey else { return nil }
            guard multiple else { return [other: said] }
            return chosen.isEmpty ? [other: rest] : [field.key: chosen, other: rest]
        }
    }

    /// The options a reply names, and whatever it says beyond them. Picked labels arrive joined
    /// by a comma and a space, and a label may hold one itself, so the longest label that begins
    /// what is left is taken each time.
    private static func choices(
        in said: String, among options: [Option], multiple: Bool
    ) -> (chosen: [String], rest: String?) {
        var chosen: [String] = []
        var left = said
        let byLength = options.sorted { $0.label.count > $1.label.count }
        while !left.isEmpty {
            let match = byLength.first { option in
                left.caseInsensitiveCompare(option.label) == .orderedSame
                    || left.lowercased().hasPrefix(option.label.lowercased() + ", ")
                    || left == option.value
            }
            guard let match else { break }
            chosen.append(match.value)
            left = left.count > match.label.count + 2 && left != match.value
                ? String(left.dropFirst(match.label.count + 2)) : ""
            if !multiple { break }
        }
        let rest = left.trimmingCharacters(in: .whitespacesAndNewlines)
        return (chosen, rest.isEmpty ? nil : rest)
    }

    private static func quoteless(_ text: String) -> String {
        text.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ")
    }

    private static func kind(of property: Any?) -> Kind? {
        guard let property = property as? [String: Any] else { return nil }
        switch property["type"] as? String {
        case "boolean":
            return .flag
        case "number":
            return .number(whole: false)
        case "integer":
            return .number(whole: true)
        case "array":
            let items = property["items"] as? [String: Any] ?? [:]
            let offered = options(items["anyOf"] ?? items["oneOf"] ?? items["enum"])
            return offered.isEmpty ? .words : .choice(offered, multiple: true)
        case "string", nil:
            let offered = options(property["oneOf"] ?? property["anyOf"] ?? property["enum"])
            return offered.isEmpty ? .words : .choice(offered, multiple: false)
        default:
            return nil
        }
    }

    /// The options of a choice, written either as entries with a value and a title or as bare
    /// values.
    private static func options(_ raw: Any?) -> [Option] {
        (raw as? [Any] ?? []).compactMap { entry in
            if let value = entry as? String { return Option(value: value, label: value, detail: "") }
            guard let entry = entry as? [String: Any], let value = entry["const"] as? String else { return nil }
            let label = (entry["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? value
            return Option(value: value, label: label, detail: entry["description"] as? String ?? "")
        }
    }

    /// Keys in the order they are first written as a key in the request's text.
    private static func ordered(_ keys: [String], in text: String) -> [String] {
        let schema = text.range(of: "\"properties\"").map { text[$0.upperBound...] } ?? text[...]
        func position(_ key: String) -> Int {
            let written = String(decoding: (try? JSONSerialization.data(withJSONObject: key, options: .fragmentsAllowed)) ?? Data(), as: UTF8.self)
            for spelling in [written + ":", written + " :"] {
                if let found = schema.range(of: spelling) {
                    return schema.distance(from: schema.startIndex, to: found.lowerBound)
                }
            }
            return Int.max
        }
        return keys.map { ($0, position($0)) }.sorted { ($0.1, $0.0) < ($1.1, $1.0) }.map(\.0)
    }
}
