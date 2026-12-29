## The asynchronous HTTP client of the native transports (`native.nim`):
## how one is made, and which redirects a request follows.
##
## `newHarborHttpClient` makes every asynchronous client of this library. A
## client is made for one URL. For an `https` URL it verifies the server's
## certificate against the system's store and accepts only a certificate that
## names that URL's host, checked by OpenSSL during the handshake
## (`nim_everywhere/tls_peer_name`), so no byte of a request reaches any other
## server. `tests/test_native_client_constructor.nim` refuses an
## asynchronous client made anywhere else in `src`.
##
## Built without `-d:ssl`, an `https` request fails in std/httpclient ("SSL
## support is not available") before anything is sent.
##
## A request that carries a secret, in its body
## (`credential_destination.carriesCredential`) or in a header
## (`carriesSecretHeader`), follows no redirect: its secret is for the server
## the caller named, and `Location` is that server's to choose. Any other
## request follows up to five, as std/httpclient does by default. They are
## followed here, each with a client of its own, because a client accepts the
## certificate of one host only.

import std/[asyncdispatch, httpclient, httpcore, strutils, uri]
import nim_everywhere
import ./credential_destination
when defined(ssl):
  import nim_everywhere/tls_peer_name

const MaxRedirects = 5  ## std/httpclient's default.

type
  HarborConnection* = ref object
    ## One request's connection: the client of the server it is at now.
    http*: AsyncHttpClient
    caFile: string

proc newHarborHttpClient*(url: string; caFile = ""): AsyncHttpClient =
  ## A client for requests to `url`'s host only, which follows no redirect
  ## itself. `caFile`, when given, names the CA certificates to trust
  ## in place of the system's store (a test's own CA); the chain and the
  ## host name are checked the same way. Raises when the host of an `https`
  ## URL cannot be checked for (`PeerNameError`) or no CA certificates
  ## can be read (`IOError`).
  when defined(ssl):
    newAsyncHttpClient(maxRedirects = 0, sslContext = contextForUrl(url, caFile))
  else:
    newAsyncHttpClient(maxRedirects = 0)

proc openHarborConnection*(url: string; caFile = ""): HarborConnection =
  HarborConnection(http: newHarborHttpClient(url, caFile), caFile: caFile)

proc close*(connection: HarborConnection) =
  connection.http.close()

proc carriesSecret*(req: nim_everywhere.HttpRequest): bool =
  ## Whether `req` carries a credential in its body or its headers.
  if carriesCredential(req.body): return true
  for h in req.headers:
    if carriesSecretHeader(h.name, h.value): return true
  false

proc isRedirect*(status: int): bool =
  ## The statuses std/httpclient follows.
  status in [301, 302, 303, 307, 308]

proc redirectTarget(at: Uri; headers: HttpHeaders): Uri =
  ## Where `Location` points, read as std/httpclient reads it: one without a
  ## host names a path on the server that answered.
  let location = headers.getOrDefault("Location")
  if location == "":
    raise newException(ProtocolError, "location header expected")
  if location.contains({'\c', '\L'}):
    # A folded header line: no URL holds one, and a request line would break.
    raise newException(ProtocolError, "location header holds a line break")
  let target = parseUri(location)
  if target.hostname == "" and target.path != "":
    result = at
    result.path = target.path
    result.query = target.query
    result.anchor = target.anchor
  elif target.scheme == "":
    # `//host/path`, which std/httpclient refuses too. Refused before the
    # target is written out as text, where its host would read as a scheme.
    raise newException(ValueError, "No uri scheme supplied.")
  else:
    result = target

proc send*(connection: HarborConnection; url: string;
           httpMethod: httpcore.HttpMethod; body: string; headers: HttpHeaders;
           followRedirects: bool): Future[AsyncResponse] {.async.} =
  ## Sends one request and answers the response, its body still arriving on
  ## `connection.http`. With `followRedirects`, up to `MaxRedirects` are
  ## followed, the method, body and headers changed as std/httpclient changes
  ## them. Pass false for a request that carries a secret.
  result = await connection.http.request(url, httpMethod = httpMethod,
    body = body, headers = headers)
  if not followRedirects: return
  var at = parseUri(url)
  for _ in 1 .. MaxRedirects:
    let status = int(result.code)
    if not isRedirect(status): return
    # The client is made for, and the request sent to, one and the same text.
    let next = $redirectTarget(at, result.headers)
    let target = parseUri(next)
    var nextMethod = httpMethod
    var nextBody = body
    if status in [301, 302, 303]:
      if httpMethod notin {HttpGet, HttpHead}: nextMethod = HttpGet
      nextBody = ""
      for name in ["Content-Length", "Content-Type", "Transfer-Encoding"]:
        headers.del(name)
    if target.hostname != at.hostname and
        not target.hostname.endsWith("." & at.hostname):
      headers.del("Host")
    # The redirect's own body ends before its connection is closed.
    discard await result.body
    connection.http.close()
    connection.http = newHarborHttpClient(next, connection.caFile)
    result = await connection.http.request(next, httpMethod = nextMethod,
      body = nextBody, headers = headers)
    at = target
