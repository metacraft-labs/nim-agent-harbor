## Starts a private, real `ah server start` from a Node process, for tests of
## a client that runs on Node: a desktop app's main process, which follows
## the server for its windows. The Node twin of `testing/real_server`: the
## same server, started with the same environment and arguments
## (`testing/server_launch`), in a fresh directory under `/tmp` that is also
## its `HOME` and XDG base, on a loopback port.
##
## Test support, not part of the client: nothing in `nim_agent_harbor`
## imports it. JavaScript on Node only (`child_process`, `fs`, `net`,
## `fetch`).

when not defined(js):
  {.error: "nim_agent_harbor/testing/real_server_node runs on Node; native tests use testing/real_server".}

import std/asyncjs
import ./server_launch

export server_launch

type
  NodeServer* = object
    root*: string
    baseUrl*: string
    pid*: int
    child: JsChild
    watcher: JsChild
      ## Stops the server when this process ends without `stopNode`.

  JsChild* = ref object  ## Node's ChildProcess

proc nodeEnv(name: cstring): cstring {.importjs:
  "(process.env[#] || '')".}
proc makeShortTempDir(): cstring {.importjs:
  "require('fs').mkdtempSync('/tmp/ahk')@".}
proc removeTree(path: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true, force: true})".}
proc freePortRaw(): Future[int] {.importjs: """
  new Promise((resolve, reject) => {
    const server = require('net').createServer();
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const port = server.address().port;
      server.close(() => resolve(port));
    });
  })@""".}
proc spawnServer(binary, cwd: cstring; args, names, values: seq[cstring]): JsChild {.importjs: """
  ((binary, cwd, args, names, values) => {
    const env = {};
    names.forEach((n, i) => { env[n] = values[i]; });
    const child = require('child_process').spawn(binary, args,
      {cwd, env, stdio: ['ignore', 'inherit', 'inherit'], detached: true});
    child.__exited = false;
    child.__exitCode = null;
    child.on('exit', (code, signal) => {
      child.__exited = true;
      child.__exitCode = code === null ? String(signal) : String(code);
    });
    child.on('error', (e) => { child.__exited = true; child.__exitCode = String(e.message); });
    child.unref();
    return child;
  })(#, #, #, #, #)""".}
  ## `detached`: the server leads a process group of its own, so what it
  ## starts can be stopped with it. `unref`: a server nobody stopped does not
  ## keep the test's process from ending.

proc spawnWatcher(script, pgid, root: cstring): JsChild {.importjs: """
  ((script, pgid, root) => {
    const child = require('child_process').spawn('sh', ['-c', script, 'sh', pgid, root],
      {stdio: ['pipe', 'ignore', 'ignore'], detached: true});
    child.on('error', () => {});
    child.stdin.on('error', () => {});
    child.unref();
    if (child.stdin.unref) child.stdin.unref();
    child.__unstopped = () => {
      console.error('a test server was never stopped: its test ran out of work first');
      if (!process.exitCode) process.exitCode = 1;
    };
    if (child.pid) process.once('beforeExit', child.__unstopped);
    return child;
  })(#, #, #)""".}
  ## `beforeExit`: a test that waits for something that never comes leaves Node
  ## without work, and Node would end with 0, as if the test had passed.

proc endInput(child: JsChild; line: cstring) {.importjs: """
  ((c, line) => { process.removeListener('beforeExit', c.__unstopped); c.stdin.end(line); })(#, #)""".}
proc childPid(child: JsChild): int {.importjs: "(#.pid || 0)".}
proc childExited(child: JsChild): bool {.importjs: "#.__exited".}
proc childExitCode(child: JsChild): cstring {.importjs: "String(#.__exitCode)".}
proc signalGroup(pgid: int; signal: cstring) {.importjs:
  "((p, s) => { try { process.kill(-p, s); } catch (e) {} })(#, #)".}
proc groupAlive(pgid: int): bool {.importjs:
  "((p) => { try { process.kill(-p, 0); return true; } catch (e) { return e.code === 'EPERM'; } })(#)".}
proc healthy(url: cstring): Future[bool] {.importjs:
  "fetch(#).then(r => r.status === 200, () => false)".}
proc sleepMs(ms: int): Future[void] {.importjs:
  "new Promise((resolve) => setTimeout(resolve, #))".}
proc nowMs(): float {.importjs: "performance.now()@".}

proc serverBinaryNode*(): string =
  ## The server to start, as `AH_SERVER_BIN` names it; "" when it is unset
  ## (a test then fails with `NoServerBinary`). An `ah` on `PATH` is not used.
  $nodeEnv("AH_SERVER_BIN")

proc freePortNode*(): Future[int] =
  ## A loopback port no one listens on at the moment of the call.
  freePortRaw()

proc watchFromHere*(pgid: int; root: string): JsChild =
  ## A watcher (`server_launch.WatchScript`) that stops the process group
  ## `pgid` and removes `root` once this process is gone, unless `dismiss`
  ## ends it before. A test whose promise is rejected ends without `stopNode`,
  ## and one that is killed runs nothing more: the server lived on and held the
  ## test's output open.
  if pgid <= 1 or root.len == 0:
    raise newException(ValueError, "no process group of a test server: " & $pgid)
  result = spawnWatcher(WatchScript, cstring($pgid), cstring root)
  if result.childPid == 0:
    raise newException(IOError, "the test server's watcher needs `sh` on PATH")

proc dismiss*(watcher: JsChild) =
  ## Ends the watcher without it doing anything. Nothing for nil or a second
  ## time.
  if not watcher.isNil: watcher.endInput("dismissed\n")

proc stopNode*(server: NodeServer): Future[void] {.async.} =
  ## Stops the server and everything it started (SIGTERM to its process group,
  ## then SIGKILL after 10 s) and removes its directory.
  if server.pid > 1:
    signalGroup(server.pid, "SIGTERM")
    let deadline = nowMs() + 10_000
    while groupAlive(server.pid) and nowMs() < deadline:
      await sleepMs(50)
    if groupAlive(server.pid):
      signalGroup(server.pid, "SIGKILL")
      let killDeadline = nowMs() + 10_000
      while groupAlive(server.pid):
        if nowMs() > killDeadline:
          raise newException(IOError, "the test server's process group " &
            $server.pid & " did not exit within 10 s of SIGKILL")
        await sleepMs(50)
  server.watcher.dismiss()
  if server.root.len > 0:
    removeTree(cstring server.root)

proc nodeFileExists(path: cstring): bool {.importjs: "require('fs').existsSync(#)".}

proc startServerNode*(binary: string; apiKey = ""; port = 0): Future[NodeServer] {.async.} =
  ## Starts the server and waits until it is up: `/healthz` answers and its
  ## daemon has finished starting (`serverReadyFile`; `/healthz` answers
  ## first, and a session created before the daemon's recorder listens is
  ## later marked interrupted). A non-empty `apiKey` turns
  ## REST authentication on. `port` 0 picks a free one. A server that fails
  ## to start or come up within 60 s is stopped, its directory removed, and
  ## the failure raised.
  var server: NodeServer
  # Unix socket paths must fit in SUN_LEN (108 bytes), so the server's state
  # lives under a short directory rather than the (often long) temp dir.
  server.root = $makeShortTempDir()
  let chosen = if port == 0: await freePortNode() else: port
  server.baseUrl = serverBaseUrl(chosen)
  var names, values, args: seq[cstring]
  for (name, value) in serverEnv(server.root, $nodeEnv("PATH"), apiKey, chosen):
    names.add cstring(name)
    values.add cstring(value)
  for arg in serverArgs(server.root): args.add cstring(arg)
  server.child = spawnServer(cstring binary, cstring server.root, args, names, values)
  server.pid = server.child.childPid
  if server.pid > 1:
    var unwatched = ""
    try:
      server.watcher = watchFromHere(server.pid, server.root)
    except:
      # Not only Nim's own: Node throws when it can start no more processes.
      unwatched = getCurrentExceptionMsg()
      if unwatched.len == 0: unwatched = "its watcher did not start"
    if unwatched.len > 0:
      await stopNode(server)
      raise newException(IOError, unwatched)
  let deadline = nowMs() + 60_000
  var failure = ""
  while true:
    if server.child.childExited:
      failure = "ah server exited with " & $server.child.childExitCode &
        " before answering /healthz"
      break
    if nodeFileExists(cstring serverReadyFile(server.root)) and
        await healthy(cstring(server.baseUrl & "/healthz")):
      return server
    if nowMs() > deadline:
      failure = "ah server did not answer /healthz and finish starting its " &
        "daemon within 60s"
      break
    await sleepMs(250)
  await stopNode(server)
  raise newException(IOError, failure)
