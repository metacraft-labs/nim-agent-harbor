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
