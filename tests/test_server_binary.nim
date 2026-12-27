## The server under test is the one `AH_SERVER_BIN` names, never an `ah` found
## on `PATH` (`nim_agent_harbor/testing/real_server`).
##
## The `ah` here is a stand-in: a script that records that it was started and
## exits. A real server would do more than a test about which program is
## started should.

import std/[os, streams, strutils, unittest]
import nim_agent_harbor/testing/[real_server, real_server_cli]

suite "the server under test is named explicitly":
  let dir = getTempDir() / "server-binary-" & $getCurrentProcessId()
  createDir(dir)
  let started = dir / "started"
  let standIn = dir / "ah"
  writeFile(standIn, "#!/bin/sh\n: > " & quoteShell(started) & "\nexit 7\n")
  setFilePermissions(standIn, {fpUserRead, fpUserWrite, fpUserExec})
  let savedBin = getEnv("AH_SERVER_BIN")
  let hadBin = existsEnv("AH_SERVER_BIN")
  let savedPath = getEnv("PATH")
  putEnv("PATH", dir & ":" & savedPath)

  test "AH_SERVER_BIN unset: an `ah` first on PATH is never started":
    delEnv("AH_SERVER_BIN")
    check findExe("ah") == standIn
    check serverBinary() == ""
    let output = newStringStream()
    check runRealServerCli("key", newStringStream(), output) == 1
    check output.data == ""
    check not fileExists(started)

  test "the control: the stand-in does leave its record when it is started":
    check execShellCmd(quoteShell(standIn)) != 0
    check fileExists(started)

  test "AH_SERVER_BIN names the server":
    putEnv("AH_SERVER_BIN", standIn)
    check serverBinary() == standIn

  test "the refusal names the variable":
    check "AH_SERVER_BIN" in NoServerBinary

  putEnv("PATH", savedPath)
  if hadBin: putEnv("AH_SERVER_BIN", savedBin) else: delEnv("AH_SERVER_BIN")
  removeDir(dir)
