## The Manager's conversations, and whether the server runs a Manager
## (`spec/manager-conversations.md`).
##
## CodeTracer sends a request to start work to Agent Harbor's Manager by
## default (codetracer-pm `spec/LiveDiff/Agentic-Coding-Integration.md`,
## ACI-REQ11). A request creates a Manager conversation, which is a session
## (agent-harbor `specs/Manager-Agent.md`, "A conversation is a session"), so
## a front-end opens it as a session tab and follows its fused event stream.
##
## The routes are agent-harbor's (`specs/REST-Service/API.md`, "Manager
## Conversations" and "Manager Status"). Each call has three forms, as the
## session writes do (`session_actions.nim`): a `…Request` builder for a
## caller with a transport of its own, a reader of the answer, and the call
## that does both with the client's transport. A refusal raises
## `HarborActionRefused` with the server's status, reason code and message.
##
## **Whether the server runs a Manager is told apart from every other
## failure.** `managerAvailabilityOf` reads the status route and answers
## `maRunning`, `maNotRunning` (with the server's reason) or `maNoManagerRoute`
## (a server without the Manager's routes); any other failure raises. The
## writes cannot tell: a server with no Manager still creates a conversation
## and takes a turn, and answers with a `system` turn that says so.

import std/[json, strutils]
import nim_everywhere
import nim_agent_harbor/[client, session_actions, types]

type
  ManagerTurn* = object
    ## One turn of a conversation (the server's `Turn`).
    seq*: int
    author*: string        ## `operator`, `manager`, `system` or `agent`
    text*: string          ## Markdown
    at*: string            ## RFC 3339
    forkSessionId*: string ## the session that served a Manager turn, "" for none

  ManagerConversation* = object
    ## A conversation with its turns (the server's `ConversationSummary` plus
    ## `turns`). Fields the server leaves out read as empty.
    id*, title*, origin*, state*: string
    sessionId*: string        ## the conversation's own session: its fused event stream
    currentSessionId*: string ## the session that answered the latest Manager turn
    unread*, main*: bool
    turnCount*: int
    turns*: seq[ManagerTurn]

  ConversationFrameKind* = enum
    cfkTurn     ## a `Turn`; a Manager turn marks a reply final
    cfkLineage  ## a routing decision: which session serves which turn
    cfkSession  ## an event of a serving session
    cfkOther    ## a frame type this client does not know; kept, never dropped

  ConversationFrame* = object
    ## One frame of `GET /manager/conversations/{id}/events`. `id` resumes
    ## the stream after this frame.
    id*, event*, raw*: string
    kind*: ConversationFrameKind
    turn*: ManagerTurn        ## cfkTurn
    sessionId*: string        ## cfkLineage, cfkSession
    role*: string             ## cfkLineage: `reply` or `distill`
    forTurn*: int             ## cfkLineage
    reused*: bool             ## cfkLineage: the conversation's live session kept
    sessionEvent*: JsonNode   ## cfkSession: the event in `GET /sessions/{id}/events` shape

  ConversationFrameCallback* = proc(frame: ConversationFrame): bool {.closure.}
    ## Receives each frame; returning false stops the stream.

  ManagerAvailabilityKind* = enum
    maRunning         ## the server runs a Manager
    maNotRunning      ## the server runs none; `reasonCode` says why
    maNoManagerRoute  ## the server has no Manager routes (404, 405 or 501)

  ManagerAvailability* = object
    kind*: ManagerAvailabilityKind
    reasonCode*: string ## maNotRunning: `no_manager_agent`, `manager_agent_invalid`,
                        ## `manager_agent_not_installed`, `manager_session_unavailable`, or newer
    agent*: string      ## maNotRunning: the agent the reason names, when it names one
    message*: string    ## maNotRunning: the server's text for a person
    httpStatus*: int    ## maNoManagerRoute: the status the route answered

const managerPath = "/api/v1/manager"

proc wireNumber(node: JsonNode): int =
  ## A JSON integer held to the 32-bit range `int` has under JS, 0 when absent
  ## (the rule of `types.nim`'s private `wireInt`; never `getInt`).
  if node.isNil or node.kind != JInt: 0
  else: int(clamp(node.getBiggestInt, int64(low(int32)), int64(high(int32))))

proc str(node: JsonNode; name: string): string =
  let value = node{name}
  if value != nil and value.kind == JString: value.getStr() else: ""

proc flag(node: JsonNode; name: string): bool =
  let value = node{name}
  value != nil and value.kind == JBool and value.getBool()

proc conversationPath(client: HarborClient; id, rest: string): string =
  # An empty id names no conversation, and `.` or `..` would change the
  # route: percent-encoding leaves them as they are (`sessionSegment` refuses
  # them for a session's id the same way).
  if id.strip().len == 0 or id in [".", ".."]:
    raise newException(HarborError, "'" & id & "' names no Manager conversation")
  client.baseUrl & managerPath & "/conversations/" & pathSegment(id) & rest

proc jsonWrite(client: HarborClient; url: string; body: JsonNode): HttpRequest =
  newRequest(hmPost, url, $body,
    @[header("Accept", "application/json"),
      header("Content-Type", "application/json; charset=utf-8")] &
      client.auth.authHeaders())

proc jsonGet(client: HarborClient; url: string): HttpRequest =
  newRequest(hmGet, url, "",
    @[header("Accept", "application/json")] & client.auth.authHeaders())

# ---------------------------------------------------------------------------
# Reading the answers
# ---------------------------------------------------------------------------

proc turnFromJson(node: JsonNode; what: string): ManagerTurn =
  if node.kind != JObject or node{"seq"} == nil or node{"seq"}.kind != JInt:
    raise newException(HarborError, what & " is not a turn: " & $node)
  ManagerTurn(seq: node{"seq"}.wireNumber, author: node.str("author"),
    text: node.str("text"), at: node.str("at"),
    forkSessionId: node.str("forkSessionId"))

proc conversationFromJson(node: JsonNode; what: string): ManagerConversation =
  if node.kind != JObject or node.str("id").len == 0:
    raise newException(HarborError, what & " is not a conversation: " & $node)
  result = ManagerConversation(id: node.str("id"), title: node.str("title"),
    origin: node.str("origin"), state: node.str("state"),
    sessionId: node.str("sessionId"), currentSessionId: node.str("currentSessionId"),
    unread: node.flag("unread"), main: node.flag("main"),
    turnCount: node{"turnCount"}.wireNumber)
  let turns = node{"turns"}
  if turns != nil and turns.kind == JArray:
    for t in turns: result.turns.add t.turnFromJson(what & "'s turn")

proc conversationOf*(response: HttpResponse): ManagerConversation =
  ## The conversation a create or a read answers. Raises
  ## `HarborActionRefused` for a refusal and `HarborError` for a 2xx answer
  ## that is not a conversation, so a failed read never reads as an empty one.
  actionOutcomeOf(response, "Manager conversation").conversationFromJson(
    "Agent Harbor's conversation")

proc turnOf*(response: HttpResponse): ManagerTurn =
  ## The turn a sent turn answers (`201 Turn`).
  actionOutcomeOf(response, "Manager turn").turnFromJson("Agent Harbor's turn")

# ---------------------------------------------------------------------------
# Creating a conversation, sending a turn, reading a conversation
# ---------------------------------------------------------------------------

proc createConversationRequest*(client: HarborClient; message: string;
                                title = ""): HttpRequest =
  ## `POST /api/v1/manager/conversations`: the operator's request as the
  ## conversation's first turn. `origin` is left out (the operator's), as the
  ## WebUI creates it; the server then titles it by the message's first line
  ## unless `title` is given.
  if message.strip().len == 0:
    raise newException(HarborError, "a message to the Manager cannot be empty")
  var body = %*{"message": message}
  if title.len > 0: body["title"] = %title
  client.jsonWrite(client.baseUrl & managerPath & "/conversations", body)

proc createConversation*(client: HarborClient; message: string;
                         title = ""): ManagerConversation =
  conversationOf(client.transport.request(
    client.createConversationRequest(message, title)))

proc sendTurnRequest*(client: HarborClient; conversationId, text: string): HttpRequest =
  ## `POST /api/v1/manager/conversations/{id}/turns`: an operator turn. The
  ## Manager's answer arrives later, as a turn on the conversation's events.
  if text.strip().len == 0:
    raise newException(HarborError, "a turn to the Manager cannot be empty")
  client.jsonWrite(client.conversationPath(conversationId, "/turns"), %*{"text": text})

proc sendTurn*(client: HarborClient; conversationId, text: string): ManagerTurn =
  turnOf(client.transport.request(client.sendTurnRequest(conversationId, text)))

proc conversationRequest*(client: HarborClient; conversationId: string): HttpRequest =
  ## `GET /api/v1/manager/conversations/{id}`: the conversation with all its turns.
  client.jsonGet(client.conversationPath(conversationId, ""))

proc fetchConversation*(client: HarborClient; conversationId: string): ManagerConversation =
  conversationOf(client.transport.request(client.conversationRequest(conversationId)))

# ---------------------------------------------------------------------------
# The conversation's event stream
# ---------------------------------------------------------------------------

proc conversationEventsRequest*(client: HarborClient; conversationId: string;
                                after = ""): HttpRequest =
  ## `GET /api/v1/manager/conversations/{id}/events` (SSE): the fused stream,
  ## replayed from the start, or after the frame `after` names
  ## (`Last-Event-ID`), then followed live.
  var headers = @[header("Accept", "text/event-stream")] & client.auth.authHeaders()
  if after.len > 0: headers.add header("Last-Event-ID", after)
  newRequest(hmGet, client.conversationPath(conversationId, "/events"), "", headers)

proc conversationFrameOf*(frame: SseFrame): ConversationFrame =
  ## Reads one frame. A frame whose data is not the object its type promises,
  ## or whose type is unknown, is `cfkOther` with its text in `raw`.
  result = ConversationFrame(id: frame.id, event: frame.event, raw: frame.data,
    kind: cfkOther)
  var data: JsonNode
  try:
    data = parseJson(frame.data)
  except:
    return  # not JSON: kept as other
  if data.kind != JObject: return
  case frame.event
  of "turn":
    try:
      result.turn = data.turnFromJson("a turn frame")
      result.kind = cfkTurn
    except HarborError:
      discard
  of "lineage":
    result.kind = cfkLineage
    result.sessionId = data.str("sessionId")
    result.role = data.str("role")
    result.forTurn = data{"forTurn"}.wireNumber
    result.reused = data.flag("reused")
  of "session":
    result.kind = cfkSession
    result.sessionId = data.str("sessionId")
    result.sessionEvent = (if data{"event"} != nil: data{"event"} else: newJNull())
  else: discard

proc followConversationEvents*(client: HarborClient; conversationId: string;
                               onFrame: ConversationFrameCallback; after = "") =
  ## Follows the conversation's stream, handing each frame to `onFrame` until
  ## it returns false. With the client's frame-stream transport the stream is
  ## followed live; without one it is read whole with `transport`, which suits
  ## a server that closes it (a fake or a capture). A refusal raises
  ## `HarborActionRefused` when the stream is read whole; over a live
  ## frame-stream transport the transport's own `HarborError` (the native one
  ## names the status in its message).
  let request = client.conversationEventsRequest(conversationId, after)
  if client.frameStreamTransport != nil:
    client.frameStreamTransport(request, proc(frame: SseFrame): bool =
      onFrame(conversationFrameOf(frame)))
    return
  let response = client.transport.request(request)
  if response.status < 200 or response.status >= 300:
    discard actionOutcomeOf(response, "Manager conversation's events")
  for frame in parseSseFrames(response.body):
    if not onFrame(conversationFrameOf(frame)): return

# ---------------------------------------------------------------------------
# Whether the server runs a Manager
# ---------------------------------------------------------------------------

proc managerStatusRequest*(client: HarborClient): HttpRequest =
  ## `GET /api/v1/manager/status`.
  client.jsonGet(client.baseUrl & managerPath & "/status")

proc managerAvailabilityOf*(response: HttpResponse): ManagerAvailability =
  ## Whether the server runs a Manager, from its status answer. A server
  ## without the Manager's routes answers 404, 405 or 501, and one older than
  ## the conversations answers 200 without `evaluation`: `maNoManagerRoute`.
  ## (A wrong base URL also answers 404; the caller names the server it used.)
  ## Every other failure raises (`HarborActionRefused` for another status,
  ## `HarborError` for an answer that is not the status object), so it is
  ## never taken for "no Manager".
  if response.status in [404, 405, 501]:
    return ManagerAvailability(kind: maNoManagerRoute, httpStatus: response.status)
  let status = actionOutcomeOf(response, "Manager status")
  let evaluation = status{"evaluation"}
  if evaluation == nil and status.kind == JObject and status{"online"} != nil:
    # A server older than the Manager's conversations (before 2026-11-13)
    # answers the status without `evaluation`; it has no conversation routes.
    return ManagerAvailability(kind: maNoManagerRoute, httpStatus: response.status)
  if evaluation == nil or evaluation.kind != JObject or
      evaluation{"running"} == nil or evaluation{"running"}.kind != JBool:
    raise newException(HarborError,
      "Agent Harbor's Manager status does not say whether the Manager runs: " &
      response.body)
  if evaluation{"running"}.getBool():
    return ManagerAvailability(kind: maRunning)
  let reason = evaluation{"reason"}
  result = ManagerAvailability(kind: maNotRunning)
  if reason != nil and reason.kind == JObject:
    result.reasonCode = reason.str("code")
    result.agent = reason.str("agent")
    result.message = reason.str("message")
  if result.reasonCode.len == 0:
    # The server always names a reason when the Manager does not run; one
    # that names none still runs no Manager, and is said so plainly.
    result.reasonCode = "unspecified"
  if result.message.len == 0:
    result.message = "Agent Harbor runs no Manager (" & result.reasonCode & ")"

proc fetchManagerAvailability*(client: HarborClient): ManagerAvailability =
  managerAvailabilityOf(client.transport.request(client.managerStatusRequest()))
