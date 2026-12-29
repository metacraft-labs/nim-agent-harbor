alias t := test
alias fmt := format

paths := "--path:src --path:../nim-everywhere/src"
# nim-everywhere's throwaway certificate authority, for the TLS test.
tls_kit := "--path:../nim-everywhere/tests"

# `build` and `test` go through the Reprobuild graph (`repro.nim`), which
# carries every leg the direct recipes below run: `check-dependencies`, each
# native test binary with its flags, the browser-target `nim js` compiles,
# and the Node runs judged by `tools/nim-js-test-gate.cjs`. A bare
# `repro build` builds the test binaries and JS modules and runs the
# dependency check; `repro test` also runs the tests. The direct recipes stay
# for running one back-end by hand.
build:
    repro build


build-native:
    nim c --threads:on -d:futureLogging {{paths}} tests/test_native_stream_lifecycle.nim
    nim c {{paths}} tests/test_agent_harbor.nim
    nim c {{paths}} tests/test_real_server_auth.nim
    nim c {{paths}} tests/test_real_server_fleet.nim
    nim c {{paths}} tests/test_real_server_session_events.nim
    nim c {{paths}} tests/test_real_server_cli.nim
    nim c {{paths}} tests/test_session_fleet.nim
    nim c {{paths}} tests/test_discovery.nim
    nim c {{paths}} tests/test_inbox.nim
    nim c {{paths}} tests/test_sse_chunks.nim
    nim c {{paths}} tests/test_server_launch.nim
    nim c {{paths}} tests/test_session_requests.nim
    nim c {{paths}} tests/test_manager_conversations.nim
    nim c {{paths}} tests/test_credential_destination.nim
    nim c {{paths}} tests/test_credential_not_sent_remote.nim
    nim c --threads:on {{paths}} tests/test_native_deadlines.nim
    nim c --threads:on {{paths}} tests/test_credential_redirect.nim
    nim c --threads:on {{paths}} tests/test_native_redirects.nim
    nim c --threads:on {{paths}} tests/test_native_client_constructor.nim
    nim c --threads:on -d:ssl {{paths}} {{tls_kit}} tests/test_native_tls_peer_name.nim
    nim c --threads:on {{paths}} tests/test_native_stream_until.nim
    nim c --threads:on {{paths}} tests/test_real_server_ready.nim
    nim c {{paths}} tests/test_real_server_stop.nim
    nim c {{paths}} tests/test_real_server_changes.nim
    nim c {{paths}} tests/test_mock_agent_binary.nim
    nim c {{paths}} tests/test_server_binary.nim
    nim c {{paths}} tests/test_server_ends_with_test.nim
    nim c {{paths}} tests/test_nimcache_is_worktree_local.nim

build-js:
    nim js {{paths}} tests/test_agent_harbor.nim
    nim js {{paths}} tests/test_session_fleet.nim
    nim js {{paths}} tests/test_inbox.nim
    nim js {{paths}} tests/test_sse_chunks.nim
    nim js {{paths}} tests/test_server_launch.nim
    nim js {{paths}} tests/test_session_requests.nim
    nim js {{paths}} tests/test_manager_conversations.nim
    nim js {{paths}} tests/test_credential_destination.nim
    nim js {{paths}} tests/test_credential_not_sent_remote.nim
    nim js {{paths}} tests/test_discovery_node.nim
    nim js {{paths}} tests/test_server_binary_node.nim
    nim js {{paths}} tests/test_server_ends_with_test_node.nim
    nim js {{paths}} tests/test_real_server_node.nim

test:
    repro test

test-native:
    nim c -r --threads:on -d:futureLogging {{paths}} tests/test_native_stream_lifecycle.nim
    nim c -r {{paths}} tests/test_agent_harbor.nim
    nim c -r {{paths}} tests/test_real_server_auth.nim
    nim c -r {{paths}} tests/test_real_server_fleet.nim
    nim c -r {{paths}} tests/test_real_server_session_events.nim
    nim c -r {{paths}} tests/test_real_server_cli.nim
    nim c -r {{paths}} tests/test_session_fleet.nim
    nim c -r {{paths}} tests/test_discovery.nim
    nim c -r {{paths}} tests/test_inbox.nim
    nim c -r {{paths}} tests/test_sse_chunks.nim
    nim c -r {{paths}} tests/test_server_launch.nim
    nim c -r {{paths}} tests/test_session_requests.nim
    nim c -r {{paths}} tests/test_session_actions.nim
    nim c -r {{paths}} tests/test_manager_conversations.nim
    nim c -r {{paths}} tests/test_credential_destination.nim
    nim c -r {{paths}} tests/test_credential_not_sent_remote.nim
    nim c -r --threads:on {{paths}} tests/test_credential_redirect.nim
    nim c -r --threads:on {{paths}} tests/test_native_redirects.nim
    nim c -r --threads:on {{paths}} tests/test_native_client_constructor.nim
    nim c -r --threads:on -d:ssl {{paths}} {{tls_kit}} tests/test_native_tls_peer_name.nim
    nim c -r {{paths}} tests/test_real_server_actions.nim
    nim c -r --threads:on {{paths}} tests/test_native_deadlines.nim
    nim c -r --threads:on {{paths}} tests/test_native_stream_until.nim
    nim c -r --threads:on {{paths}} tests/test_real_server_ready.nim
    nim c -r {{paths}} tests/test_real_server_stop.nim
    nim c -r {{paths}} tests/test_real_server_changes.nim
    nim c -r {{paths}} tests/test_mock_agent_binary.nim
    nim c -r {{paths}} tests/test_server_binary.nim
    nim c -r {{paths}} tests/test_server_ends_with_test.nim
    nim c -r {{paths}} tests/test_nimcache_is_worktree_local.nim

test-js:
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_agent_harbor.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_session_fleet.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_inbox.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_sse_chunks.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_server_launch.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_session_requests.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_session_actions.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_manager_conversations.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_credential_destination.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_credential_not_sent_remote.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_discovery_node.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_server_binary_node.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_server_ends_with_test_node.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_real_server_node.nim

lint: check-dependencies lint-nim lint-nix

check-dependencies:
    bash tools/check-dependencies.sh

lint-nim:
    nim check --threads:on -d:futureLogging {{paths}} tests/test_native_stream_lifecycle.nim
    nim check {{paths}} tests/test_agent_harbor.nim
    nim check {{paths}} tests/test_real_server_auth.nim
    nim check {{paths}} tests/test_real_server_fleet.nim
    nim check {{paths}} tests/test_real_server_session_events.nim
    nim check {{paths}} tests/test_real_server_cli.nim
    nim check {{paths}} tests/test_session_fleet.nim
    nim check {{paths}} tests/test_discovery.nim
    nim check {{paths}} tests/test_inbox.nim
    nim check {{paths}} tests/test_sse_chunks.nim
    nim check {{paths}} tests/test_server_launch.nim
    nim check {{paths}} tests/test_session_requests.nim
    nim check {{paths}} tests/test_manager_conversations.nim
    nim check {{paths}} tests/test_credential_destination.nim
    nim check {{paths}} tests/test_credential_not_sent_remote.nim
    nim check --threads:on {{paths}} tests/test_native_deadlines.nim
    nim check --threads:on {{paths}} tests/test_credential_redirect.nim
    nim check --threads:on {{paths}} tests/test_native_redirects.nim
    nim check --threads:on {{paths}} tests/test_native_client_constructor.nim
    nim check --threads:on -d:ssl {{paths}} {{tls_kit}} tests/test_native_tls_peer_name.nim
    nim check --threads:on {{paths}} tests/test_native_stream_until.nim
    nim check --threads:on {{paths}} tests/test_real_server_ready.nim
    nim check {{paths}} tests/test_real_server_stop.nim
    nim check {{paths}} tests/test_real_server_changes.nim
    nim check {{paths}} tests/test_server_binary.nim
    nim check {{paths}} tests/test_server_ends_with_test.nim
    nim check {{paths}} tests/test_nimcache_is_worktree_local.nim

lint-nix:
    nixfmt --check flake.nix

format: format-nim format-nix

format-nim:
    nimpretty src/nim_agent_harbor.nim src/nim_agent_harbor/*.nim tests/*.nim

format-nix:
    nixfmt flake.nix

bump-version version:
    sed -i "s/^version       = .*/version       = \"{{version}}\"/" nim_agent_harbor.nimble
    printf "%s\n" "{{version}}" > VERSION

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes.
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh
    bash tests/test_dev_shell_linked_worktree.sh

# Compile the CI engine's real reader (the fleet Reprobuild pin) against the
# shipping lock. Needs adjacent metacraft-github-actions (pins/reprobuild.json)
# and Reprobuild Git checkouts, the latter containing the pinned revision
# (or --reprobuild <dir> with a source tree of that revision), and python3.
test-ci-engine-lock:
    python3 tests/test_ci_engine_reads_committed_lock.py
