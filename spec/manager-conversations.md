# The Manager's conversations

> **Status:** ✓ Implemented (`src/nim_agent_harbor/manager.nim`)

CodeTracer sends a request to start work to Agent Harbor's Manager by default
(codetracer-pm `spec/LiveDiff/Agentic-Coding-Integration.md`, ACI-REQ11). This
module is the client side of that: a Manager conversation is created, turns
are sent to it, it is read with its turns, and its event stream is followed;
and the Manager's status says whether the server runs a Manager at all.

The routes are agent-harbor's REST API
([API.md](https://github.com/agent-harbor/agent-harbor/blob/agents/specs/REST-Service/API.md),
"Manager Conversations" and "Manager Status"):

| Call | Route | Answer |
| --- | --- | --- |
| `createConversation(client, message, title = "")` | `POST /api/v1/manager/conversations` | `201 Conversation`: the summary and its turns |
| `sendTurn(client, conversationId, text)` | `POST /api/v1/manager/conversations/{id}/turns` | `201 Turn` |
| `fetchConversation(client, conversationId)` | `GET /api/v1/manager/conversations/{id}` | `200 Conversation`, all turns |
| `followConversationEvents(client, conversationId, onFrame, after = "")` | `GET /api/v1/manager/conversations/{id}/events` (SSE) | `turn`, `lineage` and `session` frames |
| `fetchManagerAvailability(client)` | `GET /api/v1/manager/status` | `200`: whether the Manager runs, and why not |

Each call also has a request builder (`…Request`) and a reader of the answer
(`conversationOf`, `turnOf`, `conversationFrameOf`, `managerAvailabilityOf`),
for a caller that carries the request with a transport of its own,
as the other writes do (`session_actions.nim`).

## Requests

- The writes are `POST` with a JSON body (`Content-Type: application/json`),
  the reads `GET` with `Accept: application/json`; the event stream sends
  `Accept: text/event-stream` and, to resume, `Last-Event-ID`. Every request
  carries the client's authentication headers.
- A conversation is created with `{"message": <text>}`, and `title` when the
  caller gives one; `origin` is left out, so the conversation is the
  operator's, as the WebUI creates it. An operator turn is `{"text": <text>}`.
- An empty message or turn, and an empty conversation id, are refused before
  anything is sent. The conversation id is one path segment (`pathSegment`).

## Answers

- `Conversation` is the server's `ConversationSummary` plus `turns`: `id`,
  `title`, `origin`, `state` (`active`, `settled`, `hidden`), `unread`,
  `turnCount`, `sessionId` (the conversation's own session, whose event stream
  is the fused stream), `currentSessionId`, `main`, and the turns. A `Turn` is
  `seq`, `author` (`operator`, `manager`, `system`, `agent`), `text`, `at` and
  `forkSessionId`. A wire number is read with `wireInt`. Fields the server
  leaves out read as empty.
- A frame of the event stream is read by `conversationFrameOf` into one of
  three kinds, `cfkTurn` (a `Turn`), `cfkLineage` (`sessionId`, `role`,
  `forTurn`, `reused`) and `cfkSession` (`sessionId` and the session event as
  JSON), with the frame's `id` as its resume cursor. A frame of another type
  is `cfkOther`, kept, never dropped silently.

## Refusals and the Manager that does not run

- A write or read the server refuses raises `HarborActionRefused` with the
  HTTP status, the server's reason code and its message, as every write of
  this library does. The event stream raises it when read whole; over a live
  frame-stream transport a refusal is that transport's `HarborError`. A `2xx` answer that is not the JSON object the route
  promises raises `HarborError`.
- **Whether the server runs a Manager** is `managerAvailabilityOf(response)`
  on the status route's answer, and nothing else decides it:
  - `maRunning`: `evaluation.running` is true;
  - `maNotRunning`: `evaluation.running` is false; `reason` carries the
    server's code (`no_manager_agent`, `manager_agent_invalid`,
    `manager_agent_not_installed`, `manager_session_unavailable`, or one a
    newer server adds), the agent it names, and its message for a person;
  - `maNoManagerRoute`: the server answers the status route with 404, 405 or
    501, so it has no Manager routes at all, or with a status that carries no
    `evaluation`, as a server older than the conversations (before
    2026-11-13) does. A wrong base URL also answers 404; the caller names the
    server it asked.
  Every other failure (another status, a body that is not the status object,
  a transport error) raises, so it is never taken for "no Manager".
- A conversation can be created and a turn sent while no Manager runs; the
  server then answers, later, with a `system` turn that says so (the create
  answers with the operator's turn; the reply arrives on a read or on the
  events). The caller that must
  not lose the operator's text asks the status first.

## Tests

- `tests/test_manager_conversations.nim` checks every request's verb, route,
  headers and body, and every reader, against `fakeManagerTransport`
  (`fake.nim`), a fake of these routes that keeps its conversations in
  memory: create, send, read, the event stream with resume, the status in
  each of its states, a refusal of each write, and a failure that is not "no
  Manager". Native and JS.
- `tests/test_real_server_manager.nim` sends the same calls to a real
  `ah server`. It is written but in no test list: a real Agent Harbor server
  may not run on a ZFS or btrfs host, and the hosts this was built on are
  such. It refuses to start when it cannot tell the file system of `/tmp`, where the server keeps its state, or when that is ZFS or btrfs.
