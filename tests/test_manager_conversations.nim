## The Manager's conversations (`spec/manager-conversations.md`): creating a
## conversation, sending a turn, reading a conversation with its turns,
## following its event stream, and reading whether the server runs a Manager.
##
## Two kinds of case. The request cases build a request and check its verb,
## route, headers and JSON body against agent-harbor's API (`specs/REST-Service/
## API.md`, "Manager Conversations" and "Manager Status"). The round-trip cases
## run the calls against `fakeManagerTransport` (`fake.nim`), a fake of these
## routes that keeps its conversations in memory.
##
## Why a fake and not a real server: a real Agent Harbor server may not run on
## the ZFS or btrfs hosts this library is built on, and a server that runs a
## Manager needs an installed agent CLI. `tests/test_real_server_manager.nim`
## sends the same calls to a real server where one may run. The fake answers
## with the server's shapes (`ConversationSummary`, `Turn`, the `turn`,
## `lineage` and `session` frames, `ManagerStatusResponse` with its
## `evaluation`), and a Manager that does not run answers as the server does:
## the writes still succeed, with a `system` turn, and only the status tells.
## Runs on the C and JS targets.

import std/[json, strutils]
import unittest
import nim_everywhere
import nim_agent_harbor

const base = "http://harbor.test"

proc offline(): HarborClient =
  ## A client whose transport is never called: request cases only.
  newHarborClient(base & "/", proc(request: HttpRequest): HttpResponse =
    raise newException(HarborError, "no transport in this test"),
    HarborAuth(kind: akApiKey, token: "k"))

proc headerOf(request: HttpRequest; name: string): string =
  for h in request.headers:
    if h.name.toLowerAscii == name.toLowerAscii: return h.value
  ""

proc bodyOf(request: HttpRequest): JsonNode = parseJson(request.body)

proc onFake(manager: FakeManager): HarborClient =
  newHarborClient(base, fakeManagerTransport(manager),
    HarborAuth(kind: akApiKey, token: "k"))

suite "Manager conversation requests":
  test "a conversation is created with the operator's message, origin left out":
    let r = offline().createConversationRequest("Add a ledger to the TUI")
    check r.httpMethod == hmPost
    check r.url == base & "/api/v1/manager/conversations"
    check r.bodyOf == %*{"message": "Add a ledger to the TUI"}
    check r.headerOf("Authorization") == "ApiKey k"
    check r.headerOf("Content-Type").startsWith("application/json")

  test "a title goes with the message when the caller gives one":
    check offline().createConversationRequest("text", title = "T").bodyOf ==
      %*{"message": "text", "title": "T"}

  test "an operator turn goes to the conversation's turns route":
    let r = offline().sendTurnRequest("conv/1", "and the tests too")
    check r.httpMethod == hmPost
    check r.url == base & "/api/v1/manager/conversations/conv%2F1/turns"
    check r.bodyOf == %*{"text": "and the tests too"}

  test "a conversation is read whole, with its turns":
    let r = offline().conversationRequest("conv-1")
    check r.httpMethod == hmGet
    check r.url == base & "/api/v1/manager/conversations/conv-1"
    check r.headerOf("Accept") == "application/json"

  test "the event stream is resumed after a frame's id":
    let r = offline().conversationEventsRequest("conv-1", after = "7")
    check r.httpMethod == hmGet
    check r.url == base & "/api/v1/manager/conversations/conv-1/events"
    check r.headerOf("Accept") == "text/event-stream"
    check r.headerOf("Last-Event-ID") == "7"
    check offline().conversationEventsRequest("conv-1").headerOf("Last-Event-ID") == ""

  test "the Manager's status is a read of its own route":
    let r = offline().managerStatusRequest()
    check r.httpMethod == hmGet
    check r.url == base & "/api/v1/manager/status"

  test "an empty message, turn or id is refused before anything is sent":
    for bad in ["", "   ", "\n"]:
      expect HarborError:
        discard offline().createConversationRequest(bad)
      expect HarborError:
        discard offline().sendTurnRequest("conv-1", bad)
    for bad in ["", ".", ".."]:
      expect HarborError:
        discard offline().sendTurnRequest(bad, "text")
      expect HarborError:
        discard offline().conversationRequest(bad)

suite "Manager conversations against the fake server":
  test "a created conversation opens with the operator's turn and a session":
    let manager = newFakeManager()
    let conv = manager.onFake.createConversation("Add a ledger to the TUI")
    check conv.id.len > 0
    check conv.origin == "operator"
    check conv.state == "active"
    check conv.sessionId.len > 0
    check conv.title == "Add a ledger to the TUI"
    check conv.turns.len >= 1
    check conv.turns[0].seq == 1
    check conv.turns[0].author == "operator"
    check conv.turns[0].text == "Add a ledger to the TUI"

  test "a sent turn comes back as the next turn, and the conversation holds it":
    let manager = newFakeManager()
    let client = manager.onFake
    let conv = client.createConversation("first")
    # The Manager's reply arrives after the create; read the conversation now.
    let before = client.fetchConversation(conv.id)
    check before.turns.len > conv.turns.len
    let turn = client.sendTurn(conv.id, "second")
    check turn.author == "operator"
    check turn.text == "second"
    check turn.seq == before.turns.len + 1
    let read = client.fetchConversation(conv.id)
    check read.id == conv.id
    check read.turns.len >= turn.seq
    check read.turns[turn.seq - 1].text == "second"
    check read.turnCount == read.turns.len

  test "the event stream gives the turns as turn frames, with resumable ids":
    let manager = newFakeManager()
    let client = manager.onFake
    let conv = client.createConversation("first")
    discard client.sendTurn(conv.id, "second")
    var frames: seq[ConversationFrame]
    client.followConversationEvents(conv.id, proc(f: ConversationFrame): bool =
      frames.add f
      true)
    var turns: seq[string]
    var kinds: set[ConversationFrameKind]
    for f in frames:
      kinds.incl f.kind
      check f.id.len > 0
      if f.kind == cfkTurn: turns.add f.turn.text
    check "first" in turns
    check "second" in turns
    check cfkLineage in kinds
    check cfkSession in kinds
    # Resuming after the first frame gives every later frame and not that one.
    var resumed: seq[ConversationFrame]
    client.followConversationEvents(conv.id, proc(f: ConversationFrame): bool =
      resumed.add f
      true, after = frames[0].id)
    check resumed.len == frames.len - 1
    check resumed[0].id == frames[1].id

  test "a consumer that returns false stops the stream":
    let manager = newFakeManager()
    let client = manager.onFake
    let conv = client.createConversation("first")
    discard client.sendTurn(conv.id, "second")
    var seen = 0
    client.followConversationEvents(conv.id, proc(f: ConversationFrame): bool =
      inc seen
      false)
    check seen == 1

  test "an unknown frame type is kept as other, never dropped":
    let f = conversationFrameOf(SseFrame(event: "future_kind", data: """{"x":1}""", id: "9"))
    check f.kind == cfkOther
    check f.event == "future_kind"
    check f.id == "9"
    check f.raw == """{"x":1}"""

  test "a session frame keeps the session's event as JSON":
    let f = conversationFrameOf(SseFrame(event: "session",
      data: """{"sessionId":"s-2","event":{"type":"thought","thought":"hm"}}""", id: "4"))
    check f.kind == cfkSession
    check f.sessionId == "s-2"
    check f.sessionEvent["type"].getStr == "thought"

  test "a lineage frame names its session, role and turn":
    let f = conversationFrameOf(SseFrame(event: "lineage",
      data: """{"sessionId":"s-3","role":"reply","forTurn":2,"reused":true}""", id: "5"))
    check f.kind == cfkLineage
    check f.sessionId == "s-3"
    check f.role == "reply"
    check f.forTurn == 2
    check f.reused

suite "whether the server runs a Manager":
  test "a running Manager":
    let a = newFakeManager().onFake.fetchManagerAvailability()
    check a.kind == maRunning
    check a.reasonCode == ""

  test "each reason the server gives for running no Manager is told apart":
    for code in ["no_manager_agent", "manager_agent_invalid",
                 "manager_agent_not_installed", "manager_session_unavailable",
                 "a_code_a_newer_server_adds"]:
      let manager = newFakeManager(running = false, reasonCode = code,
        reasonAgent = (if code == "manager_agent_not_installed": "codex" else: ""))
      let a = manager.onFake.fetchManagerAvailability()
      check a.kind == maNotRunning
      check a.reasonCode == code
      check a.message.len > 0
      if code == "manager_agent_not_installed":
        check a.agent == "codex"

  test "a server without the Manager's routes":
    for status in [404, 405, 501]:
      let a = newFakeManager(statusRouteAnswer = status).onFake.fetchManagerAvailability()
      check a.kind == maNoManagerRoute
      check a.httpStatus == status

  test "every other failure raises and is never taken for 'no Manager'":
    for status in [401, 403, 500, 502, 503]:
      expect HarborActionRefused:
        discard newFakeManager(statusRouteAnswer = status).onFake.fetchManagerAvailability()
    # A 200 that is not the status object.
    for body in ["not json", "[]", "{}", """{"online":true,"evaluation":{}}""",
                 """{"online":true,"evaluation":{"running":"yes"}}"""]:
      expect HarborError:
        discard managerAvailabilityOf(HttpResponse(status: 200, body: body))
    # A transport that fails with something that is no HarborError at all: it
    # propagates, and nothing reads it as an availability.
    let broken = newHarborClient(base, proc(request: HttpRequest): HttpResponse =
      raise newException(OSError, "connection refused"))
    expect OSError:
      discard broken.fetchManagerAvailability()

  test "a server older than the conversations: a status without evaluation":
    let a = managerAvailabilityOf(HttpResponse(status: 200,
      body: """{"online":true,"channels_count":0}"""))
    check a.kind == maNoManagerRoute

  test "with no Manager the writes still succeed, and a system turn says so":
    let manager = newFakeManager(running = false, reasonCode = "no_manager_agent")
    let client = manager.onFake
    let created = client.createConversation("start some work")
    check created.turns[0].author == "operator"
    check created.turns[0].text == "start some work"
    # The system turn arrives later, as the Manager's reply would.
    let conv = client.fetchConversation(created.id)
    var system = false
    for t in conv.turns:
      if t.author == "system": system = true
    check system

suite "refusals of the Manager's routes":
  test "an unknown conversation is a typed refusal with the server's status and code":
    let client = newFakeManager().onFake
    try:
      discard client.fetchConversation("no-such-conversation")
      check false
    except HarborActionRefused as e:
      check e.status == 404
      check e.reason == "not_found"
    try:
      discard client.sendTurn("no-such-conversation", "text")
      check false
    except HarborActionRefused as e:
      check e.status == 404
    expect HarborActionRefused:
      client.followConversationEvents("no-such-conversation",
        proc(f: ConversationFrame): bool = true)

  test "a create the server refuses is a typed refusal, not a conversation":
    let manager = newFakeManager(createAnswer = 403)
    try:
      discard manager.onFake.createConversation("text")
      check false
    except HarborActionRefused as e:
      check e.status == 403
      check e.reason == "forbidden"

  test "a 2xx answer that is not a conversation is an error, never an empty one":
    for body in ["", "not json", "[]", """{"turns":[]}"""]:
      expect HarborError:
        discard conversationOf(HttpResponse(status: 201, body: body))
    expect HarborError:
      discard turnOf(HttpResponse(status: 201, body: """{"text":"no seq"}"""))
