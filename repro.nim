## Reprobuild project file for nim-agent-harbor.
##
## **Typed-Cross-Project-Deps rollout — the first genuine Nim-library
## CONSUMER (SC-11 develop-mode from-source sibling consumption).** Unlike
## the Wave-0 leaves (nim-acp / nim-termctl / nim-pty / nim-libvterm /
## nim-stackable-hooks / nim-everywhere), this repo is NOT a leaf: its
## ``src/`` imports a sibling workspace Nim library at build time —
## ``src/nim_agent_harbor/client.nim`` and ``.../fake.nim`` both
## ``import nim_everywhere`` (the umbrella at ``../nim-everywhere/src/
## nim_everywhere.nim``). The repo's own ``Justfile`` resolves that import
## with a hand-maintained ``paths := "--path:src --path:../nim-everywhere/src"``
## (``Justfile:4``) threaded onto every ``nim c``. This recipe expresses
## that sibling dependency the reprobuild-native way instead:
##
##   * ``uses: "nim-everywhere"`` names the sibling PRODUCER project by its
##     workspace directory name (the selector ``findSiblingProjectFile``
##     resolves to ``../nim-everywhere/repro.nim``). The producer declares
##     ``library nim_everywhere`` (``nim-everywhere/repro.nim:167``) with no
##     ``exportedPath`` (convention default ``"src"``), so the SC-11 Nim
##     library-source channel (Cross-Repo-Source-Consumption.md §4.2a)
##     builds the sibling from source and threads its ``src/`` onto THIS
##     repo's ``nim c --path:`` via the ``nimPathDirs`` aux channel — no
##     hardcoded ``../nim-everywhere/src``, no direnv, no Justfile ``--path:``.
##     Editing the sibling's ``src/`` invalidates+rebuilds this repo's test
##     compiles (the reused SC-4 fold, §4.2a.5).
##
## nim-everywhere is in the rollout's AVAILABLE set (it ships a landed
## ``repro.nim`` with ``library nim_everywhere``), so this is a proper
## ``uses: "<sibling>"`` develop-mode consumption per SC-11 — NOT a SKIP and
## NOT a hardcoded path.
##
## A Mode 1 / Mode 3 hybrid (per
## ``reprobuild-specs/Three-Mode-Convention-System.md``) modelled on the
## canonical ``runquota/repro.nim`` / ``nim-acp/repro.nim`` recipes:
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
##   test template from ``reprobuild-specs/Package-Model.md`` §"The test
##   template", exactly as reprobuild's own ``repro.nim`` does it. The BUILD
##   halves collect into ``test-builds`` and the EXECUTE halves into ``test``
##   so ``repro build test`` / ``repro test`` materialise the runnable
##   closure.
##
## **``paths = @["src"]``.** The repo ships no ``config.nims`` / ``nim.cfg``;
## its ``Justfile`` supplies ``--path:src`` explicitly on every ``nim c``
## line (the ``--path:../nim-everywhere/src`` half is now supplied by the
## SC-11 channel, not this slot). So every BUILD edge passes
## ``paths = @["src"]`` to reproduce the local ``--path:src``; without it
## ``import nim_agent_harbor`` does not resolve. ``src`` and the nimble file
## are ``extraInputs`` so the monitor tracks the transitively imported
## ``src/nim_agent_harbor/`` modules.
##
## **Per-test platform gating.** The single ``tests/test_agent_harbor.nim``
## imports only ``std/json``, ``std/strutils``, ``unittest``, and
## ``nim_agent_harbor`` (which pulls in the sibling ``nim_everywhere``). It
## carries NO ``{.error.}`` module guard, NO OS-only import, and NO
## ``when defined(<os>)`` head-guard — it compiles + runs to ``exit 0`` on
## this Linux host under the default native backend, exactly what the repo's
## own ``just test-native`` (``nim c -r --path:src …``) runs. So there is a
## single unconditional test edge — no per-OS partition. (The repo's
## ``just test`` also runs a ``nim js`` pass via
## ``tools/nim-js-test-gate.sh``; the JS backend is a separate matrix point
## outside the two-edge native template — the native ``nim c -r`` pass is
## the baseline this corpus models, mirroring how the ``nim-everywhere``
## leaf recipe models the default-native pass and treats the JS/backend
## matrix reruns as a follow-on define/backend overlay on the same sources.)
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
    ## One entry per test file. ``source`` is the repo-relative ``.nim``
    ## path; ``binary`` is the ``build/test-bin/<stem>`` output.
    source: string
    binary: string

# The corpus includes portable protocol assertions and a native real-TCP
# control-deadline suite. The latter is deliberately outside the JS gate. It compiles
# + runs to exit 0 on every host (pure ``std/json`` + ``std/strutils`` +
# ``unittest`` + ``nim_agent_harbor``/``nim_everywhere`` — no OS gate), so
# there is one unconditional edge and no per-OS partition.
const portableTestSpecs: seq[AgentHarborTestSpec] = @[
  AgentHarborTestSpec(source: "tests/test_native_stream_lifecycle.nim",
    binary: "build/test-bin/test_native_stream_lifecycle"),
  AgentHarborTestSpec(source: "tests/test_native_deadlines.nim",
    binary: "build/test-bin/test_native_deadlines"),
  AgentHarborTestSpec(source: "tests/test_native_stream_until.nim",
    binary: "build/test-bin/test_native_stream_until"),
  AgentHarborTestSpec(source: "tests/test_real_server_ready.nim",
    binary: "build/test-bin/test_real_server_ready"),
  AgentHarborTestSpec(source: "tests/test_agent_harbor.nim",
    binary: "build/test-bin/test_agent_harbor"),
  AgentHarborTestSpec(source: "tests/test_session_fleet.nim",
    binary: "build/test-bin/test_session_fleet"),
  AgentHarborTestSpec(source: "tests/test_discovery.nim",
    binary: "build/test-bin/test_discovery"),
]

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
    # ``just`` runs the Justfile cross-checks (``just build`` / ``just test``)
    # that CI re-plays inside this environment; the environment's PATH holds
    # only declared tools, so an undeclared ``just`` is "Requested command not
    # found: 'just'" (Windows) / "cannot execute just" (macOS).
    "just >=1"
    when defined(windows):
      # ``just`` runs recipes with ``sh``; ``check-dependencies.sh`` and
      # ``nim-js-test-gate.sh`` are bash scripts (Git for Windows' bash, whose
      # launcher also puts grep, mktemp and tee on the script's PATH); and
      # ``nim js -r`` (``just test-js``) executes the compiled JS under
      # ``node``. Linux/macOS get all three from the flake dev shell.
      "sh"
      "bash >=4"
      "node >=18"
    # The C back-end `nim c` shells out to: Apple clang on macOS, gcc elsewhere.
    # The action PATH holds only declared tools, so macOS needs clang declared
    # (otherwise: `clang: command not found`).
    when defined(macosx):
      "clang >=14"
    else:
      "gcc >=12"

    # Sibling Nim-library producer (SC-11 develop-mode from-source
    # consumption). ``src/nim_agent_harbor/{client,fake}.nim`` ``import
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
    # Two-edge test template (Package-Model.md §"The test template"): one
    # compile-only BUILD edge + one EXECUTE edge per test file. BUILD halves
    # collect into ``test-builds`` (compile-only verification); EXECUTE
    # halves collect into ``test`` so ``repro test`` / ``repro build test``
    # materialise the runnable closure (each execute edge transitively
    # depends on its build edge). ``paths = @["src"]`` reproduces the repo's
    # ``--path:src``; the sibling ``nim_everywhere`` src root is threaded
    # automatically by the SC-11 ``nimPathDirs`` channel off ``uses:
    # "nim-everywhere"``.
    var testBuildActions: seq[BuildActionDef] = @[]
    var testExecuteActions: seq[BuildActionDef] = @[]

    proc emitTestPair(source, binary: string;
                      buildActions, executeActions: var seq[BuildActionDef]) =
      var lastSlash = -1
      for i in 0 ..< binary.len:
        if binary[i] == '/' or binary[i] == '\\':
          lastSlash = i
      let stem =
        if lastSlash >= 0: binary[lastSlash + 1 .. ^1]
        else: binary
      let edge = buildNimUnittest.build(
        source = source,
        binary = binary,
        paths = @["src"],
        defines = (if source == "tests/test_native_stream_lifecycle.nim":
          @["futureLogging"] else: @[]),
        actionId = "nim_agent_harbor.test_build." & stem,
        # The fleet test embeds the captured server responses it reads.
        extraInputs = @["src", "nim_agent_harbor.nimble"] &
          (if source == "tests/test_session_fleet.nim": @["tests/fixtures/fleet"]
           else: @[]))
      # Bind Nim's real platform C backend to the compile action.
      when defined(macosx):
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["clang"])
      else:
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["gcc"])
      buildActions.add(edge.action)
      # ``registerImplicitName = false`` because the BUILD edge already owns
      # the binary basename as the implicit target name; the explicit
      # ``actionId`` is the execute edge's selector (mirrors reprobuild's
      # ``repro.nim`` two-edge shape).
      let executeEdge = edge.testBinary.run(
        actionId = "nim_agent_harbor.test_execute." & stem,
        registerImplicitName = false)
      executeActions.add(executeEdge)

    for spec in portableTestSpecs:
      emitTestPair(spec.source, spec.binary,
        testBuildActions, testExecuteActions)

    discard collect("test", testExecuteActions)
    discard collect("test-builds", testBuildActions)
