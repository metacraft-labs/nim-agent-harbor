## `mockAgentBinary` (`nim_agent_harbor/testing/real_server`): the
## `mock-agent` a live test runs, named by `MOCK_AGENT_BIN` or found on `PATH`.
## A variable that names a missing or non-executable file is "", so the test
## that asked reports mock-agent missing rather than starting a task with it.

import std/[os, unittest]
import nim_agent_harbor/testing/real_server

suite "mockAgentBinary":
  let dir = getTempDir() / "mock-agent-binary-" & $getCurrentProcessId()
  createDir(dir)
  let runnable = dir / "mock-agent"
  writeFile(runnable, "#!/bin/sh\nexit 0\n")
  setFilePermissions(runnable, {fpUserRead, fpUserWrite, fpUserExec})
  let notRunnable = dir / "not-runnable"
  writeFile(notRunnable, "")
  setFilePermissions(notRunnable, {fpUserRead, fpUserWrite})
  let savedBin = getEnv("MOCK_AGENT_BIN")
  let savedPath = getEnv("PATH")

  test "MOCK_AGENT_BIN naming a runnable file is that file":
    putEnv("MOCK_AGENT_BIN", runnable)
    check mockAgentBinary() == runnable

  test "MOCK_AGENT_BIN naming a missing file is none":
    putEnv("MOCK_AGENT_BIN", dir / "no-such-mock-agent")
    check mockAgentBinary() == ""

  test "MOCK_AGENT_BIN naming a file that cannot be run is none":
    putEnv("MOCK_AGENT_BIN", notRunnable)
    check mockAgentBinary() == ""

  test "a missing MOCK_AGENT_BIN is not replaced by one on PATH":
    putEnv("PATH", dir & ":" & savedPath)
    putEnv("MOCK_AGENT_BIN", dir / "no-such-mock-agent")
    check mockAgentBinary() == ""

  test "without MOCK_AGENT_BIN, the one on PATH":
    putEnv("PATH", dir & ":" & savedPath)
    delEnv("MOCK_AGENT_BIN")
    check mockAgentBinary() == runnable

  putEnv("PATH", savedPath)
  if savedBin.len > 0: putEnv("MOCK_AGENT_BIN", savedBin) else: delEnv("MOCK_AGENT_BIN")
  removeDir(dir)
