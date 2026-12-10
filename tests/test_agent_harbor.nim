## The fake HTTP peer isolates serialization and error handling without model/network
## nondeterminism. These are protocol unit tests, not live Harbor E2E evidence.
import std/json
import std/strutils
import unittest
import nim_everywhere
import nim_agent_harbor

suite "nim-agent-harbor":
  test "standalone session wire contract is distinct from task creation":
    let node = sessionToJson(CreateSessionRequest(prompt: "first user turn",
      workspacePath: "/work/project", agent: defaultAgent(), output: defaultOutput(),
      sandbox: defaultSandbox()))
    check node["prompt"].getStr() == "first user turn"
    check node["workspace_path"].getStr() == "/work/project"
    check node["output"]["nonInteractive"].getBool() == false
    check node.hasKey("agent")
    check not node.hasKey("agents")
    check not node.hasKey("task_id")
    check sessionResponseFromJson(%*{"session_id": "real", "status": "queued"}).sessionId == "real"
    expect HarborError:
      discard sessionResponseFromJson(%*{"task_id": "not-a-session"})

  test "agent_harbor_client_task_request_roundtrip":
    let client = newHarborClient("http://localhost:18080",
      fakeHarborTransport(apiKey = "test"), apiKeyAuth("test"))
    let response = client.createTask(CreateTaskRequest(
      tenantId: "acme",
      projectId: "storefront",
      prompt: "fix tests",
      repo: RepoConfig(mode: "git", url: "git@example.com/repo.git", branch: "main"),
      runtime: defaultRuntime(),
      workspacePath: "/tmp/repo",
      workingCopyMode: "git_worktree",
      executionHostId: "executor-a",
      sandbox: SandboxConfig(
        mode: "static",
        allowNetwork: true,
        blacklistPaths: @["~/.ssh"],
        limits: SandboxLimits(pidsMax: 2048, memoryMax: "4G")),
      delivery: DeliveryConfig(mode: "pr", targetBranch: "main"),
      agents: @[AgentConfig(
        agent: AgentSoftware(software: "acp", version: "latest"),
        model: "mock",
        count: 1,
        settings: %*{"maxTokens": 8000},
        acpStdioLaunchCommand: AcpStdioLaunchCommand(binary: "mock-agent", args: @["--scenario", "turn.json"]))],
      output: defaultOutput(),
      llmProvider: LlmProviderConfig(apiStyle: "openai", baseUrl: "https://api.openai.com/v1", model: "gpt-5"),
      labels: %*{"priority": "p2"}))
    check response.taskId == "task-1"
    check response.sessionIds == @["session-1"]
    check response.links.events.endsWith("/events")

    let camelResponse = taskResponseFromJson(%*{
      "taskId": "task-camel",
      "sessionIds": ["session-camel"],
      "status": "queued"
    })
    check camelResponse.taskId == "task-camel"
    check camelResponse.sessionIds == @["session-camel"]

    let wrappedResponse = taskResponseFromJson(%(
      "{\"task_id\":\"task-wrapped\",\"session_ids\":[\"session-wrapped\"],\"status\":\"queued\"}"))
    check wrappedResponse.taskId == "task-wrapped"
    check wrappedResponse.sessionIds == @["session-wrapped"]

    let accepted = client.sendPrompt("session-1", @[harborTextBlock("continue")])
    check accepted.accepted
    check accepted.sessionId == "session-1"

  test "API-key auth is sent as Authorization: ApiKey":
    check apiKeyAuth("k").authHeaders() == @[header("Authorization", "ApiKey k")]
    let transport = fakeHarborTransport(apiKey = "k")
    let legacy = transport.request(newRequest(hmGet,
      "http://localhost:18080/api/v1/sessions/session-1/report", "",
      @[header("X-API-Key", "k")]))
    check legacy.status == 401
    let wrongKey = newHarborClient("http://localhost:18080", transport,
      apiKeyAuth("other"))
    expect HarborError:
      discard wrongKey.sendPrompt("session-1", @[harborTextBlock("continue")])

  test "prompt rejection preserves actual Unicode budget and durable boundary metadata":
    let rejected = promptAcceptedFromJson(%* {"sessionId":"live", "accepted":false,
      "operationId":newJNull(), "stopReason":"context_limit", "limitChars":16000,
      "currentChars":12000, "remainingChars":4000, "usedChars":16004, "overLimitBy":4})
    check not rejected.accepted
    check rejected.operationId == ""
    check rejected.noOperation
    check rejected.stopReason == "context_limit"
    check rejected.limitChars == 16000
    check rejected.currentChars == 12000
    check rejected.remainingChars == 4000
    check rejected.usedChars == 16004
    check rejected.overLimitBy == 4
    check rejected.operationIdPresent
    var omitted = %* {"sessionId":"live", "accepted":false,
      "stopReason":"context_limit", "limitChars":16000, "currentChars":12000,
      "remainingChars":4000, "usedChars":16004, "overLimitBy":4}
    check promptAcceptedFromJson(omitted).noOperation
    check not promptAcceptedFromJson(omitted).operationIdPresent
    let noSession = parseJson($omitted)
    noSession.delete("sessionId")
    check not promptAcceptedFromJson(noSession).noOperation
    for malformed in [%42, %true, %* {"unexpected":"object"}, %""]:
      let invalid = parseJson($omitted)
      invalid["deliveryState"] = malformed
      check not promptAcceptedFromJson(invalid).noOperation
      check promptAcceptedFromJson(invalid).deliveryStatePresent
    let nullState = parseJson($omitted)
    nullState["deliveryState"] = newJNull()
    check promptAcceptedFromJson(nullState).noOperation
    omitted["remainingChars"] = %3999
    check not promptAcceptedFromJson(omitted).noOperation
    let uncertain = promptAcceptedFromJson(%* {"accepted":false, "operationId":"actual-operation",
      "deliveryState":"uncertain", "stopReason":"delivery_uncertain"})
    check not uncertain.noOperation
    check uncertain.operationId == "actual-operation"
    check uncertain.deliveryState == "uncertain"
    check uncertain.remainingChars == -1
    check not promptAcceptedFromJson(%* {"accepted":false,"stopReason":"context_limit"}).noOperation
    check not promptAcceptedFromJson(%* {"accepted":false,"operationId":"","stopReason":"context_limit"}).noOperation

  test "task request serializes workspace sandbox delivery and agent settings":
    let node = taskToJson(CreateTaskRequest(
      prompt: "fix tests",
      repo: RepoConfig(mode: "git", url: "git@example.com/repo.git", branch: "main"),
      runtime: defaultRuntime(),
      workspacePath: "/tmp/repo",
      workingCopyMode: "git_worktree",
      executionHostId: "executor-a",
      sandbox: defaultSandbox(),
      delivery: DeliveryConfig(mode: "branch", targetBranch: "main"),
      agents: @[AgentConfig(
        agent: AgentSoftware(software: "acp", version: "latest"),
        model: "mock",
        count: 1,
        settings: %*{"temperature": 0},
        acpStdioLaunchCommand: AcpStdioLaunchCommand(binary: "mock-agent", args: @["--stdio"]))],
      output: defaultOutput(),
      labels: newJObject()))
    check node["prompt"].getStr() == "fix tests"
    check node["workspace_path"].getStr() == "/tmp/repo"
    check node["working_copy_mode"].getStr() == "git_worktree"
    check node["workspace"]["executionHostId"].getStr() == "executor-a"
    check node["sandbox"]["debug"].getBool()
    check node["sandbox"]["mode"].getStr() == "dynamic"
    check not node["sandbox"].hasKey("tmpfs-size")
    check not node["sandbox"].hasKey("limits")
    check not node["sandbox"].hasKey("allow-network")
    check node["delivery"]["mode"].getStr() == "branch"
    check node["agents"][0]["type"].getStr() == "acp"
    check node["agents"][0]["version"].getStr() == "latest"
    check node["agents"][0]["settings"]["model"].getStr() == "mock"
    check node["agents"][0]["settings"]["temperature"].getInt() == 0
    check node["agents"][0]["acpStdioLaunchCommand"]["binary"].getStr() == "mock-agent"

  test "reads and subscribes to session events endpoint":
    let client = newHarborClient("http://localhost:18080", fakeHarborTransport())
    let events = client.readSessionEvents("session-1", EventsQuery(types: @["workspace", "thought"], sort: "asc"))
    check events.len == 5
    check events[0].kind == hekWorkspace
    check events[0].status == "provisioning"
    check events[1].mountPath == "/tmp/ah-workspace"
    check events[2].kind == hekThought
    check events[3].kind == hekToolUse
    check events[3].toolExecutionId == "tool-1"
    check events[4].kind == hekDelivery
    check events[4].deliveryMode == "pr"

    var seen: seq[HarborEventKind] = @[]
    client.subscribeSessionEvents("session-1", proc(event: HarborEvent) =
      seen.add event.kind)
    check seen == @[hekWorkspace, hekWorkspace, hekThought, hekToolUse, hekDelivery]

  test "reads paginated event history":
    let client = newHarborClient("http://localhost:18080", fakeHarborTransport())
    let history = client.readEventHistory("session-1", EventHistoryQuery(limit: 2))
    check history.events.len == 2
    check history.events[0].kind == hekFileEdit
    check history.events[0].filePath == "src/app.nim"
    check history.events[1].kind == hekToolResult
    check history.oldestTimestamp == 1714300002

    let wrappedHistory = eventHistoryFromJson(%(
      "{\"events\":[{\"type\":\"diff\",\"file_path\":\"src/app.nim\"}],\"has_more\":false,\"total_count\":1}"))
    check wrappedHistory.events.len == 1
    check wrappedHistory.events[0].kind == hekDiff
    check wrappedHistory.events[0].filePath == "src/app.nim"
    check wrappedHistory.totalCount == 1

    let arrayHistory = eventHistoryFromJson(%*[
      {"type": "workspace", "mountPath": "/tmp/agent"}
    ])
    check arrayHistory.events.len == 1
    check arrayHistory.events[0].kind == hekWorkspace

  test "reads the latest task report for a session":
    let client = newHarborClient("http://localhost:18080",
      fakeHarborTransport())
    let report = client.fetchTaskReport("session-1")

    check report.taskId == ""
    check report.sessionIds == @["session-1"]
    check report.workspacePath == "/tmp/ah-workspace"
    check report.workingCopyMode == "isolated"
    check report.status == "queued"
    check report.raw{"task", "prompt"}.getStr() == "authentication probe"
    check fakeHarborTransport().request(newRequest(hmGet,
      "http://localhost:18080/api/v1/sessions/session-1/report")).status == 404

  test "failed session refreshes expose HTTP status and response body":
    for status in [401, 404, 503]:
      let failureStatus = status
      let transport: HttpTransport = proc(req: HttpRequest): HttpResponse =
        check req.httpMethod == hmGet
        check req.url == "http://localhost:18080/api/v1/sessions/session-1"
        HttpResponse(status: failureStatus, body: "refresh refused")
      let client = newHarborClient("http://localhost:18080", transport)
      try:
        discard client.fetchTaskReport("session-1")
        check false
      except HarborError as error:
        check $status in error.msg
        check "refresh refused" in error.msg

  test "session refresh transport failures propagate":
    let transport: HttpTransport = proc(req: HttpRequest): HttpResponse =
      raise newException(IOError, "connection lost")
    let client = newHarborClient("http://localhost:18080", transport)
    expect IOError:
      discard client.fetchTaskReport("session-1")

  test "SSE data lines parse as typed events":
    let events = parseSseEvents("event: message\ndata: {\"type\":\"log\",\"message\":\"Running tests\",\"ts\":\"now\"}\n\n")
    check events.len == 1
    check events[0].kind == hekLog
    check events[0].message == "Running tests"

  test "harbor content blocks are owned by Harbor":
    let item = contentBlockFromJson(%*{"type": "resource", "uri": "file:///tmp/repo", "mimeType": "text/plain"})
    check item.kind == hcbResource
    check item.uri == "file:///tmp/repo"
    check contentBlockToJson(harborTextBlock("owned"))["text"].getStr() == "owned"

  # Under the JS target `int` is 32 bits, and std/json's `getInt` raises a
  # RangeDefect on a wire integer past 2^31-1. Each reader holds such a value
  # to the 32-bit range on every target, so native and JS builds agree.
  test "event line counts past the int range read as the 32-bit bounds":
    for (wire, expected) in [("10000000000", int(high(int32))),
                             ("-10000000000", int(low(int32)))]:
      let event = eventFromJson(parseJson("{\"type\": \"file_edit\", " &
        "\"lines_added\": " & wire & ", \"lines_removed\": " & wire & "}"))
      check event.kind == hekFileEdit
      check event.linesAdded == expected
      check event.linesRemoved == expected

  test "event history counts past the int range read as the 32-bit bounds":
    for (wire, expected) in [("10000000000", int(high(int32))),
                             ("-10000000000", int(low(int32)))]:
      for key in ["total_count", "totalCount"]:
        let history = eventHistoryFromJson(parseJson("{\"events\": [], \"" &
          key & "\": " & wire & "}"))
        check history.totalCount == expected

  test "context-limit fields past the int range read as the 32-bit bounds":
    for (wire, expected) in [("10000000000", int(high(int32))),
                             ("-10000000000", int(low(int32)))]:
      let response = promptAcceptedFromJson(parseJson("{\"accepted\": false, " &
        "\"limitChars\": " & wire & ", \"usedChars\": " & wire &
        ", \"currentChars\": " & wire & ", \"remainingChars\": " & wire &
        ", \"overLimitBy\": " & wire & "}"))
      check response.limitChars == expected
      check response.usedChars == expected
      check response.currentChars == expected
      check response.remainingChars == expected
      check response.overLimitBy == expected

  test "a quota rejection is judged on the wire values, not the clamped ones":
    # Clamped, usedChars (2147483647) - limitChars (2147483637) == overLimitBy
    # (10) would look consistent; on the wire values it is not.
    let inconsistent = promptAcceptedFromJson(parseJson("""{"sessionId": "live",
      "accepted": false, "stopReason": "context_limit", "limitChars": 2147483637,
      "currentChars": 0, "remainingChars": 0, "usedChars": 10000000000,
      "overLimitBy": 10}"""))
    check not inconsistent.noOperation
    check inconsistent.usedChars == int(high(int32))
    # A consistent rejection past the int range is a rejection on every target.
    let consistent = promptAcceptedFromJson(parseJson("""{"sessionId": "live",
      "accepted": false, "stopReason": "context_limit", "limitChars": 10000000000,
      "currentChars": 10000000000, "remainingChars": 0, "usedChars": 10000000004,
      "overLimitBy": 4}"""))
    check consistent.noOperation
    check consistent.overLimitBy == 4

proc quotaRejection(limit, used, current, remaining, over: int64): JsonNode =
  ## A complete `context_limit` refusal carrying the given quota.
  %*{"sessionId": "live", "accepted": false, "stopReason": "context_limit",
    "limitChars": limit, "usedChars": used, "currentChars": current,
    "remainingChars": remaining, "overLimitBy": over}

suite "the wire shapes of requests and answers":
  test "content blocks keep their kind, URI, MIME type and data":
    for (wire, kind) in [("text", hcbText), ("image", hcbImage),
                         ("audio", hcbAudio), ("resource", hcbResource),
                         ("resource_link", hcbResource)]:
      check contentBlockFromJson(%*{"type": wire}).kind == kind
    check contentBlockFromJson(newJObject()).kind == hcbText
    var image = harborImageBlock("file:///shot.png", "image/png")
    image.data = "iVBORw0KGgo="
    let node = contentBlockToJson(image)
    check node == %*{"type": "image", "uri": "file:///shot.png",
      "mimeType": "image/png", "data": "iVBORw0KGgo="}
    check contentBlockFromJson(node) == image
    # Empty optional fields stay off the wire.
    check contentBlockToJson(harborAudioBlock("file:///a.wav")) ==
      %*{"type": "audio", "uri": "file:///a.wav"}

  test "a task request leaves the caller's agent settings unchanged":
    let settings = %*{"temperature": 0}
    let node = taskToJson(CreateTaskRequest(agents: @[AgentConfig(
      agent: AgentSoftware(software: "acp", version: "latest"), model: "mock",
      count: 1, settings: settings)]))
    check node["agents"][0]["settings"] == %*{"temperature": 0, "model": "mock"}
    check settings == %*{"temperature": 0}

  test "an agent's display name is sent only when it has one":
    let agent = AgentConfig(agent: AgentSoftware(software: "acp", version: "latest"),
      count: 1)
    check not taskToJson(CreateTaskRequest(agents: @[agent]))["agents"][0].hasKey(
      "display_name")
    var named = agent
    named.displayName = "reviewer"
    check taskToJson(CreateTaskRequest(agents: @[named]))["agents"][0][
      "display_name"].getStr() == "reviewer"

  test "every sandbox setting has its own key, and unset ones are left out":
    let full = taskToJson(CreateTaskRequest(sandbox: SandboxConfig(
      mode: "static", allowNetwork: true, containers: true, vm: true,
      allowKvm: true, debug: true, rwPaths: @["/rw"], overlayPaths: @["/ov"],
      blacklistPaths: @["/bl"], tmpfsSize: "1G",
      limits: SandboxLimits(pidsMax: 64, memoryMax: "4G", memoryHigh: "3G",
        cpuMax: "200000 100000", ioMax: "8:0 rbps=1048576"))))
    check full["sandbox"] == %*{"mode": "static", "allow-network": true,
      "containers": true, "vm": true, "allow-kvm": true, "debug": true,
      "rw-paths": ["/rw"], "overlay-paths": ["/ov"], "blacklist-paths": ["/bl"],
      "tmpfs-size": "1G", "limits": {"pids-max": 64, "memory-max": "4G",
        "memory-high": "3G", "cpu-max": "200000 100000",
        "io-max": "8:0 rbps=1048576"}}
    check taskToJson(CreateTaskRequest(sandbox: SandboxConfig(mode: "dynamic")))[
      "sandbox"] == %*{"mode": "dynamic"}
    check not taskToJson(CreateTaskRequest()).hasKey("sandbox")

  test "a task request's repo, runtime and LLM provider":
    let bare = taskToJson(CreateTaskRequest(prompt: "p",
      repo: RepoConfig(mode: "none"),
      runtime: RuntimeConfig(kind: "devcontainer", devcontainerPath: ".devcontainer",
        cpu: 2, memoryMiB: 512)))
    # An empty URL is absent, not "": Harbor parses it as a URL.
    check bare["repo"] == %*{"mode": "none", "branch": "", "commit": ""}
    check bare["runtime"] == %*{"type": "devcontainer",
      "devcontainerPath": ".devcontainer", "resources": {"cpu": 2, "memoryMiB": 512}}
    check not bare.hasKey("llmProvider")
    let provider = taskToJson(CreateTaskRequest(llmProvider: LlmProviderConfig(
      apiStyle: "openai", baseUrl: "https://llm.example/v1", apiKey: "sk", model: "m")))
    check provider["llmProvider"] == %*{"apiStyle": "openai",
      "baseUrl": "https://llm.example/v1", "apiKey": "sk", "model": "m"}

  test "a standalone session request carries its labels when it has them":
    let labelled = sessionToJson(CreateSessionRequest(prompt: "p",
      agent: defaultAgent(), labels: %*{"team": "core"}))
    check labelled["labels"] == %*{"team": "core"}
    check not sessionToJson(CreateSessionRequest(prompt: "p",
      agent: defaultAgent())).hasKey("labels")

  test "a task answer's status and links":
    let response = taskResponseFromJson(%*{"task_id": "t", "session_ids": ["s"],
      "status": "queued", "links": {"self": "/self", "events": "/events",
        "logs": "/logs"}})
    check response.status == "queued"
    check response.links == LinkSet(self: "/self", events: "/events", logs: "/logs")

  test "a prompt answer without accepted is not accepted":
    check not promptAcceptedFromJson(%*{"sessionId": "s"}).accepted

  test "a quota field that is not an integer reads as absent (-1)":
    let response = promptAcceptedFromJson(%*{"accepted": false,
      "limitChars": "16000", "usedChars": 1.5, "currentChars": true,
      "remainingChars": newJNull(), "overLimitBy": [4]})
    check response.limitChars == -1
    check response.usedChars == -1
    check response.currentChars == -1
    check response.remainingChars == -1
    check response.overLimitBy == -1
    check eventFromJson(%*{"type": "file_edit", "lines_added": "5"}).linesAdded == 0

  test "a quota rejection must be complete and consistent":
    # Consistent: over the limit by exactly overLimitBy, and remainingChars is
    # what the current text leaves, or 0 when nothing is held yet.
    check promptAcceptedFromJson(quotaRejection(100, 104, 100, 0, 4)).noOperation
    check promptAcceptedFromJson(quotaRejection(100, 101, 0, 100, 1)).noOperation
    check promptAcceptedFromJson(quotaRejection(100, 101, 0, 0, 1)).noOperation
    # A zero limit, a use that does not pass the limit, a use below the
    # current text, or a remainder that matches neither reading: no rejection.
    check not promptAcceptedFromJson(quotaRejection(0, 5, 0, 0, 5)).noOperation
    check not promptAcceptedFromJson(quotaRejection(100, 100, 100, 0, 0)).noOperation
    check not promptAcceptedFromJson(quotaRejection(100, 150, 200, 0, 50)).noOperation
    check not promptAcceptedFromJson(quotaRejection(100, 101, 0, 50, 1)).noOperation

  test "a consistent quota is no rejection without the context-limit refusal":
    let otherReason = quotaRejection(100, 104, 100, 0, 4)
    otherReason["stopReason"] = %"delivery_uncertain"
    check not promptAcceptedFromJson(otherReason).noOperation
    let notBool = quotaRejection(100, 104, 100, 0, 4)
    notBool["accepted"] = %"false"
    check not promptAcceptedFromJson(notBool).noOperation
    let delivered = quotaRejection(100, 104, 100, 0, 4)
    delivered["operationId"] = %"op-1"
    check not promptAcceptedFromJson(delivered).noOperation

  test "every event type reads as its kind, and an unknown one as hekUnknown":
    for (wire, kind) in [("log", hekLog), ("thought", hekThought),
        ("tool_use", hekToolUse), ("tool_result", hekToolResult),
        ("file_edit", hekFileEdit), ("diff", hekDiff), ("workspace", hekWorkspace),
        ("workspace_ready", hekWorkspace), ("delivery", hekDelivery),
        ("llm_request", hekLlmRequest), ("sub_agent", hekSubAgent),
        ("status", hekStatus), ("something_new", hekUnknown)]:
      check eventFromJson(%*{"type": wire}).kind == kind
    check eventFromJson(newJObject()).kind == hekUnknown

  test "an event's fields are read under each of their wire names":
    check eventFromJson(%*{"type": "thought", "thought": "reading"}).message == "reading"
    check eventFromJson(%*{"type": "log", "message": "m", "thought": "t"}).message == "m"
    check eventFromJson(%*{"type": "diff", "path": "src/a.nim"}).filePath == "src/a.nim"
    check eventFromJson(%*{"type": "workspace", "mount_path": "/m"}).mountPath == "/m"
    check eventFromJson(%*{"type": "workspace", "workspace_path": "/w"}).mountPath == "/w"
    check eventFromJson(%*{"type": "workspace",
      "working_copy_mode": "overlay"}).workingCopyMode == "overlay"
    let edit = eventFromJson(%*{"type": "file_edit", "lines_added": 5,
      "lines_removed": 1, "timestamp": 1714300003000'i64})
    check edit.linesAdded == 5
    check edit.linesRemoved == 1
    check edit.timestamp == 1714300003000'i64

  test "event history reads both spellings, and counts its events by default":
    let camel = eventHistoryFromJson(%*{"events": [{"type": "log"}],
      "hasMore": true, "oldestTimestamp": 42, "totalCount": 7})
    check camel.hasMore
    check camel.oldestTimestamp == 42
    check camel.totalCount == 7
    check eventHistoryFromJson(%*{"events": [], "has_more": true}).hasMore
    check eventHistoryFromJson(%*{"events": [{"type": "log"},
      {"type": "log"}]}).totalCount == 2

proc answering(status: int; body: string; sent: ref seq[HttpRequest]): HttpTransport =
  ## A transport that records each request in `sent` and answers `status`
  ## with `body`.
  result = proc(req: HttpRequest): HttpResponse =
    sent[].add req
    HttpResponse(status: status, body: body)

suite "creating and prompting over the client":
  test "a task refused with a status outside 2xx raises":
    let sent = new seq[HttpRequest]
    let client = newHarborClient("http://harbor.test",
      answering(300, """{"task_id":"t"}""", sent))
    expect HarborError:
      discard client.createTask(CreateTaskRequest(prompt: "p", labels: newJObject()))

  test "a standalone session is created on the sessions route":
    let sent = new seq[HttpRequest]
    let client = newHarborClient("http://harbor.test/",
      answering(201, """{"session_id":"s-1","status":"queued"}""", sent))
    let created = client.createSession(CreateSessionRequest(prompt: "first turn",
      agent: defaultAgent(), sandbox: defaultSandbox()))
    check created.sessionId == "s-1"
    check created.status == "queued"
    check sent[].len == 1
    check sent[][0].httpMethod == hmPost
    check sent[][0].url == "http://harbor.test/api/v1/sessions"
    check parseJson(sent[][0].body)["prompt"].getStr() == "first turn"

  test "a session without a prompt is refused before it is sent, and a refusal raises":
    let sent = new seq[HttpRequest]
    let client = newHarborClient("http://harbor.test",
      answering(400, """{"session_id":"s-1"}""", sent))
    expect HarborError:
      discard client.createSession(CreateSessionRequest(prompt: " \n",
        agent: defaultAgent(), sandbox: defaultSandbox()))
    check sent[].len == 0
    expect HarborError:
      discard client.createSession(CreateSessionRequest(prompt: "p",
        agent: defaultAgent(), sandbox: defaultSandbox()))
    check sent[].len == 1

  test "a session with no sandbox setting is sent without a sandbox key":
    # As in a task request, and as with labels: an unset sandbox has no key,
    # so the session runs with the sandbox off. A set one is still sent.
    let sent = new seq[HttpRequest]
    let client = newHarborClient("http://harbor.test",
      answering(201, """{"session_id":"s-1","status":"queued"}""", sent))
    let created = client.createSession(CreateSessionRequest(
      prompt: "first turn", agent: defaultAgent()))
    check created.sessionId == "s-1"
    check sent[].len == 1
    let body = parseJson(sent[][0].body)
    check not body.hasKey("sandbox")
    check body["prompt"].getStr() == "first turn"
    check body["agent"]["type"].getStr() == "acp"
    discard client.createSession(CreateSessionRequest(prompt: "first turn",
      agent: defaultAgent(), sandbox: defaultSandbox()))
    check parseJson(sent[][1].body)["sandbox"] == %*{"mode": "dynamic", "debug": true}

  test "a prompt's text blocks are joined by newlines, and only text is sent":
    let sent = new seq[HttpRequest]
    let client = newHarborClient("http://harbor.test",
      answering(202, """{"sessionId":"s-1","accepted":true}""", sent))
    discard client.sendPrompt("s-1", @[harborTextBlock("one"), harborTextBlock("two")])
    check sent[][0].url == "http://harbor.test/api/v1/sessions/s-1/prompt"
    check parseJson(sent[][0].body) == %*{"prompt": "one\ntwo"}
    expect HarborError:
      discard client.sendPrompt("s-1", @[harborImageBlock("file:///shot.png")])
    check sent[].len == 1

  test "a refused prompt raises even when its body reads as an answer":
    let sent = new seq[HttpRequest]
    let client = newHarborClient("http://harbor.test",
      answering(500, """{"sessionId":"s-1","accepted":true}""", sent))
    expect HarborError:
      discard client.sendPrompt("s-1", @[harborTextBlock("continue")])
