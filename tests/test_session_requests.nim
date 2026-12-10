## The session calls a front-end needs to follow one session's activity,
## for a caller that carries the requests with a transport of its own (a
## JavaScript host's `fetch`): `GET /api/v1/sessions/{id}` (the session's
## report), `GET /api/v1/sessions/{id}/events/history` (its history, a page
## at a time) and `GET /api/v1/sessions/{id}/events` (its event stream).
##
## The HTTP peer is a recording closure, as in `test_inbox.nim`: these cases
## pin that each built request is the one the client sends (method, URL,
## headers, body) and that each reader reads what the client reads and
## refuses what it refuses, on the native and the JS backend. The bodies are
## shaped like a running server's answers, with invented values.
import std/[json, strutils]
import unittest
import nim_everywhere
import nim_agent_harbor

const
  base = "http://127.0.0.1:18082"
  sessionId = "5e551011-0000-4000-8000-00000000c0de"
  reportBody = """{"id":"5e551011-0000-4000-8000-00000000c0de","status":"completed",
    "workspace":{"mountPath":"/work/example","snapshotProvider":"git"}}"""
  historyBody = """{"events":[{"type":"status","status":"completed","timestamp":1793826002000},
    {"type":"thought","thought":"reading","timestamp":1793826001000}],
    "has_more":true,"total_count":5,"oldest_timestamp":1793826001000}"""
  streamBody = "event: session\ndata: {\"type\":\"status\",\"status\":\"running\"}\n\n"

type Recorder = ref object
  requests: seq[HttpRequest]

proc answering(recorder: Recorder;
    answer: proc(req: HttpRequest): HttpResponse): HttpTransport =
  result = proc(req: HttpRequest): HttpResponse =
    recorder.requests.add req
    answer(req)

proc ok(body: string): HttpResponse = HttpResponse(status: 200, body: body)

proc sameRequest(built, sent: HttpRequest): bool =
  built.httpMethod == sent.httpMethod and built.url == sent.url and
    built.body == sent.body and built.headers == sent.headers

suite "a session's requests, for a caller with its own transport":
  test "each request is the one the client sends":
    let recorder = Recorder()
    let client = newHarborClient(base, recorder.answering(proc(req: HttpRequest): HttpResponse =
      if req.url.contains("/events/history"): ok(historyBody)
      elif req.url.endsWith("/events"): ok(streamBody)
      else: ok(reportBody)), apiKeyAuth("k"))
    discard client.fetchTaskReport(sessionId)
    discard client.readEventHistoryJson(sessionId, limit = 200, before = 1793826001001'i64)
    discard client.readEventHistoryJson(sessionId, limit = 1)
    client.followSessionEvents(sessionId, proc(frame: SseFrame): bool = false)
    client.followSessionEvents(sessionId, proc(frame: SseFrame): bool = false,
                               after = "7")
    check recorder.requests.len == 5
    check sameRequest(client.sessionReportRequest(sessionId), recorder.requests[0])
    check sameRequest(client.eventHistoryRequest(sessionId, limit = 200,
      before = 1793826001001'i64), recorder.requests[1])
    check sameRequest(client.eventHistoryRequest(sessionId, limit = 1),
                      recorder.requests[2])
    check sameRequest(client.sessionEventsRequest(sessionId), recorder.requests[3])
    check sameRequest(client.sessionEventsRequest(sessionId, after = "7"),
                      recorder.requests[4])

  test "the requests' paths, queries and headers":
    let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
      ok("")), bearerAuth("tok"))
    let report = client.sessionReportRequest(sessionId)
    check report.httpMethod == hmGet
    check report.url == base & "/api/v1/sessions/" & sessionId
    check header("Authorization", "Bearer tok") in report.headers
    let page = client.eventHistoryRequest(sessionId, limit = 200, before = 42'i64)
    check page.url == base & "/api/v1/sessions/" & sessionId &
      "/events/history?limit=200&before=42"
    check header("Accept", "application/json") in page.headers
    let stream = client.sessionEventsRequest(sessionId, after = "3")
    check stream.url == base & "/api/v1/sessions/" & sessionId & "/events"
    check header("Accept", "text/event-stream") in stream.headers
    check header("Last-Event-ID", "3") in stream.headers
    check header("Authorization", "Bearer tok") in stream.headers

  test "the readers read what the client reads":
    let report = taskReportOf(sessionId, ok(reportBody))
    check report.status == "completed"
    check report.sessionIds == @[sessionId]
    check report.workspacePath == "/work/example"
    check report.workingCopyMode == "git"
    let page = eventHistoryJsonOf(ok(historyBody))
    check page["total_count"].getInt() == 5
    check page["events"].len == 2

  test "the readers refuse what the client refuses":
    expect HarborError: discard taskReportOf(sessionId,
      HttpResponse(status: 404, body: "{\"detail\":\"no session\"}"))
    expect HarborError: discard taskReportOf(sessionId, ok("not json"))
    expect HarborError: discard eventHistoryJsonOf(
      HttpResponse(status: 404, body: "{\"detail\":\"no session\"}"))
    expect HarborError: discard eventHistoryJsonOf(ok("not json"))
    expect HarborError: discard eventHistoryJsonOf(ok("{\"no\":\"events\"}"))

  test "a refused history says its status, as a missing session's 404 is told apart":
    var said = ""
    try: discard eventHistoryJsonOf(HttpResponse(status: 404, body: "gone"))
    except HarborError as refused: said = refused.msg
    check "(HTTP 404)" in said

suite "reading a session's events":
  test "every events filter goes in the query, and none sends no query":
    let recorder = Recorder()
    let client = newHarborClient(base, recorder.answering(proc(req: HttpRequest): HttpResponse =
      ok("[]")))
    discard client.readSessionEvents(sessionId, EventsQuery(
      types: @["workspace", "thought"], level: "info", since: "s", until: "u",
      page: 2, perPage: 50, sort: "asc"))
    discard client.readSessionEvents(sessionId)
    check recorder.requests[0].url == base & "/api/v1/sessions/" & sessionId &
      "/events?type=workspace,thought&level=info&since=s&until=u&page=2&perPage=50&sort=asc"
    check recorder.requests[1].url == base & "/api/v1/sessions/" & sessionId & "/events"
    check client.eventHistoryRequest(sessionId).url ==
      base & "/api/v1/sessions/" & sessionId & "/events/history"

  test "a JSON answer, a list or an events object, reads as typed events":
    for body in ["""[{"type":"log","message":"a"},{"type":"status","status":"running"}]""",
                 """{"events":[{"type":"log","message":"a"},{"type":"status","status":"running"}]}"""]:
      let answer = body
      let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
        ok(answer)))
      let events = client.readSessionEvents(sessionId)
      check events.len == 2
      check events[0].message == "a"
      check events[1].kind == hekStatus

  test "a refused event read or history read raises":
    let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
      HttpResponse(status: 500, body: "[]")))
    expect HarborError: discard client.readSessionEvents(sessionId)
    expect HarborError: discard client.readEventHistory(sessionId)

  test "a history page whose events are not a list raises":
    expect HarborError: discard eventHistoryJsonOf(ok("""{"events":{}}"""))

  test "an event-stream body's last event is read without a closing blank line":
    let events = parseSseEvents("data: {\"type\":\"log\",\"message\":\"one\"}\n\n" &
      "data: {\"type\":\"log\",\"message\":\"two\"}")
    check events.len == 2
    check events[1].message == "two"

  test "a refresh answered with a status outside 2xx raises":
    for status in [199, 300]:
      expect HarborError:
        discard taskReportOf(sessionId, HttpResponse(status: status, body: reportBody))

suite "following a session's events":
  const twoEvents = "data: {\"type\":\"log\",\"message\":\"one\"}\n\n" &
    "data: {\"type\":\"log\",\"message\":\"two\"}\n\n"

  test "without a stream transport the events are read once, until the consumer stops":
    let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
      ok(twoEvents)))
    var seen: seq[string] = @[]
    client.streamSessionEvents(sessionId, proc(event: HarborEvent; cursor: string): bool =
      seen.add event.message
      false)
    check seen == @["one"]

  test "a stream transport carries the stream, resuming after the cursor":
    let recorder = Recorder()
    var client = newHarborClient(base, recorder.answering(proc(req: HttpRequest): HttpResponse =
      ok("")), apiKeyAuth("k"))
    var streamed: seq[HttpRequest] = @[]
    client.streamTransport = proc(req: HttpRequest; onEvent: HarborStreamCallback) =
      streamed.add req
    client.streamSessionEvents(sessionId, proc(event: HarborEvent; cursor: string): bool =
      true, after = "7")
    client.streamSessionEvents(sessionId, proc(event: HarborEvent; cursor: string): bool =
      true)
    check recorder.requests.len == 0
    check streamed.len == 2
    check streamed[0].url == base & "/api/v1/sessions/" & sessionId & "/events"
    check header("Last-Event-ID", "7") in streamed[0].headers
    check header("Authorization", "ApiKey k") in streamed[0].headers
    for item in streamed[1].headers: check item.name != "Last-Event-ID"

  test "followSessionEvents stops when the consumer returns false":
    let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
      ok(twoEvents)))
    var count = 0
    client.followSessionEvents(sessionId, proc(frame: SseFrame): bool =
      inc count
      false)
    check count == 1

  test "followSessionEvents uses the frame stream transport when set":
    let recorder = Recorder()
    var client = newHarborClient(base, recorder.answering(proc(req: HttpRequest): HttpResponse =
      ok(twoEvents)))
    var streamed: seq[HttpRequest] = @[]
    client.frameStreamTransport = proc(req: HttpRequest; onFrame: HarborFrameCallback) =
      streamed.add req
    client.followSessionEvents(sessionId, proc(frame: SseFrame): bool = true, after = "3")
    check recorder.requests.len == 0
    check streamed.len == 1
    check sameRequest(client.sessionEventsRequest(sessionId, after = "3"), streamed[0])

  test "a refused session event stream raises and names the status":
    let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
      HttpResponse(status: 404, body: "")))
    try:
      client.followSessionEvents(sessionId, proc(frame: SseFrame): bool = true)
      check false
    except HarborError as error:
      check "(HTTP 404)" in error.msg
