## The session calls a front-end needs to follow one session's activity,
## for a caller that carries the requests with a transport of its own (a
## JavaScript host's `fetch`): `GET /api/v1/sessions/{id}` (the session's
## report), `GET /api/v1/sessions/{id}/events/history` (its history, a page
## at a time) and `GET /api/v1/sessions/{id}/events` (its event stream);
## and the reads of what a session changed: `GET /api/v1/sessions/{id}/changes`
## (its branch's changes), `/diff` (its whole diff), `/diff/{path}` (one
## file's diff) and `/files/content/{path}` (one file's bytes).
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
    check header("Accept", "application/json") in report.headers
    # The id is one encoded segment: a `/`, a space or a `?` in it cannot
    # name another route or start a query, and an id that names no
    # session is refused before anything is sent.
    check client.sessionReportRequest("a/b c?d").url ==
      base & "/api/v1/sessions/a%2Fb%20c%3Fd"
    for bad in ["", ".", ".."]:
      expect HarborError:
        discard client.sessionReportRequest(bad)
    let page = client.eventHistoryRequest(sessionId, limit = 200, before = 42'i64)
    check page.url == base & "/api/v1/sessions/" & sessionId &
      "/events/history?limit=200&before=42"
    check header("Accept", "application/json") in page.headers
    let stream = client.sessionEventsRequest(sessionId, after = "3")
    check stream.url == base & "/api/v1/sessions/" & sessionId & "/events"
    check header("Accept", "text/event-stream") in stream.headers
    check header("Last-Event-ID", "3") in stream.headers
    check header("Authorization", "Bearer tok") in stream.headers
    # Every session route takes the id the same way: one encoded segment.
    check client.eventHistoryRequest("a/b c?d", limit = 1).url ==
      base & "/api/v1/sessions/a%2Fb%20c%3Fd/events/history?limit=1"
    check client.sessionEventsRequest("a/b c?d").url ==
      base & "/api/v1/sessions/a%2Fb%20c%3Fd/events"
    for bad in ["", ".", ".."]:
      expect HarborError:
        discard client.eventHistoryRequest(bad)
      expect HarborError:
        discard client.sessionEventsRequest(bad)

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
    discard client.readSessionEvents("a/b c?d")
    check recorder.requests[2].url == base & "/api/v1/sessions/a%2Fb%20c%3Fd/events"
    expect HarborError:
      discard client.readSessionEvents("..")
    check recorder.requests.len == 3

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

  test "a JSON object that holds no list of events raises":
    for body in ["{}", """{"events":null}""", """{"events":{}}"""]:
      let answer = body
      let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
        ok(answer)))
      expect HarborError: discard client.readSessionEvents(sessionId)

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
    client.streamSessionEvents("a/b c?d", proc(event: HarborEvent; cursor: string): bool =
      true)
    check streamed[2].url == base & "/api/v1/sessions/a%2Fb%20c%3Fd/events"
    expect HarborError:
      client.streamSessionEvents("..", proc(event: HarborEvent; cursor: string): bool =
        true)
    check streamed.len == 3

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

const
  changesBody = """{"repo":"/work/example","branch":"session/example","sessionId":"5e551011-0000-4000-8000-00000000c0de",
    "sessionAlias":null,"stage":"waiting_for_review",
    "record":{"areq_changes":[{"id":"EX-REQ1","path":"spec/a.md","change":"added"}],
      "wide_blast_radius":[],"spec_files":[{"path":"spec/a.md","status":"added","category":"spec",
      "wide_blast_radius":false}],"test_files":[],"implementation_files":[],"other_files":[]},
    "byMilestone":[],"byCommit":[{"key":"0123abcd","label":"add a","kind":"commit",
      "record":{"areq_changes":[],"wide_blast_radius":[],"spec_files":[],"test_files":[],
      "implementation_files":[],"other_files":[]}}]}"""
  diffBody = """{"subject":{"kind":"session","id":"5e551011-0000-4000-8000-00000000c0de"},
    "from":{"kind":"snapshot","id":"s1","contentId":"ah1s:1"},
    "to":{"kind":"git","id":"5e551011:worktree","contentId":"5e551011:worktree"},
    "diff":"--- a/a.md\n+++ b/a.md\n","stat":" a.md | 1 +","filesChanged":1,"linesAdded":1,
    "linesRemoved":0,"files":[{"path":"a.md","status":"added","linesAdded":1,"linesRemoved":0,
    "binary":false}]}"""
  fileDiffBody = """{"path":"docs/a b.md","status":"modified","diff":"@@ -1 +1 @@\n-a\n+b\n",
    "linesAdded":1,"linesRemoved":1,"binary":false,"contextLines":3,
    "sessionId":"5e551011-0000-4000-8000-00000000c0de",
    "baseSnapshot":{"kind":"snapshot","id":"s1","contentId":"ah1s:1"},
    "snapshot":{"kind":"snapshot","id":"s2","contentId":"ah1s:2"}}"""
  notFoundBody = """{"type":"about:blank","title":"Session Not Found","status":404,
    "detail":"no such session"}"""

proc allBytes(): string =
  for code in 0 .. 255:
    result.add char(code)

suite "a session's changes, for a caller with its own transport":
  test "each request is the one the client sends":
    let recorder = Recorder()
    let client = newHarborClient(base, recorder.answering(proc(req: HttpRequest): HttpResponse =
      if req.url.contains("/files/content/"): ok("bytes")
      elif req.url.contains("/diff/"): ok(fileDiffBody)
      elif req.url.endsWith("/diff"): ok(diffBody)
      else: ok(changesBody)), apiKeyAuth("k"))
    discard client.fetchSessionChanges(sessionId)
    discard client.fetchSessionDiff(sessionId)
    discard client.fetchSessionFileDiff(sessionId, "docs/a b.md")
    discard client.fetchSessionFileDiff(sessionId, "docs/a b.md", snapshotId = "s2")
    discard client.fetchSessionFileContent(sessionId, "src/main.nim")
    discard client.fetchSessionFileContent(sessionId, "src/main.nim", snapshotId = "s2")
    check recorder.requests.len == 6
    check sameRequest(client.sessionChangesRequest(sessionId), recorder.requests[0])
    check sameRequest(client.sessionDiffRequest(sessionId), recorder.requests[1])
    check sameRequest(client.sessionFileDiffRequest(sessionId, "docs/a b.md"),
                      recorder.requests[2])
    check sameRequest(client.sessionFileDiffRequest(sessionId, "docs/a b.md",
      snapshotId = "s2"), recorder.requests[3])
    check sameRequest(client.sessionFileContentRequest(sessionId, "src/main.nim"),
                      recorder.requests[4])
    check sameRequest(client.sessionFileContentRequest(sessionId, "src/main.nim",
      snapshotId = "s2"), recorder.requests[5])

  test "the routes, as the server names them":
    let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
      ok("")))
    let session = base & "/api/v1/sessions/" & sessionId
    check client.sessionChangesRequest(sessionId).url == session & "/changes"
    check client.sessionDiffRequest(sessionId).url == session & "/diff"
    check client.sessionFileDiffRequest(sessionId, "src/main.nim").url ==
      session & "/diff/src/main.nim"
    check client.sessionFileContentRequest(sessionId, "src/main.nim").url ==
      session & "/files/content/src/main.nim"
    for request in [client.sessionChangesRequest(sessionId),
        client.sessionDiffRequest(sessionId),
        client.sessionFileDiffRequest(sessionId, "a"),
        client.sessionFileContentRequest(sessionId, "a")]:
      check request.httpMethod == hmGet
      check request.body == ""

  test "a session id is one segment, and a file path one segment per part":
    let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
      ok("")))
    let odd = "a/b:c d?e"
    check client.sessionDiffRequest(odd).url ==
      base & "/api/v1/sessions/a%2Fb%3Ac%20d%3Fe/diff"
    check client.sessionFileDiffRequest(sessionId, "docs/a b+c/ü.md").url ==
      base & "/api/v1/sessions/" & sessionId & "/diff/docs/a%20b%2Bc/%C3%BC.md"
    check client.sessionFileContentRequest(sessionId, "docs/a b+c/ü.md").url ==
      base & "/api/v1/sessions/" & sessionId & "/files/content/docs/a%20b%2Bc/%C3%BC.md"
    check filePathSegments("a/b") == "a/b"
    check filePathSegments("a b") == "a%20b"
    check pathSegment("a+b c") == "a%2Bb%20c"

  test "a snapshot id goes in the query only when it is given, encoded":
    let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
      ok("")))
    let session = base & "/api/v1/sessions/" & sessionId
    check client.sessionFileDiffRequest(sessionId, "a.md", snapshotId = "sess:worktree").url ==
      session & "/diff/a.md?snapshotId=sess%3Aworktree"
    check client.sessionFileContentRequest(sessionId, "a.md", snapshotId = "s 2").url ==
      session & "/files/content/a.md?snapshotId=s%202"
    check "?" notin client.sessionFileDiffRequest(sessionId, "a.md").url
    check "?" notin client.sessionFileContentRequest(sessionId, "a.md").url

  test "the headers: what each answer is read as, and the client's auth":
    for auth in [apiKeyAuth("k"), bearerAuth("tok")]:
      let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
        ok("")), auth)
      let expected = authHeaders(auth)
      check expected.len == 1
      for request in [client.sessionChangesRequest(sessionId),
          client.sessionDiffRequest(sessionId),
          client.sessionFileDiffRequest(sessionId, "a")]:
        check request.headers == @[header("Accept", "application/json")] & expected
      check client.sessionFileContentRequest(sessionId, "a").headers ==
        @[header("Accept", "application/octet-stream, */*")] & expected
    let anonymous = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
      ok("")))
    check anonymous.sessionDiffRequest(sessionId).headers ==
      @[header("Accept", "application/json")]

  test "the JSON readers return the server's JSON as it came":
    let changes = sessionChangesJsonOf(ok(changesBody))
    check changes["stage"].getStr() == "waiting_for_review"
    check changes["record"]["spec_files"][0]["path"].getStr() == "spec/a.md"
    check changes["byCommit"][0]["key"].getStr() == "0123abcd"
    check changes["sessionAlias"].kind == JNull
    let diff = sessionDiffJsonOf(ok(diffBody))
    check diff["to"]["kind"].getStr() == "git"
    check diff["files"][0]["status"].getStr() == "added"
    let fileDiff = sessionFileDiffJsonOf(ok(fileDiffBody))
    check fileDiff["path"].getStr() == "docs/a b.md"
    check fileDiff["snapshot"]["id"].getStr() == "s2"

  test "a refusal raises and names its status and body":
    for reader in [sessionChangesJsonOf, sessionDiffJsonOf, sessionFileDiffJsonOf]:
      for answer in [HttpResponse(status: 404, body: notFoundBody),
          HttpResponse(status: 503, body: """{"code":"inspection_in_progress","retryAfterSeconds":2}""",
            headers: @[header("Retry-After", "2")]),
          HttpResponse(status: 500, body: "boom"),
          HttpResponse(status: 300, body: diffBody)]:
        var said = ""
        try: discard reader(answer)
        except HarborError as refused: said = refused.msg
        check ("(HTTP " & $answer.status & ")") in said
        check answer.body in said
    var said = ""
    try: discard sessionFileContentOf(HttpResponse(status: 404, body: notFoundBody))
    except HarborError as refused: said = refused.msg
    check "(HTTP 404)" in said
    check "Session Not Found" in said

  test "a 2xx body that is not a JSON object raises":
    for reader in [sessionChangesJsonOf, sessionDiffJsonOf, sessionFileDiffJsonOf]:
      expect HarborError: discard reader(ok("not json"))
      expect HarborError: discard reader(ok("[]"))
      expect HarborError: discard reader(ok(""))

  test "the file content reader returns the transport's body as it is, every byte value":
    let bytes = allBytes()
    check bytes.len == 256
    let answer = HttpResponse(status: 200, body: bytes, headers: @[
      header("Content-Type", "application/octet-stream")])
    check sessionFileContentOf(answer) == bytes
    check sessionFileContentOf(HttpResponse(status: 206, body: "ab")) == "ab"
    check sessionFileContentOf(ok("")) == ""
    let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
      answer))
    check client.fetchSessionFileContent(sessionId, "src/main.nim") == bytes

  test "a status just outside 2xx is refused, and just inside it is read":
    for status in [199, 300, 500, 503]:
      expect HarborError: discard sessionFileContentOf(HttpResponse(status: status, body: "x"))
      expect HarborError: discard sessionDiffJsonOf(HttpResponse(status: status, body: diffBody))
    for status in [200, 299]:
      check sessionFileContentOf(HttpResponse(status: status, body: "x")) == "x"
      check sessionDiffJsonOf(HttpResponse(status: status, body: diffBody))["filesChanged"].getInt() == 1

  test "a path or id that names no file or session is refused before anything is sent":
    let recorder = Recorder()
    let client = newHarborClient(base, recorder.answering(proc(req: HttpRequest): HttpResponse =
      ok(changesBody)))
    for path in ["", "/a.md", "a.md/", "a//b.md", ".", "..", "../changes", "a/./b", "a/../b", "a/.."]:
      expect HarborError: discard client.sessionFileDiffRequest(sessionId, path)
      expect HarborError: discard client.sessionFileContentRequest(sessionId, path)
      expect HarborError: discard client.fetchSessionFileDiff(sessionId, path)
      expect HarborError: discard client.fetchSessionFileContent(sessionId, path)
    for id in ["", ".", ".."]:
      expect HarborError: discard client.sessionChangesRequest(id)
      expect HarborError: discard client.sessionDiffRequest(id)
      expect HarborError: discard client.fetchSessionChanges(id)
      expect HarborError: discard client.fetchSessionDiff(id)
      expect HarborError: discard client.fetchSessionFileDiff(id, "a.md")
    check recorder.requests.len == 0

  test "a percent sign, dots inside a name and query delimiters stay data":
    let client = newHarborClient(base, Recorder().answering(proc(req: HttpRequest): HttpResponse =
      ok("")))
    let session = base & "/api/v1/sessions/" & sessionId
    check client.sessionFileDiffRequest(sessionId, "a%b/%2e/...x/.env").url ==
      session & "/diff/a%25b/%252e/...x/.env"
    check client.sessionFileContentRequest(sessionId, "a.md", snapshotId = "a+b&c=d#e").url ==
      session & "/files/content/a.md?snapshotId=a%2Bb%26c%3Dd%23e"
    check client.sessionChangesRequest("...").url ==
      base & "/api/v1/sessions/.../changes"
