## Which redirects the native transports follow: none for a request that
## carries a secret in a header, up to five for any other.
##
## No mocks: two real loopback servers (`recording_server`), one answering with
## a redirect to the other, each recording the requests it received. The
## other server is reached under another host name (`localhost`) and under the
## same one with another port, because std/httpclient treats these apart.
##
## A credential in a request's body is `test_credential_redirect`'s.
##
## Mutants this suite must catch: a secret header not counted
## (`credential_destination.carriesSecretHeader`), or redirects followed
## regardless -> the "with a secret" tests; none followed -> the "without a
## secret" tests.

import std/[strutils, unittest]
import nim_everywhere
import nim_agent_harbor/[native, types]
import ./recording_server

const Frame = "data: {\"type\":\"status\",\"status\":\"running\"}\n\n"

type
  Outcome = object
    error, body: string
    status, frames: int
    first, target: seq[string]  ## the requests each server received

proc run(streamed: bool; status: int; targetHost: string;
         headers: seq[HttpHeader]; httpMethod = hmGet; body = ""): Outcome =
  let target = startServer(if streamed: Answer(frames: @[Frame])
                           else: Answer(body: "arrived"))
  let first = startServer(Answer(status: status, body: "moved",
    location: "http://" & targetHost & ":" & $target.port & "/target"))
  let request = newRequest(httpMethod,
    "http://127.0.0.1:" & $first.port & "/first", body, headers)
  var frames = 0
  try:
    if streamed:
      nativeHarborFrameStream(10_000)(request, proc(frame: SseFrame): bool =
        inc frames
        false)
    else:
      let response = nativeHarborTransport(10_000)(request)
      result.status = response.status
      result.body = response.body
  except CatchableError as e:
    result.error = e.msg
  result.frames = frames
  result.first = first.stop()
  result.target = target.stop()

const Secret = "a-token-for-the-first-server"

suite "a redirect answered to a request with a secret":
  for streamed in [false, true]:
    for host in ["localhost", "127.0.0.1"]:
      for status in [301, 302, 303, 307, 308]:
        test (if streamed: "event stream" else: "request") & ", " & $status &
            " to " & host & ": the other server receives nothing":
          let o = run(streamed, status, host,
            @[header("Authorization", "ApiKey " & Secret)])
          check o.first.len == 1
          check o.target.len == 0
          check $status in o.error
          check Secret notin o.error

  test "each header that carries a secret counts, in any case":
    for h in [header("authorization", "Bearer " & Secret), header("X-API-Key", Secret),
              header("Api-Key", Secret), header("X-Auth-Token", Secret),
              header("X-Access-Token", Secret),
              header("Cookie", "session=" & Secret),
              header("Proxy-Authorization", "Basic " & Secret)]:
      for streamed in [false, true]:
        let o = run(streamed, 307, "localhost", @[h])
        check o.first.len == 1
        check o.target.len == 0
        check "307" in o.error

  test "a POST with a token is not sent on":
    for status in [302, 307]:
      let o = run(false, status, "localhost",
        @[header("Authorization", "Bearer " & Secret)], hmPost, """{"prompt":"x"}""")
      check o.first.len == 1
      check o.target.len == 0
      check $status in o.error

  test "an answer that is not a redirect is handed back":
    let server = startServer(Answer(status: 304))
    let response = nativeHarborTransport(10_000)(newRequest(hmGet,
      "http://127.0.0.1:" & $server.port & "/x", "",
      @[header("Authorization", "Bearer " & Secret)]))
    check response.status == 304
    check server.stop().len == 1

suite "a redirect answered to a request without a secret":
  for host in ["localhost", "127.0.0.1"]:
    test "a request follows it to " & host:
      let o = run(false, 302, host, @[header("Accept", "text/plain")])
      check o.error == ""
      check (o.status, o.body) == (200, "arrived")
      check o.first.len == 1
      check o.target.len == 1
      check o.target[0].startsWith("GET /target ")

    test "an event stream follows it to " & host:
      let o = run(true, 302, host, @[header("Accept", "text/event-stream")])
      check o.error == ""
      check o.frames == 1
      check o.target.len == 1

  test "a 302 turns a POST into a GET without its body; a 307 keeps both":
    let headers = @[header("Content-Type", "application/json")]
    let found = run(false, 302, "localhost", headers, hmPost, """{"a":1}""")
    check found.target.len == 1
    check found.target[0].startsWith("GET /target ")
    check """{"a":1}""" notin found.target[0]
    check "application/json" notin found.target[0]
    let kept = run(false, 307, "localhost", headers, hmPost, """{"a":1}""")
    check kept.target.len == 1
    check kept.target[0].startsWith("POST /target ")
    check kept.target[0].endsWith("""{"a":1}""")
    check "application/json" in kept.target[0]

  test "a path alone names the same server, and the sixth redirect is handed back":
    let server = startServer(Answer(status: 302, location: "/again?n=1"))
    let response = nativeHarborTransport(10_000)(newRequest(hmGet,
      "http://127.0.0.1:" & $server.port & "/x", "", @[]))
    check response.status == 302
    let requests = server.stop()
    check requests.len == 6
    check requests[^1].startsWith("GET /again?n=1 ")

  test "a location without a scheme, and one folded over two lines, are refused":
    for (location, why) in [("//127.0.0.1:1/ok", "No uri scheme supplied"),
                            ("/ok\r\n folded", "line break")]:
      let server = startServer(Answer(status: 302, location: location))
      var error = ""
      try:
        discard nativeHarborTransport(10_000)(newRequest(hmGet,
          "http://127.0.0.1:" & $server.port & "/x", "", @[]))
      except CatchableError as e: error = e.msg
      check why in error
      check server.stop().len == 1

suite "a build without TLS support":
  when not defined(ssl):
    test "an https request fails, and nothing is sent":
      for streamed in [false, true]:
        let server = startServer(Answer(body: "x"))
        let request = newRequest(hmGet, "https://127.0.0.1:" & $server.port & "/x",
          "", @[header("Authorization", "Bearer " & Secret)])
        var why = ""
        try:
          if streamed:
            nativeHarborFrameStream(10_000)(request,
              proc(frame: SseFrame): bool = false)
          else: discard nativeHarborTransport(10_000)(request)
        except CatchableError as e: why = e.msg
        check "SSL support is not available" in why
        discard server.stop()
        check server.bytes == 0
