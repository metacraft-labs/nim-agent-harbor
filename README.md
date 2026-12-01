# nim-agent-harbor

`nim-agent-harbor` is a transport-neutral Nim client model for Agent Harbor REST and SSE APIs.

Implemented surface:
- `POST /api/v1/tasks`
- `POST /api/v1/sessions/{id}/prompt`
- the writes that drive a session (`session_actions`): a follow-up prompt,
  an answer to a question or permission gate
  (`POST /api/v1/sessions/{id}/feedback/{request}/respond`), sudo and domain
  approval decisions, stop, pause and resume; each as a request builder for
  callers with their own transport, and a refusal (an error status or
  `accepted: false`) always raises `HarborActionRefused`
- auth header helpers for API keys and bearer tokens
- SSE `data:` parsing into typed events
- deterministic fake transport tests
