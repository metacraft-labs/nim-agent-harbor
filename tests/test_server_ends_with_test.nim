## The watcher of `testing/real_server` (`endWithThisProcess`): a test that ends
## without calling `stop` takes its server with it, and lets go of its output.
##
## No server and no `ah`: the watched group is a `sleep` and its own child, in
## a process group as `startServer` makes one. The test that ends is this same
## binary, run again with an argument, ending as real ones did: by `quit` past
## a `defer`, as a failed `require` does, or by a signal.

import std/[monotimes, os, osproc, posix, streams, strutils, tempfiles, times,
            unittest]
import nim_agent_harbor/testing/real_server

const Watched = "sleep 600 & exec sleep 600"
  ## The stand-in: a process with a child, both holding the output they were
  ## started with.

proc startWatched(): Pid =
  let pid = fork()
  if pid == 0:
    discard setpgid(0, 0)
    discard execv("/bin/sh", allocCStringArray(["sh", "-c", Watched]))
    exitnow(127)
  discard setpgid(pid, pid)
  pid

if paramCount() == 3 and paramStr(1) == "ends":
  let pid = startWatched()
  # Said here, not by the stand-in, which may be stopped before it speaks.
  echo pid
  flushFile(stdout)
  let watcher = endWithThisProcess(pid, paramStr(3))
  doAssert not watcher.isNil
  defer: writeFile(paramStr(3) & ".deferred", "")
  case paramStr(2)
  of "quit": quit 1
  of "killed": discard kill(getpid(), SIGKILL)
  else: discard

proc groupGone(pgid: Pid): bool = kill(-pgid, 0) != 0 and errno == ESRCH

proc within(seconds: int; done: proc(): bool): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    if done(): return true
    sleep(50)
  false

suite "a test server ends with its test":
  for how in ["quit", "killed"]:
    test "a test that ends by " & how & " leaves no server and closes its output":
      let root = createTempDir("ahw", "")
      defer:
        removeDir(root)
        removeFile(root & ".deferred")
      let test = startProcess(getAppFilename(), args = ["ends", how, root])
      # Reads to the end of the output: it ends only once nothing holds it.
      let started = getMonoTime()
      let pid = Pid(parseInt(test.outputStream.readLine.strip))
      discard test.outputStream.readAll()
      let took = getMonoTime() - started
      let code = test.waitForExit()
      test.close()
      check code != 0
      check not fileExists(root & ".deferred")   # nothing of the test ran on
      check took < initDuration(seconds = 30)    # not the 600 s of the sleeps
      check within(5, proc(): bool = groupGone(pid))
      check within(5, proc(): bool = not dirExists(root))

  test "a dismissed watcher does nothing, and a second dismissal neither":
    let root = createTempDir("ahw", "")
    defer: removeDir(root)
    let pid = startWatched()
    let watcher = endWithThisProcess(pid, root)
    watcher.dismiss()
    watcher.dismiss()
    sleep(1500)
    # Asked of the child itself: a killed one is still in its group until it
    # is reaped, so the group alone would read as alive.
    var status: cint
    let ended = waitpid(pid, status, WNOHANG)
    discard kill(-pid, SIGKILL)
    if ended == 0: discard waitpid(pid, status, 0)
    check ended == 0
    check dirExists(root)

  test "no group or directory that is not a server's is ever watched":
    for pgid in [Pid(-1), Pid(0), Pid(1)]:
      expect ValueError: discard endWithThisProcess(pgid, "/nowhere")
    expect ValueError: discard endWithThisProcess(Pid(getpid()), "")
