## The native transports speak TLS only to a server whose certificate names
## the URL's host.
##
## No mocks. Each server is a real TLS server on loopback (`recording_server`)
## with a certificate from a CA this test makes in its own directory
## (nim-everywhere's `throwaway_tls`); the transports are given that CA's file,
## so every certificate here chains to a trusted CA and only its name
## differs. What reached a server is read at the server.
##
## Guards: std/httpclient's own asynchronous client, trusting the same CA,
## completes a request to the server with the other name, so a refusal comes
## from the check of the name and not from the stand; and the same requests to
## a server with the right name arrive and are answered.
##
## Mutant this suite must catch: a client made without the URL's host
## (`native_http.newHarborHttpClient`) -> every "another name" test.

when not defined(ssl):
  {.error: "test_native_tls_peer_name needs -d:ssl".}

import std/[asyncdispatch, httpclient, net, os, strutils, sysrand, tempfiles,
  times, unittest]
import nim_everywhere
import nim_agent_harbor/[client, native, session_actions, types]
import throwaway_tls
import ./recording_server

proc secretText(): string =
  for b in urandom(16): result.add toHex(int(b), 2)

const Frames = @["id: 1\ndata: {\"type\":\"status\",\"status\":\"running\"}\n\n",
                 "id: 2\ndata: {\"type\":\"status\",\"status\":\"completed\"}\n\n"]

let dir = createTempDir("harbor-tls-", "")
var ca = newThrowawayCa(dir, "trusted")
let otherName = ca.issueServer(dir, "other", "DNS:other.example.test")
let localhostOnly = ca.issueServer(dir, "localhost-only", "DNS:localhost")
let addressOnly = ca.issueServer(dir, "address-only", "IP:127.0.0.1")
let both = ca.issueServer(dir, "both", "DNS:localhost,IP:127.0.0.1")

proc over(answer: Answer; id: ServerIdentity): Answer =
  result = answer
  result.certFile = id.certFile
  result.keyFile = id.keyFile

let accepted = Answer(body: """{"accepted": true}""")
let stream = Answer(frames: Frames)

type Outcome = object
  error: string
  frames: int
  handshakes, bytes: int
  clientLeft: bool
  requests: seq[string]

proc finish(o: var Outcome; server: RecordingServer) =
  o.requests = server.stop()
  o.handshakes = server.handshakes
  o.bytes = server.bytes
  o.clientLeft = server.clientLeft

proc approve(host: string; id: ServerIdentity; key, password: string;
             scheme = "https"): Outcome =
  ## A sudo approval, its password in the body, to `host` at a server
  ## presenting `id`.
  let server = startServer(accepted.over(id))
  let c = newHarborClient(scheme & "://" & host & ":" & $server.port,
    nativeHarborTransport(10_000, ca.certFile),
    HarborAuth(kind: akApiKey, token: key))
  try:
    discard c.decideApproval("1", "7", akSudo, avAllow, credential = password)
  except CatchableError as e:
    result.error = e.msg
  result.finish(server)

proc follow(host: string; id: ServerIdentity; key: string; untilMs = 0'i64;
            scheme = "https"): Outcome =
  ## An event stream with an API key, stopped after its second frame, or
  ## `untilMs` milliseconds from now when that is not 0.
  let server = startServer(stream.over(id))
  let until = if untilMs == 0: 0'i64 else: int64(epochTime() * 1000) + untilMs
  let read = nativeHarborFrameStream(10_000, until, ca.certFile)
  var frames = 0
  try:
    read(newRequest(hmGet, scheme & "://" & host & ":" & $server.port & "/events", "",
        @[header("Authorization", "ApiKey " & key)]),
      proc(frame: SseFrame): bool =
        inc frames
        untilMs != 0 or frames < 2)
  except CatchableError as e:
    result.error = e.msg
  result.frames = frames
  result.finish(server)

suite "a server whose certificate names another host":
  test "guard: std's own asynchronous client completes a request to it":
    let server = startServer(accepted.over(otherName))
    let http = newAsyncHttpClient(sslContext = newContext(caFile = ca.certFile))
    let response = waitFor http.request("https://127.0.0.1:" & $server.port & "/x")
    check response.code == Http200
    http.close()
    check server.stop().len == 1

  for (host, id) in [("127.0.0.1", otherName), ("localhost", otherName),
                     ("127.0.0.1", localhostOnly), ("localhost", addressOnly)]:
    test "a sudo approval to " & host & " is not sent to " &
        id.certFile.extractFilename:
      let o = approve(host, id, secretText(), secretText())
      check "certificate verify failed" in o.error
      check o.handshakes == 0
      check o.bytes == 0
      check o.requests.len == 0

    test "an event stream from " & host & " is not opened at " &
        id.certFile.extractFilename:
      let o = follow(host, id, secretText())
      check "certificate verify failed" in o.error
      check o.frames == 0
      check o.handshakes == 0
      check o.bytes == 0
      check o.requests.len == 0

  test "an upper-case scheme and a user part change nothing":
    for o in [approve("127.0.0.1", otherName, secretText(), secretText(), "HTTPS"),
              follow("127.0.0.1", otherName, secretText(), scheme = "HTTPS"),
              approve("localhost@127.0.0.1", localhostOnly, secretText(), secretText()),
              follow("localhost@127.0.0.1", localhostOnly, secretText())]:
      check "certificate verify failed" in o.error
      check o.bytes == 0

  test "an address in another spelling is refused before a connection":
    # A resolver reads `127.1` as 127.0.0.1; no certificate can name it.
    let server = startServer(accepted.over(both))
    expect CatchableError:
      discard nativeHarborTransport(10_000, ca.certFile)(newRequest(hmGet,
        "https://127.1:" & $server.port & "/x", "", @[]))
    discard server.stop()
    check server.connections == 0

suite "a server whose certificate names the host":
  for host in ["127.0.0.1", "localhost", "LocalHost"]:
    test "a sudo approval to " & host & " arrives and is answered":
      let (key, password) = (secretText(), secretText())
      let o = approve(host, both, key, password)
      check o.error == ""
      check o.requests.len == 1
      check ("ApiKey " & key) in o.requests[0]
      check password in o.requests[0]

    test "an event stream from " & host & " delivers frames and stops cleanly":
      let key = secretText()
      let o = follow(host, both, key)
      check o.error == ""
      check o.frames == 2
      check o.clientLeft
      check o.requests.len == 1
      check ("ApiKey " & key) in o.requests[0]

  test "a silent stream stops cleanly at its moment":
    let o = follow("127.0.0.1", both, secretText(), untilMs = 800)
    check o.error == ""
    check o.frames == 2
    check o.clientLeft

suite "a redirect without a secret, over TLS":
  proc read(streamed: bool; url: string): string =
    try:
      if streamed:
        nativeHarborFrameStream(10_000, 0, ca.certFile)(newRequest(hmGet, url, "", @[]),
          proc(frame: SseFrame): bool = false)
      else:
        discard nativeHarborTransport(10_000, ca.certFile)(newRequest(hmGet, url, "", @[]))
    except CatchableError as e:
      result = e.msg

  for streamed in [false, true]:
    let what = if streamed: "event stream" else: "request"
    test what & ": it is followed to another host its certificate names":
      let target = startServer((if streamed: stream else: accepted).over(addressOnly))
      let first = startServer(Answer(status: 302, body: "moved",
        location: "https://127.0.0.1:" & $target.port & "/x").over(localhostOnly))
      check read(streamed, "https://localhost:" & $first.port & "/x") == ""
      check first.stop().len == 1
      check target.stop().len == 1

    test what & ": nothing is sent on to a server with another name":
      let target = startServer((if streamed: stream else: accepted).over(otherName))
      let first = startServer(Answer(status: 302,
        location: "https://127.0.0.1:" & $target.port & "/x").over(localhostOnly))
      check "certificate verify failed" in
        read(streamed, "https://localhost:" & $first.port & "/x")
      check first.stop().len == 1
      check target.stop().len == 0
      check target.bytes == 0

ca.release()
removeDir(dir)
