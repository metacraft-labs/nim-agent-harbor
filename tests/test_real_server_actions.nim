## The writes that drive a session, sent to a real Agent Harbor REST server
## over the library's native transport: a follow-up prompt, an answer to a
## question, a sudo decision, the viewing heartbeat and stop. Each is
## checked for what the server does with it, and each refusal for arriving
## as `HarborActionRefused` with the server's status and reason, never as
## success (Agent Harbor `specs/Agent-Question-Automation.md` AQA-AREQ1-3:
## a refused answer is shown as a failure).
##
## It starts `ah server start` (`nim_agent_harbor/testing/real_server.nim`)
## with authentication on and runs one probe task to its end
## (`probeTask`: an ACP agent whose launch command is `true`, so no model
## runs). A probe session never asks a question or a sudo approval and has
## ended before the first write, so the prompt, answer and decision cases
## here are refusals; an accepted prompt or answer needs a live session held
## on a question, which needs a deterministic way to make one ask (requested
## from Agent Harbor's owners, 2026-12-01).
##
## When no `ah` binary is available the test is skipped with the reason
## printed, so hosts without Agent Harbor stay green. Native only.

import std/[json, os, osproc, strutils, times]
import unittest
import nim_everywhere
import nim_agent_harbor
import nim_agent_harbor/testing/real_server

const apiKey = "nim-agent-harbor-actions-key"

proc liveClient(server: RealServer; auth: HarborAuth): HarborClient =
  result = newNativeHarborClient(server.baseUrl, auth)
  result.frameStreamTransport = nativeHarborFrameStream(timeoutMs = 20_000)

proc gitRepo(dir: string) =
  createDir(dir)
  for args in [@["init", "-q", "-b", "main", dir],
      @["-C", dir, "-c", "user.name=actions", "-c", "user.email=actions@example.invalid",
        "commit", "-q", "--allow-empty", "-m", "init"]]:
    let p = startProcess("git", args = args, options = {poUsePath, poParentStreams})
    doAssert p.waitForExit() == 0, "git " & args.join(" ")
    p.close()

proc runProbeToItsEnd(client: HarborClient; repoDir: string): string =
  ## Creates a probe task and follows the lifecycle feed until its session
  ## completes; returns the session's id.
  var sessionId = ""
  var frames = 0
  client.followSessionLifecycle(proc(frame: SseFrame): bool =
    inc frames
    if frames == 1:
      let created = client.createTask(probeTask(repoDir, "actions probe"))
      doAssert created.sessionIds.len == 1
      sessionId = created.sessionIds[0]
      return true
    let data = parseJson(frame.data)
    not (data{"kind"}.getStr() == "session_completed" and
      data{"sessionId"}.getStr() == sessionId) and frames < 50)
  sessionId

proc refusalOf(body: proc()): ref HarborActionRefused =
  ## The refusal `body` raises; nil when it raises none.
  try:
    body()
  except HarborActionRefused as refused:
    return refused
  nil

suite "real ah-rest-server session actions":
  let binary = serverBinary()

  test "prompt, answer, decide and stop reach the server; refusals are typed":
    if binary.len == 0:
      echo "SKIPPED: no Agent Harbor server binary: `ah` is not on PATH and " &
        "AH_SERVER_BIN is unset"
      skip()
    else:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let client = server.liveClient(apiKeyAuth(apiKey))
      let repoDir = server.root / "repo"
      gitRepo(repoDir)
      let sessionId = runProbeToItsEnd(client, repoDir)
      check sessionId.len > 0

      # Without credentials every write is refused as such.
      let anonymous = server.liveClient(HarborAuth(kind: akNone))
      let unauthorized = refusalOf(proc() =
        discard anonymous.promptSession(sessionId, "follow-up"))
      check unauthorized != nil
      if unauthorized != nil:
        check unauthorized.status == 401

      # A session the server does not have.
      let missing = refusalOf(proc() =
        discard client.promptSession("no-such-session", "follow-up"))
      check missing != nil
      if missing != nil:
        check missing.status == 404

      # A follow-up prompt to a session that has ended is not delivered: the
      # server tries to resume it and cannot (measured 2026-12-01, ah
      # 0.6.17-dev: `200 {accepted: false, stopReason: "delivery_uncertain"}`,
      # "Unsupported agent type" for the probe's ACP agent). It must arrive
      # as a refusal carrying the server's reason, never as accepted. An
      # accepted prompt needs a live session, which a private test server
      # cannot run yet (no agent starts in its sandbox; reported to Agent
      # Harbor's owners 2026-12-01).
      let notDelivered = refusalOf(proc() =
        discard client.promptSession(sessionId, "actions follow-up"))
      check notDelivered != nil
      if notDelivered != nil:
        echo "prompt to an ended session: ", notDelivered.msg
        check notDelivered.status == 200
        check notDelivered.reason.len > 0
        check notDelivered.detail.len > 0

      # An answer to a question the session is not held on.
      let notHeld = refusalOf(proc() =
        discard client.answerQuestion(sessionId, sessionId & ":native-question:1",
          textAnswer("yes")))
      check notHeld != nil
      if notHeld != nil:
        check notHeld.status == 200
        check notHeld.reason == "question_not_held"
        check notHeld.detail.len > 0

      # A sudo decision on a session with no sudo broker armed.
      let noBroker = refusalOf(proc() =
        discard client.decideApproval(sessionId, "1", akSudo, avDeny))
      check noBroker != nil
      if noBroker != nil:
        check noBroker.status == 404

      # The viewing heartbeat is accepted (204, no body), and refused for a
      # session the server does not have.
      check client.markViewing(sessionId) == newJObject()
      let viewingMissing = refusalOf(proc() =
        discard client.markViewing("no-such-session"))
      check viewingMissing != nil
      if viewingMissing != nil:
        check viewingMissing.status == 404

      # Stop is accepted, and the session's report then says it ended.
      discard client.stopSession(sessionId)
      let report = client.fetchTaskReport(sessionId)
      echo "status after stop: ", report.status
      check report.status in ["stopped", "completed", "failed", "cancelled"]

  test "an approval request's verdict needs the person credential":
    # An approval request is created here directly (`POST
    # /api/v1/approval-requests`, as a person may), for the probe session.
    # Its verdict needs agent-harbor's person credential (APR-AREQ6 of
    # `specs/Interactive-Login-Requests.md`): the Agent Harbor desktop app's
    # or the signed-in WebUI's UI credential and an operating-system
    # confirmation of the request. A client with an API key is refused with
    # 403, which must arrive as `HarborActionRefused` carrying the server's
    # reason, and the request stays pending (measured 2026-12-01, ah
    # 0.6.17-dev).
    if binary.len == 0:
      echo "SKIPPED: no Agent Harbor server binary: `ah` is not on PATH and " &
        "AH_SERVER_BIN is unset"
      skip()
    else:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let client = server.liveClient(apiKeyAuth(apiKey))
      let repoDir = server.root / "repo"
      gitRepo(repoDir)
      let sessionId = runProbeToItsEnd(client, repoDir)
      let expires = (now().utc + initDuration(hours = 1)).format(
        "yyyy-MM-dd'T'HH:mm:ss'Z'")
      let created = client.transport.request(newRequest(hmPost,
        server.baseUrl & "/api/v1/approval-requests",
        $(%*{"category": "publication.approve",
             "step": {"kind": "message", "summary": "Send the release note",
                      "counterparty": "list@example.invalid",
                      "text": "v1 is out"},
             "sessionId": sessionId, "expiresAt": expires}),
        @[header("Content-Type", "application/json")] &
          apiKeyAuth(apiKey).authHeaders()))
      check created.status == 200
      let id = parseJson(created.body){"id"}.getStr()
      check id.len > 0

      let refused = refusalOf(proc() =
        discard client.sendApprovalVerdict(id, approve = true))
      check refused != nil
      if refused != nil:
        check refused.status == 403
        check "person credential" in refused.detail

      let after = client.transport.request(newRequest(hmGet,
        server.baseUrl & "/api/v1/approval-requests/" & id, "",
        apiKeyAuth(apiKey).authHeaders()))
      check parseJson(after.body){"status"}.getStr() == "pending"
