## The writes a front-end sends to drive an Agent Harbor session -- a
## follow-up prompt, an answer to a question or permission gate, a sudo or
## domain approval decision, stop, pause and resume -- as requests, and how
## their answers are read.
##
## Pure: each case builds a request and checks its verb, path, headers and
## JSON body against the server's contract, or reads a response value built
## here. No server and no fake: the shapes are the contract's
## (agent-harbor `crates/ah-rest-api-contract`: `SessionPromptRequest`,
## `RespondToFeedbackRequest`, `ResolveSudoApprovalRequest`,
## `ResolveDomainApprovalRequest`; `crates/ah-rest-server/src/handlers/
## session_question_answer.rs` for the per-kind answer payload), and
## `tests/test_real_server_actions.nim` sends the same requests to a real
## server. Runs on the C and JS targets.

import std/[json, strutils]
import unittest
import nim_everywhere
import nim_agent_harbor

const base = "http://harbor.test"

proc client(): HarborClient =
  ## A client whose transport is never called: these cases only build
  ## requests and read responses.
  newHarborClient(base & "/", proc(request: HttpRequest): HttpResponse =
    raise newException(HarborError, "no transport in this test"),
    HarborAuth(kind: akApiKey, token: "k"))

proc headerOf(request: HttpRequest; name: string): string =
  for h in request.headers:
    if h.name.toLowerAscii == name.toLowerAscii: return h.value
  ""

proc bodyOf(request: HttpRequest): JsonNode = parseJson(request.body)

proc response(status: int; body: string): HttpResponse =
  HttpResponse(status: status, body: body)

suite "session action requests":
  test "a follow-up prompt goes to the session's prompt route":
    let r = client().promptSessionRequest("s1", "next step")
    check r.httpMethod == hmPost
    check r.url == base & "/api/v1/sessions/s1/prompt"
    check r.bodyOf == %*{"prompt": "next step"}
    check r.headerOf("Authorization") == "ApiKey k"
    check r.headerOf("Content-Type").startsWith("application/json")

  test "the session id is one encoded segment, and an id that names no session is refused":
    check client().promptSessionRequest("a/b c?d", "next").url ==
      base & "/api/v1/sessions/a%2Fb%20c%3Fd/prompt"
    for bad in ["", ".", ".."]:
      expect HarborError:
        discard client().promptSessionRequest(bad, "next")

  test "an operation id makes a prompt's delivery durable":
    let r = client().promptSessionRequest("s1", "next", operationId = "op-1")
    check r.bodyOf == %*{"prompt": "next", "operationId": "op-1"}

  test "an empty prompt is refused before it is sent":
    expect HarborError:
      discard client().promptSessionRequest("s1", "  \n")

  test "a free-form answer to a parked question":
    let r = client().answerQuestionRequest("s1", "s1:native-question:2",
      textAnswer("use the cache"))
    check r.httpMethod == hmPost
    check r.url == base & "/api/v1/sessions/s1/feedback/s1%3Anative-question%3A2/respond"
    check r.bodyOf == %*{"response": {"text": "use the cache"}}

  test "options and a confirmation, for a parked question or permission gate":
    let c = client()
    check c.answerQuestionRequest("s1", "q", optionsAnswer(@["allow_once"])).bodyOf ==
      %*{"response": {"optionIds": ["allow_once"]}}
    check c.answerQuestionRequest("s1", "q", confirmAnswer(false)).bodyOf ==
      %*{"response": {"confirm": false}}

  test "a session's feedback request (a numeric id) takes the feedback payload":
    # The route answers a numeric id that names one of the session's feedback
    # requests as the task route does, whose validation reads
    # `selectedOptions` and `confirmed`, not `optionIds` and `confirm`.
    let c = client()
    check c.answerQuestionRequest("s1", "42", optionsAnswer(@["a", "b"])).bodyOf ==
      %*{"response": {"selectedOptions": ["a", "b"]}}
    check c.answerQuestionRequest("s1", "42", confirmAnswer(true)).bodyOf ==
      %*{"response": {"confirmed": true}}
    check c.answerQuestionRequest("s1", "42", textAnswer("ok")).bodyOf ==
      %*{"response": {"text": "ok"}}

  test "a comment travels beside the answer":
    let r = client().answerQuestionRequest("s1", "q", textAnswer("yes"),
      comment = "checked")
    check r.bodyOf == %*{"response": {"text": "yes"}, "comment": "checked"}

  test "an empty answer is refused before it is sent":
    expect HarborError:
      discard client().answerQuestionRequest("s1", "q", textAnswer(" "))
    expect HarborError:
      discard client().answerQuestionRequest("s1", "q", optionsAnswer(@[]))

  test "sudo and domain decisions go to their own collections":
    let c = client()
    let sudo = c.decideApprovalRequest("s1", "7", akSudo, avAllow)
    check sudo.url == base & "/api/v1/sessions/s1/sudo-approvals/7/decision"
    check sudo.bodyOf == %*{"decision": {"action": "allow"}}
    let domain = c.decideApprovalRequest("s1", "8", akDomain, avDeny)
    check domain.url == base & "/api/v1/sessions/s1/domain-approvals/8/decision"
    check domain.bodyOf == %*{"decision": {"action": "deny"}}
    check c.decideApprovalRequest("s1", "9", akDomain, avAllowForSession).bodyOf ==
      %*{"decision": {"action": "allow-persist", "scope": "session"}}

  test "a sudo credential travels only in the sudo decision":
    # Over https: a credential is never built for plain http to a remote
    # host (`test_credential_destination.nim`).
    let c = newHarborClient("https://harbor.test", proc(request: HttpRequest): HttpResponse =
      raise newException(HarborError, "no transport in this test"),
      HarborAuth(kind: akApiKey, token: "k"))
    check c.decideApprovalRequest("s1", "7", akSudo, avAllow,
      credential = "pw").bodyOf ==
      %*{"decision": {"action": "allow"}, "credential": "pw"}
    expect HarborError:
      discard c.decideApprovalRequest("s1", "8", akDomain, avAllow,
        credential = "pw")

  test "an approval id the server cannot parse is refused before it is sent":
    expect HarborError:
      discard client().decideApprovalRequest("s1", "abc", akSudo, avAllow)

  test "stop, pause and resume":
    let c = client()
    for (request, verb) in [(c.stopSessionRequest("s1"), "stop"),
                            (c.pauseSessionRequest("s1"), "pause"),
                            (c.resumeSessionRequest("s1"), "resume")]:
      check request.httpMethod == hmPost
      check request.url == base & "/api/v1/sessions/s1/" & verb
      check request.bodyOf == newJObject()

  test "a task's feedback request is answered on the task's route":
    let c = client()
    let r = c.answerTaskFeedbackRequest("t1", "42", optionsAnswer(@["a"]))
    check r.httpMethod == hmPost
    check r.url == base & "/api/v1/tasks/t1/feedback/42/respond"
    check r.bodyOf == %*{"response": {"selectedOptions": ["a"]}}
    check c.answerTaskFeedbackRequest("t1", "42", confirmAnswer(false)).bodyOf ==
      %*{"response": {"confirmed": false}}

  test "the viewing heartbeat is a PUT without a body":
    let r = client().markViewingRequest("s1")
    check r.httpMethod == hmPut
    check r.url == base & "/api/v1/sessions/s1/viewing"
    check r.body == ""
    check r.headerOf("Authorization") == "ApiKey k"

  test "an approval request's verdict: approve, edit-and-approve, reject":
    let c = client()
    let r = c.approvalVerdictRequest("12", approve = true)
    check r.httpMethod == hmPost
    check r.url == base & "/api/v1/approval-requests/12/decision"
    check r.bodyOf == %*{"decision": "approve"}
    check c.approvalVerdictRequest("12", approve = true,
      editedText = "v1 is out today").bodyOf ==
      %*{"decision": "approve", "editedText": "v1 is out today"}
    check c.approvalVerdictRequest("12", approve = false,
      reason = "not yet").bodyOf ==
      %*{"decision": "reject", "reason": "not yet"}

  test "a rejection needs a reason, and an edit is for an approval only":
    expect HarborError:
      discard client().approvalVerdictRequest("12", approve = false)
    expect HarborError:
      discard client().approvalVerdictRequest("12", approve = false,
        reason = "no", editedText = "x")

  test "a session id is one path segment":
    check client().stopSessionRequest("a/b").url ==
      base & "/api/v1/sessions/a%2Fb/stop"

suite "session action outcomes":
  test "an accepted answer is returned":
    let body = actionOutcomeOf(response(200,
      """{"sessionId":"s1","request":"q","accepted":true,"deliverer":"human"}"""),
      "answer")
    check body["deliverer"].getStr == "human"

  test "an empty 2xx body is an accepted outcome":
    check actionOutcomeOf(response(200, ""), "stop") == newJObject()
    check actionOutcomeOf(response(204, ""), "stop") == newJObject()

  test "accepted: false is a refusal, with the server's reason and message":
    try:
      discard actionOutcomeOf(response(200,
        """{"accepted":false,"reason":"question_not_held","message":"gone"}"""),
        "answer")
      fail()
    except HarborActionRefused as refused:
      check refused.status == 200
      check refused.reason == "question_not_held"
      check refused.detail == "gone"
      check "gone" in refused.msg

  test "a prompt the server did not deliver is a refusal, with its stop reason":
    try:
      discard actionOutcomeOf(response(200,
        """{"sessionId":"s1","accepted":false,"stopReason":"not_live","stopDetail":"ended"}"""),
        "prompt")
      fail()
    except HarborActionRefused as refused:
      check refused.reason == "not_live"
      check refused.detail == "ended"

  test "an error status is a refusal, whatever its body":
    try:
      discard actionOutcomeOf(response(404, "no pending sudo approval with id 7"),
        "sudo decision")
      fail()
    except HarborActionRefused as refused:
      check refused.status == 404
      check refused.detail == "no pending sudo approval with id 7"
    try:
      discard actionOutcomeOf(response(400,
        """{"code":"bad_request","message":"the answer is empty"}"""), "answer")
      fail()
    except HarborActionRefused as refused:
      check refused.status == 400
      check refused.reason == "bad_request"
      check refused.detail == "the answer is empty"

  test "a refusal is a HarborError":
    expect HarborError:
      discard actionOutcomeOf(response(500, "boom"), "stop")

  test "a 2xx body that is not JSON is an error, not an accepted outcome":
    expect HarborError:
      discard actionOutcomeOf(response(200, "<html>"), "answer")

proc refusalOf(status: int; body: string): ref HarborActionRefused =
  ## The refusal `actionOutcomeOf` raises for this answer, or nil.
  try:
    discard actionOutcomeOf(response(status, body), "answer")
  except HarborActionRefused as refused:
    return refused

suite "session action ids and payloads":
  test "every id is one path segment, a space encoded as %20":
    let c = client()
    check c.stopSessionRequest("a b").url == base & "/api/v1/sessions/a%20b/stop"
    check c.answerQuestionRequest("s1", "q/1", textAnswer("x")).url ==
      base & "/api/v1/sessions/s1/feedback/q%2F1/respond"
    check c.answerTaskFeedbackRequest("t/1", "f/2", textAnswer("x")).url ==
      base & "/api/v1/tasks/t%2F1/feedback/f%2F2/respond"
    check c.approvalVerdictRequest("a/1", approve = true).url ==
      base & "/api/v1/approval-requests/a%2F1/decision"

  test "any integer id, a negative one too, names a feedback request":
    check client().answerQuestionRequest("s1", "-5", optionsAnswer(@["a"])).bodyOf ==
      %*{"response": {"selectedOptions": ["a"]}}

  test "a comment travels beside a task's feedback answer":
    check client().answerTaskFeedbackRequest("t1", "42", textAnswer("yes"),
      comment = "checked").bodyOf ==
      %*{"response": {"text": "yes"}, "comment": "checked"}

  test "a refusal for the rest of the session is deny-persist":
    check client().decideApprovalRequest("s1", "9", akSudo, avDenyForSession).bodyOf ==
      %*{"decision": {"action": "deny-persist", "scope": "session"}}

  test "a blank reason is no reason for a rejection":
    expect HarborError:
      discard client().approvalVerdictRequest("12", approve = false, reason = "  ")

suite "reading a refusal":
  test "a problem document gives its type and title":
    let refused = refusalOf(422,
      """{"type":"https://harbor.test/problems/invalid","title":"Invalid answer"}""")
    check refused != nil
    check refused.reason == "https://harbor.test/problems/invalid"
    check refused.detail == "Invalid answer"

  test "an empty reason or message gives way to the next one":
    let refused = refusalOf(400,
      """{"reason":"","code":"bad_request","message":"","detail":"empty"}""")
    check refused.reason == "bad_request"
    check refused.detail == "empty"

  test "an error body that is JSON but not an object is the message":
    let refused = refusalOf(500, "[1,2]")
    check refused.reason == ""
    check refused.detail == "[1,2]"

  test "the message is trimmed, and the error names the status and reason":
    check refusalOf(500, "  boom \n").detail == "boom"
    let refused = refusalOf(200,
      """{"accepted":false,"code":"busy","message":"try later"}""")
    check refused.reason == "busy"
    check "HTTP 200" in refused.msg
    check "busy" in refused.msg

  test "a blank 2xx body is an accepted outcome":
    check actionOutcomeOf(response(200, " \n"), "stop") == newJObject()

  test "a 2xx answer that is JSON but not an object is an error":
    for body in ["[]", "\"ok\""]:
      try:
        discard actionOutcomeOf(response(200, body), "answer")
        fail()
      except HarborActionRefused:
        fail()
      except HarborError:
        discard

  test "only a boolean accepted: false is a refusal":
    check actionOutcomeOf(response(200, """{"accepted":"false"}"""),
      "answer")["accepted"].getStr() == "false"

suite "sending session actions":
  test "each write sends the request its builder builds":
    var sent: seq[HttpRequest] = @[]
    # Over https: the sudo decision below carries a credential, which is never
    # sent over plain http to a remote host (`test_credential_destination`).
    let c = newHarborClient("https://harbor.test", proc(request: HttpRequest): HttpResponse =
      sent.add request
      response(200, """{"accepted":true}"""), HarborAuth(kind: akApiKey, token: "k"))
    c.promptSession("s1", "next", operationId = "op-1")
    c.answerQuestion("s1", "q", textAnswer("yes"), comment = "checked")
    c.answerTaskFeedback("t1", "42", confirmAnswer(true), comment = "ok")
    c.decideApproval("s1", "7", akSudo, avAllow, credential = "pw")
    c.sendApprovalVerdict("12", approve = true, reason = "fine", editedText = "v2")
    c.pauseSession("s1")
    c.resumeSession("s1")
    c.stopSession("s1")
    c.markViewing("s1")
    let built = [c.promptSessionRequest("s1", "next", operationId = "op-1"),
      c.answerQuestionRequest("s1", "q", textAnswer("yes"), comment = "checked"),
      c.answerTaskFeedbackRequest("t1", "42", confirmAnswer(true), comment = "ok"),
      c.decideApprovalRequest("s1", "7", akSudo, avAllow, credential = "pw"),
      c.approvalVerdictRequest("12", approve = true, reason = "fine",
        editedText = "v2"),
      c.pauseSessionRequest("s1"), c.resumeSessionRequest("s1"),
      c.stopSessionRequest("s1"), c.markViewingRequest("s1")]
    check sent.len == built.len
    for i, request in built:
      check sent[i].httpMethod == request.httpMethod
      check sent[i].url == request.url
      check sent[i].body == request.body
      check sent[i].headers == request.headers

  test "a refused viewing heartbeat raises":
    let c = newHarborClient(base, proc(request: HttpRequest): HttpResponse =
      response(404, "no such session"))
    expect HarborActionRefused:
      c.markViewing("s1")
