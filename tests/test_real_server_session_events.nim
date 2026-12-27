## A session's event history and its event stream against a real Agent Harbor
## REST server, over the library's native transports: what an activity view
## reads to show one session, and follows to keep it live.
##
## It starts `ah server start` (`nim_agent_harbor/testing/real_server.nim`)
## with authentication on, runs one probe task to its end, and checks that:
##
## - the history (`GET /api/v1/sessions/{id}/events/history`) and the stream
##   (`GET /api/v1/sessions/{id}/events`) both need the client's credentials;
## - the stream opened without a cursor replays the whole history: the same
##   events (type and timestamp), each once, and the history counts exactly
##   those (`total_count`). The order may differ. The history is in time
##   order; the replay is in the order the server stored the events, and it
##   stores a session's account handoff before the user input that calls for
##   it but stamps it after (measured with `ah` 0.6.28, 2026-12-27, 5 ms);
## - the history is in time order;
## - of the history's events only a connection's first may lack an id, and
##   the ids after it are consecutive;
## - a frame after the last event of an ended session has no id and is not in
##   the history, so it is neither counted nor resumed from;
## - a page (`limit`) holds the newest events and says there are more;
## - resuming the stream after an id sends, as its first frame with an id,
##   the event after that id, never one before it.
##
## What a reader may rely on is only that: it counts the replay against the
## history's `total_count` and drops a frame without an id on a resume. The
## ids themselves are not positions to compute with. Measured 2026-12-24 with
## `ah` 0.6.28 on a private server: a probe session's events are numbered
## from 1, a resume resends nothing, and after the last event comes one frame
## without an id, `prevented_halts`, which the history does not hold. An
## earlier server could leave a connection's first event without an id, so
## the test allows that.
##
## `AH_SERVER_BIN` names the server to test; unset, the test fails and says
## so. Native only.

import std/[algorithm, json, os, osproc, sequtils, strutils, times]
import unittest
import nim_agent_harbor
import nim_agent_harbor/testing/real_server

const apiKey = "nim-agent-harbor-events-key"

proc liveClient(server: RealServer; auth: HarborAuth): HarborClient =
  result = newNativeHarborClient(server.baseUrl, auth)
  # A short read deadline: an ended session's stream sends nothing after its
  # replay, and the reads below stop by count before it expires.
  result.frameStreamTransport = nativeHarborFrameStream(timeoutMs = 20_000)

proc gitRepo(dir: string) =
  createDir(dir)
  for args in [@["init", "-q", "-b", "main", dir],
      @["-C", dir, "-c", "user.name=events", "-c", "user.email=events@example.invalid",
        "commit", "-q", "--allow-empty", "-m", "init"]]:
    let p = startProcess("git", args = args, options = {poUsePath, poParentStreams})
    doAssert p.waitForExit() == 0, "git " & args.join(" ")
    p.close()

proc runProbeToItsEnd(client, creator: HarborClient; repoDir: string): string =
  ## Creates a probe task and follows the lifecycle feed until its session
  ## completes; returns the session's id.
  var sessionId = ""
  var frames = 0
  client.followSessionLifecycle(proc(frame: SseFrame): bool =
    inc frames
    if frames == 1:
      let created = creator.createTask(probeTask(repoDir, "events probe"))
      doAssert created.sessionIds.len == 1
      sessionId = created.sessionIds[0]
      return true
    let data = parseJson(frame.data)
    not (data{"kind"}.getStr() == "session_completed" and
      data{"sessionId"}.getStr() == sessionId) and frames < 50)
  sessionId

proc readFrames(client: HarborClient; sessionId: string; count: int;
                after = ""): seq[SseFrame] =
  ## The stream's first `count` frames.
  var frames: seq[SseFrame] = @[]
  client.followSessionEvents(sessionId, proc(frame: SseFrame): bool =
    frames.add frame
    frames.len < count, after = after)
  frames

proc key(event: JsonNode): string =
  ## What identifies an event across the two reads: its type and timestamp.
  event{"type"}.getStr() & "@" & $event{"timestamp"}.getBiggestInt()

suite "real ah-rest-server session event history and stream":
  let binary = serverBinary()

  test "history and stream agree, and the stream resumes after an id":
    if binary.len == 0:
      echo NoServerBinary
      fail()
    else:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let client = server.liveClient(apiKeyAuth(apiKey))
      let creator = newHarborClient(server.baseUrl, nativeTransport(),
        apiKeyAuth(apiKey))
      let repoDir = server.root / "repo"
      gitRepo(repoDir)
      let sessionId = runProbeToItsEnd(client, creator, repoDir)
      check sessionId.len > 0

      # Credentials: both reads are refused without them.
      let anonymous = server.liveClient(HarborAuth(kind: akNone))
      expect HarborError:
        discard anonymous.readEventHistoryJson(sessionId)
      expect HarborError:
        discard anonymous.readFrames(sessionId, 1)

      # A session can still add an event (a final `status`) after its
      # lifecycle says it completed: wait until its history stops growing,
      # so both reads below see the same events.
      var history = client.readEventHistoryJson(sessionId, limit = 200)
      for _ in 0 ..< 20:
        sleep(500)
        let again = client.readEventHistoryJson(sessionId, limit = 200)
        if again["total_count"].getInt() == history["total_count"].getInt():
          break
        history = again
      let total = history["total_count"].getInt()
      let events = history["events"]
      echo "probe session: ", total, " events in its history"
      check total >= 3
      check events.len == total          # the probe's history fits a page
      check not history["has_more"].getBool()

      # The whole replay holds the history's events, each once. Only the
      # first frame may lack an id; the ids after it are consecutive.
      let replay = client.readFrames(sessionId, total)
      check replay.len == total
      var oldestFirst: seq[JsonNode] = @[]
      for i in countdown(events.len - 1, 0): oldestFirst.add events[i]
      check replay.mapIt(key(parseJson(it.data))).sorted ==
        oldestFirst.mapIt(key(it)).sorted
      for p in 1 ..< oldestFirst.len:
        check oldestFirst[p - 1]{"timestamp"}.getBiggestInt() <=
          oldestFirst[p]{"timestamp"}.getBiggestInt()
      var last = -1
      for p in 0 ..< replay.len:
        if replay[p].id.len == 0:
          check p == 0
          continue
        let id = parseInt(replay[p].id)
        if last >= 0: check id == last + 1
        last = id

      # A page holds the newest events and says there are more.
      let page = client.readEventHistoryJson(sessionId, limit = 2)
      check page["events"].len == 2
      check page["has_more"].getBool()
      check page["total_count"].getInt() == total
      check key(page["events"][0]) == key(oldestFirst[^1])

      # Resuming after the next-to-last id: the first frame with an id is
      # the last event, never one the caller already applied. A frame
      # without an id may come first (a running daemon resends the event
      # named by the cursor that way); a reader drops it.
      let cursor = replay[^2].id
      check cursor.len > 0
      var resumed: seq[SseFrame] = @[]
      client.followSessionEvents(sessionId, proc(frame: SseFrame): bool =
        resumed.add frame
        frame.id.len == 0 and resumed.len < 3, after = cursor)
      var firstWithId = -1
      for i, frame in resumed:
        if frame.id.len > 0:
          firstWithId = i
          break
        check i == 0
      check firstWithId >= 0
      if firstWithId >= 0:
        check resumed[firstWithId].id == replay[^1].id
        check resumed[firstWithId].data == replay[^1].data

      # What follows the last event, for three seconds or until the server closes
      # the stream of the ended session, whichever comes first: nothing, or
      # frames that name no id and that the history does not hold.
      var known: seq[string] = @[]
      for event in oldestFirst: known.add key(event)
      var trailing = server.liveClient(apiKeyAuth(apiKey))
      trailing.frameStreamTransport = nativeHarborFrameStream(
        timeoutMs = 20_000, untilEpochMs = int64(epochTime() * 1000) + 3_000)
      var extra: seq[string] = @[]
      var seen = 0
      try:
        trailing.followSessionEvents(sessionId, proc(frame: SseFrame): bool =
          if frame.id.len == 0:
            let event = parseJson(frame.data)
            if key(event) notin known: extra.add event{"type"}.getStr()
            else: inc seen
          else:
            check key(parseJson(frame.data)) in known
            inc seen
          true)
      except HarborError as error:
        # The message is all that tells this end from a failure; asyncdispatch
        # appends its traceback to it.
        if not error.msg.startsWith("Harbor event stream closed by the server"):
          raise
      check seen == total                # the whole replay came before the end
      echo "frames after the last event: ", extra
      for kind in extra: check kind == "prevented_halts"
      check client.readEventHistoryJson(sessionId)["total_count"].getInt() == total
