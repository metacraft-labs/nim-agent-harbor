## Where a request carrying the operator's credential may go
## (`credential_destination`): over https, to a loopback literal, or
## over a unix socket, and nowhere else, at every point a request is built or
## sent: `decideApprovalRequest` and every `newHarborClient`'s transport. The
## native transport's own check is in `test_credential_redirect.nim`.
##
## The transport here is a recording closure, not a server: what is under test
## is whether the request is handed to it at all, and a real server would add
## a network round trip and nothing the check reads. Runs on the C and JS
## targets.
##
## Mutant this suite must catch: the check dropped (`checkCredentialDestination`
## returning at once) -> "a credential to plain http on a remote host is
## refused, by name"; the check dropped from `decideApprovalRequest` ->
## "a decision is not built for an unsafe destination"; only the start of the host compared with the loopback
## address -> "a URL whose host only looks like loopback is refused".

import std/[json, strutils]
import unittest
import nim_everywhere
import nim_agent_harbor

var sent: seq[string]

proc recording(base: string): HarborClient =
  newHarborClient(base, proc(request: HttpRequest): HttpResponse =
    sent.add request.url
    HttpResponse(status: 200, body: """{"accepted": true}"""),
    HarborAuth(kind: akApiKey, token: "k"))

proc decide(base: string; credential = "hunter2"): string =
  ## "" when the decision was sent, else the refusal.
  try:
    discard recording(base).decideApproval("s1", "7", akSudo, avAllow, credential)
    ""
  except HarborError as e:
    e.msg

suite "a credential goes only to a safe destination":
  setup: sent.setLen(0)

  test "a credential to plain http on a remote host is refused, by name":
    for base in ["http://harbor.example.com", "http://10.0.0.5:8080",
                 "http://192.168.1.2", "http://localhost.example.com",
                 "http://127.0.0.1.nip.io", "http://user@127.0.0.1",
                 "http://[::2]", "http://0177.0.0.1", "ftp://127.0.0.1",
                 "http://localhost", "http://localhost:7777", "http://LOCALHOST:9"]:
      let why = decide(base)
      check why.contains("refused to send the operator's credential")
      check not why.contains("hunter2")
    check sent.len == 0

  test "a URL whose host only looks like loopback is refused":
    # The host is what a URL parser takes it to be: what follows a user part,
    # and the whole of what follows a bracketed address.
    for base in ["http://127.0.0.1:80@harbor.example.com",
                 "http://127.0.0.1:x@harbor.example.com:8080",
                 "http://[::1]@harbor.example.com",
                 "http://[::1]:80@harbor.example.com",
                 "http://[::1].example.com", "http://127.0.0.1:80:81",
                 "http://127.0.0.1:", "http://127.0.0.1\\@harbor.example.com",
                 "//harbor.example.com", "/\\harbor.example.com",
                 "/\t/harbor.example.com", "https://harbor\n.example.com",
                 "unix://harbor.example.com", "UNIX://127.0.0.1",
                 "unix:harbor.example.com"]:
      check decide(base).contains("refused to send the operator's credential")
    check sent.len == 0

  test "a refusal names the host and never a URL's user part":
    let why = decide("http://ann:s3cret@harbor.example.com:8080")
    check why.contains("harbor.example.com")
    check not why.contains("ann")
    check not why.contains("s3cret")
    check sent.len == 0

  test "https and loopback literals are allowed":
    for base in ["https://harbor.example.com", "https://10.0.0.5:8443",
                 "http://127.0.0.1:7777", "http://127.10.20.30",
                 "http://[::1]:7777", "HTTPS://Harbor.Example.com"]:
      check decide(base) == ""
    check sent.len == 6

  test "the name localhost is refused by name; only address literals pass":
    # No name is ever resolved here, so a hosts entry or a resolver answer
    # that maps a name to loopback cannot widen what is allowed.
    let why = decide("http://localhost:7777")
    check why.contains("plain http to localhost")
    check sent.len == 0

  test "a request without a credential is not held to it":
    let c = recording("http://harbor.example.com")
    discard c.decideApproval("s1", "7", akSudo, avDeny)
    check sent.len == 1

  test "the check holds for a request sent through a client's transport directly":
    let c = recording("http://harbor.example.com")
    let req = newRequest(hmPost, "http://harbor.example.com/api/v1/sessions/s1/sudo-approvals/7/decision",
      $(%*{"decision": {"action": "allow"}, "credential": "hunter2"}))
    expect HarborError:
      discard c.transport(req)
    check sent.len == 0

  test "a body that is not JSON but names a credential is held to it":
    check carriesCredential("""{"credential": "x" """)
    check carriesCredential("""{"credenti\u0061l": "x"}""")
    check not carriesCredential("""{"text": "\u0061"}""")
    check not carriesCredential("""{"credential": ""}""")
    check not carriesCredential("""{"decision": {"action": "allow"}}""")
    check credentialDestinationRefusal("http://harbor.example.com").len > 0
    check credentialDestinationRefusal("unix:/run/ah.sock") == ""
    check credentialDestinationRefusal("/api/v1/sessions/s1/sudo-approvals/7/decision") == ""

  test "a decision is not built for an unsafe destination":
    # The builder alone: a host that sends requests itself never gets one.
    let c = recording("http://harbor.example.com")
    expect HarborError:
      discard c.decideApprovalRequest("s1", "7", akSudo, avAllow,
        credential = "hunter2")
    check c.decideApprovalRequest("s1", "7", akSudo, avDeny).url.len > 0
    check sent.len == 0

  test "a redirect answered to a credential is a refusal on any transport":
    let c = newHarborClient("https://harbor.example.com",
      proc(request: HttpRequest): HttpResponse =
        HttpResponse(status: 307, body: ""),
      HarborAuth(kind: akApiKey, token: "k"))
    let url = "https://harbor.example.com/api/v1/x"
    expect HarborError:
      discard c.transport(newRequest(hmPost, url, """{"credential": "hunter2"}"""))
    check c.transport(newRequest(hmPost, url, "{}")).status == 307
