## The reads of a session's changes against a real Agent Harbor REST server:
## the review record (`GET /api/v1/sessions/{id}/changes`), the whole diff
## (`…/diff`), one file's diff (`…/diff/{path}`) and one file's bytes
## (`…/files/content/{path}`).
##
## The session's agent is `sh`, which changes one file of a private Git
## folder, adds another in a directory whose name must be encoded, and exits.
## No model, no `mock-agent`, no sandbox (`mockAgentTask` says why).
##
## Every answer is said on the output, status and body, before anything is
## checked, so a server that answers otherwise shows what it does answer.
##
## `AH_SERVER_BIN` names the server to test; unset, the test fails and says
## so. Native only.

import std/[json, os, osproc, sequtils, strutils]
import unittest
import nim_everywhere
import nim_agent_harbor
import nim_agent_harbor/testing/real_server

const
  apiKey = "nim-agent-harbor-changes-key"
  Kept = "kept.txt"
  Added = "a dir/new#1.txt"
  AddedText = "one\ntwo\n"
  Final = ["completed", "failed", "cancelled", "interrupted", "stopped"]

proc git(dir: string; args: varargs[string]) =
  let p = startProcess("git", args = @["-C", dir, "-c", "user.name=changes",
    "-c", "user.email=changes@example.invalid"] & @args,
    options = {poUsePath, poParentStreams})
  doAssert p.waitForExit() == 0, "git " & args.join(" ")
  p.close()

proc changingTask(dir: string): CreateTaskRequest =
  ## `mockAgentTask`'s shape, its agent a shell line that writes the changes.
  result = mockAgentTask(dir, "changes probe", "sh", "")
  result.agents[0].acpStdioLaunchCommand.args = @["-c",
    "cd \"$0\" && printf 'after\\n' > kept.txt && mkdir -p 'a dir' && " &
    "printf 'one\\ntwo\\n' > 'a dir/new#1.txt'", dir]

proc answerTo(transport: HttpTransport; what: string;
              request: HttpRequest): HttpResponse =
  result = transport.request(request)
  echo what, ": ", result.status, " ", result.body[0 ..< min(1500, result.body.len)]

proc paths(diff: JsonNode): seq[string] =
  for file in diff{"files"}.getElems: result.add file{"path"}.getStr

suite "real ah-rest-server session changes":
  test "the review record, the diff, a file's diff and a file's bytes":
    let binary = serverBinary()
    if binary.len == 0:
      echo NoServerBinary
      fail()
    else:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let transport = nativeTransport()
      let client = newHarborClient(server.baseUrl, transport, apiKeyAuth(apiKey))
      let dir = server.root / "repo"
      createDir(dir)
      writeFile(dir / Kept, "before\n")
      git(dir, "init", "-q", "-b", "main")
      git(dir, "add", ".")
      git(dir, "commit", "-q", "-m", "init")

      let created = client.createTask(changingTask(dir))
      require created.sessionIds.len == 1
      let id = created.sessionIds[0]
      var status = ""
      for _ in 0 ..< 600:
        status = client.fetchTaskReport(id).status
        if status in Final: break
        sleep(100)
      echo "session ended as: ", status
      require status in Final
      # The premise of every check below: the agent ran and wrote its files.
      require fileExists(dir / Added)

      let changes = transport.answerTo("changes", client.sessionChangesRequest(id))
      let diff = transport.answerTo("diff", client.sessionDiffRequest(id))
      let fileDiff = transport.answerTo("file diff",
        client.sessionFileDiffRequest(id, Added))
      let content = transport.answerTo("file content",
        client.sessionFileContentRequest(id, Added))

      check changes.status == 200
      check diff.status == 200
      check fileDiff.status == 200
      check content.status == 200
      if changes.status == 200:
        check sessionChangesJsonOf(changes).kind == JObject
      if diff.status == 200:
        let read = sessionDiffJsonOf(diff)
        check read{"subject", "id"}.getStr == id
        check Kept in read.paths
        check Added in read.paths
        check read{"files"}.getElems.allIt(it{"status"}.getStr.len > 0)
      if fileDiff.status == 200:
        let read = sessionFileDiffJsonOf(fileDiff)
        check read{"path"}.getStr == Added
        check "+two" in read{"diff"}.getStr
      if content.status == 200:
        check sessionFileContentOf(content) == AddedText

      # A path the session does not hold is refused, never an empty file.
      let missing = transport.answerTo("missing file",
        client.sessionFileContentRequest(id, "no such file"))
      check missing.status == 404
