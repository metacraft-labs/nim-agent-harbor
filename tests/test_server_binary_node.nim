## The Node harness starts the server `AH_SERVER_BIN` names, never an `ah`
## found on `PATH` (`nim_agent_harbor/testing/real_server_node`). The `ah`
## here is a stand-in that is only looked up; nothing is started.
##
## Run with `nim js -d:nodejs -r` (Node).

when not defined(js):
  {.error: "test_server_binary_node is the JavaScript (Node) harness's test".}

import std/unittest
import nim_agent_harbor/testing/real_server_node

proc makeStandIn(): cstring {.importjs: """
  (() => {
    const fs = require('fs'), path = require('path');
    const dir = fs.mkdtempSync(path.join(require('os').tmpdir(), 'server-binary-'));
    fs.writeFileSync(path.join(dir, 'ah'), '\x23!/bin/sh\nexit 7\n', {mode: 0o700});
    process.env.PATH = dir + path.delimiter + (process.env.PATH || '');
    return dir;
  })(@)""".}
proc setServerBin(value: cstring) {.importjs: "(process.env.AH_SERVER_BIN = #)".}
proc unsetServerBin() {.importjs: "(delete process.env.AH_SERVER_BIN@)".}
proc removeStandIn(dir: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true})".}

suite "the server under test is named explicitly (Node)":
  let dir = makeStandIn()

  test "AH_SERVER_BIN unset: an `ah` first on PATH is not taken":
    unsetServerBin()
    check serverBinaryNode() == ""

  test "AH_SERVER_BIN names the server":
    setServerBin(cstring($dir & "/ah"))
    check serverBinaryNode() == $dir & "/ah"

  removeStandIn(dir)
