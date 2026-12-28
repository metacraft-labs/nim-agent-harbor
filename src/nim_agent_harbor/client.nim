import std/json
import std/strutils
import std/uri
import nim_everywhere
import nim_agent_harbor/types
import nim_agent_harbor/credential_destination

type
  HarborStreamCallback* = proc(event: HarborEvent; cursor: string): bool {.closure.}
  HarborStreamTransport* = proc(request: HttpRequest; onEvent: HarborStreamCallback) {.closure.}
  HarborFrameCallback* = proc(frame: SseFrame): bool {.closure.}
    ## Receives each frame of an event stream; returning false stops it.
  HarborFrameStreamTransport* = proc(request: HttpRequest;
    onFrame: HarborFrameCallback) {.closure.}
    ## Opens an event stream and hands each frame to `onFrame` as it arrives,
    ## until `onFrame` returns false. Raises `HarborError` when the server
    ## refuses the request or the stream ends or stalls.
  HarborClient* = object
    baseUrl*: string
    auth*: HarborAuth
    transport*: HttpTransport
    streamTransport*: HarborStreamTransport
      ## Carries a session's event stream; nil reads it with `transport`.
    frameStreamTransport*: HarborFrameStreamTransport
      ## Carries the session lifecycle feed; nil reads it with `transport`,
      ## which suits a server that closes the stream (a fake or a capture)
      ## and never a live one, whose feed does not end.

proc authHeaders*(auth: HarborAuth): seq[HttpHeader] =
  case auth.kind
  of akNone: @[]
  of akApiKey: @[header("Authorization", "ApiKey " & auth.token)]
  of akBearer: @[header("Authorization", "Bearer " & auth.token)]

proc guardedTransport*(transport: HttpTransport): HttpTransport =
  ## `transport`, refusing a request whose body carries the operator's
  ## credential unless it goes over https, to a loopback address or over a
  ## unix socket (`credential_destination`). `newHarborClient` builds every
  ## client over it; a transport assigned to a client later is its own.
  if transport.isNil: return nil
  let inner = transport
  result = proc(req: HttpRequest): HttpResponse =
    checkCredentialDestination(req.url, req.body)
    result = inner(req)
    # Not followed, wherever it points: a transport that hands a 3xx back
    # for a credential-bearing request has its answer refused here.
    if carriesCredential(req.body): refuseCredentialRedirect(result.status)

proc newHarborClient*(baseUrl: string; transport: HttpTransport;
    auth = HarborAuth(kind: akNone)): HarborClient =
  HarborClient(baseUrl: baseUrl.strip(leading = false, trailing = true, chars = {'/'}),
    transport: guardedTransport(transport), auth: auth)

proc queryJoin(parts: seq[string]): string =
  if parts.len == 0: ""
  else: "?" & parts.join("&")

proc parseBodyOrRaise(body, what: string): JsonNode =
  ## The body as JSON, or `HarborError` naming `what`. On the JS backend
  ## `parseJson` throws the engine's own `SyntaxError`, which no Nim
  ## exception type catches, so the bare `except` is what keeps a body that
  ## is not JSON from escaping as a foreign exception there.
  try:
    result = parseJson(body)
  except JsonParsingError as error:
    raise newException(HarborError, what & " is not JSON: " & error.msg)
  except:
    raise newException(HarborError, what & " is not JSON")


proc addParam(parts: var seq[string]; name, value: string) =
  if value.len > 0:
    parts.add name & "=" & value

proc sessionSegment*(sessionId: string): string
  ## The session id as one encoded segment of a route's path (below).

proc eventsPath(sessionId: string; query: EventsQuery): string =
  var parts: seq[string] = @[]
  if query.types.len > 0:
    parts.add "type=" & query.types.join(",")
  parts.addParam("level", query.level)
  parts.addParam("since", query.since)
  parts.addParam("until", query.until)
  if query.page > 0:
    parts.add "page=" & $query.page
  if query.perPage > 0:
    parts.add "perPage=" & $query.perPage
  parts.addParam("sort", query.sort)
  "/api/v1/sessions/" & sessionSegment(sessionId) & "/events" & queryJoin(parts)

proc historyPath(sessionId: string; query: EventHistoryQuery): string =
  var parts: seq[string] = @[]
  if query.limit > 0:
    parts.add "limit=" & $query.limit
  if query.before > 0:
    parts.add "before=" & $query.before
  "/api/v1/sessions/" & sessionSegment(sessionId) & "/events/history" &
    queryJoin(parts)

type
  HarborTaskReport* = object
    ## Snapshot of a Harbor session's server-side state used by the
    ## codetracer ViewModel to refresh per-session entries after the
    ## workspace provisioning step lands or the agent's lifecycle
    ## transitions. ``raw`` is the complete parsed JSON body so callers can
    ## reach into provider-specific fields without forcing the
    ## structured surface to grow ahead of upstream. The session endpoint
    ## does not provide ``taskId``; ``sessionIds`` contains the requested ID.
    taskId*: string
    sessionIds*: seq[string]
    workspacePath*: string
    workingCopyMode*: string
    status*: string
    raw*: JsonNode

proc taskReportOf*(sessionId: string; response: HttpResponse): HarborTaskReport =
  ## The report an answer to `sessionReportRequest` for `sessionId` carries.
  ## A refusal or an unreadable body raises `HarborError`, so a failed
  ## refresh cannot replace the caller's last known state with empty values.
  result.sessionIds = @[sessionId]
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError,
      "Harbor session refresh failed (HTTP " & $response.status & "): " & response.body)
  let parsed = parseBodyOrRaise(response.body, "Harbor session report")
  result.raw = parsed
  result.workspacePath = parsed{"workspace", "mountPath"}.getStr("")
  # The server stores the requested working-copy mode as snapshotProvider,
  # and exposes that same value as working_copy_mode on /sessions/{id}/info.
  result.workingCopyMode = parsed{"workspace", "snapshotProvider"}.getStr("")
  result.status = parsed{"status"}.getStr("")

proc pathSegment*(value: string): string =
  ## `value` as ONE path segment: every byte outside the unreserved set is
  ## percent-encoded, `/`, `:` and `?` included, and a space is `%20`,
  ## never `+` (a server reads `+` in a path as a plus sign).
  encodeUrl(value, usePlus = false)

proc isDotSegment(part: string): bool =
  # `pathSegment` leaves `.` unencoded (it is unreserved), and a URL parser,
  # a browser's or Node's `fetch` among them, removes a `.` or `..` segment
  # before the request is sent (RFC 3986 §5.2.4,
  # https://url.spec.whatwg.org/#single-dot-path-segment). Encoding the dot
  # would not help: the parser treats `%2E` as a dot too. Any other part,
  # `%2e` spelt out included, is sent with its `%` encoded and stays a name.
  part == "." or part == ".."

proc filePathSegments*(path: string): string =
  ## A file path for a route that captures the rest of the URL as the path:
  ## each `/`-separated part encoded as `pathSegment` encodes it, with the
  ## separators kept, so `docs/a b.md` is `docs/a%20b.md`. A path that names
  ## no file inside the session raises `HarborError`: an empty path, a
  ## leading or trailing `/`, an empty part (`a//b`), and a `.` or `..`
  ## part, which a URL parser would resolve into another route.
  if path.len == 0:
    raise newException(HarborError, "Harbor file path is empty")
  var parts: seq[string] = @[]
  for part in path.split('/'):
    if part.len == 0 or isDotSegment(part):
      raise newException(HarborError,
        "Harbor file path names no file in the session: " & path)
    parts.add pathSegment(part)
  parts.join("/")

proc sessionSegment*(sessionId: string): string =
  ## The session id as one segment of a session route's URL, percent-encoded,
  ## so that a `/`, a space or a `?` in it can neither name another route nor
  ## start a query. An empty id, `.` or `..` raises `HarborError`, because
  ## none of them names a session's route.
  if sessionId.len == 0 or isDotSegment(sessionId):
    raise newException(HarborError,
      "Harbor session id names no session: '" & sessionId & "'")
  pathSegment(sessionId)

proc sessionReadUrl(client: HarborClient; sessionId, rest: string;
    snapshotId = ""): string =
  var query: seq[string] = @[]
  if snapshotId.len > 0:
    query.add "snapshotId=" & pathSegment(snapshotId)
  client.baseUrl & "/api/v1/sessions/" & sessionSegment(sessionId) & rest &
    queryJoin(query)

proc jsonRead(client: HarborClient; url: string): HttpRequest

proc sessionReportRequest*(client: HarborClient; sessionId: string): HttpRequest =
  ## The request `fetchTaskReport` sends, for a caller that carries it with a
  ## transport of its own (a JavaScript host's `fetch`); read the answer
  ## with `taskReportOf`. The id is one encoded segment of the URL, so an
  ## empty id, `.` or `..` raises `HarborError` instead of naming another
  ## route.
  client.jsonRead(client.sessionReadUrl(sessionId, ""))

proc fetchTaskReport*(client: HarborClient; sessionId: string): HarborTaskReport =
  ## Pull the canonical session snapshot, preserving its JSON in ``raw``.
  ## A session snapshot does not enumerate sibling sessions or identify its
  ## orchestration task. Non-2xx responses raise ``HarborError`` so a failed
  ## refresh cannot replace the caller's last known state with empty values.
  taskReportOf(sessionId,
    client.transport.request(client.sessionReportRequest(sessionId)))

# A session's changes: what it changed in its workspace and on its branch.
# The four reads below follow agent-harbor's REST API
# (https://github.com/agent-harbor/agent-harbor/blob/agents/specs/REST-Service/API.md):
# `GET /api/v1/sessions/{id}/changes`, `/diff`, `/diff/{path}` and
# `/files/content/{path}`. Each is a request builder, for a caller that
# carries it with a transport of its own, a reader of the answer and a
# `fetch…` that does both with the client's transport. The three JSON
# readers return the server's JSON as it came: typing it is the caller's
# choice. The contract is in `spec/session-changes.md`.

proc refuseOutside2xx(response: HttpResponse; what: string) =
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, what & " failed (HTTP " &
      $response.status & "): " & response.body)

proc jsonRead(client: HarborClient; url: string): HttpRequest =
  newRequest(hmGet, url, "",
    @[header("Accept", "application/json")] & client.auth.authHeaders())

proc jsonObjectOf(response: HttpResponse; what: string): JsonNode =
  ## The JSON object an answer carries. A status outside 2xx raises
  ## `HarborError` with the status and the body; so does a body that is not
  ## a JSON object, so a failed read never reads as an empty one.
  response.refuseOutside2xx(what)
  result = parseBodyOrRaise(response.body, what)
  if result.kind != JObject:
    raise newException(HarborError, what & " is not a JSON object: " &
      response.body)

proc sessionChangesRequest*(client: HarborClient; sessionId: string): HttpRequest =
  ## `GET /api/v1/sessions/{id}/changes`: the changes on the session's
  ## branch, grouped by milestone and by commit. Read the answer with
  ## `sessionChangesJsonOf`.
  client.jsonRead(client.sessionReadUrl(sessionId, "/changes"))

proc sessionChangesJsonOf*(response: HttpResponse): JsonNode =
  ## The branch changes an answer to `sessionChangesRequest` carries.
  response.jsonObjectOf("Harbor session changes read")

proc fetchSessionChanges*(client: HarborClient; sessionId: string): JsonNode =
  ## `sessionChangesRequest` sent with the client's transport, read by
  ## `sessionChangesJsonOf`.
  sessionChangesJsonOf(client.transport.request(
    client.sessionChangesRequest(sessionId)))

proc sessionDiffRequest*(client: HarborClient; sessionId: string): HttpRequest =
  ## `GET /api/v1/sessions/{id}/diff`: the session's whole diff, from its
  ## starting snapshot to its end (or its current head while it runs).
  ## Read the answer with `sessionDiffJsonOf`.
  client.jsonRead(client.sessionReadUrl(sessionId, "/diff"))

proc sessionDiffJsonOf*(response: HttpResponse): JsonNode =
  ## The diff an answer to `sessionDiffRequest` carries.
  response.jsonObjectOf("Harbor session diff read")

proc fetchSessionDiff*(client: HarborClient; sessionId: string): JsonNode =
  ## `sessionDiffRequest` sent with the client's transport, read by
  ## `sessionDiffJsonOf`.
  sessionDiffJsonOf(client.transport.request(client.sessionDiffRequest(sessionId)))

proc sessionFileDiffRequest*(client: HarborClient; sessionId, path: string;
    snapshotId = ""): HttpRequest =
  ## `GET /api/v1/sessions/{id}/diff/{path}`: one file's diff, at
  ## `snapshotId` when it is given. Read the answer with
  ## `sessionFileDiffJsonOf`.
  client.jsonRead(client.sessionReadUrl(sessionId,
    "/diff/" & filePathSegments(path), snapshotId))

proc sessionFileDiffJsonOf*(response: HttpResponse): JsonNode =
  ## The file diff an answer to `sessionFileDiffRequest` carries.
  response.jsonObjectOf("Harbor session file diff read")

proc fetchSessionFileDiff*(client: HarborClient; sessionId, path: string;
    snapshotId = ""): JsonNode =
  ## `sessionFileDiffRequest` sent with the client's transport, read by
  ## `sessionFileDiffJsonOf`.
  sessionFileDiffJsonOf(client.transport.request(
    client.sessionFileDiffRequest(sessionId, path, snapshotId)))

proc sessionFileContentRequest*(client: HarborClient; sessionId, path: string;
    snapshotId = ""): HttpRequest =
  ## `GET /api/v1/sessions/{id}/files/content/{path}`: one file's bytes, at
  ## `snapshotId` when it is given. The server answers raw bytes, not JSON.
  ## Read the answer with `sessionFileContentOf`.
  newRequest(hmGet, client.sessionReadUrl(sessionId,
      "/files/content/" & filePathSegments(path), snapshotId), "",
    @[header("Accept", "application/octet-stream, */*")] &
      client.auth.authHeaders())

proc sessionFileContentOf*(response: HttpResponse): string =
  ## The file's bytes, exactly as the transport handed them over: a
  ## transport that decodes the body as text alters a binary file, so a
  ## caller that reads binary files carries the request with one that hands
  ## the body over undecoded. A status outside 2xx raises `HarborError`
  ## with the status and the body. The answer's headers (`Content-Type`,
  ## `x-ah-snapshot-id`, …) stay on `response` for a caller that needs them.
  response.refuseOutside2xx("Harbor session file content read")
  response.body

proc fetchSessionFileContent*(client: HarborClient; sessionId, path: string;
    snapshotId = ""): string =
  ## `sessionFileContentRequest` sent with the client's transport, read by
  ## `sessionFileContentOf`.
  sessionFileContentOf(client.transport.request(
    client.sessionFileContentRequest(sessionId, path, snapshotId)))

proc createTask*(client: HarborClient; req: CreateTaskRequest): CreateTaskResponse =
  let response = client.transport.request(newRequest(
    hmPost,
    client.baseUrl & "/api/v1/tasks",
    $taskToJson(req),
    @[header("Content-Type", "application/json; charset=utf-8")] & client.auth.authHeaders()))
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, response.body)
  taskResponseFromJson(parseJson(response.body))

proc createSession*(client: HarborClient; req: CreateSessionRequest): CreateSessionResponse =
  ## Create a standalone session with its first user prompt, not an orchestration task.
  if req.prompt.strip().len == 0:
    raise newException(HarborError, "Harbor session creation requires an initial prompt")
  let response = client.transport.request(newRequest(
    hmPost, client.baseUrl & "/api/v1/sessions", $sessionToJson(req),
    @[header("Content-Type", "application/json; charset=utf-8")] & client.auth.authHeaders()))
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, response.body)
  sessionResponseFromJson(parseJson(response.body))

proc sendPrompt*(client: HarborClient; sessionId: string;
    prompt: seq[HarborContentBlock]): PromptAcceptedResponse =
  var text: seq[string] = @[]
  for item in prompt:
    if item.kind != hcbText:
      raise newException(HarborError, "Harbor REST prompts currently accept text only")
    text.add item.text
  let response = client.transport.request(newRequest(
    hmPost,
    client.baseUrl & "/api/v1/sessions/" & sessionSegment(sessionId) & "/prompt",
    $(%*{"prompt": text.join("\n")}),
    @[header("Content-Type", "application/json; charset=utf-8")] & client.auth.authHeaders()))
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, response.body)
  promptAcceptedFromJson(parseJson(response.body))

proc parseSseEvents*(sseText: string): seq[HarborEvent]

proc readSessionEvents*(client: HarborClient; sessionId: string;
    query = EventsQuery()): seq[HarborEvent] =
  let response = client.transport.request(newRequest(
    hmGet,
    client.baseUrl & eventsPath(sessionId, query),
    "",
    @[header("Accept", "text/event-stream, application/json")] & client.auth.authHeaders()))
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, response.body)
  if response.body.strip().startsWith("{") or response.body.strip().startsWith("["):
    let node = parseJson(response.body)
    if node.kind == JArray:
      for item in node.items:
        result.add eventFromJson(item)
    else:
      let events = node{"events"}
      if events.isNil or events.kind != JArray:
        raise newException(HarborError,
          "Harbor session events: the answer holds no list of events")
      for item in events.items:
        result.add eventFromJson(item)
  else:
    result = parseSseEvents(response.body)

proc subscribeSessionEvents*(client: HarborClient; sessionId: string;
    onEvent: proc(event: HarborEvent) {.closure.};
    query = EventsQuery()) =
  for event in client.readSessionEvents(sessionId, query):
    onEvent(event)

proc readEventHistory*(client: HarborClient; sessionId: string;
    query = EventHistoryQuery()): EventHistoryResponse =
  let response = client.transport.request(newRequest(
    hmGet,
    client.baseUrl & historyPath(sessionId, query),
    "",
    @[header("Accept", "application/json")] & client.auth.authHeaders()))
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, response.body)
  eventHistoryFromJson(parseJson(response.body))

proc eventHistoryRequest*(client: HarborClient; sessionId: string;
    limit = 0; before = 0'i64): HttpRequest =
  ## The request `readEventHistoryJson` sends, for a caller that carries it
  ## with a transport of its own; read the answer with `eventHistoryJsonOf`.
  newRequest(hmGet, client.baseUrl & historyPath(sessionId,
      EventHistoryQuery(limit: limit, before: before)), "",
    @[header("Accept", "application/json")] & client.auth.authHeaders())

proc eventHistoryJsonOf*(response: HttpResponse): JsonNode =
  ## The events page an answer to `eventHistoryRequest` carries, as the
  ## server's JSON. A refusal says its HTTP status (`(HTTP 404)` for a
  ## session the server does not know); a refusal or a body that is not an
  ## events page raises `HarborError`.
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, "Harbor session event history failed (HTTP " &
      $response.status & "): " & response.body)
  result = parseBodyOrRaise(response.body, "Harbor session event history")
  if result.kind != JObject or result{"events"}.isNil or
      result{"events"}.kind != JArray:
    raise newException(HarborError,
      "Harbor session event history is not an events page: " & response.body)

proc readEventHistoryJson*(client: HarborClient; sessionId: string;
    limit = 0; before = 0'i64): JsonNode =
  ## `GET /api/v1/sessions/{id}/events/history` as the server's JSON: the
  ## newest `limit` events (the server's default when 0, at most 200), newest
  ## first, older than `before` (a timestamp in ms) when it is not 0, with
  ## `total_count`, `has_more` and `oldest_timestamp`. For a reader that folds
  ## the events as sent, with every field the typed `readEventHistory` drops.
  ##
  ## The history counts every event of the session, the first included. The
  ## history is in time order, the stream (`followSessionEvents`) in the order
  ## the server stored the events. The two can differ, so match their events
  ## by content, not by position; nor may a reader compute with the stream's
  ## ids: see there.
  eventHistoryJsonOf(client.transport.request(
    client.eventHistoryRequest(sessionId, limit, before)))

proc parseSseEvents*(sseText: string): seq[HarborEvent] =
  var events: seq[HarborEvent] = @[]
  var dataLines: seq[string] = @[]
  proc flush() =
    if dataLines.len == 0:
      return
    let data = dataLines.join("\n")
    events.add eventFromJson(parseJson(data))
    dataLines = @[]
  for line in sseText.splitLines:
    if line.len == 0:
      flush()
    elif line.startsWith("data:"):
      dataLines.add line[5 .. ^1].strip()
  flush()
  events

proc streamSessionEvents*(client: HarborClient; sessionId: string;
    onEvent: HarborStreamCallback; after = "") =
  ## Follow the durable event stream, stopping when the consumer returns false.
  ## A cursor belongs to one session and is supplied again on the next turn.
  if client.streamTransport == nil:
    for event in client.readSessionEvents(sessionId):
      if not onEvent(event, ""): break
    return
  var headers = @[header("Accept", "text/event-stream")] & client.auth.authHeaders()
  if after.len > 0: headers.add header("Last-Event-ID", after)
  client.streamTransport(newRequest(hmGet,
    client.baseUrl & "/api/v1/sessions/" & sessionSegment(sessionId) & "/events", "",
    headers), onEvent)

type
  SseReader* = object
    ## Incremental reader of a `text/event-stream` body, fed one line at a
    ## time. It implements the parts of the format the Harbor streams use
    ## (https://html.spec.whatwg.org/multipage/server-sent-events.html#event-stream-interpretation):
    ## `event`, `data` (repeated lines joined by a newline), `id`, comments,
    ## one optional space after the colon, and dispatch at a blank line when
    ## the block carried data. `retry` and unknown fields are ignored. Unlike
    ## a browser, it reports each block's own `id` rather than carrying the
    ## last one forward, because a Harbor cursor names the frame it came with.
    event: string
    data: string
    id: string
    hasData: bool

proc initSseReader*(): SseReader = SseReader()

proc feedLine*(reader: var SseReader; line: string; frame: var SseFrame): bool =
  ## Feeds one line, without its terminator (a trailing CR is dropped).
  ## Returns true, with `frame` set, when the line completes an event.
  let line = if line.endsWith('\r'): line[0 ..< ^1] else: line
  if line.len == 0:
    if reader.hasData:
      frame = SseFrame(event: (if reader.event.len > 0: reader.event else: "message"),
        data: reader.data, id: reader.id)
      result = true
    reader = SseReader()
    return
  if line[0] == ':':
    return false
  let colon = line.find(':')
  var field = line
  var value = ""
  if colon >= 0:
    field = line[0 ..< colon]
    value = line[colon + 1 .. ^1]
    if value.startsWith(' '): value = value[1 .. ^1]
  case field
  of "event":
    reader.event = value
  of "data":
    if reader.hasData: reader.data.add '\n'
    reader.data.add value
    reader.hasData = true
  of "id":
    # The format ignores an id that contains NUL.
    if '\0' notin value: reader.id = value
  else:
    discard

proc feedChunk*(reader: var SseReader; pending: var string; chunk: string;
                onFrame: proc(frame: SseFrame): bool): bool =
  ## Feeds one chunk of a streamed body. `pending` is the caller's buffer
  ## for the line a chunk ends in the middle of: it starts empty and is
  ## passed back with every chunk of the stream. Each complete line is fed
  ## to `reader` in order, and every event it completes goes to `onFrame`.
  ## When `onFrame` returns false no later line is fed and the result is
  ## false (the caller stops the stream); otherwise it is true.
  ##
  ## The cost is linear in the chunk and the carried tail. Lines are found by
  ## index, and the consumed prefix is cut from `pending` once, at the end.
  ## Cutting it after every line, as both stream readers used to, re-copied
  ## the rest of the buffer per line. A session's history arrives as one
  ## chunk of thousands of lines, so a window's main process spent minutes
  ## on it.
  pending.add chunk
  result = true
  var start = 0
  var frame: SseFrame
  while true:
    let eol = pending.find('\n', start)
    if eol < 0: break
    let line = pending[start ..< eol]  # copies this line only
    start = eol + 1
    if reader.feedLine(line, frame):
      if not onFrame(frame):
        result = false
        break
      frame = SseFrame()
  if start > 0:
    pending = pending[start .. ^1]

proc parseSseFrames*(text: string): seq[SseFrame] =
  ## The events of a whole event-stream body. A last block that is not ended
  ## by a blank line is incomplete and yields nothing, as the format says.
  var reader = initSseReader()
  var frame: SseFrame
  for line in text.splitLines:
    if reader.feedLine(line, frame):
      result.add frame

proc addEncoded(parts: var seq[string]; name, value: string) =
  if value.len > 0:
    parts.add name & "=" & encodeUrl(value, usePlus = false)

proc sessionsPath(query: SessionListQuery): string =
  var parts: seq[string] = @[]
  parts.addEncoded("status", query.status)
  if query.page > 0: parts.add "page=" & $query.page
  if query.perPage > 0: parts.add "perPage=" & $query.perPage
  "/api/v1/sessions" & queryJoin(parts)

proc listSessionsRequest*(client: HarborClient;
    query = SessionListQuery()): HttpRequest =
  ## The request `listSessions` sends, for a caller that carries it with a
  ## transport of its own (a JavaScript host's `fetch`); read the answer
  ## with `sessionListPageOf`.
  newRequest(hmGet, client.baseUrl & sessionsPath(query), "",
    @[header("Accept", "application/json")] & client.auth.authHeaders())

proc sessionListPageOf*(response: HttpResponse): SessionListPage =
  ## The page an answer to `listSessionsRequest` carries. A refusal or an
  ## unreadable body raises `HarborError`, so a failed refresh never reads
  ## as an empty fleet.
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, "Harbor session list failed (HTTP " &
      $response.status & "): " & response.body)
  sessionListPageFromJson(parseBodyOrRaise(response.body, "Harbor session list"))

proc listSessions*(client: HarborClient;
    query = SessionListQuery()): SessionListPage =
  ## One page of `GET /api/v1/sessions`: the sessions the caller may list.
  ## A refusal or an unreadable body raises `HarborError`, so a failed
  ## refresh never reads as an empty fleet.
  sessionListPageOf(client.transport.request(client.listSessionsRequest(query)))

proc nextSessionsRequest*(client: HarborClient; page: SessionListPage;
    query = SessionListQuery()): HttpRequest =
  ## The request for the page after `page`, which `query` asked for: the path
  ## the server gave, on this client's own server, or `query` with the page
  ## number it gave. Raises `HarborError` when `page` names no usable one.
  if page.nextPath.len > 0:
    return newRequest(hmGet, client.baseUrl & page.nextPath, "",
      @[header("Accept", "application/json")] & client.auth.authHeaders())
  if page.nextPage <= 0:
    raise newException(HarborError,
      if page.nextPageError.len > 0: page.nextPageError
      else: "Harbor session list names no next page")
  var next = query
  next.page = page.nextPage
  client.listSessionsRequest(next)

proc listAllSessions*(client: HarborClient; query = SessionListQuery();
    perPage = 200): seq[JsonNode] =
  ## Every session of `GET /api/v1/sessions`, following `nextPage` from page
  ## 1 (`perPage` rows a page; the server's maximum is 200).
  ##
  ## A first page that cannot be read raises `HarborError`. A later one, a
  ## `nextPage` that cannot be used or was followed before, and an empty page
  ## that names a next one raise `HarborListingError`, whose `items` are the
  ## sessions read until then: a listing is never cut short in silence, and
  ## never asked for in a loop.
  var paged = query
  paged.perPage = perPage
  paged.page = 1
  var page = client.listSessions(paged)
  var followed: seq[string] = @[]
  while true:
    result.add page.items
    if not page.hasNextPage and page.nextPageError.len == 0: return
    try:
      let request = client.nextSessionsRequest(page, paged)
      if page.items.len == 0:
        raise newException(HarborError,
          "an empty Harbor session list page names a next page")
      if request.url in followed or
          (page.nextPath.len == 0 and page.nextPage <= paged.page):
        raise newException(HarborError,
          "the Harbor session list names a page it already sent")
      followed.add request.url
      if page.nextPage > 0: paged.page = page.nextPage
      page = sessionListPageOf(client.transport.request(request))
    except CatchableError as error:
      let stopped = newException(HarborListingError, error.msg, error)
      stopped.items = result
      raise stopped

proc lifecyclePath(after: string): string =
  var parts: seq[string] = @[]
  parts.addEncoded("after", after)
  "/api/v1/session-lifecycle/events" & queryJoin(parts)

proc lifecycleRequest*(client: HarborClient; after = ""): HttpRequest =
  ## The request `followSessionLifecycle` opens, for a caller that follows
  ## the feed with a transport of its own (a JavaScript host's streaming
  ## `fetch`) and reads its frames with an `SseReader`.
  newRequest(hmGet, client.baseUrl & lifecyclePath(after), "",
    @[header("Accept", "text/event-stream")] & client.auth.authHeaders())

proc followSessionLifecycle*(client: HarborClient; onFrame: HarborFrameCallback;
    after = "") =
  ## Follows `GET /api/v1/session-lifecycle/events`, handing each frame to
  ## `onFrame` until it returns false. Frames are `lifecycle` (with an
  ## `<epoch>-<seq>` cursor in `id`), `resync` (rebuild from `listSessions`;
  ## sent first when `after` cannot be replayed) and `caught_up` (the replay
  ## after a valid `after` is over). `after` is the last cursor the caller
  ## applied, "" for none; it is sent as `?after=`, which the server prefers
  ## over `Last-Event-ID`.
  let request = client.lifecycleRequest(after)
  if client.frameStreamTransport != nil:
    client.frameStreamTransport(request, onFrame)
    return
  let response = client.transport.request(request)
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, "Harbor session lifecycle feed failed (HTTP " &
      $response.status & "): " & response.body)
  for frame in parseSseFrames(response.body):
    if not onFrame(frame): return

proc sessionEventsRequest*(client: HarborClient; sessionId: string;
    after = ""): HttpRequest =
  ## The request `followSessionEvents` opens, for a caller that follows the
  ## stream with a transport of its own (a JavaScript host's streaming
  ## `fetch`) and reads its frames with an `SseReader`.
  var headers = @[header("Accept", "text/event-stream")] & client.auth.authHeaders()
  if after.len > 0: headers.add header("Last-Event-ID", after)
  newRequest(hmGet,
    client.baseUrl & "/api/v1/sessions/" & sessionSegment(sessionId) & "/events", "", headers)

proc followSessionEvents*(client: HarborClient; sessionId: string;
    onFrame: HarborFrameCallback; after = "") =
  ## Follows `GET /api/v1/sessions/{id}/events`, handing each frame (event
  ## `session`, the event's JSON in `data`) to `onFrame` until it returns
  ## false. Opened with no `after`, the server replays the whole session and
  ## then follows it live; with `after`, the last id the caller applied, sent
  ## as `Last-Event-ID`, it sends the events after it.
  ##
  ## An event's frame carries its id, ascending by one. A frame without an id
  ## is no place to resume from, and there are two kinds. `prevented_halts`
  ## is a running total that the session's history does not hold: `ah` 0.6.28
  ## sends it after the last event of an ended session (measured 2026-12-24
  ## on a private server), so a reader that counts frames against the
  ## history's `total_count` must leave it out. And an earlier server could
  ## send a connection's first event without its id, the event `after` once
  ## more on a resume. Unlike `streamSessionEvents`, the frames are not
  ## parsed into typed events.
  let request = client.sessionEventsRequest(sessionId, after)
  if client.frameStreamTransport != nil:
    client.frameStreamTransport(request, onFrame)
    return
  let response = client.transport.request(request)
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, "Harbor session event stream failed (HTTP " &
      $response.status & "): " & response.body)
  for frame in parseSseFrames(response.body):
    if not onFrame(frame): return

# ---------------------------------------------------------------------------
# The inbox and its cursors
# ---------------------------------------------------------------------------
#
# Every request shape the inbox calls send is in this section, so a change of
# the wire is made here alone: the paths, the query parameters, the body of a
# cursor move. The answers are returned as JSON for the caller to read (as
# `listSessions` returns its items), so the items' and the cursor's shapes are
# read in one place too, by the caller.

type
  InboxQuery* = object
    ## The scope of an inbox read or stream, as on `GET /api/v1/sessions`.
    cursor*: string
      ## `?cursor=<name>`: the read also carries that cursor's position and
      ## the targets of its next presses (`ahead`). "" for none.
    orgId*, projectId*: string

  InboxCursorDirection* = enum
    icNext = "next"
    icPrev = "prev"

  InboxCursorMove* = object
    ## One press of Next or Prev, sent to the server after the front-end has
    ## already switched to `landedOn`.
    direction*: InboxCursorDirection
    expectedVersion*: int64
      ## The `cursorVersion` the caller's `ahead` was based on;
      ## `NoCursorVersion` when it holds none.
    landedOn*: string
      ## The item id the caller switched to; "" when it switched to none
      ## and waits for the answer.

const
  DefaultInboxCursor* = "default"
    ## The caller's one walk through the inbox, shared by all of its devices
    ## and front-ends.
  NoCursorVersion* = -1'i64

proc cursorMove*(direction: InboxCursorDirection;
    expectedVersion = NoCursorVersion; landedOn = ""): InboxCursorMove =
  InboxCursorMove(direction: direction, expectedVersion: expectedVersion,
    landedOn: landedOn)

proc validCursorName*(name: string): bool =
  ## A cursor name the server accepts: `[a-z0-9-]{1,64}`.
  if name.len < 1 or name.len > 64: return false
  for c in name:
    if c notin {'a'..'z', '0'..'9', '-'}: return false
  true

proc inboxQueryParts(query: InboxQuery): seq[string] =
  result.addEncoded("cursor", query.cursor)
  result.addEncoded("org_id", query.orgId)
  result.addEncoded("project_id", query.projectId)

proc inboxPath*(query = InboxQuery()): string =
  "/api/v1/inbox" & queryJoin(inboxQueryParts(query))

proc inboxEventsPath*(query = InboxQuery()): string =
  var scoped = query
  scoped.cursor = ""   # the stream names the caller's cursors itself
  "/api/v1/inbox/events" & queryJoin(inboxQueryParts(scoped))

proc cursorMovePath*(name: string; direction: InboxCursorDirection;
    query = InboxQuery()): string =
  var scoped = query
  scoped.cursor = ""
  "/api/v1/inbox/cursors/" & name & "/" & $direction &
    queryJoin(inboxQueryParts(scoped))

proc cursorMoveBody*(move: InboxCursorMove): string =
  ## `{"expectedVersion", "landedOn"}`, each only when the caller has one.
  var body = newJObject()
  if move.expectedVersion >= 0: body["expectedVersion"] = %move.expectedVersion
  if move.landedOn.len > 0: body["landedOn"] = %move.landedOn
  $body

proc checkCursorName(name: string) =
  if not validCursorName(name):
    raise newException(HarborError, "Harbor inbox cursor name is invalid: '" &
      name & "' (expected [a-z0-9-]{1,64})")

proc inboxRequest*(client: HarborClient; query = InboxQuery()): HttpRequest =
  ## The request `getInbox` sends, for a caller that carries it with a
  ## transport of its own (a JavaScript host's `fetch`); read the answer with
  ## `inboxOf`. Raises `HarborError` for a cursor name the API refuses.
  if query.cursor.len > 0: checkCursorName(query.cursor)
  newRequest(hmGet, client.baseUrl & inboxPath(query), "",
    @[header("Accept", "application/json")] & client.auth.authHeaders())

proc inboxOf*(response: HttpResponse): JsonNode =
  ## The inbox an answer to `inboxRequest` carries. A refusal or a body that
  ## is not an object with an `items` list raises `HarborError`, so a failed
  ## read never reads as an empty inbox.
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, "Harbor inbox read failed (HTTP " &
      $response.status & "): " & response.body)
  result = parseBodyOrRaise(response.body, "Harbor inbox")
  if result.kind != JObject or result{"items"}.isNil or
      result["items"].kind != JArray:
    raise newException(HarborError, "Harbor inbox has no items list: " &
      response.body)

proc getInbox*(client: HarborClient; query = InboxQuery()): JsonNode =
  ## `GET /api/v1/inbox`: every item waiting for the operator, in the
  ## server's order, and with `query.cursor` that cursor's position and
  ## `ahead`. A refusal or a body that is not an object with an `items` list
  ## raises `HarborError`, so a failed read never reads as an empty inbox.
  inboxOf(client.transport.request(client.inboxRequest(query)))

proc moveInboxCursorRequest*(client: HarborClient; name: string;
    move: InboxCursorMove; query = InboxQuery()): HttpRequest =
  ## The request `moveInboxCursor` sends, for a caller that carries it with a
  ## transport of its own; read the answer with `cursorAnswerOf`. Raises
  ## `HarborError` for a cursor name the API refuses.
  checkCursorName(name)
  newRequest(hmPost, client.baseUrl & cursorMovePath(name, move.direction, query),
    cursorMoveBody(move),
    @[header("Accept", "application/json"),
      header("Content-Type", "application/json; charset=utf-8")] &
      client.auth.authHeaders())

proc cursorAnswerOf*(response: HttpResponse;
                     direction: InboxCursorDirection): JsonNode =
  ## The answer to a `moveInboxCursorRequest` in `direction` (`item`, the
  ## item landed on or null; `visitedDepth`; `cursorVersion`; `ahead`). A
  ## refusal, a 404 from a server without cursors among them, or an answer
  ## without `item` raises `HarborError`: a failed move never reads as
  ## "nothing to move to".
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, "Harbor inbox cursor " & $direction &
      " failed (HTTP " & $response.status & "): " & response.body)
  result = parseBodyOrRaise(response.body, "Harbor inbox cursor answer")
  if result.kind != JObject or not result.hasKey("item"):
    raise newException(HarborError, "Harbor inbox cursor answer has no item: " &
      response.body)

proc moveInboxCursor*(client: HarborClient; name: string;
    move: InboxCursorMove; query = InboxQuery()): JsonNode =
  ## `POST /api/v1/inbox/cursors/{name}/next` or `…/prev`. Returns the answer
  ## (`item`, the item landed on or null; `visitedDepth`; `cursorVersion`;
  ## `ahead`). A refusal, a 404 from a server without cursors among them, or
  ## an answer without `item` raises `HarborError`: a failed move never
  ## reads as "nothing to move to".
  cursorAnswerOf(client.transport.request(
    client.moveInboxCursorRequest(name, move, query)), move.direction)

proc inboxEventsRequest*(client: HarborClient; query = InboxQuery();
                         lastEventId = ""): HttpRequest =
  ## The request `followInbox` sends (`GET /api/v1/inbox/events`, with
  ## `Last-Event-ID` on a reconnection), for a caller that reads the stream
  ## with a transport of its own; read its body line by line with
  ## `SseReader`.
  var headers = @[header("Accept", "text/event-stream")]
  if lastEventId.len > 0: headers.add header("Last-Event-ID", lastEventId)
  newRequest(hmGet, client.baseUrl & inboxEventsPath(query), "",
    headers & client.auth.authHeaders())

proc followInbox*(client: HarborClient; onFrame: HarborFrameCallback;
    query = InboxQuery(); lastEventId = "") =
  ## Follows `GET /api/v1/inbox/events`, handing each frame to `onFrame`
  ## until it returns false. The stream notifies and carries no items:
  ## `resync` (read the inbox again; always the first frame) and `changed`
  ## (what changed, and with the `cursor` reason the caller's cursors' moves).
  ## `id` is `<epoch>:<seq>`. `lastEventId`, sent as `Last-Event-ID`, only
  ## tells the server this is a reconnection: the stream keeps no history,
  ## so it starts over with a `resync` either way.
  let request = client.inboxEventsRequest(query, lastEventId)
  if client.frameStreamTransport != nil:
    client.frameStreamTransport(request, onFrame)
    return
  let response = client.transport.request(request)
  if response.status < 200 or response.status >= 300:
    raise newException(HarborError, "Harbor inbox stream failed (HTTP " &
      $response.status & "): " & response.body)
  for frame in parseSseFrames(response.body):
    if not onFrame(frame): return
