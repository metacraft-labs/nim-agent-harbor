## An event stream read until a moment (`nativeHarborFrameStream`'s
## `untilEpochMs`): a caller that keeps a stream open for a while only, such
## as a client settling an ended session's last events, stops it cleanly at
## that moment, whatever the server sends meanwhile.
##
## The external HTTP service is a controlled real TCP peer, as in
## `test_native_stream_lifecycle`: it sends one event and then either keeps
## sending SSE comments (keepalives, which complete no frame, so no frame
## callback could stop the stream) or stays silent. No socket, transport or
## parser is replaced.
import std/[net, os, strutils, times, atomics, unittest]
import nim_everywhere
import nim_agent_harbor/[native, types]

type
  PeerState = ref object
    disconnected: Atomic[bool]
  PeerArgs = tuple[listener: Socket, mode: string, state: PeerState]

proc serve(args: PeerArgs) {.thread.} =
  var peer: Socket
  args.listener.accept(peer)
  defer: peer.close()
  while true:
    let line = peer.recvLine()
    if line.len == 0 or line == "\r\n": break
  peer.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
    "Transfer-Encoding: chunked\r\n\r\n", flags = {})
  let event = "event: session\ndata: {\"type\":\"status\",\"status\":\"failed\"}\n\n"
  peer.send(toHex(event.len) & "\r\n" & event & "\r\n", flags = {})
  if args.mode == "keepalive":
    # A comment every 100 ms for up to 10 s, until the client leaves.
    for i in 0 ..< 100:
      let comment = ":keepalive\n\n"
      try: peer.send(toHex(comment.len) & "\r\n" & comment & "\r\n", flags = {})
      except OSError:
        args.state.disconnected.store(true)
        return
      sleep(100)
  # Disconnected: the client closed its side within 10 s.
  try: args.state.disconnected.store(peer.recv(1, timeout = 10_000).len == 0)
  except TimeoutError: args.state.disconnected.store(false)

proc nowMs(): int64 = int64(epochTime() * 1000)

proc readUntil(mode: string; untilFromNowMs: int):
    tuple[frames: int; elapsedMs: int64; error: string; disconnected: bool] =
  let listener = newSocket()
  listener.setSockOpt(OptReuseAddr, true)
  listener.bindAddr(Port(0), "127.0.0.1")
  listener.listen()
  let port = listener.getLocalAddr()[1]
  let state = PeerState()
  var peer: Thread[PeerArgs]
  createThread(peer, serve, (listener, mode, state))
  let stream = nativeHarborFrameStream(timeoutMs = 30_000,
                                       untilEpochMs = nowMs() + untilFromNowMs)
  let started = nowMs()
  var frames = 0
  try:
    stream(newRequest(hmGet, "http://127.0.0.1:" & $port.int & "/events", "", @[]),
      proc(frame: SseFrame): bool =
        inc frames
        true)
  except CatchableError as e:
    result.error = e.msg
  result.frames = frames
  result.elapsedMs = nowMs() - started
  joinThread(peer)
  listener.close()
  result.disconnected = state.disconnected.load()

suite "native event stream read until a moment":
  test "a stream that keeps sending comments stops cleanly at the moment":
    let r = readUntil("keepalive", 800)
    check r.error == ""
    check r.frames == 1
    check r.elapsedMs >= 700
    check r.elapsedMs < 3_000
    check r.disconnected

  test "a silent stream stops cleanly at the moment, not at its read timeout":
    let r = readUntil("silent", 800)
    check r.error == ""
    check r.frames == 1
    check r.elapsedMs >= 700
    check r.elapsedMs < 3_000
    check r.disconnected

  test "a moment already past stops the stream at once":
    let r = readUntil("silent", -1_000)
    check r.error == ""
    check r.elapsedMs < 3_000
    check r.disconnected
