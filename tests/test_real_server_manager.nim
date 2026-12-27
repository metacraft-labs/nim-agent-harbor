## The Manager's conversations against a real Agent Harbor REST server
## (`spec/manager-conversations.md`), over the library's native transport.
##
## NOT IN ANY TEST LIST, on purpose: a real Agent Harbor server may not run on
## a ZFS or btrfs host (it can damage datasets there), and the hosts this was
## written on are such. It is kept so that it runs where a server may: build it
## with `nim c -r` like the other real-server tests and name the server in
## `AH_SERVER_BIN`. It refuses to start the server when the folder the server
## would keep its state in is on ZFS or btrfs, and says so.
##
## What it checks, with the server `startServer` starts (no Manager
## configuration, so it runs no Manager):
## - the status reads as `maNotRunning`, with the server's reason code;
## - a conversation is still created, with the operator's turn first, and a
##   `system` turn says that no Manager runs;
## - a sent turn comes back as the next turn, and a read holds it;
## - the event stream gives the turns as `turn` frames;
## - an unknown conversation is a typed refusal (404).
## A server that runs a Manager needs an installed agent CLI and a Manager
## configuration; the running case is covered by the fake
## (`tests/test_manager_conversations.nim`) until a safe host has both.
##
## Native only.

import std/[os, osproc, sequtils, strutils]
import unittest
import nim_agent_harbor
import nim_agent_harbor/testing/real_server

const apiKey = "nim-agent-harbor-manager-key"

proc fileSystemOf(path: string): string =
  ## The file system type `path` lies on, as GNU `stat -f` names it; "" when
  ## it cannot tell (BSD `stat` on macOS has no `-c`), and then the test does
  ## not start the server: the check fails closed.
  let (output, code) = execCmdEx("stat -f -c %T " & quoteShell(path))
  if code != 0: return ""
  output.strip()

suite "real ah-rest-server Manager conversations":
  let binary = serverBinary()

  test "status, create, send, read, follow and refuse against a real server":
    # `startServer` keeps the server's state under /tmp (`createTempDir` in
    # testing/real_server.nim), whatever $TMPDIR says: that is the folder checked.
    let fsType = fileSystemOf("/tmp")
    if binary.len == 0:
      echo NoServerBinary
      fail()
    elif fsType.len == 0 or fsType in ["btrfs", "zfs"]:
      echo "refused: the server's state folder /tmp is on " &
        (if fsType.len == 0: "a file system this test cannot name" else: fsType) &
        ", where a real Agent Harbor server may not run"
      fail()
    else:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      var client = newNativeHarborClient(server.baseUrl, apiKeyAuth(apiKey))
      client.frameStreamTransport = nativeHarborFrameStream(timeoutMs = 20_000)

      let availability = client.fetchManagerAvailability()
      check availability.kind == maNotRunning
      check availability.reasonCode.len > 0
      check availability.message.len > 0

      let conv = client.createConversation("Add a ledger to the TUI")
      check conv.id.len > 0
      check conv.turns.len >= 1
      check conv.turns[0].author == "operator"
      check conv.turns[0].text == "Add a ledger to the TUI"

      let turn = client.sendTurn(conv.id, "and its tests")
      check turn.author == "operator"
      check turn.text == "and its tests"
      check "and its tests" in client.fetchConversation(conv.id).turns.mapIt(it.text)

      # The answer arrives later: follow the events until the system turn
      # that says no Manager runs (the stream's 20 s idle limit ends a wait
      # for one that never comes, and then the check fails).
      var system = false
      var turnFrames = 0
      try:
        client.followConversationEvents(conv.id, proc(f: ConversationFrame): bool =
          if f.kind == cfkTurn:
            inc turnFrames
            if f.turn.author == "system": system = true
          not system)
      except HarborError:
        discard
      check turnFrames >= 2
      check system

      try:
        discard client.fetchConversation("no-such-conversation")
        check false
      except HarborActionRefused as e:
        check e.status == 404
