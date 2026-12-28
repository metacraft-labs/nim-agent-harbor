## A request carrying the operator's credential follows no redirect on the
## library's native transport
## (`credential_destination.refuseCredentialRedirect`).
##
## A real loopback server, on its own thread and a raw socket, answers every
## request with a redirect to `http://harbor.invalid/` (RFC 6761: never
## resolves). The credential-bearing request goes through the real native
## transport and must be refused naming the redirect, with exactly one request
## reaching the server and none attempted at the redirect's target (which
## would fail on DNS instead, with a different message). A request without a
## credential is not held to this. No mocks.
##
## The native transport's own refusals are tested on it directly, without a
## client around it.
##
## Mutants this suite must catch: redirects followed -> "a credential is not
## sent on by a 302 or a 307"; the transport's destination check, its scheme
## check or its 3xx refusal removed -> "the native transport refuses by itself".

import std/[net, os, strutils, atomics, unittest]
import nim_everywhere
import nim_agent_harbor/[client, native, types, session_actions]

var served: Atomic[int]
var answered: Atomic[int]   ## the status every request is answered
var stopServer: Atomic[bool]

proc serve(listener: Socket) {.thread.} =
  while not stopServer.load:
    var peer: Socket
    try:
      listener.accept(peer)
    except CatchableError:
      break
    served.atomicInc
    var head = ""
    try:
      while not head.contains("\r\n\r\n"):
        let chunk = peer.recv(1, timeout = 2000)
        if chunk.len == 0: break
        head.add chunk
      var length = 0
      for line in head.splitLines:
        if line.toLowerAscii.startsWith("content-length:"):
          length = parseInt(line.split(':', 1)[1].strip)
      if length > 0: discard peer.recv(length, timeout = 2000)
      peer.send("HTTP/1.1 " & $answered.load & " Redirect\r\nLocation: http://harbor.invalid/api/v1/x\r\n" &
                "Content-Length: 0\r\nConnection: close\r\n\r\n")
    except CatchableError:
      discard
    peer.close()

proc startServer(): (Socket, int) =
  let listener = newSocket()
  listener.setSockOpt(OptReuseAddr, true)
  listener.bindAddr(Port(0), "127.0.0.1")
  listener.listen()
  (listener, int(listener.getLocalAddr()[1]))

suite "a credential never follows a redirect":
  var thread: Thread[Socket]
  let (listener, port) = startServer()
  answered.store(302)
  createThread(thread, serve, listener)
  let base = "http://127.0.0.1:" & $port
  let c = newHarborClient(base, nativeHarborTransport(timeoutMs = 10_000),
                          HarborAuth(kind: akApiKey, token: "k"))

  test "a credential is not sent on by a 302 or a 307":
    # 307 has the client send the same method and body on.
    for status in [302, 307]:
      answered.store(status)
      served.store(0)
      var why = ""
      try:
        discard c.decideApproval("1", "7", akSudo, avAllow, credential = "hunter2")
      except HarborError as e:
        why = e.msg
      check why.contains("redirect (" & $status & ")")
      check not why.contains("hunter2")
      check served.load == 1
    answered.store(302)

  test "a request without a credential is not held to it":
    served.store(0)
    var why = ""
    try:
      discard c.transport(newRequest(hmGet, base & "/api/v1/sessions", ""))
    except CatchableError as e:
      why = e.msg   # followed to harbor.invalid, which does not resolve
    check not why.contains("refused to send the operator's credential")
    check served.load >= 1

  test "the native transport refuses by itself":
    let native = nativeHarborTransport(timeoutMs = 10_000)
    proc refusal(url: string): string =
      try:
        discard native(newRequest(hmPost, url, """{"credential": "hunter2"}"""))
      except HarborError as e:
        result = e.msg
    served.store(0)
    check refusal("http://harbor.invalid/x").contains("plain http to harbor.invalid")
    check refusal("unix://127.0.0.1:" & $port & "/x").contains("refused to send")
    check refusal("unix:/run/x.sock").contains("http and https URLs only")
    check served.load == 0
    check refusal(base & "/x").contains("redirect")
    check served.load == 1

  stopServer.store(true)
  # Wake the blocked accept with one last connection, then let it finish.
  try:
    let poke = newSocket()
    poke.connect("127.0.0.1", Port(port))
    poke.close()
  except CatchableError: discard
  joinThread(thread)
  listener.close()
