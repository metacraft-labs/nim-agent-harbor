import std/json
import std/strutils
import std/uri
import nim_everywhere

# Captured from a real ah server; see tests/fixtures/README.md. This fixture
# keeps the fake on the server's actual session route and nested wire shape.
const sessionSnapshot = staticRead("fixtures/session.json")

proc hasApiKey(req: HttpRequest; apiKey: string): bool =
  for item in req.headers:
    if item.name.cmpIgnoreCase("Authorization") == 0 and
        item.value == "ApiKey " & apiKey:
      return true

proc fakeHarborTransport*(apiKey = ""): HttpTransport =
  ## With `apiKey` set, the fake enforces authentication as `ah-rest-server`
  ## does when started with an API key: a request without
  ## `Authorization: ApiKey <apiKey>` gets 401. Other headers, `X-API-Key`
  ## among them, are ignored.
  proc(req: HttpRequest): HttpResponse =
    if apiKey.len > 0 and not req.hasApiKey(apiKey):
      return HttpResponse(status: 401, body: $(%*{
        "error": "unauthorized",
        "message": "Missing or invalid Authorization header"
      }))
    if req.httpMethod == hmPost and req.url.endsWith("/api/v1/tasks"):
      return HttpResponse(status: 201, body: $(%*{
        "task_id": "task-1",
        "session_ids": ["session-1"],
        "status": "queued",
        "links": {
          "self": "/api/v1/sessions/session-1",
          "events": "/api/v1/sessions/session-1/events",
          "logs": "/api/v1/sessions/session-1/logs"
        }
      }))
    if req.httpMethod == hmPost and req.url.endsWith("/prompt"):
      return HttpResponse(status: 202, body: $(%*{
        "sessionId": "session-1",
        "accepted": true,
        "ts": "2026-05-04T00:00:00Z"
      }))
    if req.httpMethod == hmGet and req.url.contains("/api/v1/sessions/session-1/events/history"):
      return HttpResponse(status: 200, body: $(%*{
        "events": [
          {"type": "file_edit", "file_path": "src/app.nim", "lines_added": 5, "lines_removed": 1, "timestamp": 1714300003},
          {"type": "tool_result", "tool_name": "nim", "tool_execution_id": "tool-1", "status": "completed", "timestamp": 1714300002}
        ],
        "has_more": false,
        "oldest_timestamp": 1714300002,
        "total_count": 2
      }))
    if req.httpMethod == hmGet and
        req.url.endsWith("/api/v1/sessions/session-1"):
      return HttpResponse(status: 200, body: sessionSnapshot)
    if req.httpMethod == hmGet and req.url.contains("/api/v1/sessions/session-1/events"):
      return HttpResponse(status: 200, body:
        "event: message\n" &
        "data: {\"type\":\"workspace\",\"status\":\"provisioning\",\"workingCopyMode\":\"overlay\",\"provider\":\"agentfs\",\"ts\":\"2026-05-04T00:00:00Z\"}\n\n" &
        "event: message\n" &
        "data: {\"type\":\"workspace\",\"status\":\"ready\",\"mountPath\":\"/tmp/ah-workspace\",\"workingCopyMode\":\"overlay\",\"provider\":\"agentfs\",\"ts\":\"2026-05-04T00:00:01Z\"}\n\n" &
        "event: message\n" &
        "data: {\"type\":\"thought\",\"thought\":\"Inspecting files\",\"ts\":\"2026-05-04T00:00:02Z\"}\n\n" &
        "event: message\n" &
        "data: {\"type\":\"tool_use\",\"tool_name\":\"nim\",\"tool_execution_id\":\"tool-1\",\"status\":\"started\",\"ts\":\"2026-05-04T00:00:03Z\"}\n\n" &
        "event: message\n" &
        "data: {\"type\":\"delivery\",\"mode\":\"pr\",\"url\":\"https://example.invalid/pr/1\",\"ts\":\"2026-05-04T00:00:04Z\"}\n\n")
    HttpResponse(status: 404, body: "not found")

# ---------------------------------------------------------------------------
# The Manager's conversations (spec/manager-conversations.md)
# ---------------------------------------------------------------------------
#
# A fake of agent-harbor's Manager routes that keeps its conversations in
# memory, answering in the server's shapes (`specs/REST-Service/API.md`,
# "Manager Conversations" and "Manager Status"). It is a fake on purpose: a
# real Agent Harbor server may not run on the ZFS or btrfs hosts this library
# is built on, and a server whose Manager runs needs an installed agent CLI.
# A Manager that does not run answers as the server does: the writes still
# succeed and a `system` turn says so, and only the status tells.

type
  FakeConversation = object
    id, sessionId, title: string
    turns: seq[JsonNode]
    frames: seq[tuple[event, data: string]]  ## the fused stream; a frame's id is its index + 1
  FakeManager* = ref object
    running*: bool
    reasonCode*, reasonAgent*: string
    statusRouteAnswer*: int  ## 0: the status object; any other: that HTTP status, no body object
    createAnswer*: int       ## 0: create; any other: refuse the create with that status
    conversations: seq[FakeConversation]

proc newFakeManager*(running = true; reasonCode = ""; reasonAgent = "";
                     statusRouteAnswer = 0; createAnswer = 0): FakeManager =
  FakeManager(running: running, reasonCode: reasonCode, reasonAgent: reasonAgent,
    statusRouteAnswer: statusRouteAnswer, createAnswer: createAnswer)

proc fakeStamp(n: int): string = "2026-12-28T10:00:" & align($(n mod 60), 2, '0') & "Z"

proc addTurn(conv: var FakeConversation; author, text: string): JsonNode =
  let seqNo = conv.turns.len + 1
  result = %*{"seq": seqNo, "author": author, "text": text, "at": fakeStamp(seqNo),
              "forkSessionId": nil}
  conv.turns.add result
  conv.frames.add (event: "turn", data: $result)

proc answerAsManager(manager: FakeManager; conv: var FakeConversation) =
  ## What the server does with an operator turn: with a Manager, a serving
  ## session (a lineage frame, one of its events) and the Manager's reply; with
  ## none, a `system` turn that says so.
  let forTurn = conv.turns.len
  if manager.running:
    let session = conv.id & "-reply-" & $forTurn
    conv.frames.add (event: "lineage", data: $(%*{"sessionId": session, "role": "reply",
      "forTurn": forTurn, "reused": false}))
    conv.frames.add (event: "session", data: $(%*{"sessionId": session,
      "event": {"type": "thought", "thought": "Reading the request", "ts": fakeStamp(forTurn)}}))
    discard conv.addTurn("manager", "On it.")
  else:
    discard conv.addTurn("system", "No Manager runs on this server (" &
      (if manager.reasonCode.len > 0: manager.reasonCode else: "no_manager_agent") & ").")

proc conversationJson(conv: FakeConversation): JsonNode =
  let last = conv.turns[^1]
  %*{"id": conv.id, "title": conv.title, "origin": "operator", "originReason": nil,
     "agent": "manager", "mandate": "answer", "state": "active",
     "createdAt": fakeStamp(1), "lastActivityAt": last["at"], "unread": true,
     "turnCount": conv.turns.len, "sessionId": conv.sessionId, "currentSessionId": nil,
     "main": false,
     "lastTurn": {"seq": last["seq"], "author": last["author"],
                  "preview": last["text"], "at": last["at"]},
     "waiting": {"proposedAreqs": 0, "feedbackRequests": 0},
     "turns": conv.turns}

proc refusal(status: int; code, message: string): HttpResponse =
  HttpResponse(status: status, body: $(%*{"code": code, "message": message}))

proc conversationIndex(manager: FakeManager; id: string): int =
  for i, conv in manager.conversations:
    if conv.id == id: return i
  -1

proc fakeManagerTransport*(manager: FakeManager): HttpTransport =
  ## Answers the Manager's routes; any other route is 404.
  const prefix = "/api/v1/manager/"
  proc(req: HttpRequest): HttpResponse =
    let at = req.url.find(prefix)
    if at < 0: return HttpResponse(status: 404, body: "not found")
    let rest = req.url[at + prefix.len .. ^1]
    if rest == "status" and req.httpMethod == hmGet:
      if manager.statusRouteAnswer != 0:
        return HttpResponse(status: manager.statusRouteAnswer, body: "")
      var evaluation = %*{"running": manager.running}
      if not manager.running:
        var reason = %*{"code": (if manager.reasonCode.len > 0: manager.reasonCode
                                 else: "no_manager_agent"),
                        "message": "the fake server runs no Manager"}
        if manager.reasonAgent.len > 0: reason["agent"] = %manager.reasonAgent
        evaluation["reason"] = reason
      return HttpResponse(status: 200, body: $(%*{"online": true, "channels_count": 0,
        "evaluation": evaluation, "tenant": "default"}))
    if rest == "conversations" and req.httpMethod == hmPost:
      if manager.createAnswer != 0:
        return refusal(manager.createAnswer, "forbidden", "the fake server refuses the create")
      let body = parseJson(req.body)
      let message = body{"message"}.getStr
      let n = manager.conversations.len + 1
      var conv = FakeConversation(id: "conv-" & $n, sessionId: "s_conv-" & $n,
        title: (if body{"title"} != nil: body{"title"}.getStr else: message.splitLines()[0]))
      discard conv.addTurn("operator", message)
      # The server answers the create with the operator's turn; the Manager's
      # reply (or the system turn that no Manager runs) arrives later, on a
      # read or on the events. The fake adds it after building the answer.
      let created = HttpResponse(status: 201, body: $conversationJson(conv))
      manager.answerAsManager(conv)
      manager.conversations.add conv
      return created
    if rest.startsWith("conversations/"):
      let tail = rest["conversations/".len .. ^1]
      let parts = tail.split('/')
      let id = decodeUrl(parts[0])
      let i = manager.conversationIndex(id)
      if i < 0: return refusal(404, "not_found", "no conversation " & id)
      if parts.len == 1 and req.httpMethod == hmGet:
        return HttpResponse(status: 200, body: $conversationJson(manager.conversations[i]))
      if parts.len == 2 and parts[1] == "turns" and req.httpMethod == hmPost:
        let text = parseJson(req.body){"text"}.getStr
        let turn = manager.conversations[i].addTurn("operator", text)
        manager.answerAsManager(manager.conversations[i])
        return HttpResponse(status: 201, body: $turn)
      if parts.len == 2 and parts[1] == "events" and req.httpMethod == hmGet:
        var after = 0
        for h in req.headers:
          if h.name.cmpIgnoreCase("Last-Event-ID") == 0 and h.value.len > 0:
            try: after = parseInt(h.value)
            except ValueError: return refusal(400, "bad_request", "unknown cursor " & h.value)
        var sse = ""
        for k, frame in manager.conversations[i].frames:
          if k + 1 > after:
            sse.add "event: " & frame.event & "\nid: " & $(k + 1) & "\ndata: " & frame.data & "\n\n"
        return HttpResponse(status: 200, body: sse)
    HttpResponse(status: 404, body: "not found")
