## The test server launcher reports the server up only once its daemon has
## finished starting (`nim_agent_harbor/testing/real_server.nim`).
##
## `ah server start` answers `/healthz` while its daemon is still starting:
## measured with `ah` 0.6.17 on a slower host (2026-11-29), REST accepted a
## task 2 s before the daemon's startup completed, so the session launched
## before the recording aggregator listened; 12 s later the daemon judged it
## stale and marked it interrupted ("no recorder reconnected after the
## daemon restarted"), after the session had already failed. Tests that
## create a session at once then read events no fast host ever writes. The
## daemon publishes its PID file (`server.pid` under its state directory)
## when its startup is complete; the launcher waits for it.
##
## A real `ah server start`, no doubles. Without an `ah` binary the case
## fails: the launcher cannot be checked without the server it launches.

import std/[os, unittest]
import nim_agent_harbor/testing/[real_server, server_launch]

suite "the test server launcher":
  test "the server is reported up once its daemon has finished starting":
    let binary = serverBinary()
    doAssert binary.len > 0,
      "no Agent Harbor server binary: `ah` is not on PATH and AH_SERVER_BIN is unset"
    let server = startServer(binary)
    defer: server.stop()
    check fileExists(serverReadyFile(server.root))
