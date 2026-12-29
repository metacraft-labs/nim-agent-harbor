## A real HTTP server on loopback for the native transports' tests: plain, or
## over TLS with `-d:ssl`. It runs in a thread of its own, answers every
## request the same way and records what reached it: connections, finished TLS
## handshakes, bytes after the handshake, and each request's text. A test so
## states what arrived at a server, not only what the client reported.

import std/[atomics, net, strutils]

type
  Answer* = object
    status*: int         ## 200 unless given
    location*: string    ## the `Location` header; none when empty
    body*: string
    frames*: seq[string] ## not empty: an event stream that sends these
                         ## frames and stays open until the client leaves
    certFile*, keyFile*: string ## TLS when given

  Seen = object
    connections, handshakes, bytes: Atomic[int]
    left: Atomic[bool]
    stopping: Atomic[bool]
    requests: Channel[string]

  ServerArgs = tuple[listener: Socket; answer: Answer; seen: ptr Seen]

  RecordingServer* = ref object
    listener: Socket
    seen: ptr Seen
    thread: Thread[ServerArgs]
    port*: int

proc handle(peer: Socket; answer: Answer; seen: ptr Seen) =
  var head = ""
  while not head.endsWith("\r\n\r\n"):
    let got = peer.recv(1, timeout = 5000)
    if got.len == 0: return
    seen.bytes.atomicInc
    head.add got
  var length = 0
  for line in head.splitLines:
    if line.toLowerAscii.startsWith("content-length:"):
      length = parseInt(line.split(':', 1)[1].strip)
  var body = ""
  if length > 0: body = peer.recv(length, timeout = 5000)
  seen.bytes.atomicInc(body.len)
  seen.requests.send(head & body)
  if answer.frames.len > 0:
    peer.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
      "Transfer-Encoding: chunked\r\n\r\n", flags = {})
    for frame in answer.frames:
      peer.send(toHex(frame.len) & "\r\n" & frame & "\r\n", flags = {})
    # Open until the client closes its side.
    seen.left.store(peer.recv(1, timeout = 10_000).len == 0)
    return
  var text = "HTTP/1.1 " & $(if answer.status == 0: 200 else: answer.status) &
    " Answer\r\n"
  if answer.location.len > 0: text.add "Location: " & answer.location & "\r\n"
  peer.send(text & "Content-Length: " & $answer.body.len &
    "\r\nConnection: close\r\n\r\n" & answer.body, flags = {})

proc serve(args: ServerArgs) {.thread.} =
  when defined(ssl):
    let tls = if args.answer.certFile.len == 0: nil
      else: newContext(verifyMode = CVerifyNone, certFile = args.answer.certFile,
        keyFile = args.answer.keyFile)
  while true:
    var peer: Socket
    args.listener.accept(peer)
    if args.seen.stopping.load:
      peer.close()
      break
    args.seen.connections.atomicInc
    try:
      when defined(ssl):
        if tls != nil:
          tls.wrapConnectedSocket(peer, handshakeAsServer)
      args.seen.handshakes.atomicInc
      handle(peer, args.answer, args.seen)
    except CatchableError:
      discard # the client refused the certificate, or left
    try: peer.close() except CatchableError: discard
  when defined(ssl):
    if tls != nil: tls.destroyContext()

proc startServer*(answer: Answer): RecordingServer =
  result = RecordingServer(listener: newSocket(), seen: createShared(Seen))
  result.seen.requests.open()
  result.listener.setSockOpt(OptReuseAddr, true)
  result.listener.bindAddr(Port(0), "127.0.0.1")
  result.listener.listen()
  result.port = int(result.listener.getLocalAddr()[1])
  createThread(result.thread, serve, (result.listener, answer, result.seen))

proc connections*(s: RecordingServer): int = s.seen.connections.load
proc handshakes*(s: RecordingServer): int = s.seen.handshakes.load
proc bytes*(s: RecordingServer): int = s.seen.bytes.load
proc clientLeft*(s: RecordingServer): bool = s.seen.left.load

proc stop*(s: RecordingServer): seq[string] =
  ## Ends the server, once it finished with its current client, and returns
  ## every request it received.
  s.seen.stopping.store(true)
  let poke = newSocket()
  try: poke.connect("127.0.0.1", Port(s.port)) except CatchableError: discard
  poke.close()
  joinThread(s.thread)
  s.listener.close()
  while true:
    let (some, request) = s.seen.requests.tryRecv()
    if not some: break
    result.add request
