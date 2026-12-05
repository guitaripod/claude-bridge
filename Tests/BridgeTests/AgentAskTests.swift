import Foundation
import Testing

@testable import tailscode_server

private func text(of message: Message) -> String {
    message.parts.compactMap { part -> String? in
        if case .text(let value) = part { return value }
        return nil
    }.joined()
}

private func tools(of message: Message) -> [ToolCall] {
    message.parts.compactMap { part -> ToolCall? in
        if case .tool(let call) = part { return call }
        return nil
    }
}

private func input(_ call: ToolCall) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(call.input.utf8))) as? [String: Any] ?? [:]
}

private func answers(_ session: Session) -> [Message] {
    session.messages.filter { $0.role == .assistant }
}

private func lastAnswer(_ session: Session) throws -> Message {
    try #require(answers(session).last)
}

private func card(in session: Session) -> ToolCall? {
    answers(session).flatMap(tools).last { $0.name == "AskUserQuestion" }
}

private func questions(_ call: ToolCall) -> [[String: Any]] {
    input(call)["questions"] as? [[String: Any]] ?? []
}

@Suite("What an agent asks of the person", .serialized)
struct AgentAskTests {

    @Test("A tool announced before its input is known is drawn with the input it was then given")
    func lateInput() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("LATE INPUT", in: id)
        try await machine.settled(id)
        let calls = tools(of: try lastAnswer(try await machine.session(id)))
        #expect(calls.map(\.name) == ["Bash", "Edit", "Bash"])
        #expect(input(calls[0])["command"] as? String == "echo late")
        #expect(calls[0].status == .completed)
        #expect(calls[0].output == "late")
        #expect(input(calls[1])["file_path"] as? String == "/tmp/note.txt")
        #expect(input(calls[1])["old_string"] as? String == "hello")
        #expect(input(calls[1])["new_string"] as? String == "goodbye")
        #expect(input(calls[2])["command"] as? String == "false")
        #expect(calls[2].status == .error)
        await machine.cleanUp()
    }

    @Test("A subagent is the call that started it: what it thinks, says and runs is not the agent's answer")
    func subagent() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("SUBAGENT", in: id)
        try await machine.settled(id)
        let answer = try lastAnswer(try await machine.session(id))
        #expect(text(of: answer) == "The subagent said: pong")
        let calls = tools(of: answer)
        #expect(calls.map(\.name) == ["Agent"])
        #expect(input(calls[0])["subagent_type"] as? String == "general")
        #expect(input(calls[0])["prompt"] as? String == "Reply with the word pong")
        #expect(calls[0].output == "pong")
        #expect(!answer.parts.contains { part in
            if case .reasoning = part { return true }
            return false
        })
        await machine.cleanUp()
    }

    @Test("A question ends the turn on its card, and the next message answers it inside the agent's same prompt")
    func questionAndAnswer() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("ASK COLOUR", in: id)
        try await machine.settled(id)

        let asked = try await machine.session(id)
        let open = try #require(card(in: asked))
        #expect(open.id == "q-1")
        #expect(open.status == .running)
        #expect(questions(open).first?["question"] as? String == "Which colour do you prefer?")
        #expect(questions(open).first?["header"] as? String == "Colour")
        let labels = (questions(open).first?["options"] as? [[String: Any]])?.compactMap { $0["label"] as? String }
        #expect(labels == ["Red", "Blue"])
        #expect(await machine.store.lastEnding(id)?.ending == .question)
        #expect(SessionStore.ending(of: asked.messages) == .question)

        let outcome = await machine.say("Answering \"Which colour do you prefer?\": Blue", in: id)
        #expect(outcome == .started)
        try await machine.settled(id)

        let answered = try await machine.session(id)
        #expect(text(of: try lastAnswer(answered)) == "you chose: {\"colour\": \"blue\"}")
        let settled = try #require(card(in: answered))
        #expect(settled.status == .completed)
        #expect(settled.output == "User has answered your questions: \"Which colour do you prefer?\"=\"Blue\".")
        #expect(answered.messages.last { $0.role == .user }?.answers == "q-1")
        #expect(answered.agentSessionID == "fake-1")
        #expect(answers(answered).count == 2)
        await machine.cleanUp()
    }

    @Test("An answer in the person's own words goes to the choice's own-words field")
    func ownWords() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("ASK COLOUR", in: id)
        try await machine.settled(id)
        await machine.say("Green, like moss", in: id)
        try await machine.settled(id)
        let answered = try await machine.session(id)
        #expect(text(of: try lastAnswer(answered)) == "you chose: {\"colour_custom\": \"Green, like moss\"}")
        await machine.cleanUp()
    }

    @Test("Several questions are answered by name: one choice, several choices and words beyond them")
    func severalQuestions() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("ASK ORDER", in: id)
        try await machine.settled(id)

        let asked = try #require(card(in: try await machine.session(id)))
        #expect(asked.id == "ask-1")
        #expect(questions(asked).map { $0["question"] as? String } == ["Pick a size", "Pick toppings"])
        #expect(questions(asked).map { $0["multiSelect"] as? Bool } == [false, true])

        await machine.say(
            "Answering \"Pick a size\": Large\nAnswering \"Pick toppings\": Ham, Olives, green, extra cheese", in: id)
        try await machine.settled(id)
        let said = text(of: try lastAnswer(try await machine.session(id)))
        #expect(
            said == "you chose: {\"q0\": \"Large\", \"q1\": [\"Ham\", \"Olives, green\"], \"q1__other\": \"extra cheese\"}")
        await machine.cleanUp()
    }

    @Test("A form with no tool behind it gets a card of its own, and plain words fill its one field")
    func bareField() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("ASK NAME", in: id)
        try await machine.settled(id)
        let asked = try #require(card(in: try await machine.session(id)))
        #expect(questions(asked).first?["question"] as? String == "Name the branch")
        #expect((questions(asked).first?["options"] as? [Any])?.isEmpty == true)

        await machine.say("feature/one-bridge", in: id)
        try await machine.settled(id)
        let answered = try await machine.session(id)
        #expect(text(of: try lastAnswer(answered)) == "you chose: {\"value\": \"feature/one-bridge\"}")
        #expect(card(in: answered)?.output?.contains("\"Name the branch\"=\"feature/one-bridge\"") == true)
        await machine.cleanUp()
    }

    @Test("A form the agent drew is one card, whether its own call is announced after the form or before it")
    func drawnForm() async throws {
        for order in ["ASK DRAWN", "ASK DRAWN, CALL FIRST"] {
            let machine = try await ScriptedAgentMachine()
            let id = await machine.begin()
            await machine.say(order, in: id)
            try await machine.settled(id)
            let asked = try #require(card(in: try await machine.session(id)))
            #expect(questions(asked).map { $0["question"] as? String } == ["Colour"])
            #expect((questions(asked).first?["options"] as? [[String: Any]])?.map { $0["label"] as? String } == ["Red", "Blue"])

            await machine.say("Answering \"Colour\": Teal, almost", in: id)
            try await machine.settled(id)
            let answered = try await machine.session(id)
            #expect(text(of: try lastAnswer(answered)) == "you chose: {\"colour_other\": \"Teal, almost\"}")
            let calls = answers(answered).flatMap(tools)
            #expect(calls.map(\.name) == ["AskUserQuestion"])
            #expect(calls.first?.status == .completed)
            #expect(calls.first?.output?.contains("\"Colour\"=\"Teal, almost\"") == true)
            await machine.cleanUp()
        }
    }

    @Test("A message that is no answer dismisses the question and is then put to the agent as a prompt")
    func notAnAnswer() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("ASK ORDER", in: id)
        try await machine.settled(id)
        await machine.say("PLAIN never mind, list the files", in: id)
        try await machine.settled(id)
        let after = try await machine.session(id)
        let said = text(of: try lastAnswer(after))
        #expect(said.contains("no answer: cancel"))
        #expect(said.contains("plain: PLAIN never mind, list the files"))
        let dismissed = try #require(card(in: after))
        #expect(dismissed.status == .error)
        #expect(dismissed.output == SessionStore.questionDismissed)
        await machine.cleanUp()
    }

    @Test("An agent that goes on without an answer has what it said kept, and its card stops asking")
    func wentOnUnanswered() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("ASK THEN GO ON", in: id)
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            let said = answers(try await machine.session(id)).map(text).joined()
            if said.contains("went on"), await !machine.store.hasQueuedOrRunningTurn(id) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let after = try await machine.session(id)
        #expect(text(of: try lastAnswer(after)) == "nobody answered, so I went on")
        #expect(card(in: after)?.status == .error)
        #expect(SessionStore.ending(of: after.messages) == .finished)

        await machine.say("PLAIN and now this", in: id)
        try await machine.settled(id)
        #expect(text(of: try lastAnswer(try await machine.session(id))) == "plain: PLAIN and now this")
        await machine.cleanUp()
    }

    @Test("Leave an agent asks for is held on a card for an app that shows one, and its answer is the agent's")
    func permissionCard() async throws {
        let machine = try await ScriptedAgentMachine(agent: "opencode")
        let id = await machine.begin()
        await machine.say("hello", in: id, features: [SessionStore.clientFeaturePermissions])
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline, await machine.store.heldPermissions(id).isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        let held = try #require(await machine.store.heldPermissions(id).first)
        #expect(held.title == "uname -s")
        #expect(held.tool == "Bash")
        #expect(held.toolCallID == "tc-1")
        #expect(held.offers == ["once", "reject"])
        #expect(await machine.store.hasQueuedOrRunningTurn(id))
        #expect(await machine.store.answerPermission(id, ask: "nothing", decision: "once") == .unknownAsk)
        #expect(await machine.store.answerPermission(id, ask: held.id, decision: "maybe") == .unknownDecision)

        #expect(await machine.store.answerPermission(id, ask: held.id, decision: "reject") == .answered)
        try await machine.settled(id)
        let shell = try #require(tools(of: try lastAnswer(try await machine.session(id))).first { $0.name == "Bash" })
        #expect(shell.status == .error)
        #expect(shell.output == "denied")
        #expect(await machine.store.heldPermissions(id).isEmpty)
        #expect(await machine.store.answerPermission(id, ask: held.id, decision: "once") == .unknownAsk)
        await machine.cleanUp()
    }

    @Test("A standing yes the agent does not offer is given as this once")
    func permissionAlways() async throws {
        let machine = try await ScriptedAgentMachine(agent: "opencode")
        let id = await machine.begin()
        await machine.say("hello", in: id, features: [SessionStore.clientFeaturePermissions])
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline, await machine.store.heldPermissions(id).isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        let held = try #require(await machine.store.heldPermissions(id).first)
        #expect(await machine.store.answerPermission(id, ask: held.id, decision: "always") == .answered)
        try await machine.settled(id)
        let shell = try #require(tools(of: try lastAnswer(try await machine.session(id))).first { $0.name == "Bash" })
        #expect(shell.status == .completed)
        #expect(shell.output == "Linux")
        await machine.cleanUp()
    }

    @Test("An app that shows no cards, and an agent that asks before everything, are given leave as before")
    func permissionGiven() async throws {
        let older = try await ScriptedAgentMachine(agent: "opencode")
        let first = await older.begin()
        await older.say("hello", in: first, features: ["media-by-path"])
        try await older.settled(first)
        #expect(tools(of: try lastAnswer(try await older.session(first))).first { $0.name == "Bash" }?.output == "Linux")
        await older.cleanUp()

        let eager = try await ScriptedAgentMachine(agent: "fake")
        let second = await eager.begin()
        await eager.say("hello", in: second, features: [SessionStore.clientFeaturePermissions])
        try await eager.settled(second)
        #expect(tools(of: try lastAnswer(try await eager.session(second))).first { $0.name == "Bash" }?.output == "Linux")
        await eager.cleanUp()
    }

    @Test("Stopping a turn takes its card down")
    func permissionStopped() async throws {
        let machine = try await ScriptedAgentMachine(agent: "opencode")
        let id = await machine.begin()
        await machine.say("hello", in: id, features: [SessionStore.clientFeaturePermissions])
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline, await machine.store.heldPermissions(id).isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await machine.store.heldPermissions(id).count == 1)
        _ = await machine.store.abortTurn(id)
        try await machine.settled(id)
        #expect(await machine.store.heldPermissions(id).isEmpty)
        await machine.cleanUp()
    }
}

@Suite("Agent forms")
struct AgentFormTests {
    private func form(_ json: String) -> AgentForm? {
        let raw = Data(json.utf8)
        let object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
        return AgentForm.read(object?["params"] as? [String: Any] ?? [:], raw: raw)
    }

    @Test("Fields are asked in the order the agent wrote them, whatever their keys are")
    func order() throws {
        let read = try #require(
            form(
                #"{"id":7,"method":"elicitation/create","params":{"mode":"form","message":"Two things","requestedSchema":{"type":"object","properties":{"zeta":{"type":"string","title":"Last letter?"},"alpha":{"type":"boolean","title":"Go on?"},"zeta_custom":{"type":"string"}},"required":["alpha"]}}}"#
            ))
        #expect(read.fields.map(\.key) == ["zeta", "alpha", "zeta_custom"])
        #expect(read.fields.map(\.question) == ["Last letter?", "Go on?", "zeta_custom"])
    }

    @Test("A choice's own-words field is folded into the choice, however the agent spells its key")
    func ownWordsKeys() throws {
        for suffix in ["_custom", "__other", "_other"] {
            let request =
                #"{"params":{"mode":"form","message":"Pick","requestedSchema":{"properties":{"q":{"type":"string","title":"Which?","enum":["one","two"]},"qSUFFIX":{"type":"string","title":"Other"}}}}}"#
            let read = try #require(form(request.replacingOccurrences(of: "SUFFIX", with: suffix)))
            #expect(read.fields.map(\.key) == ["q"])
            #expect(read.fields.first?.otherKey == "q" + suffix)
            #expect(read.answer(in: "two")?.content == ["q": "two"])
            #expect(read.answer(in: "three")?.content == ["q" + suffix: "three"])
        }
    }

    @Test("A yes or no, a number and a list of bare values are each read and answered as what they are")
    func kinds() throws {
        let read = try #require(
            form(
                #"{"params":{"message":"Settings","requestedSchema":{"properties":{"sure":{"type":"boolean","title":"Sure?"},"count":{"type":"integer","title":"How many?"},"pick":{"type":"string","title":"Which?","enum":["one","two"]}}}}}"#
            ))
        #expect(read.fields.map(\.kind) == [
            .flag, .number(whole: true),
            .choice([.init(value: "one", label: "one", detail: ""), .init(value: "two", label: "two", detail: "")], multiple: false),
        ])
        let answer = try #require(
            read.answer(in: "Answering \"Sure?\": Yes\nAnswering \"How many?\": 3\nAnswering \"Which?\": two"))
        #expect(answer.content == ["sure": true, "count": 3, "pick": "two"])
        #expect(read.answer(in: "Answering \"How many?\": lots") == nil)
        #expect(read.answer(in: "something else entirely") == nil)
    }

    @Test("A url to open, or a form with nothing to fill in, is no form")
    func notAForm() {
        #expect(form(#"{"params":{"mode":"url","message":"Open this","url":"https://example.com"}}"#) == nil)
        #expect(form(#"{"params":{"mode":"form","message":"Nothing","requestedSchema":{"properties":{}}}}"#) == nil)
    }
}
