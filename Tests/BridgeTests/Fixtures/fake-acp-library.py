import json
import sys
import time

LIBRARY = sys.argv[1]
PAGE = 2


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def load():
    with open(LIBRARY) as handle:
        return json.load(handle)


def save(library):
    with open(LIBRARY, "w") as handle:
        json.dump(library, handle)


def stamp():
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + ".%03dZ" % int((time.time() % 1) * 1000)


def update(session_id, body):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session_id, "update": body}})


def config():
    return [{"id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "fast",
             "options": [{"value": "fast", "name": "Fast"}, {"value": "deep", "name": "Deep"}]}]


def replay(session_id, session):
    for turn in session["turns"]:
        update(session_id, {"sessionUpdate": "user_message_chunk", "messageId": turn["id"] + "-u",
                            "content": {"type": "text", "text": turn["said"]}})
        if turn.get("thought"):
            update(session_id, {"sessionUpdate": "agent_thought_chunk", "messageId": turn["id"] + "-a:reasoning:0",
                                "content": {"type": "text", "text": turn["thought"]}})
        if turn.get("command"):
            call = turn["id"] + "-call"
            update(session_id, {"sessionUpdate": "tool_call", "toolCallId": call, "title": turn["command"], "kind": "execute",
                                "status": "pending", "rawInput": {"command": turn["command"]}})
            update(session_id, {"sessionUpdate": "tool_call_update", "toolCallId": call, "status": "completed",
                                "content": [{"type": "content", "content": {"type": "text", "text": "ok"}}]})
        if turn.get("answer") is not None:
            update(session_id, {"sessionUpdate": "agent_message_chunk", "messageId": turn["id"] + "-a",
                                "content": {"type": "text", "text": turn["answer"]}})
    if session.get("title"):
        update(session_id, {"sessionUpdate": "session_info_update", "title": session["title"]})


for line in sys.stdin:
    message = json.loads(line)
    method = message.get("method")
    request_id = message.get("id")
    params = message.get("params", {})
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": request_id, "result": {
            "protocolVersion": 1, "agentInfo": {"name": "library-agent", "version": "1.2.3"},
            "agentCapabilities": {"loadSession": True, "sessionCapabilities": {
                "resume": {}, "list": {}, "fork": {}, "delete": {}, "close": {}}}}})
    elif method == "session/list":
        library = load()
        rows = sorted(library.items(), key=lambda item: item[1]["updatedAt"], reverse=True)
        start = int(params.get("cursor") or 0)
        page = rows[start:start + PAGE]
        result = {"sessions": [{"sessionId": key, "cwd": value.get("cwd"), "title": value.get("title"),
                                "updatedAt": value["updatedAt"]} for key, value in page]}
        if start + PAGE < len(rows):
            result["nextCursor"] = str(start + PAGE)
        send({"jsonrpc": "2.0", "id": request_id, "result": result})
    elif method == "session/load":
        library = load()
        session = library.get(params["sessionId"])
        if session is None:
            send({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32002, "message": "Session not found"}})
            continue
        replay(params["sessionId"], session)
        send({"jsonrpc": "2.0", "id": request_id, "result": {"configOptions": config()}})
    elif method == "session/resume":
        library = load()
        if params["sessionId"] not in library:
            send({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32002, "message": "Session not found"}})
            continue
        send({"jsonrpc": "2.0", "id": request_id, "result": {"configOptions": config()}})
    elif method == "session/new":
        library = load()
        session_id = "lib-new-%d" % (len(library) + 1)
        library[session_id] = {"cwd": params.get("cwd"), "title": None, "updatedAt": stamp(), "turns": []}
        save(library)
        send({"jsonrpc": "2.0", "id": request_id, "result": {"sessionId": session_id, "configOptions": config()}})
    elif method == "session/fork":
        library = load()
        source = library[params["sessionId"]]
        session_id = "lib-fork-%d" % (len(library) + 1)
        library[session_id] = {"cwd": source.get("cwd"), "title": source.get("title"), "updatedAt": stamp(),
                               "turns": list(source["turns"])}
        save(library)
        send({"jsonrpc": "2.0", "id": request_id, "result": {"sessionId": session_id, "configOptions": config()}})
    elif method == "session/delete":
        library = load()
        library.pop(params["sessionId"], None)
        save(library)
        send({"jsonrpc": "2.0", "id": request_id, "result": {}})
    elif method == "session/close":
        send({"jsonrpc": "2.0", "id": request_id, "result": {}})
    elif method == "session/set_config_option":
        send({"jsonrpc": "2.0", "id": request_id, "result": {"configOptions": config()}})
    elif method == "session/prompt":
        text = "".join(block.get("text", "") for block in params.get("prompt", []))
        session_id = params["sessionId"]
        library = load()
        session = library[session_id]
        answer = "turn %d heard: %s" % (len(session["turns"]) + 1, text.splitlines()[0])
        session["turns"].append({"id": "t%d" % (len(session["turns"]) + 1), "said": text, "answer": answer})
        session["updatedAt"] = stamp()
        save(library)
        update(session_id, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": answer}})
        send({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "end_turn"}})
    elif method == "session/cancel":
        pass
    elif request_id is not None:
        send({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32601, "message": "Method not found"}})
