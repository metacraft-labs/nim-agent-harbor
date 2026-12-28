## The writes that drive one Agent Harbor session: a follow-up prompt, an
## answer to a question or permission gate the session is held on (or to a
## task's feedback request), a sudo or domain approval decision, an
## approval request's verdict, stop, pause and resume, and the viewing
## heartbeat.
##
## Each write has three forms, as the inbox cursor calls do:
##
## - `<write>Request` builds the `HttpRequest`, for a caller that carries it
##   with a transport of its own (CodeTracer's desktop main process does);
## - `actionOutcomeOf` reads any of their responses;
## - `<write>` (`promptSession`, `answerQuestion`, …) does both with the
##   client's transport.
##
## **Refusals are never success.** A write the server refuses raises
## `HarborActionRefused`, carrying the HTTP status, the server's reason code
## and its message. That covers an error status and also the server's
## `200 {accepted: false, …}`, which is how the answer route (`reason`,
## `message`) and the prompt route (`stopReason`, `stopDetail`) refuse a
## write that is not the caller's fault (agent-harbor
## `specs/Agent-Question-Automation.md` AQA-AREQ1-3: a refused answer is
## shown as a failure).
##
## The bodies are the server's contract (agent-harbor
## `crates/ah-rest-api-contract`): `SessionPromptRequest` (`prompt`,
## `operationId`), `RespondToFeedbackRequest` (`response`, `comment`),
## `ResolveSudoApprovalRequest` (`decision`, `credential`) and
## `ResolveDomainApprovalRequest` (`decision`), whose decision is tagged by
## `action` (`allow`, `deny`, `allow-persist` with a `scope`). The routes are
## the router's (`crates/ah-rest-server/src/server.rs`), which
## `public-repo/api/openapi.json` does not list yet.
##
## Validation here is only what keeps an unanswerable request off the wire
## (an empty prompt or answer, an approval id the route cannot parse, a
## credential on a decision that takes none); the server decides the rest.

import std/[json, strutils]
import nim_everywhere
import nim_agent_harbor/[client, types, credential_destination]

type
  HarborActionRefused* = object of HarborError
    ## The server refused a write. `status` is the HTTP status (200 for an
    ## `accepted: false` answer), `reason` the server's reason code when it
    ## gives one (`question_not_held`, `no_recorder`, …), `detail` its
    ## message for a person.
    status*: int
    reason*: string
    detail*: string

  QuestionAnswerKind* = enum
    qakText     ## free-form text
    qakOptions  ## the ids of the options chosen (a permission gate's too)
    qakConfirm  ## yes or no to a confirmation

  QuestionAnswer* = object
    ## An answer to a question a session is held on, in the shape the
    ## question asks for.
    case kind*: QuestionAnswerKind
    of qakText: text*: string
    of qakOptions: optionIds*: seq[string]
    of qakConfirm: confirm*: bool

  ApprovalKind* = enum
    ## Which broker an approval belongs to; each has its own collection.
    akSudo = "sudo-approvals"
    akDomain = "domain-approvals"

  ApprovalVerdict* = enum
    avAllow            ## allow this once
    avDeny             ## refuse this once
    avAllowForSession  ## allow, and keep allowing for the rest of the session
    avDenyForSession   ## refuse, and keep refusing for the rest of the session

proc textAnswer*(text: string): QuestionAnswer =
  QuestionAnswer(kind: qakText, text: text)

proc optionsAnswer*(optionIds: seq[string]): QuestionAnswer =
  QuestionAnswer(kind: qakOptions, optionIds: optionIds)

proc confirmAnswer*(confirm: bool): QuestionAnswer =
  QuestionAnswer(kind: qakConfirm, confirm: confirm)

proc sessionPath(client: HarborClient; sessionId, rest: string): string =
  client.baseUrl & "/api/v1/sessions/" & sessionSegment(sessionId) & rest

proc jsonPost(client: HarborClient; url: string; body: JsonNode): HttpRequest =
  newRequest(hmPost, url, $body,
    @[header("Accept", "application/json"),
      header("Content-Type", "application/json; charset=utf-8")] &
      client.auth.authHeaders())

# ---------------------------------------------------------------------------
# Reading an answer
# ---------------------------------------------------------------------------

proc firstString(node: JsonNode; names: openArray[string]): string =
  for name in names:
    let value = node{name}
    if value != nil and value.kind == JString and value.getStr().len > 0:
      return value.getStr()
  ""

proc refuse(what: string; status: int; reason, detail: string) =
  var error = newException(HarborActionRefused,
    "Agent Harbor refused the " & what & " (HTTP " & $status &
      (if reason.len > 0: ", " & reason else: "") & ")" &
      (if detail.len > 0: ": " & detail else: ""))
  error.status = status
  error.reason = reason
  error.detail = detail
  raise error

proc actionOutcomeOf*(response: HttpResponse; what: string): JsonNode =
  ## The server's answer to one of this module's writes; an empty object for
  ## an empty 2xx body (stop, pause and resume answer with none). `what`
  ## names the write in an error.
  ##
  ## Raises `HarborActionRefused` for an error status, reading the reason
  ## and message from a problem document (`type`, `title`, `detail`), a
  ## refusal (`reason`, `message`) or another error body (`code` or
  ## `error`, `message` or `detail`), else the body as text; and for a 2xx
  ## answer that says `accepted: false`. Raises `HarborError` for a 2xx
  ## body that is not a JSON object, so an answer nobody can read is never
  ## taken for an accepted one.
  if response.status < 200 or response.status >= 300:
    var reason = ""
    var detail = response.body.strip()
    try:
      let body = parseJson(response.body)
      if body.kind == JObject:
        reason = body.firstString(["reason", "code", "error", "type"])
        detail = body.firstString(["message", "detail", "title"])
    except:
      discard  # not JSON: the body is the message
    refuse(what, response.status, reason, detail)
  if response.body.strip().len == 0:
    return newJObject()
  var body: JsonNode
  try:
    body = parseJson(response.body)
  except:
    raise newException(HarborError, "Agent Harbor's answer to the " & what &
      " is not JSON: " & response.body)
  if body.kind != JObject:
    raise newException(HarborError, "Agent Harbor's answer to the " & what &
      " is not an object: " & response.body)
  let accepted = body{"accepted"}
  if accepted != nil and accepted.kind == JBool and not accepted.getBool():
    # The answer route says why in `reason` and `message`; the prompt route
    # in `stopReason` and `stopDetail` (`SessionPromptResponse`).
    refuse(what, response.status, body.firstString(["reason", "stopReason", "code"]),
      body.firstString(["message", "stopDetail", "detail"]))
  body

# ---------------------------------------------------------------------------
# A follow-up prompt
# ---------------------------------------------------------------------------

proc promptSessionRequest*(client: HarborClient; sessionId, text: string;
                           operationId = ""): HttpRequest =
  ## `POST /api/v1/sessions/{id}/prompt`: the next instruction to an existing
  ## session (it also resumes a dormant or paused one). `operationId` makes
  ## the delivery durable: resending the same prompt with the same id is one
  ## delivery.
  if text.strip().len == 0:
    raise newException(HarborError, "a prompt to a session cannot be empty")
  var body = %*{"prompt": text}
  if operationId.len > 0:
    body["operationId"] = %operationId
  client.jsonPost(client.sessionPath(sessionId, "/prompt"), body)

proc promptSession*(client: HarborClient; sessionId, text: string;
                    operationId = ""): JsonNode {.discardable.} =
  ## Sends a follow-up prompt and returns the server's answer
  ## (`sessionId`, `accepted`, `operationId`, `deliveryState`, …).
  actionOutcomeOf(client.transport.request(
    client.promptSessionRequest(sessionId, text, operationId)), "prompt")

# ---------------------------------------------------------------------------
# Answering a question or a permission gate
# ---------------------------------------------------------------------------

proc isFeedbackRequestId(requestId: string): bool =
  ## Whether the route reads `requestId` as one of the session's feedback
  ## requests: the server's own test is that it parses as an integer
  ## (`respond_to_session_question`). Any other id is a question the
  ## session's recorder parked.
  if requestId.len == 0: return false
  try:
    discard parseBiggestInt(requestId)
    true
  except ValueError:
    false

proc answerPayload(answer: QuestionAnswer; feedbackRequest: bool): JsonNode =
  ## The `response` object. A feedback request is validated as the task
  ## route validates it (`selectedOptions`, `confirmed`); a parked question
  ## takes `optionIds` and `confirm`. Both take `text`.
  case answer.kind
  of qakText:
    if answer.text.strip().len == 0:
      raise newException(HarborError, "an answer's text cannot be empty")
    %*{"text": answer.text}
  of qakOptions:
    if answer.optionIds.len == 0:
      raise newException(HarborError, "an answer must choose at least one option")
    if feedbackRequest: %*{"selectedOptions": answer.optionIds}
    else: %*{"optionIds": answer.optionIds}
  of qakConfirm:
    if feedbackRequest: %*{"confirmed": answer.confirm}
    else: %*{"confirm": answer.confirm}

proc answerQuestionRequest*(client: HarborClient; sessionId, requestId: string;
                            answer: QuestionAnswer; comment = ""): HttpRequest =
  ## `POST /api/v1/sessions/{id}/feedback/{request}/respond`: the answer to
  ## the question `requestId` the session is held on. A permission gate is
  ## such a question whose options carry permission kinds, answered with
  ## the chosen option's id or a confirmation.
  var body = %*{"response": answerPayload(answer, requestId.isFeedbackRequestId)}
  if comment.len > 0:
    body["comment"] = %comment
  client.jsonPost(client.sessionPath(sessionId,
    "/feedback/" & pathSegment(requestId) & "/respond"), body)

proc answerQuestion*(client: HarborClient; sessionId, requestId: string;
                     answer: QuestionAnswer; comment = ""): JsonNode {.discardable.} =
  ## Sends the answer; raises `HarborActionRefused` when the session is not
  ## held on that question any more or nothing can take the answer.
  actionOutcomeOf(client.transport.request(
    client.answerQuestionRequest(sessionId, requestId, answer, comment)), "answer")

proc answerTaskFeedbackRequest*(client: HarborClient; taskId, feedbackId: string;
                                answer: QuestionAnswer; comment = ""): HttpRequest =
  ## `POST /api/v1/tasks/{id}/feedback/{fid}/respond`: the answer to one of a
  ## task's feedback requests, in the task route's payload
  ## (`selectedOptions`, `confirmed`).
  var body = %*{"response": answerPayload(answer, feedbackRequest = true)}
  if comment.len > 0:
    body["comment"] = %comment
  client.jsonPost(client.baseUrl & "/api/v1/tasks/" & pathSegment(taskId) &
    "/feedback/" & pathSegment(feedbackId) & "/respond", body)

proc answerTaskFeedback*(client: HarborClient; taskId, feedbackId: string;
                         answer: QuestionAnswer; comment = ""): JsonNode {.discardable.} =
  actionOutcomeOf(client.transport.request(client.answerTaskFeedbackRequest(
    taskId, feedbackId, answer, comment)), "feedback answer")

# ---------------------------------------------------------------------------
# Sudo and domain approvals
# ---------------------------------------------------------------------------

proc decisionJson(verdict: ApprovalVerdict): JsonNode =
  case verdict
  of avAllow: %*{"action": "allow"}
  of avDeny: %*{"action": "deny"}
  of avAllowForSession: %*{"action": "allow-persist", "scope": "session"}
  of avDenyForSession: %*{"action": "deny-persist", "scope": "session"}

proc decideApprovalRequest*(client: HarborClient; sessionId, requestId: string;
                            kind: ApprovalKind; verdict: ApprovalVerdict;
                            credential = ""): HttpRequest =
  ## `POST /api/v1/sessions/{id}/sudo-approvals/{rid}/decision` or
  ## `…/domain-approvals/{rid}/decision`. A sudo decision may carry the
  ## operator's password (`credential`), which the server never stores; a
  ## domain decision takes none.
  # The route's id is an unsigned integer; anything else answers 400 there.
  try:
    discard parseBiggestUInt(requestId)
  except ValueError:
    raise newException(HarborError, "an approval request id is a number, not '" &
      requestId & "'")
  var body = %*{"decision": decisionJson(verdict)}
  if credential.len > 0:
    if kind != akSudo:
      raise newException(HarborError, "only a sudo decision carries a credential")
    body["credential"] = %credential
  result = client.jsonPost(client.sessionPath(sessionId,
    "/" & $kind & "/" & requestId & "/decision"), body)
  # Refused where it is built, too: a request for an unsafe destination is
  # never made (`credential_destination`).
  checkCredentialDestination(result.url, result.body)

proc decideApproval*(client: HarborClient; sessionId, requestId: string;
                     kind: ApprovalKind; verdict: ApprovalVerdict;
                     credential = ""): JsonNode {.discardable.} =
  ## Sends the decision; raises `HarborActionRefused` (404) when the session
  ## has no such pending approval or no broker armed.
  actionOutcomeOf(client.transport.request(client.decideApprovalRequest(
    sessionId, requestId, kind, verdict, credential)), $kind & " decision")

# ---------------------------------------------------------------------------
# An approval request's verdict
# ---------------------------------------------------------------------------

proc approvalVerdictRequest*(client: HarborClient; approvalId: string;
                             approve: bool; reason = "";
                             editedText = ""): HttpRequest =
  ## `POST /api/v1/approval-requests/{id}/decision`
  ## (`ApprovalDecisionRequest`): approve, approve with `editedText` in place
  ## of the agent's text (a message step only), or reject with a `reason`,
  ## which a rejection needs.
  ##
  ## The server takes a verdict only with the person credential of
  ## agent-harbor `specs/Interactive-Login-Requests.md` APR-AREQ6: the
  ## desktop app's or the signed-in WebUI's UI credential, and an
  ## operating-system confirmation of this request. A client that has only
  ## an API key or a bearer token is refused with 403, which
  ## `actionOutcomeOf` raises as a `HarborActionRefused`.
  if not approve and reason.strip().len == 0:
    raise newException(HarborError, "a rejection needs a reason")
  if not approve and editedText.len > 0:
    raise newException(HarborError, "only an approval carries edited text")
  var body = %*{"decision": (if approve: "approve" else: "reject")}
  if editedText.len > 0: body["editedText"] = %editedText
  if reason.strip().len > 0: body["reason"] = %reason
  client.jsonPost(client.baseUrl & "/api/v1/approval-requests/" &
    pathSegment(approvalId) & "/decision", body)

proc sendApprovalVerdict*(client: HarborClient; approvalId: string;
                          approve: bool; reason = "";
                          editedText = ""): JsonNode {.discardable.} =
  actionOutcomeOf(client.transport.request(client.approvalVerdictRequest(
    approvalId, approve, reason, editedText)), "approval verdict")

# ---------------------------------------------------------------------------
# Stop, pause, resume
# ---------------------------------------------------------------------------

proc stopSessionRequest*(client: HarborClient; sessionId: string): HttpRequest =
  ## `POST /api/v1/sessions/{id}/stop`.
  client.jsonPost(client.sessionPath(sessionId, "/stop"), newJObject())

proc pauseSessionRequest*(client: HarborClient; sessionId: string): HttpRequest =
  ## `POST /api/v1/sessions/{id}/pause`.
  client.jsonPost(client.sessionPath(sessionId, "/pause"), newJObject())

proc resumeSessionRequest*(client: HarborClient; sessionId: string): HttpRequest =
  ## `POST /api/v1/sessions/{id}/resume`: continues a dormant or paused
  ## session from its history.
  client.jsonPost(client.sessionPath(sessionId, "/resume"), newJObject())

proc pauseSession*(client: HarborClient; sessionId: string): JsonNode {.discardable.} =
  actionOutcomeOf(client.transport.request(client.pauseSessionRequest(sessionId)),
    "pause")

proc resumeSession*(client: HarborClient; sessionId: string): JsonNode {.discardable.} =
  actionOutcomeOf(client.transport.request(client.resumeSessionRequest(sessionId)),
    "resume")

proc stopSession*(client: HarborClient; sessionId: string): JsonNode {.discardable.} =
  ## Stops the session. A refusal (an unknown session, missing credentials)
  ## raises `HarborActionRefused`, a `HarborError`, as it always raised one.
  actionOutcomeOf(client.transport.request(client.stopSessionRequest(sessionId)),
    "stop")

# ---------------------------------------------------------------------------
# The viewing heartbeat
# ---------------------------------------------------------------------------

proc markViewingRequest*(client: HarborClient; sessionId: string): HttpRequest =
  ## `PUT /api/v1/sessions/{id}/viewing`: the operator is looking at the
  ## session's waiting item now, so the server holds it (answers 204).
  newRequest(hmPut, client.sessionPath(sessionId, "/viewing"), "",
    client.auth.authHeaders())

proc markViewing*(client: HarborClient; sessionId: string): JsonNode {.discardable.} =
  actionOutcomeOf(client.transport.request(client.markViewingRequest(sessionId)),
    "viewing heartbeat")
