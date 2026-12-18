## A streamed event-stream body, fed chunk by chunk (`feedChunk`).
##
## A stream arrives in chunks that cut lines anywhere (Node's are up to
## 64 KiB), and a session's history is megabytes of short lines. `feedChunk`
## feeds a chunk's complete lines to an `SseReader` and keeps the unfinished
## tail for the next chunk. These tests hold it to the format
## (https://html.spec.whatwg.org/multipage/server-sent-events.html#event-stream-interpretation)
## across chunk boundaries, and to a cost that grows with the body, not with
## the size of the chunks it came in: cutting the buffer after every line
## re-copied the rest of the chunk per line, several hundred times the
## chunk's bytes, and a desktop window's main process spent minutes on one
## history.
##
## No mocks: the reader is the library's own, fed real event-stream text.

import std/[monotimes, strutils, times, unittest]
import nim_agent_harbor

proc feedAll(chunks: openArray[string]; stopAfter = -1): seq[SseFrame] =
  ## The frames of `chunks` fed in order, stopping after `stopAfter` frames
  ## when it is not negative.
  var reader = initSseReader()
  var pending = ""
  var frames: seq[SseFrame]
  for chunk in chunks:
    let go = reader.feedChunk(pending, chunk, proc(frame: SseFrame): bool =
      frames.add frame
      stopAfter < 0 or frames.len < stopAfter)
    if not go: break
  frames

proc history(events: int): string =
  ## A history body of `events` events, each a `data:` line of about 100
  ## bytes and the blank line that ends it.
  let payload = "{\"type\":\"log\",\"message\":\"" & repeat('x', 80) & "\"}"
  for i in 0 ..< events:
    result.add "data: " & payload & "\n\n"

proc feedTime(body: string; chunkSize: int): float =
  ## Seconds to feed `body` in chunks of `chunkSize` bytes, the least of
  ## three runs; every event must arrive.
  var chunks: seq[string]
  var at = 0
  while at < body.len:
    chunks.add body[at ..< min(at + chunkSize, body.len)]
    at += chunkSize
  result = Inf
  for _ in 0 ..< 3:
    var reader = initSseReader()
    var pending = ""
    var n = 0
    let t0 = getMonoTime()
    for chunk in chunks:
      discard reader.feedChunk(pending, chunk, proc(frame: SseFrame): bool =
        inc n
        true)
    result = min(result, (getMonoTime() - t0).inNanoseconds.float / 1e9)
    doAssert n == body.count("\n\n")

suite "feedChunk":
  test "lines cut across chunks make the same frames as one whole body":
    let body = "event: changed\ndata: {\"a\":1}\nid: 7\n\n: a comment\n" &
      "data: one\ndata: two\n\n"
    let whole = feedAll([body])
    check whole.len == 2
    check whole[0].event == "changed"
    check whole[0].data == "{\"a\":1}"
    check whole[0].id == "7"
    check whole[1].event == "message"
    check whole[1].data == "one\ntwo"
    # Every cut point, including inside "\n\n" and inside a field name.
    for cut in 1 ..< body.len:
      check feedAll([body[0 ..< cut], body[cut .. ^1]]) == whole
    # One character at a time.
    var chars: seq[string]
    for c in body: chars.add $c
    check feedAll(chars) == whole

  test "CRLF line ends, the CR in one chunk and the LF in the next":
    check feedAll(["data: x\r", "\n\r", "\n"]) ==
      @[SseFrame(event: "message", data: "x", id: "")]

  test "an unfinished last line is kept for the next chunk, not fed":
    var reader = initSseReader()
    var pending = ""
    var frames: seq[SseFrame]
    let onFrame = proc(frame: SseFrame): bool =
      frames.add frame
      true
    check reader.feedChunk(pending, "data: par", onFrame)
    check pending == "data: par"
    check frames.len == 0
    check reader.feedChunk(pending, "tial\n\n", onFrame)
    check pending == ""
    check frames == @[SseFrame(event: "message", data: "partial", id: "")]

  test "false from the callback stops feeding, in the middle of a chunk":
    let frames = feedAll(["data: 1\n\ndata: 2\n\ndata: 3\n\n"], stopAfter = 2)
    check frames.len == 2
    check frames[1].data == "2"

  test "the cost follows the body, not the size of the chunks it came in":
    # The same 2 MB history in 16 KiB and in 64 KiB chunks: linear work takes
    # the same time either way; the per-line cut copies about a chunk per
    # line, so 4x the chunk is about 4x the time. The bound sits between
    # them, with a floor for timer noise on a fast run.
    let body = history(20_000)
    let small = feedTime(body, 16 * 1024)
    let large = feedTime(body, 64 * 1024)
    checkpoint "16 KiB chunks: " & formatFloat(small * 1000, ffDecimal, 1) &
      " ms, 64 KiB chunks: " & formatFloat(large * 1000, ffDecimal, 1) & " ms"
    check large < 2 * small + 0.05
