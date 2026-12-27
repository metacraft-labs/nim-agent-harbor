## `stop` stops the test server AND what it started, then removes its
## directory (`nim_agent_harbor/testing/real_server.nim`).
##
## A task makes the server run `ah branch create` in a child process, which
## outlives the server: measured with `ah` 0.6.22 (2026-12-07) it was still
## running 4.5 s after the server had exited and been reaped. Removing the
## directory raced its writes ("Directory not empty", codetracer's
## test_ctf_m3_agent_harbor_tui), and the orphan ran on. So each round here
## starts a server, creates a task, waits until the task's `ah branch create`
## is running (Linux: `/proc`; elsewhere a fixed 3 s, as the probe that found
## this waited), stops the server, and checks that nothing whose HOME is the
## server's directory is left running and that the directory is gone.
##
## A real `ah server start`, no doubles; with `AH_SERVER_BIN` unset the case
## fails, as the launcher cannot be checked without the server it launches.

import std/[monotimes, os, osproc, strutils, times, unittest]
import nim_agent_harbor
import nim_agent_harbor/testing/[real_server, server_launch]

const Rounds = 10

proc leftUnder(root: string): seq[string] =
  ## The processes whose environment says HOME is `root`, as "pid command".
  when defined(linux):
    for kind, p in walkDir("/proc"):
      let pid = p.extractFilename
      if pid.len == 0 or not pid[0].isDigit: continue
      try:
        if ("HOME=" & root & "\0") in readFile(p / "environ"):
          result.add pid & " " & readFile(p / "cmdline").replace('\0', ' ').strip
      except CatchableError:
        discard   # gone meanwhile, or not ours to read

proc waitForBranchCreate(root: string): bool =
  ## Until a process whose HOME is `root` runs `ah branch create`: the child
  ## that outlived the server. False if none appeared within 20 s.
  when defined(linux):
    let deadline = getMonoTime() + initDuration(seconds = 20)
    while getMonoTime() < deadline:
      for p in leftUnder(root):
        if " branch create" in p: return true
      sleep(50)
    false
  else:
    sleep(3000)
    true

suite "the test server's stop":
  test "a server stopped right after a task leaves nothing running and no directory":
    let binary = serverBinary()
    if binary.len == 0:
      echo NoServerBinary
      fail()
    if binary.len > 0:
      for round in 1 .. Rounds:
        let server = startServer(binary)
        check execCmd("git init -q " & quoteShell(server.root / "repo") &
          " && git -C " & quoteShell(server.root / "repo") &
          " -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m i") == 0
        let client = newHarborClient(server.baseUrl, nativeTransport())
        discard client.createTask(probeTask(server.root / "repo", "stop probe " & $round))
        check waitForBranchCreate(server.root)
        var raised = ""
        try:
          server.stop()
        except CatchableError as e:
          raised = e.msg
        checkpoint("round " & $round)
        check raised == ""
        check leftUnder(server.root).len == 0
        check not dirExists(server.root)
