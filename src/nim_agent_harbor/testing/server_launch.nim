## How a test starts a private, real `ah server start`: its environment, its
## arguments and a task it accepts without running a model. One description
## for both harnesses, the native one (`testing/real_server`) and the Node
## one (`testing/real_server_node`), so they start the same server.
##
## Test support, not part of the client: nothing in `nim_agent_harbor`
## imports it. Pure: native and JavaScript.

import std/[json, strutils]
import nim_agent_harbor/[discovery, types]

const
  ServerHost* = "127.0.0.1"
    ## The server listens on loopback only.
  IsolatedDirs* = ["XDG_RUNTIME_DIR", "XDG_STATE_HOME", "XDG_CONFIG_HOME",
                   "XDG_DATA_HOME", "XDG_CACHE_HOME"]
    ## The base directories moved under the server's own root, with `HOME`,
    ## so it never sees the operator's configuration, sessions or
    ## credentials.

const NoServerBinary* =
  "no Agent Harbor server binary: AH_SERVER_BIN is unset (it names the `ah` to test)"
  ## What a test that needs a real server says, and fails with, when nobody
  ## named one.

const WatchScript* = """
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
  ## `sh` of the watcher that ends a server with its test (`endWithThisProcess`
  ## natively, `watchFromHere` on Node): $1 the server's process group, $2 its
  ## directory, removed only once the group is gone. Its input ends when the
  ## test is gone, whatever ended it: the kernel closes the test's end of the
  ## pipe.
  ## (Asking for the test's pid would not do: an ended test keeps its pid until
  ## it is reaped, and who reaps it may first read its output to an end that
  ## the server holds open.) No `kill --`: dash's `kill` refuses it.

proc serverEnv*(root, path, apiKey: string; port: int): seq[(string, string)] =
  ## The server's whole environment: `PATH` (to find the tools it runs),
  ## `HOME` and the XDG bases under `root`, its REST address, and its API
  ## key when `apiKey` is not empty (REST authentication is then on).
  result = @[("PATH", path), ("HOME", root)]
  for name in IsolatedDirs:
    result.add (name, root & "/" & name.toLowerAscii())
  if apiKey.len > 0:
    result.add ("AH_API_KEY", apiKey)
  result.add ("AH_REST_HOST", ServerHost)
  result.add ("AH_REST_PORT", $port)

proc serverArgs*(root: string): seq[string] =
  ## The arguments after the binary. `--task-manager-sock` places the
  ## task-manager socket explicitly: without it the server derives the path
  ## from XDG_RUNTIME_DIR and refuses any base whose ancestors are not owned
  ## by root or the current user, which is the case inside user-namespace
  ## sandboxes. `--acp-agent-cmd true` satisfies the requirement for at
  ## least one ACP agent; no agent is ever started.
  @["server", "start",
    "--acp-uds", root & "/acp.sock",
    "--task-manager-sock", root & "/tm.sock",
    "--acp-agent-cmd", "true"]

proc serverReadyFileFor*(os: DaemonHostOs; root: string): string =
  ## The file whose existence says the server's daemon has finished starting,
  ## on `os`: its PID file, which `ah server start` publishes when its
  ## startup is complete ("daemon startup complete; PID file published"),
  ## after its REST listener already answers `/healthz`. It is written where
  ## the local daemon's discovery looks (`daemonPidFilePathFor`), resolved in
  ## the server's own environment (`serverEnv`): `$XDG_STATE_HOME` on Linux,
  ## `$HOME/Library/Application Support` on macOS, both under `root`.
  let env = serverEnv(root, "", "", 0)
  daemonPidFilePathFor(os, proc(name: string): string =
    for (key, value) in env:
      if key == name: return value
    "")

proc serverReadyFile*(root: string): string =
  ## `serverReadyFileFor` on the OS this process runs on.
  serverReadyFileFor(thisHostOs(), root)

proc serverBaseUrl*(port: int): string =
  "http://" & ServerHost & ":" & $port

proc probeTask*(repoDir, prompt: string): CreateTaskRequest =
  ## A task the server accepts without running a model: an ACP agent whose
  ## launch command is `true`. The session it creates fails at workspace
  ## preparation or agent start, which is enough to produce its lifecycle.
  ## It has no `sandbox` key, as `mockAgentTask` has none and for the same
  ## reason: the key is optional, and with it the server's launcher needs a
  ## running user service manager, which a private server may not have.
  CreateTaskRequest(
    prompt: prompt,
    repo: RepoConfig(mode: "git", url: "file://" & repoDir, branch: "main"),
    runtime: defaultRuntime(),
    workspacePath: repoDir,
    delivery: DeliveryConfig(mode: "branch"),
    agents: @[AgentConfig(
      agent: AgentSoftware(software: "acp", version: "latest"),
      model: "mock",
      count: 1,
      acpStdioLaunchCommand: AcpStdioLaunchCommand(binary: "true"))],
    output: defaultOutput(),
    labels: newJObject())

proc mockAgentTask*(workspaceDir, prompt, mockAgent, scenarioPath: string):
    CreateTaskRequest =
  ## A task whose session runs Agent Harbor's `mock-agent` on a scenario, so
  ## it lives and acts as the scenario says (asks for a permission, answers a
  ## prompt) without a model. The shape is the one Agent Harbor's own suite
  ## launches mock-agent with (relayed from its owners, 2026-12-01):
  ##
  ## - no `sandbox` key (and no `sudo`): the sandbox stays off. A sandbox of
  ##   any mode starts a scope through the user's service manager, which a
  ##   test server with its own `XDG_RUNTIME_DIR` cannot reach, so the agent
  ##   never starts;
  ## - `repo` mode `none` and the working copy `in_place` in `workspaceDir`:
  ##   the default working copy needs a FUSE mount;
  ## - an empty model: mock-agent has no `session/set_model`, so naming one
  ##   fails the launch.
  CreateTaskRequest(
    prompt: prompt,
    repo: RepoConfig(mode: "none"),
    runtime: defaultRuntime(),
    workspacePath: workspaceDir,
    workingCopyMode: "in_place",
    # The client always sends `delivery`, and the server refuses an empty
    # mode; `patch` is the client's default and needs no branch.
    delivery: defaultDelivery(),
    agents: @[AgentConfig(
      agent: AgentSoftware(software: "acp", version: "test"),
      count: 1,
      acpStdioLaunchCommand: AcpStdioLaunchCommand(binary: mockAgent,
        args: @["--disable-follower", "--scenario", scenarioPath]))],
    output: defaultOutput(),
    labels: newJObject())
