# Native transports

`nativeHarborTransport` (one request, one response) and
`nativeHarborFrameStream` (an event stream; `nativeHarborStream` reads a
session's events over it) carry requests over HTTP/1.1 on the C backend.

## The server

- An `https` request is sent only to a server whose certificate chains to a
  trusted CA and names the host of the request's URL. Both are checked during
  the handshake, before any byte of the request is sent. The matching rules
  are those of nim-everywhere's `tls_peer_name`: a DNS name against the
  certificate's DNS names, an address against its address entries only.
- The trusted CAs are the system's. `caFile` on either transport names a file
  of CA certificates to trust in their place, for a test with its own CA.
  Nothing switches a check off, and `newNativeHarborClient` takes no CA file.
- A build without `-d:ssl` fails an `https` request before it is sent.
- Every asynchronous HTTP client is made by `native_http.newHarborHttpClient`.

## Redirects

- A request that carries a secret follows no redirect, to any host. A secret
  is a `credential` in the body, or a header `Authorization`,
  `Proxy-Authorization`, `Cookie`, `Api-Key`, `X-API-Key`, `X-Auth-Token` or
  `X-Access-Token` that is not empty. This library sends `Authorization` only;
  a secret under any other name is not recognised.
  - The transport raises `HarborError` naming the status when such a request is
    answered 301, 302, 303, 307 or 308 (any 3xx for a credential in the body).
  - The event stream raises `HarborError` as for any answer outside 2xx.
- Any other request follows up to five, with the method, body and headers
  changed as std/httpclient changes them. Each server on the way is held to the
  rules above for its own host. A `Location` folded over two lines raises
  `ProtocolError`: no URL holds a line break. The answer to the sixth request is handed back
  whatever it is.

## Tests

- `tests/test_native_tls_peer_name.nim`: certificates for the right and for
  another name, both transports, and redirects over TLS.
- `tests/test_native_redirects.nim`: redirects with and without a secret in a
  header; an `https` request in a build without TLS support.
- `tests/test_credential_redirect.nim`: redirects with a credential in the body.
- `tests/test_native_client_constructor.nim`: the one constructor.
