## A sudo decision that carries the operator's credential, for a plain-http
## remote server, is refused and never handed to the transport.
##
## This suite uses the client's public API only (`newHarborClient`,
## `decideApproval`, `HarborError`), as an application does. The transport is
## a recording closure, not a server: what is under test is whether the
## request reaches it at all. Runs on the C and JS targets.

import std/unittest
import nim_everywhere
import nim_agent_harbor

suite "a credential and a remote http server":
  test "a sudo password for http://remote.example is refused and not sent":
    var sent = 0
    let c = newHarborClient("http://remote.example", proc(request: HttpRequest): HttpResponse =
      inc sent
      HttpResponse(status: 200, body: """{"accepted": true}"""),
      HarborAuth(kind: akApiKey, token: "k"))
    var refused = false
    try:
      discard c.decideApproval("s1", "7", akSudo, avAllow, credential = "hunter2")
    except HarborError:
      refused = true
    check refused
    check sent == 0
