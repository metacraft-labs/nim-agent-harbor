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
    let c = client()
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
