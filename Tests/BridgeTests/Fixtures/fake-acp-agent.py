import json
import os
import sys

sessions = {}
pending_permission = {}
pending_form = {}
next_id = [1000]


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def update(session_id, body):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session_id, "update": body}})


def models():
    return {"availableModels": [{"modelId": "fast", "name": "Fast"}, {"modelId": "deep", "name": "Deep"}], "currentModelId": "fast"}


MODES = [{"value": "build", "name": "Build", "description": "Makes the changes"},
         {"value": "plan", "name": "Plan", "description": "Plans and changes nothing"}]

COMMANDS = [{"name": "compact", "description": "Sum up the conversation so far"},
            {"name": "/init", "description": "Write the project's notes", "input": {"hint": "[focus]"}}]


def config(session_id=None):
    mode = sessions.get(session_id, {}).get("mode", "build")
    return [{"id": "effort", "name": "Effort", "category": "thought_level", "type": "select", "currentValue": "low",
             "options": [{"value": "low", "name": "Low"}, {"value": "high", "name": "High"}]},
            {"id": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": mode, "options": MODES}]


def say(session_id, text):
    update(session_id, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}})


def end(request_id):
    send({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "end_turn"}})


DRAWN = {"type": "object", "properties": {
    "colour": {"type": "string", "title": "Colour", "oneOf": [{"const": "Red", "title": "Red"}, {"const": "Blue", "title": "Blue"}]},
    "colour_other": {"type": "string", "title": "Colour \u2014 Other", "description": "Your own answer instead"}}}

DRAWN_CALL = {"toolCallId": "drawn-1", "name": "ask", "title": "ask", "kind": "other",
              "rawInput": {"html": "<form><fieldset><legend>Colour</legend></fieldset></form>"}}


def ask_form(request_id, session_id, params, call=None, waits=True, linked=True):
    next_id[0] += 1
    if waits:
        pending_form[next_id[0]] = (request_id, session_id, call)
    body = {"mode": "form", "sessionId": session_id}
    body.update(params)
    if call and linked:
        body["toolCallId"] = call
    send({"jsonrpc": "2.0", "id": next_id[0], "method": "elicitation/create", "params": body})


def late_input(request_id, session_id):
    update(session_id, {"sessionUpdate": "tool_call", "toolCallId": "late-1", "name": "shell", "title": "shell", "kind": "execute", "status": "pending", "locations": [], "rawInput": {}})
    update(session_id, {"sessionUpdate": "tool_call_update", "toolCallId": "late-1", "status": "in_progress", "kind": "execute", "title": "echo late", "rawInput": {"command": "echo late"}})
    update(session_id, {"sessionUpdate": "tool_call_update", "toolCallId": "late-1", "status": "completed",
                        "content": [{"type": "content", "content": {"type": "text", "text": "late"}}], "rawOutput": {"metadata": {"exit": 0}}})
    update(session_id, {"sessionUpdate": "tool_call", "toolCallId": "late-2", "name": "edit", "title": "edit", "kind": "edit", "status": "pending", "locations": [], "rawInput": {}})
    update(session_id, {"sessionUpdate": "tool_call_update", "toolCallId": "late-2", "status": "in_progress", "kind": "edit", "title": "edit",
                        "locations": [{"path": "/tmp/note.txt"}], "rawInput": {"path": "note.txt", "oldString": "hello", "newString": "goodbye"}})
    update(session_id, {"sessionUpdate": "tool_call_update", "toolCallId": "late-2", "status": "completed", "rawOutput": {"metadata": {"exit": 0}}})
    update(session_id, {"sessionUpdate": "tool_call", "toolCallId": "late-3", "name": "shell", "title": "shell", "kind": "execute", "status": "pending", "rawInput": {}})
    update(session_id, {"sessionUpdate": "tool_call_update", "toolCallId": "late-3", "status": "completed", "title": "false", "rawInput": {"command": "false"},
                        "content": [], "rawOutput": {"metadata": {"exit": 1}}})
    say(session_id, "ran them")
    end(request_id)


COLOUR = {"type": "object", "required": [], "properties": {
    "colour": {"type": "string", "title": "Colour", "oneOf": [{"const": "red", "title": "Red", "description": "warm"}, {"const": "blue", "title": "Blue", "description": "cool"}]},
    "colour_custom": {"type": "string", "title": "Colour (other)", "description": "Type your own answer"}}}

ORDER = {"type": "object", "properties": {
    "q0": {"type": "string", "title": "Pick a size", "oneOf": [{"const": "Small", "title": "Small"}, {"const": "Large", "title": "Large"}], "default": "Small"},
    "q0__other": {"type": "string", "title": "Other"},
    "q1": {"type": "array", "title": "Pick toppings", "description": "Toppings", "items": {"anyOf": [{"const": "Ham", "title": "Ham"}, {"const": "Olives, green", "title": "Olives, green"}, {"const": "Corn", "title": "Corn"}]}},
    "q1__other": {"type": "string", "title": "Other"}}}


def ask_colour(request_id, session_id):
    update(session_id, {"sessionUpdate": "tool_call", "toolCallId": "q-1", "name": "question", "title": "question", "kind": "other", "status": "pending", "locations": [], "rawInput": {}})
    update(session_id, {"sessionUpdate": "tool_call_update", "toolCallId": "q-1", "status": "in_progress", "kind": "other", "title": "question",
                        "rawInput": {"questions": [{"question": "Which colour do you prefer?", "header": "Colour", "options": [{"label": "Red", "description": "warm"}, {"label": "Blue", "description": "cool"}]}]}})
    ask_form(request_id, session_id, {"message": "Colour", "requestedSchema": COLOUR}, call="q-1")


def form_answered(form_id, message):
    request_id, session_id, call = pending_form.pop(form_id)
    result = message.get("result", {})
    accepted = result.get("action") == "accept"
    if call == "drawn-1" and not sessions[session_id].pop("drawn", False):
        update(session_id, dict(DRAWN_CALL, sessionUpdate="tool_call", status="pending"))
    if call:
        update(session_id, {"sessionUpdate": "tool_call_update", "toolCallId": call, "status": "completed" if accepted else "failed",
                            "content": [{"type": "content", "content": {"type": "text", "text": "the agent's own word on it"}}]})
    say(session_id, "you chose: " + json.dumps(result.get("content"), sort_keys=True) if accepted else "no answer: " + str(result.get("action")))
    end(request_id)


def answer_prompt(request_id, session_id, text):
    if "LATE INPUT" in text:
        late_input(request_id, session_id)
        return
    if "ASK COLOUR" in text:
        ask_colour(request_id, session_id)
        return
    if "ASK ORDER" in text:
        update(session_id, {"sessionUpdate": "tool_call", "toolCallId": "ask-1", "name": "ask", "title": "ask", "kind": "other", "status": "in_progress",
                            "rawInput": {"questions": [{"id": "a", "question": "Pick a size", "options": [{"label": "Small"}, {"label": "Large"}]},
                                                       {"id": "b", "question": "Pick toppings", "multi": True, "options": [{"label": "Ham"}, {"label": "Olives, green"}, {"label": "Corn"}]}]}})
        ask_form(request_id, session_id, {"message": "Answer 2 questions", "requestedSchema": ORDER})
        return
    if "ASK DRAWN" in text:
        if "CALL FIRST" in text:
            sessions[session_id]["drawn"] = True
            update(session_id, dict(DRAWN_CALL, sessionUpdate="tool_call", status="pending"))
        ask_form(request_id, session_id, {"message": "Fill in the form", "requestedSchema": DRAWN}, call="drawn-1", linked=False)
        return
    if "ASK NAME" in text:
        ask_form(request_id, session_id, {"message": "Name the branch", "requestedSchema": {"type": "object", "properties": {"value": {"type": "string"}}, "required": ["value"]}})
        return
    if "ASK THEN GO ON" in text:
        ask_form(request_id, session_id, {"message": "Shall I go on?", "requestedSchema": {"type": "object", "properties": {"value": {"type": "boolean"}}, "required": ["value"]}}, waits=False)
        say(session_id, "nobody answered, so I went on")
        end(request_id)
        return
    if "SUBAGENT" in text:
        child = {"opencode/child-session": {"id": "child-1", "parentID": session_id, "depth": 1, "title": "Reply with pong"}}
        update(session_id, {"sessionUpdate": "tool_call", "toolCallId": "sub-1", "name": "subagent", "title": "subagent", "kind": "think", "status": "pending", "rawInput": {}})
        update(session_id, {"sessionUpdate": "tool_call_update", "toolCallId": "sub-1", "status": "in_progress", "kind": "think", "title": "subagent",
                            "rawInput": {"agent": "general", "description": "Reply with pong", "prompt": "Reply with the word pong"}})
        update(session_id, {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "the child thinks"}, "_meta": child})
        update(session_id, {"sessionUpdate": "tool_call", "toolCallId": "child-1:tool", "name": "shell", "title": "Reply with pong: ls", "kind": "execute", "status": "pending", "rawInput": {"command": "ls"}, "_meta": child})
        update(session_id, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "pong"}, "_meta": child})
        update(session_id, {"sessionUpdate": "tool_call_update", "toolCallId": "sub-1", "status": "completed",
                            "content": [{"type": "content", "content": {"type": "text", "text": "pong"}}]})
        say(session_id, "The subagent said: pong")
        end(request_id)
        return
    if "COMPACT" in text:
        marker = {"messageId": "msg_1", "reason": "manual"}
        update(session_id, {"sessionUpdate": "session_info_update", "_meta": {"opencode/compaction": dict(marker, status="started")}})
        if "FAILS" in text:
            update(session_id, {"sessionUpdate": "session_info_update", "_meta": {"opencode/compaction": dict(marker, status="failed", error={"message": "the summary model is away"})}})
        else:
            update(session_id, {"sessionUpdate": "compaction_update", "compactionId": "msg_1", "status": "completed", "summary": [{"type": "text", "text": "They talked about colours."}]})
        say(session_id, "carrying on")
        end(request_id)
        return
    if "USAGE" in text:
        update(session_id, {"sessionUpdate": "usage_update", "used": 1200, "size": 200000, "cost": {"amount": 0.25, "currency": "USD"}})
        say(session_id, "counted")
        end(request_id)
        update(session_id, {"sessionUpdate": "usage_update", "used": 1500, "size": 200000, "cost": {"amount": 0.5, "currency": "USD"}})
        return
    if "WHICH MODE" in text:
        say(session_id, "mode=%s" % sessions[session_id].get("mode", "build"))
        end(request_id)
        return
    if "APPROVE PLAN" in text:
        sessions[session_id]["mode"] = "build"
        update(session_id, {"sessionUpdate": "config_option_update", "configOptions": config(session_id)})
        say(session_id, "building")
        end(request_id)
        return
    if text.startswith("PLAIN"):
        say(session_id, "plain: " + text.splitlines()[0])
        end(request_id)
        return
    if "QUIET" in text and "NOTHING NEW" in text:
        update(session_id, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "NOTHING NEW"}})
        send({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "end_turn"}})
        return
    if "FAIL" in text:
        send({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32603, "message": "Internal error", "data": {"details": "the fake agent was told to fail"}}})
        return
    update(session_id, {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "thinking about it"}})
    update(session_id, {"sessionUpdate": "plan", "entries": [{"content": "Look", "priority": "high", "status": "completed"}, {"content": "Answer", "priority": "high", "status": "in_progress"}]})
    update(session_id, {"sessionUpdate": "tool_call", "toolCallId": "tc-1", "title": "terminal: uname -s", "kind": "execute", "status": "pending", "content": []})
    next_id[0] += 1
    permission_id = next_id[0]
    pending_permission[permission_id] = (request_id, session_id, text)
    send({"jsonrpc": "2.0", "id": permission_id, "method": "session/request_permission", "params": {
        "sessionId": session_id,
        "toolCall": {"toolCallId": "tc-1"},
        "options": [{"optionId": "deny", "name": "Deny", "kind": "reject_once"}, {"optionId": "yes", "name": "Allow", "kind": "allow_once"}],
    }})


def finish_prompt(request_id, session_id, text, allowed):
    update(session_id, {"sessionUpdate": "tool_call_update", "toolCallId": "tc-1", "status": "completed" if allowed else "failed",
                        "content": [{"type": "content", "content": {"type": "text", "text": "Linux" if allowed else "denied"}}]})
    update(session_id, {"sessionUpdate": "session_info_update", "title": "Fake titled chat"})
    reply = "model=%s effort=%s you said: %s" % (sessions[session_id]["model"], sessions[session_id]["effort"], text.splitlines()[0])
    for piece in [reply[:10], reply[10:]]:
        update(session_id, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": piece}})
    send({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "end_turn"}})


for line in sys.stdin:
    message = json.loads(line)
    method = message.get("method")
    if method is None and message.get("id") in pending_form:
        form_answered(message["id"], message)
        continue
    if method is None and message.get("id") in pending_permission:
        request_id, session_id, text = pending_permission.pop(message["id"])
        outcome = message.get("result", {}).get("outcome", {})
        finish_prompt(request_id, session_id, text, outcome.get("optionId") == "yes")
        continue
    request_id = message.get("id")
    params = message.get("params", {})
    if method == "initialize":
        auth = [{"id": "fake-login", "name": "Log in", "type": "terminal", "args": ["--login"]}]
        send({"jsonrpc": "2.0", "id": request_id, "result": {"protocolVersion": 1, "agentInfo": {"name": "fake-agent", "version": "9.9.9"},
              "agentCapabilities": {"loadSession": True, "sessionCapabilities": {"resume": {}}}, "authMethods": auth}})
    elif method == "session/new":
        if os.environ.get("FAKE_NEEDS_PROVIDER") and not os.environ.get("FAKE_PROVIDER"):
            send({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32603, "message": "Internal error", "data": {"details": "No LLM provider configured. Run `fake model`."}}})
            continue
        session_id = "fake-%d" % (len(sessions) + 1)
        sessions[session_id] = {"model": "fast", "effort": "low"}
        send({"jsonrpc": "2.0", "id": request_id, "result": {"sessionId": session_id, "models": models(), "configOptions": config(session_id)}})
        update(session_id, {"sessionUpdate": "available_commands_update", "availableCommands": COMMANDS})
    elif method == "session/resume":
        session_id = params["sessionId"]
        sessions.setdefault(session_id, {"model": "fast", "effort": "low"})
        send({"jsonrpc": "2.0", "id": request_id, "result": {"models": models(), "configOptions": config(session_id)}})
    elif method == "session/set_model":
        sessions[params["sessionId"]]["model"] = params["modelId"]
        send({"jsonrpc": "2.0", "id": request_id, "result": {}})
    elif method == "session/set_config_option":
        sessions[params["sessionId"]][params["configId"]] = params["value"]
        send({"jsonrpc": "2.0", "id": request_id, "result": {"configOptions": config(params["sessionId"])}})
    elif method == "session/prompt":
        text = "".join(block.get("text", "") for block in params.get("prompt", []))
        answer_prompt(request_id, params["sessionId"], text)
    elif method == "session/cancel":
        pass
    elif request_id is not None:
        send({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32601, "message": "Method not found"}})
