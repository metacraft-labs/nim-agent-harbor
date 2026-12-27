# A session's changes

> **Status:** ✓ Implemented

The client reads what a session changed through four routes of
agent-harbor's REST API
([API.md](https://github.com/agent-harbor/agent-harbor/blob/agents/specs/REST-Service/API.md)):

| Request builder | Route | Answer |
| --- | --- | --- |
| `sessionChangesRequest(client, sessionId)` | `GET /api/v1/sessions/{id}/changes` | JSON: the changes on the session's branch, by milestone and by commit |
| `sessionDiffRequest(client, sessionId)` | `GET /api/v1/sessions/{id}/diff` | JSON: the session's whole diff |
| `sessionFileDiffRequest(client, sessionId, path, snapshotId = "")` | `GET /api/v1/sessions/{id}/diff/{path}[?snapshotId=]` | JSON: one file's diff |
| `sessionFileContentRequest(client, sessionId, path, snapshotId = "")` | `GET /api/v1/sessions/{id}/files/content/{path}[?snapshotId=]` | Raw bytes: one file's content |

Each builder is for a caller that carries the request with a transport of
its own, such as a JavaScript host's `fetch`. Each has a reader of the
answer (`sessionChangesJsonOf`, `sessionDiffJsonOf`, `sessionFileDiffJsonOf`,
`sessionFileContentOf`) and a `fetch…` procedure that sends the request with
the client's transport and reads the answer.

## Requests

- Every request is a `GET` with the client's authentication headers. The
  three JSON routes send `Accept: application/json`; the file content route
  sends `Accept: application/octet-stream, */*`.
- The session id is one path segment: `pathSegment` percent-encodes every
  byte outside the unreserved set (`A-Z a-z 0-9 - . _ ~`), so an id holding
  `/`, `:` or `?` stays one segment.
- The file path is encoded by `filePathSegments`: each `/`-separated part as
  one segment, with the separators kept, because the server captures the
  rest of the URL as the path. A space is `%20` and a `+` is `%2B`; a space
  is never sent as `+`, which a server reads in a path as a plus sign.
- A path or id that names nothing raises `HarborError` before any request
  is built, so nothing is sent: an empty session id, `.` or `..` as the
  id; an empty file path, a leading or trailing `/`, an empty part
  (`a//b`), and a `.` or `..` part. A URL parser, such as a browser's or
  Node's `fetch`, removes `.` and `..` segments before sending, encoded or
  not, so such a path would read another route
  ([RFC 3986 §5.2.4](https://www.rfc-editor.org/rfc/rfc3986#section-5.2.4);
  the [URL Standard](https://url.spec.whatwg.org/#single-dot-path-segment)
  treats `%2e` as a dot).
  Any other part is a name: `...`, `.env`, and `%2e` (sent as `%252e`).
- `snapshotId` is sent only when it is not empty, encoded as one segment.
  No other query parameter (`context`, a `Range` header) is sent.
- The session write requests (`session_actions`) encode their ids with the
  same `pathSegment`.

## Answers

- A status outside 2xx raises `HarborError` whose message names the read,
  the HTTP status (`(HTTP 404)`) and the response body. A failed read never
  reads as an empty answer.
- The three JSON readers return the server's JSON object as it came, without
  typing it. A 2xx body that is not JSON, or not a JSON object, raises
  `HarborError` on the native and the JavaScript backend.
- The file content reader returns the body exactly as the transport handed
  it over. A transport that decodes the body as text alters a binary file,
  so reading binary files needs a transport that hands the body over
  undecoded, as `nativeHarborTransport` does. The answer's headers
  (`Content-Type`, `x-ah-session-id`, `x-ah-snapshot-id`, `x-ah-file-path`)
  stay on the `HttpResponse`, for a caller that reads them itself.
- Transport exceptions propagate to the caller.

## Implementation

[`client.nim`](../src/nim_agent_harbor/client.nim) holds the builders,
readers and encoders.

## Key Tests

[`test_real_server_changes.nim`](../tests/test_real_server_changes.nim) reads
the four routes from the real server `AH_SERVER_BIN` names, for a session
whose agent changed one file and added another.

[`test_session_requests.nim`](../tests/test_session_requests.nim) runs on the
native and the JavaScript backend against a recording transport. The answers
are shaped like the server's, with invented values. It checks that each
built request is the one its `fetch…` procedure sends, the encoded URLs
(spaces, `+`, `%`, UTF-8 and query delimiters), the refused paths and ids
with nothing sent, the authentication headers, every reader's 2xx answer, a
refusal naming its status and body at the edges of 2xx, a body that is not a
JSON object, and that the content reader returns a body holding every byte
value as it was handed over.
