## Where a request that carries the operator's credential may go.
##
## A sudo approval's decision carries the operator's machine password in its
## body (`"credential"`, `session_actions.decideApprovalRequest`). The server
## URL comes from the caller's configuration or environment, and the
## transports speak plain `http` as well as `https`, so where a credential may
## go is decided here.
##
## A request whose body carries a credential is sent only to:
## * an `https://` URL;
## * an `http://` URL whose host is a loopback ADDRESS LITERAL: an IPv4
##   address in 127.0.0.0/8 or `[::1]`, with or without a port and with no
##   user part. Never a name, `localhost` included:
##   a name means trusting `/etc/hosts` and the resolver, and what it resolves
##   to can change between the check and the connect. Nothing here resolves
##   a name, so no hosts entry or resolver answer can widen this;
## * a `unix:/path` socket URL, by a transport that speaks to unix sockets.
## Anything else is refused with `HarborError`, naming the destination's
## scheme and host and never the credential. A relative URL (a request built
## for no server, which a host completes and sends) passes here and is
## checked again where the host sends it.

import std / [ json, strutils ]
import nim_agent_harbor/types

proc loopbackLiteral(host: string): bool =
  if host == "[::1]":
    return true
  let parts = host.split('.')
  if parts.len != 4 or parts[0] != "127":
    return false
  for p in parts:
    if p.len == 0 or p.len > 3: return false
    for c in p:
      if c notin {'0'..'9'}: return false
    if p.len > 1 and p[0] == '0': return false   # no octal-looking spelling
    if parseInt(p) > 255: return false
  true

proc authorityOf(rest: string): string =
  ## The authority of `rest` (what follows `scheme://`): up to the first `/`,
  ## `?` or `#`.
  result = rest
  for stop in ['/', '?', '#']:
    let i = result.find(stop)
    if i >= 0: result = result[0 ..< i]

proc loopbackAuthority(authority: string): bool =
  ## Whether `authority` is a loopback literal, alone or with a numeric port,
  ## and nothing else. The whole text must match: in `127.0.0.1:80@other` and
  ## `[::1].other` a loopback address comes first, and the host is another.
  let hostEnd =
    if authority.startsWith("["): authority.find(']') + 1
    else: (let colon = authority.find(':');
      if colon < 0: authority.len else: colon)
  if not loopbackLiteral(authority[0 ..< hostEnd]): return false
  let port = authority[hostEnd .. ^1]
  if port.len == 0: return true
  if port.len notin 2 .. 6 or port[0] != ':': return false
  for c in port[1 .. ^1]:
    if c notin {'0'..'9'}: return false
  true

proc hostNamed(authority: string): string =
  ## The host of `authority` for a message: without its port, and without a
  ## user part, which can hold a password.
  result = authority[authority.rfind('@') + 1 .. ^1]
  if result.startsWith("["):
    let close = result.find(']')
    if close >= 0: result = result[0 .. close]
  else:
    let colon = result.find(':')
    if colon >= 0: result = result[0 ..< colon]

proc credentialDestinationRefusal*(url: string): string =
  ## "" when a credential may be sent to `url`; otherwise why not, naming the
  ## scheme and host only.
  for c in url:
    # URL parsers disagree about control characters (some drop them), so what
    # such a URL names is not decided here.
    if c < ' ' or c == '\x7f':
      return "a credential is not sent to a URL with a control character"
  let lower = url.toLowerAscii
  if lower.startsWith("https://"):
    return ""
  if lower.startsWith("unix:/") and not lower.startsWith("unix://"):
    return ""   # a socket's absolute path; `unix://other` names a host
  if lower.startsWith("http://"):
    let authority = authorityOf(lower["http://".len .. ^1])
    if loopbackAuthority(authority):
      return ""
    return "a credential is sent only over https, to a loopback address or " &
      "over a unix socket, not over plain http to " &
      (if '@' in authority: "a URL with a user part, for " else: "") &
      hostNamed(authority)
  if lower.startsWith("/") and not (lower.len > 1 and lower[1] in {'/', '\\'}):
    # Relative: completed and checked by the host that sends it. `//other`
    # is not: it names a host.
    return ""
  "a credential is sent only over https, to a loopback address or over a " &
    "unix socket, not to a URL of another kind"

proc isHttpUrl*(url: string): bool =
  ## Whether `url` is an `http://` or `https://` URL.
  let lower = url.toLowerAscii
  lower.startsWith("http://") or lower.startsWith("https://")

proc carriesCredential*(body: string): bool =
  ## Whether a request body is a JSON object with a non-empty `credential`.
  # `\u` too: JSON can spell any letter of the key as an escape.
  let named = "credential" in body
  if not named and "\\u" notin body:
    return false
  try:
    let node = parseJson(body)
    if node.kind != JObject: return false
    let c = node{"credential"}
    return not c.isNil and not (c.kind == JString and c.getStr.len == 0) and
      c.kind != JNull
  except:
    # A bare `except`: on JavaScript `parseJson` throws a `SyntaxError`. A
    # body that is not JSON but names a credential is treated as carrying
    # one, so a malformed body cannot slip a password past the check.
    return named

proc carriesSecretHeader*(name, value: string): bool =
  ## Whether a request header carries a secret: an API key, a token or a
  ## session cookie. This library sends `Authorization` only; the other names
  ## are the usual ones, for a caller that sends a request of its own. A
  ## secret under any other name is not recognised.
  value.strip.len > 0 and name.strip.toLowerAscii in
    ["authorization", "proxy-authorization", "cookie", "api-key", "x-api-key",
     "x-auth-token", "x-access-token"]

proc checkCredentialDestination*(url, body: string) =
  ## Raises `HarborError` when `body` carries a credential and `url` is not a
  ## destination it may go to.
  if not carriesCredential(body): return
  let why = credentialDestinationRefusal(url)
  if why.len > 0:
    raise newException(HarborError, "refused to send the operator's credential: " & why)

proc refuseCredentialRedirect*(status: int) =
  ## Raises `HarborError` when a request that carried a credential was
  ## answered with a redirect, wherever it points. Whether a redirect is
  ## followed is the transport's to decide; this refuses one handed back.
  if status >= 300 and status < 400:
    raise newException(HarborError, "refused to send the operator's credential " &
      "on: the server answered with a redirect (" & $status & "), which is " &
      "never followed for a credential")
