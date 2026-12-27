## Starts a private, real `ah server start`, for tests that check a client of
## Agent Harbor against the server itself: this repository's
## `test_real_server_*.nim`, and the consumers' live-source tests. It is test
## support, not part of the client: nothing in `nim_agent_harbor` imports it,
## and a consumer imports `nim_agent_harbor/testing/real_server` explicitly.
##
## The server is the binary `AH_SERVER_BIN` names; none is looked for when the
## variable is unset. Its state lives in a fresh directory under `/tmp` that is
## also its `HOME` and XDG base, so it never sees the operator's own
## configuration, sessions or credentials, and it listens on a free loopback
## port. Native only: it spawns a process and talks plain HTTP. The
## environment, the arguments and `probeTask` are `testing/server_launch`'s,
## shared with the Node harness (`testing/real_server_node`).

when defined(js):
  {.error: "nim_agent_harbor/testing/real_server starts a process; it is native only".}

import std/[monotimes, net, os, osproc, posix, streams, strtabs, strutils, tempfiles, times]
from std/httpclient import nil
from std/httpcore import nil
import nim_everywhere
import nim_agent_harbor
import ./server_launch

export server_launch

type ServerWatcher* = ref object
  ## See `endWithThisProcess`.
  process: Process
    ## nil once dismissed.

type RealServer* = object
  process*: Process
  watcher: ServerWatcher
    ## Stops the server when the test ends without `stop`.
  root*: string
  baseUrl*: string

func toStdMethod(httpMethod: nim_everywhere.HttpMethod): httpcore.HttpMethod =
  case httpMethod
  of hmGet: httpcore.HttpGet
  of hmPost: httpcore.HttpPost
  of hmPut: httpcore.HttpPut
  of hmDelete: httpcore.HttpDelete

proc nativeTransport*(): HttpTransport =
  ## A blocking transport with a 10 s timeout, independent of the library's
  ## own native transport, so a defect there cannot hide behind itself.
  proc(req: HttpRequest): HttpResponse =
    let http = httpclient.newHttpClient(timeout = 10_000)
    defer: httpclient.close(http)
    for item in req.headers:
      httpcore.`[]=`(http.headers, item.name, item.value)
    let response = httpclient.request(http, req.url,
      httpMethod = req.httpMethod.toStdMethod, body = req.body)
    HttpResponse(status: httpclient.code(response).int,
      body: httpclient.body(response))

proc serverBinary*(): string =
  ## The server to start, as `AH_SERVER_BIN` names it; "" when it is unset
  ## (a test then fails with `NoServerBinary`). An `ah` on `PATH` is not used.
  getEnv("AH_SERVER_BIN")

proc mockAgentBinary*(): string =
  ## Agent Harbor's `mock-agent` (`cargo build -p mock-agent --bin
  ## mock-agent` in an agent-harbor checkout), named by `MOCK_AGENT_BIN` or
  ## found on `PATH`; "" when there is none. A `MOCK_AGENT_BIN` that names a
  ## file that does not exist, or one its owner cannot run, is none too: the
  ## caller then reports mock-agent missing instead of starting a task that
  ## fails later with no word about why. It is never replaced by a
  ## `mock-agent` found on `PATH`, since the variable says which one to use.
  let named = getEnv("MOCK_AGENT_BIN")
  if named.len > 0:
    return (if fileExists(named) and fpUserExec in getFilePermissions(named): named
            else: "")
  findExe("mock-agent")

proc freePort*(): Port =
  ## A loopback port no one listens on at the moment of the call.
  let socket = newSocket()
  defer: socket.close()
  socket.bindAddr(Port(0), "127.0.0.1")
  socket.getLocalAddr()[1]

const WatchScript = """
exec >/dev/null 2>&1
read -r word
[ "$word" = dismissed ] && exit 0
kill -TERM "-$1"
n=0
while kill -0 "-$1" && [ $n -lt 20 ]; do
  [ $n -eq 10 ] && kill -KILL "-$1"
  n=$((n + 1))
  sleep 1
done
kill -0 "-$1" || rm -rf "$2"
"""
  ## `sh` of the watcher: $1 the server's process group, $2 its directory,
  ## removed only once the group is gone. Its input ends when the test is
  ## gone, whatever ended it: the kernel closes the test's end of the pipe.
  ## (Asking for the test's pid would not do: an ended test keeps its pid until
  ## it is reaped, and who reaps it may first read its output to an end that
  ## the server holds open.) No `kill --`: dash's `kill` refuses it.

proc setsidBinary(): string =
  ## util-linux `setsid`, which gives what it runs a group of its own.
  result = findExe("setsid")
  if result.len == 0:
    raise newException(IOError, "the test server is started through " &
      "util-linux `setsid`, which gives it a process group of its own " &
      "on Linux, and `setsid` is not on PATH")

proc endWithThisProcess*(pgid: Pid; root: string): ServerWatcher =
  ## A watcher that stops the process group `pgid` and removes `root` once
  ## this process is gone, unless `dismiss` ends it before. A test whose
  ## `require` fails ends in `quit`, and one that crashes or is killed runs
  ## nothing more either: `defer` is skipped, `stop` is never called, and the
  ## server lived on, holding the test's output open. The watcher is in a
  ## process group of its own and holds none of the test's streams.
  if pgid <= 1 or root.len == 0:
    raise newException(ValueError, "no process group of a test server: " & $pgid)
  let sh = findExe("sh")
  if sh.len == 0:
    raise newException(IOError, "the test server's watcher needs `sh` on PATH")
  let args = @["-c", WatchScript, "sh", $pgid, root]
  result = ServerWatcher(process:
    when defined(linux): startProcess(setsidBinary(), args = @[sh] & args, options = {})
    else: startProcess(sh, args = args, options = {poDaemon}))
  # What the test starts later must not hold the pipe open in its place.
  if fcntl(result.process.inputHandle.cint, F_SETFD, FD_CLOEXEC) == -1:
    raiseOSError(osLastError())

proc dismiss*(watcher: ServerWatcher) =
  ## Ends the watcher without it doing anything. Nothing for nil or a second
  ## time.
  if watcher.isNil or watcher.process.isNil: return
  let process = watcher.process
  watcher.process = nil
  try:
    process.inputStream.write("dismissed\n")
    process.inputStream.flush()
  except IOError, OSError:
    discard                            # it is gone already
  discard process.waitForExit()
  process.close()

proc stop*(server: RealServer)

proc startServer*(binary: string; apiKey = ""; port = Port(0)): RealServer =
  ## Starts the server and waits until it is up: `/healthz` answers and its
  ## daemon has finished starting (`serverReadyFile`; `/healthz` answers
  ## first, and a session created before the daemon's recorder listens is
  ## later marked interrupted). A non-empty `apiKey` turns
  ## REST authentication on (`AH_API_KEY`). `port` 0 picks a free one; a
  ## test that must know the address before the server exists (a client
  ## started first, or a server restarted at the same address) passes one.
  # Unix socket paths must fit in SUN_LEN (108 bytes), so the server's state
  # lives under a short directory rather than the (often long) temp dir.
  result.root = createTempDir("ahk", "", "/tmp")
  let root = result.root
  let port = if port == Port(0): freePort() else: port
  result.baseUrl = serverBaseUrl(port.int)
  let env = newStringTable(modeCaseSensitive)
  for (name, value) in serverEnv(root, getEnv("PATH"), apiKey, port.int):
    env[name] = value
  # The caller only owns the server once this returns, so a server that fails
  # to start or come up is stopped and its directory removed here.
  try:
    # The server leads a process group (and on Linux a session) of its own,
    # so `stop` can reach everything it starts (see there). On Linux that
    # takes util-linux `setsid`: `poDaemon` sets no group there, because
    # osproc honours it only on its posix_spawn path, which it does not use
    # on Linux (Nim 2.2.4), so the server stayed in the test's own group.
    # `setsid`, run as the child osproc forks (never a group leader), execs
    # the server in place: same pid, a new session and group.
    when defined(linux):
      result.process = startProcess(setsidBinary(), workingDir = root,
        args = @[binary] & serverArgs(root),
        env = env,
        options = {poParentStreams})
    else:
      result.process = startProcess(binary, workingDir = root,
        args = serverArgs(root),
        env = env,
        options = {poParentStreams, poDaemon})
    # The premise `stop` rests on: the server leads its group. Checked, not
    # assumed, since an option that silently did nothing is what broke it.
    let pid = Pid(result.process.processID)
    let groupDeadline = getMonoTime() + initDuration(seconds = 10)
    while getpgid(pid) != pid:
      if not result.process.running or getMonoTime() > groupDeadline:
        raise newException(IOError, "the test server (pid " & $pid &
          ") does not lead a process group of its own (pgid " &
          $getpgid(pid) & "), so `stop` could not reach what it starts")
      sleep(10)
    result.watcher = endWithThisProcess(pid, root)

    # Monotonic, so a wall-clock step (NTP, suspend) cannot cut the wait short
    # or stretch it.
    let deadline = getMonoTime() + initDuration(seconds = 60)
    let transport = nativeTransport()
    while true:
      if not result.process.running:
        raise newException(IOError, "ah server exited with " &
          $result.process.peekExitCode & " before answering /healthz")
      try:
        if fileExists(serverReadyFile(root)) and
            transport.request(newRequest(hmGet, result.baseUrl & "/healthz")).status == 200:
          return
      except CatchableError:
        discard
      if getMonoTime() > deadline:
        raise newException(IOError, "ah server did not answer /healthz and " &
          "finish starting its daemon within 60s")
      sleep(250)
  except CatchableError:
    result.stop()
    raise

proc groupAlive(pgid: Pid): bool =
  ## Whether any process is still in the process group `pgid`.
  kill(-pgid, 0) == 0 or errno == EPERM

proc stopGroup(pgid: Pid) =
  ## SIGTERM to every process in the group, then SIGKILL to whatever is still
  ## there after 10 s, and back only once the group is empty.
  if not groupAlive(pgid): return
  discard kill(-pgid, SIGTERM)
  let deadline = getMonoTime() + initDuration(seconds = 10)
  while groupAlive(pgid) and getMonoTime() < deadline:
    sleep(50)
  if groupAlive(pgid):
    discard kill(-pgid, SIGKILL)
    let killDeadline = getMonoTime() + initDuration(seconds = 10)
    while groupAlive(pgid):
      if getMonoTime() > killDeadline:
        raise newException(OSError, "the test server's process group " & $pgid &
          " did not exit within 10 s of SIGKILL")
      sleep(50)

proc stop*(server: RealServer) =
  ## Stops the server AND everything it started, then removes its directory.
  ##
  ## The server runs work in child processes (`ah branch create` for a task,
  ## among others) that outlive it: measured with `ah` 0.6.22 (2026-12-07), a
  ## task's `ah branch create` was still running 4.5 s after the server had
  ## exited and been reaped, its HOME this directory. Removing the directory
  ## then raced its writes ("Directory not empty",
  ## codetracer's test_ctf_m3_agent_harbor_tui), and the orphan ran on against
  ## a directory that no longer existed. So the server leads its own process
  ## group (`startServer` makes it so, and checks it), and the whole group is
  ## stopped and gone before the directory is removed.
  if server.process != nil:
    let pgid = Pid(server.process.processID)
    # A server that already exited has been reaped, and signalling it would
    # raise ESRCH and hide the failure that ended it.
    if server.process.running:
      server.process.terminate()
    if server.process.waitForExit(10_000) == -1 and server.process.running:
      server.process.kill()
      discard server.process.waitForExit()
    server.process.close()
    # What it started is still in its group, the server gone or not.
    stopGroup(pgid)
    server.watcher.dismiss()
  if server.root.len > 0:
    removeDir(server.root)
