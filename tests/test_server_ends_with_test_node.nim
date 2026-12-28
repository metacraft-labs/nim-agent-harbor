## The watcher of `testing/real_server_node` (`watchFromHere`): a Node test
## that ends without `stopNode` takes its server with it, and lets go of its
## output. The Node twin of `test_server_ends_with_test`.
##
## No server and no `ah`: the watched group is a `sleep` and its own child. The
## test that ends is this same module, run again with an argument.
##
## Run with `nim js -d:nodejs -r` (Node).

when not defined(js):
  {.error: "test_server_ends_with_test_node is the JavaScript (Node) harness's test".}

import std/unittest
import nim_agent_harbor/testing/real_server_node

proc argument(at: int): cstring {.importjs: "(process.argv[2 + #] || '')".}
proc tempRoot(): cstring {.importjs:
  "require('fs').mkdtempSync(require('path').join(require('os').tmpdir(), 'ahw'))@".}
proc exists(path: cstring): bool {.importjs: "require('fs').existsSync(#)".}
proc removeTree(path: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true, force: true})".}
proc sleepSync(ms: int) {.importjs:
  "Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, #)".}
proc endGroup(pgid: int) {.importjs:
  "((p) => { try { process.kill(-p, 'SIGKILL'); } catch (e) {} })(#)".}
proc groupAlive(pgid: int): bool {.importjs:
  "((p) => { try { process.kill(-p, 0); return true; } catch (e) { return e.code !== 'ESRCH'; } })(#)".}
proc startWatched(output: cstring): int {.importjs: """
  ((output) => {
    const c = require('child_process').spawn('sh', ['-c', 'sleep 600 & exec sleep 600'],
      {stdio: ['ignore', output, output], detached: true});
    c.unref();
    return c.pid;
  })(#)""".}
proc sayPid(pid: int) {.importjs: "require('fs').writeSync(1, String(#) + '\\n')".}
proc reject() {.importjs: "Promise.reject(new Error('a failed check'))@".}
proc killSelf() {.importjs: "process.kill(process.pid, 'SIGKILL')@".}

type Ended = ref object
  code {.importc.}: int     ## -1 when a signal ended it
  pid {.importc.}: int
  timedOut {.importc.}: bool

proc runAgain(how, root: cstring): Ended {.importjs: """
  ((how, root) => {
    const r = require('child_process').spawnSync(process.execPath,
      [__filename, 'ends', how, root], {encoding: 'utf8', timeout: 30000,
       stdio: ['ignore', 'pipe', 'ignore']});
    return {code: r.status === null ? -1 : r.status, pid: parseInt(r.stdout, 10) || 0,
      timedOut: !!(r.error && r.error.code === 'ETIMEDOUT')};
  })(#, #)""".}
  ## Reads to the end of the output, which comes only once nothing holds it.

proc within(seconds: int; done: proc(): bool): bool =
  for _ in 0 ..< seconds * 10:
    if done(): return true
    sleepSync(100)
  false

if argument(0) == "ends":
  let how = $argument(1)
  # The dismissed group outlives this process, so it must not hold its output.
  let pid = startWatched(if how == "dismissed": cstring"ignore" else: cstring"inherit")
  sayPid(pid)
  let watcher = watchFromHere(pid, $argument(2))
  case how
  of "killed": killSelf()
  of "rejected": reject()
  of "dismissed":
    watcher.dismiss()
    watcher.dismiss()
  else: discard   # "out of work": nothing is left to wait for
else:
  suite "a test server ends with its test (Node)":
    for how in ["rejected", "killed", "out of work"]:
      test "a test that ends " & how & " leaves no server and closes its output":
        let root = tempRoot()
        let ended = runAgain(cstring how, root)
        check ended.pid > 1
        check not ended.timedOut
        check ended.code != 0
        check within(5, proc(): bool = not groupAlive(ended.pid))
        check within(5, proc(): bool = not exists(root))
        if ended.pid > 1: endGroup(ended.pid)
        removeTree(root)

    test "a dismissed watcher does nothing, and a second dismissal neither":
      let root = tempRoot()
      let ended = runAgain("dismissed", root)
      check ended.pid > 1
      check not ended.timedOut
      check ended.code == 0
      sleepSync(2000)   # an undismissed one has ended the group long before
      check groupAlive(ended.pid)
      check exists(root)
      if ended.pid > 1: endGroup(ended.pid)
      removeTree(root)

    test "no group or directory that is not a server's is ever watched":
      for pgid in [-1, 0, 1]:
        expect ValueError: discard watchFromHere(pgid, "/nowhere")
      expect ValueError: discard watchFromHere(4242, "")
