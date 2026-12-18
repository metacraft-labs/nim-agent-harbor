## Where the test server publishes the file that says it has finished
## starting (`testing/server_launch.serverReadyFileFor`), on each OS.
##
## The server writes its PID file where the local daemon's discovery looks
## for it (`discovery.daemonPidFilePathFor`): under `$XDG_STATE_HOME` on
## Linux, under `$HOME/Library/Application Support` on macOS. The launcher
## waits for that file, so it must read the same place the server writes. It
## used to wait for the Linux path on every OS, and on a Mac never saw the
## server start: every real-server suite failed there after 60 s.
##
## Pure, no server: the paths are derived from the server's own environment.

import std/unittest
import nim_agent_harbor/discovery
import nim_agent_harbor/testing/server_launch

suite "serverReadyFileFor":
  const root = "/tmp/ah-test-root"
  test "Linux: under the server's own XDG state directory":
    check serverReadyFileFor(dhLinux, root) ==
      root & "/xdg_state_home/agent-harbor/server.pid"
  test "macOS: under the server's own HOME's Application Support":
    check serverReadyFileFor(dhMacos, root) ==
      root & "/Library/Application Support/agent-harbor/server.pid"
  test "this host: the path for the OS the test runs on":
    check serverReadyFile(root) == serverReadyFileFor(thisHostOs(), root)
