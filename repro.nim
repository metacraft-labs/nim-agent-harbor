## Reprobuild project file for nim-agent-harbor.
##
## **A Nim-library consumer.** Unlike the leaf packages (nim-acp,
## nim-termctl, nim-pty, nim-libvterm, nim-stackable-hooks, nim-everywhere),
## this repo is NOT a leaf: its ``src/`` imports a sibling workspace Nim
## library at build time — ``src/nim_agent_harbor/client.nim`` and
## ``.../fake.nim`` both ``import nim_everywhere`` (the umbrella at
## ``../nim-everywhere/src/nim_everywhere.nim``). The repo's own
## ``Justfile`` resolves that import with a hand-maintained
## ``paths := "--path:src --path:../nim-everywhere/src"`` threaded onto
## every ``nim c``. This recipe expresses that sibling dependency the
## reprobuild-native way instead:
##
##   * ``uses: "nim-everywhere"`` names the sibling PRODUCER project by its
##     workspace directory name (it resolves to ``../nim-everywhere/repro.nim``).
##     The producer declares ``library nim_everywhere`` with no
##     ``exportedPath`` (convention default ``"src"``), so reprobuild builds
##     the sibling from source and puts its ``src/`` on THIS repo's
##     ``nim c --path:`` — no hardcoded ``../nim-everywhere/src``, no direnv,
##     no Justfile ``--path:``. Editing the sibling's ``src/`` invalidates
##     and rebuilds this repo's test compiles.
##
## The recipe declares its toolchain floor and a typed test graph, modelled
## on the canonical ``runquota/repro.nim`` / ``nim-acp/repro.nim`` recipes:
##
## * Declares the toolchain floor via ``uses:`` (``nim`` + ``gcc``) plus the
##   sibling ``uses: "nim-everywhere"`` edge. Mirrors the nimble file's
##   ``requires "nim >= 2.0.0"``.
## * Declares ``library nim_agent_harbor`` so downstream consumers can
##   express a workspace dependency on this repo. The importable umbrella is
##   ``src/nim_agent_harbor.nim``; the submodules under
##   ``src/nim_agent_harbor/`` (``client``, ``fake``, ``types``) are
##   importable too.
## * Emits, per test file under ``tests/``, a BUILD edge
##   (``buildNimUnittest.build``) that compiles ``build/test-bin/<stem>`` and
##   an EXECUTE edge (``edge.testBinary.run``) that runs it — the two-edge
##   test template reprobuild's own ``repro.nim`` uses. The BUILD
##   halves collect into ``test-builds`` and the EXECUTE halves into ``test``
##   so ``repro build test`` / ``repro test`` materialise the runnable
##   closure.
##
## **``paths = @["src"]``.** The ``Justfile`` supplies ``--path:src``
## explicitly on every ``nim`` line (the ``--path:../nim-everywhere/src``
## half comes from the ``uses: "nim-everywhere"`` sibling, not this slot), so every compile
## edge passes ``paths = @["src"]``. ``src``, the nimble file and the
## repo-root ``config.nims`` (worktree-local nimcache) are ``extraInputs``.
##
## **What the graph runs.** Everything ``just build`` / ``just test`` ran
## before they became ``repro build`` / ``repro test``:
##
##   * ``check-dependencies`` (``tools/check-dependencies.sh``) as a shell
##     edge;
##   * every native test file of ``test-native`` (``nativeTestSpecs``), with
##     the recipe's defines, as a compile + execute pair;
##   * the browser-target ``nim js`` compiles of ``build-js``
##     (``jsBuildSpecs``, compile-only);
##   * the Node runs of ``test-js`` (``jsTestSpecs``): a ``nim js
##     -d:nodejs`` compile and a ``node`` edge that runs
##     ``tools/nim-js-test-gate.cjs`` on the emitted module, the same
##     pass/fail rule (failure sentinels, exit status, an ``[OK]`` line) the
##     direct recipe applies.
##
## The real-server tests start the Agent Harbor server ``AH_SERVER_BIN``
## names, and fail when it is unset; their execute edges pass the variable
## through and are never cached, since a passed-through variable's value is not
## part of an edge's key.
##
## **Tool provisioning.** On Linux/macOS ``defaultToolProvisioning "path"``
## matches the canonical recipes: the nix dev shell puts ``nim`` + ``gcc``
## (and ``just``, ``bash``, ``node``) on ``PATH``, so the weak-local PATH
## resolver is the right default. It is also required for the ``uses:``
## declarations to resolve at all ("typed tool provisioning is required for
## uses declarations"). A Windows runner has none of ``just``, ``bash`` or
## ``node`` on ``PATH`` (``repro exec: error: Requested command not found:
## 'just'``, job 127952343290), so Windows takes its tools from release
## archives, as the other Windows recipes (``runquota``, the recorders) do.

import repro_project_dsl
import repro_dsl_stdlib/foreign_env

# ``ct_test_nim_unittest`` supplies the ``buildNimUnittest.build(...)``
# typed-tool used by the test BUILD edge below, and the
# ``edge.testBinary.run(...)`` UFCS dispatch for the EXECUTE edge. It
# re-exports ``repro_project_dsl`` so the import order is unimportant.
#
# Note: like the other leaf/consumer recipes this file does NOT import
# ``ct_test_runner_install`` — that module is engine-coupled and lives at
# reprobuild's repo root, importable only from reprobuild's own project
# extraction. Without it the execute edges route through the engine's
# default direct-binary runner (run the binary, key on exit status), which
# is exactly the exit-0 verification this corpus needs; the Nim ``unittest``
# harness prints per-suite results and exits non-zero on failure.
import ct_test_nim_unittest

type
  AgentHarborTestSpec = object
    ## One entry per test file ``tests/<stem>.nim``.
    stem: string
    defines: seq[string]
      ## ``-d:`` defines the ``Justfile`` passes for this file.
    fixtures: string
      ## A fixture directory the test embeds; empty when none.
    realServer: bool
      ## The test starts the Agent Harbor server ``AH_SERVER_BIN`` names.
    compiler: bool
      ## The test runs the Nim compiler recorded at its build.
    sources: bool
      ## The test reads the files under ``src`` when it runs.
    paths: seq[string]
      ## Search paths besides ``src``.

# The native corpus: every file the ``Justfile``'s ``test-native`` recipe
# runs, with the flags it passes. ``futureLogging`` is the define the stream
# lifecycle test needs; ``buildNimUnittest`` compiles every binary
# ``--threads:on`` (the recipe names it for four of them; it is Nim 2's
# default for the rest). ``fixtures`` names the captured server answers a test
# embeds with ``staticRead``. The real-server files start the
# Agent Harbor server ``AH_SERVER_BIN`` names.
const nativeTestSpecs: seq[AgentHarborTestSpec] = @[
  AgentHarborTestSpec(stem: "test_native_stream_lifecycle",
    defines: @["futureLogging"]),
  AgentHarborTestSpec(stem: "test_agent_harbor"),
  AgentHarborTestSpec(stem: "test_real_server_auth", realServer: true),
  AgentHarborTestSpec(stem: "test_real_server_fleet", realServer: true),
  AgentHarborTestSpec(stem: "test_real_server_session_events",
    realServer: true),
  AgentHarborTestSpec(stem: "test_real_server_cli", realServer: true,
    compiler: true),
  AgentHarborTestSpec(stem: "test_session_fleet", fixtures: "tests/fixtures/fleet"),
  AgentHarborTestSpec(stem: "test_discovery"),
  AgentHarborTestSpec(stem: "test_inbox", fixtures: "tests/fixtures/inbox"),
  AgentHarborTestSpec(stem: "test_session_requests"),
  AgentHarborTestSpec(stem: "test_session_actions"),
  AgentHarborTestSpec(stem: "test_manager_conversations"),
  AgentHarborTestSpec(stem: "test_credential_destination"),
  AgentHarborTestSpec(stem: "test_credential_not_sent_remote"),
  AgentHarborTestSpec(stem: "test_real_server_actions", realServer: true),
  AgentHarborTestSpec(stem: "test_native_deadlines"),
  AgentHarborTestSpec(stem: "test_credential_redirect"),
  AgentHarborTestSpec(stem: "test_native_redirects"),
  AgentHarborTestSpec(stem: "test_native_client_constructor", sources: true),
  AgentHarborTestSpec(stem: "test_native_stream_until"),
  AgentHarborTestSpec(stem: "test_real_server_ready", realServer: true),
  AgentHarborTestSpec(stem: "test_real_server_stop", realServer: true),
  AgentHarborTestSpec(stem: "test_real_server_changes", realServer: true),
  AgentHarborTestSpec(stem: "test_mock_agent_binary"),
  AgentHarborTestSpec(stem: "test_server_binary"),
  AgentHarborTestSpec(stem: "test_server_ends_with_test"),
  AgentHarborTestSpec(stem: "test_nimcache_is_worktree_local", compiler: true),
] & (when defined(windows): newSeq[AgentHarborTestSpec]() else: @[
  # The certificate authority is nim-everywhere's test kit. It links OpenSSL,
  # which the Windows release archives do not provide.
  AgentHarborTestSpec(stem: "test_native_tls_peer_name", defines: @["ssl"],
    paths: @["../nim-everywhere/tests"])])

# The JS matrix. ``build-js`` compiles ``jsBuildSpecs`` for the browser target
# (compile-only); ``test-js`` compiles ``jsTestSpecs`` for Node and runs each
# through the JS test gate. Keep both in step with the ``Justfile``.
const jsBuildSpecs: seq[AgentHarborTestSpec] = @[
  AgentHarborTestSpec(stem: "test_agent_harbor"),
  AgentHarborTestSpec(stem: "test_session_fleet", fixtures: "tests/fixtures/fleet"),
  AgentHarborTestSpec(stem: "test_inbox", fixtures: "tests/fixtures/inbox"),
  AgentHarborTestSpec(stem: "test_session_requests"),
  AgentHarborTestSpec(stem: "test_manager_conversations"),
  AgentHarborTestSpec(stem: "test_credential_destination"),
  AgentHarborTestSpec(stem: "test_credential_not_sent_remote"),
  AgentHarborTestSpec(stem: "test_discovery_node"),
  AgentHarborTestSpec(stem: "test_server_binary_node"),
  AgentHarborTestSpec(stem: "test_server_ends_with_test_node"),
  AgentHarborTestSpec(stem: "test_real_server_node", realServer: true),
]
const jsTestSpecs: seq[AgentHarborTestSpec] = @[
  AgentHarborTestSpec(stem: "test_agent_harbor"),
  AgentHarborTestSpec(stem: "test_session_fleet", fixtures: "tests/fixtures/fleet"),
  AgentHarborTestSpec(stem: "test_inbox", fixtures: "tests/fixtures/inbox"),
  AgentHarborTestSpec(stem: "test_session_requests"),
  AgentHarborTestSpec(stem: "test_session_actions"),
  AgentHarborTestSpec(stem: "test_manager_conversations"),
  AgentHarborTestSpec(stem: "test_credential_destination"),
  AgentHarborTestSpec(stem: "test_credential_not_sent_remote"),
  AgentHarborTestSpec(stem: "test_discovery_node"),
  AgentHarborTestSpec(stem: "test_server_binary_node"),
  AgentHarborTestSpec(stem: "test_server_ends_with_test_node"),
  AgentHarborTestSpec(stem: "test_real_server_node", realServer: true),
]

# The JS pass/fail rule, shared with the ``Justfile``'s ``test-js`` recipe.
const JsTestGate = "tools/nim-js-test-gate.cjs"

package nim_agent_harbor:
  devEnv:
    when not defined(windows):
      useFlakeDevShell()

  defaultToolProvisioning (when defined(windows): tarball else: path)

  uses:
    # Toolchain floor — the PATH-resolvable binaries the build needs.
    # ``nim`` compiles the test binary (the ``buildNimUnittest.build`` edge
    # below); ``gcc`` is the C back-end ``nim c`` shells out to. Mirrors the
    # nimble file's ``requires "nim >= 2.0.0"`` (the nix dev shell supplies
    # Nim 2.2.x).
    "nim >=2.0"
    # ``just`` runs the ``Justfile`` inside this environment; its PATH holds
    # only declared tools, so an undeclared ``just`` is "Requested command not
    # found: 'just'" (Windows) / "cannot execute just" (macOS).
    "just >=1"
    # ``tools/check-dependencies.sh`` runs as a graph edge under ``bash``
    # and searches with ``grep``.
    "sh"
    "bash >=4"
    "grep"
    # Runs the ``nim js -d:nodejs`` output of the JS test matrix.
    "node >=18"
    # ``test_real_server_actions`` makes a git repository for its probe task.
    "git"
    # The TLS test (``-d:ssl``) links libssl and libcrypto and loads them.
    when not defined(windows):
      "openssl"
    # The C back-end `nim c` shells out to: Apple clang on macOS, gcc elsewhere.
    # The action PATH holds only declared tools, so macOS needs clang declared
    # (otherwise: `clang: command not found`).
    when defined(macosx):
      "clang >=14"
    else:
      "gcc >=12"

    # Sibling Nim-library producer, built from source. ``src/nim_agent_harbor/{client,fake}.nim`` ``import
    # nim_everywhere``; naming the ``nim-everywhere`` workspace project here
    # makes reprobuild build it from source (its ``library nim_everywhere``)
    # and thread its ``src/`` onto this repo's ``nim c --path:`` via the
    # ``nimPathDirs`` aux channel — replacing the ``Justfile``'s hardcoded
    # ``--path:../nim-everywhere/src``.
    "nim-everywhere"

  # Library declaration — the ``src/`` tree the ``Justfile`` puts on
  # ``--path`` is importable when this package is consumed via
  # ``uses: "nim-agent-harbor"``. The umbrella is
  # ``src/nim_agent_harbor.nim``; consumers may also import the submodules
  # under ``src/nim_agent_harbor/`` directly.
  library nim_agent_harbor

  build:
    # Reprobuild's two-edge test template: one
    # compile-only BUILD edge + one EXECUTE edge per test file. BUILD halves
    # collect into ``test-builds`` (compile-only verification); EXECUTE
    # halves collect into ``test`` so ``repro test`` / ``repro build test``
    # materialise the runnable closure (each execute edge transitively
    # depends on its build edge). ``paths = @["src"]`` reproduces the repo's
    # ``--path:src``; the sibling ``nim_everywhere`` src root is threaded
    # automatically by reprobuild off ``uses:
    # "nim-everywhere"``.
    var testBuildActions: seq[BuildActionDef] = @[]
    var testExecuteActions: seq[BuildActionDef] = @[]

    proc compileInputs(spec: AgentHarborTestSpec): seq[string] =
      result = @["src", "nim_agent_harbor.nimble", "config.nims"]
      if spec.fixtures.len > 0:
        result.add(spec.fixtures)

    proc bindRuntimeTools(actionId: string; spec: AgentHarborTestSpec) =
      ## The programs a test starts at run time. An execute action's PATH
      ## holds only the tools it names, so each one is named here. A
      ## real-server test names none and so keeps the PATH `repro` was started
      ## with: the server it starts, and the commands that server runs, are not
      ## this graph's tools. Its edge is never cached.
      if spec.realServer:
        appendRegisteredActionEnvPassthrough(actionId, ["AH_SERVER_BIN"])
        return
      if spec.compiler:
        appendRegisteredActionToolIdentityRefs(actionId, ["nim"])
        when defined(macosx):
          appendRegisteredActionToolIdentityRefs(actionId, ["clang"])
        else:
          appendRegisteredActionToolIdentityRefs(actionId, ["gcc"])

    for spec in nativeTestSpecs:
      let edge = buildNimUnittest.build(
        source = "tests/" & spec.stem & ".nim",
        binary = "build/test-bin/" & spec.stem,
        paths = @["src"] & spec.paths,
        defines = spec.defines,
        actionId = "nim_agent_harbor.test_build." & spec.stem,
        extraInputs = compileInputs(spec))
      # Bind Nim's real platform C backend to the compile action.
      when defined(macosx):
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["clang"])
      else:
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["gcc"])
      testBuildActions.add(edge.action)
      # ``registerImplicitName = false`` because the BUILD edge already owns
      # the binary basename as the implicit target name; the explicit
      # ``actionId`` is the execute edge's selector (mirrors reprobuild's
      # ``repro.nim`` two-edge shape).
      # A test that compiles a program at run time (``compiler``) or reads
      # the sources (``sources``) reads ``src`` then, not only through its
      # binary, so the run edge names it.
      let runInputs =
        if spec.compiler or spec.sources: @["src", "nim_agent_harbor.nimble", "config.nims"]
        else: newSeq[string]()
      let executeEdge = edge.testBinary.run(
        actionId = "nim_agent_harbor.test_execute." & spec.stem,
        registerImplicitName = false,
        cacheable = not spec.realServer,
        extraInputs = runInputs)
      bindRuntimeTools(executeEdge.id, spec)
      if "ssl" in spec.defines:
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["openssl"])
        appendRegisteredActionToolIdentityRefs(executeEdge.id, ["openssl"])
      testExecuteActions.add(executeEdge)

    # --- JavaScript back-end ---------------------------------------------
    # ``build-js``: ``nim js`` for the browser target (no ``-d:nodejs``),
    # compile-only, exactly as the recipe does; nothing runs the output.
    var jsBuildActions: seq[BuildActionDef] = @[]
    for spec in jsBuildSpecs:
      jsBuildActions.add(nim.js(
        source = "tests/" & spec.stem & ".nim",
        # ``.browser.js``: the implicit target name is the output basename,
        # and the ``test-js`` edges below emit ``<stem>.js``.
        output = "build/js/" & spec.stem & ".browser.js",
        paths = @["src"],
        actionId = "nim_agent_harbor.js_build." & spec.stem,
        extraInputs = compileInputs(spec)))

    # ``test-js``: ``nim js -r`` implies ``-d:nodejs`` (it makes a failing
    # ``unittest`` exit non-zero under Node), so the compile edge adds it
    # itself. The execute edge runs the emitted module through
    # ``tools/nim-js-test-gate.cjs``, the same pass/fail rule the direct
    # ``just test-js`` recipe applies: no failure sentinel, Node exits 0, and
    # at least one ``[OK]`` line. Node's exit status alone would pass a module
    # that registered no test at all.
    var jsTestBuildActions: seq[BuildActionDef] = @[]
    var jsTestExecuteActions: seq[BuildActionDef] = @[]
    for spec in jsTestSpecs:
      let jsOut = "build/js-test/" & spec.stem & ".js"
      let jsTestBuildEdge = nim.js(
        source = "tests/" & spec.stem & ".nim",
        output = jsOut,
        defines = @["nodejs"],
        paths = @["src"],
        actionId = "nim_agent_harbor.js_test_build." & spec.stem,
        extraInputs = compileInputs(spec))
      let jsTestExecuteEdge = node(
        args = @[JsTestGate, jsOut],
        actionId = "nim_agent_harbor.js_test_execute." & spec.stem,
        after = @[jsTestBuildEdge],
        cacheable = not spec.realServer,
        extraInputs = @[JsTestGate, jsOut])
      bindRuntimeTools(jsTestExecuteEdge.id, spec)
      jsTestBuildActions.add(jsTestBuildEdge)
      jsTestExecuteActions.add(jsTestExecuteEdge)

    # --- Dependency boundary ----------------------------------------------
    # ``just build`` and ``just test`` both start with ``check-dependencies``:
    # the library must not import the ACP bindings, nor put their sources on
    # the build's search path (the ``Justfile`` or ``repro.nim``'s ``uses:``).
    # It reads only ``src``, ``tests``, the ``Justfile`` and ``repro.nim``, so it is an ordinary cacheable check. A bare
    # ``repro build`` leaves out every action of the ``test`` collection, so
    # the check is declared twice, once for each entry point; on a tree that
    # passed one, the other answers from the same inputs.
    proc dependencyCheck(entryPoint: string): BuildActionDef =
      result = shell(
        command = "bash tools/check-dependencies.sh",
        actionId = "nim_agent_harbor.check_dependencies." & entryPoint,
        extraInputs = @["tools/check-dependencies.sh", "src", "tests",
                        "Justfile", "repro.nim"])
      appendRegisteredActionToolIdentityRefs(result.id, ["sh", "bash", "grep"])
    let buildDependencyCheck = dependencyCheck("build")
    let testDependencyCheck = dependencyCheck("test")

    discard collect("js-build", jsBuildActions)
    discard collect("js-test-builds", jsTestBuildActions)
    discard collect("js-test", jsTestExecuteActions)
    # ``just build`` / ``just test`` span both back-ends and the dependency
    # check, so all of it joins the collections a bare ``repro build`` and
    # ``repro test`` run.
    testBuildActions.add(jsBuildActions)
    testBuildActions.add(jsTestBuildActions)
    testBuildActions.add(buildDependencyCheck)
    testExecuteActions.add(jsTestExecuteActions)
    testExecuteActions.add(testDependencyCheck)

    discard collect("test", testExecuteActions)
    discard collect("test-builds", testBuildActions)
