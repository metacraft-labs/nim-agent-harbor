## Native HTTP and incremental SSE transports. Each operation owns its HTTP
## client so prompt delivery and cancellation can run on separate threads.
import nim_agent_harbor/credential_destination
import std/[httpclient, httpcore, asyncdispatch, asyncnet, asyncstreams, json, strutils]
import std/[os, times]
when defined(windows):
  import std/winlean
else:
  import std/posix
import nim_everywhere
import ./[client, native_http, types]

proc requestHeaders(req: nim_everywhere.HttpRequest): HttpHeaders =
  result = newHttpHeaders()
  for h in req.headers: result[h.name] = h.value

proc nativeHarborTransport*(timeoutMs = 30_000; caFile = ""): HttpTransport =
  ## One request over its own HTTP connection. An `https` server must present
  ## a certificate for the URL's host. `caFile` names the CA certificates to
  ## trust in place of the system's store, for a test with its own CA.
  ##
  ## A request that carries a secret follows no redirect: one with a
  ## credential in its body or an API key or token in its headers raises
  ## `HarborError` when the server answers with one.
  result = proc(req: nim_everywhere.HttpRequest): nim_everywhere.HttpResponse =
    # The transport itself refuses a credential to an unsafe destination too,
    # for a caller that sends a request without a client.
    checkCredentialDestination(req.url, req.body)
    let credential = carriesCredential(req.body)
    let secret = carriesSecret(req)
    if credential and not isHttpUrl(req.url):
      # std/httpclient speaks HTTP over TCP whatever the scheme says, so a
      # credential for any other kind of URL, a unix socket included, is not
      # this transport's to send.
      raise newException(HarborError, "refused to send the operator's " &
        "credential: this transport sends it to http and https URLs only")
    # A credential is never sent on by a redirect (`native_http.send`), and a
    # 3xx answer to one is a refusal (below and in `client.guardedTransport`).
    proc control(): Future[nim_everywhere.HttpResponse] {.async.} =
      let connection = openHarborConnection(req.url, caFile)
      defer: connection.close()
      proc exchange(): Future[nim_everywhere.HttpResponse] {.async.} =
        let resp = await connection.send(req.url,
          parseEnum[httpcore.HttpMethod]($req.httpMethod), req.body,
          requestHeaders(req), followRedirects = not secret)
        result.status = int(resp.code)
        result.body = await resp.body
        for name, value in resp.headers: result.headers.add header(name, value)
      let pending = exchange()
      if timeoutMs < 0: return await pending
      if not (await asyncdispatch.withTimeout(pending, timeoutMs)):
        # Closing the socket cancels pending headers/body reads. Do not leave
        # a timed-out request running on the worker's event dispatcher.
        # Close/unregister the socket explicitly, including a connection
        # which has not yet reached HttpClient.connected. Never await the
        # discarded read future: Nim does not resolve it after unregistering.
        # It has no remaining socket/event source and is local to this call.
        let socket = connection.http.getSocket()
        if socket != nil: socket.close()
        connection.close()
        raise newException(HarborError, "Harbor control request deadline exceeded")
      return await pending
    result = waitFor control()
    if credential: refuseCredentialRedirect(result.status)
    elif secret and isRedirect(result.status):
      raise newException(HarborError, "Harbor answered with a redirect (" &
        $result.status & "), which is never followed for a request that " &
        "carries an API key or token")

when defined(windows):
  const errorOperationAborted = 995 # ERROR_OPERATION_ABORTED
  const errorNotFound = 1168 # ERROR_NOT_FOUND

  proc cancelIoEx(file: Handle; overlapped: pointer): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "CancelIoEx".}

  proc isLocalCancel(error: ref OSError): bool =
    ## True for the failure a pending overlapped receive reports once
    ## `shutdownReceive` cancelled it: the Windows counterpart of the
    ## EOF a shut-down receive side yields on POSIX.
    int(error.errorCode) == errorOperationAborted
else:
  proc isLocalCancel(error: ref OSError): bool = false

proc nativeHarborFrameStream*(timeoutMs = 1_800_000;
                              untilEpochMs = 0'i64;
                              caFile = ""): HarborFrameStreamTransport =
  ## An event stream over its own HTTP connection, read incrementally: each
  ## frame goes to `onFrame` as soon as its blank line arrives. `timeoutMs`
  ## bounds the wait for the headers and for every later read, so a stream
  ## that stalls raises `HarborError`, as do a refusal and a stream the
  ## server closes; returning false from `onFrame` stops it cleanly.
  ##
  ## `untilEpochMs`, when not 0, is a moment (milliseconds since the Unix
  ## epoch) at which the stream stops cleanly, as if `onFrame` had returned
  ## false: whatever the server sends meanwhile, comments included (which
  ## complete no frame, so no `onFrame` could stop it), and however silent
  ## it stays. A caller keeps a stream open for a while only with it, such as
  ## a client settling an ended session's last events.
  ##
  ## The server's certificate, `caFile` and redirects are as for
  ## `nativeHarborTransport`: a redirect answered to a request that carries an
  ## API key or token is a refusal.
  result = proc(req: nim_everywhere.HttpRequest; onFrame: HarborFrameCallback) =
    proc consume() {.async.} =
      let connection = openHarborConnection(req.url, caFile)
      defer: connection.close()
      var pendingRead: Future[(bool, string)]
      proc shutdownReceive() =
        let socket = connection.http.getSocket()
        if socket != nil and not socket.isClosed():
          when defined(windows):
            # shutdown(SD_RECEIVE) does not complete an overlapped WSARecv that
            # asyncdispatch (IOCP) already posted, so the reader would stay
            # pending for as long as the peer keeps the connection open.
            # Cancel the pending I/O instead: it completes with
            # ERROR_OPERATION_ABORTED while the handle stays open, which keeps
            # the settle-before-close protocol below intact. Nothing pending
            # (ERROR_NOT_FOUND) is fine.
            if cancelIoEx(Handle(socket.getFd()), nil) == 0:
              let cancelError = int(osLastError())
              if cancelError != errorNotFound: raiseOSError(OSErrorCode(cancelError))
          # SHUT_RD / SD_RECEIVE are both zero. Do not release the descriptor.
          if shutdown(socket.getFd(), 0.cint) != 0:
            # A peer that has already closed leaves nothing to receive, so
            # the receive side is down already. Linux returns 0 here; macOS
            # and the BSDs report ENOTCONN, and Winsock reports WSAENOTCONN
            # (10057). See shutdown(2) on macOS / FreeBSD, and
            # https://learn.microsoft.com/windows/win32/api/winsock/nf-winsock-shutdown.
            # Any other error is real and is raised.
            when defined(windows):
              const WsaENotConn = 10057
              let err = wsaGetLastError()
              if err != WsaENotConn:
                raiseOSError(OSErrorCode(err))
            else:
              let err = osLastError()
              if int(err) != int(ENOTCONN):
                raiseOSError(err)
      proc stopReader(resp: AsyncResponse) {.async.} =
        # Settle the owned background parser before releasing its descriptor.
        shutdownReceive()
        proc drain() {.async.} =
          while true:
            try:
              # FutureStream supports one active reader. Reuse a timed-out
              # read rather than replacing its callback with a second read.
              let next = if pendingRead != nil and not pendingRead.finished:
                pendingRead else: resp.bodyStream.read()
              pendingRead = nil
              let (available, _) = await next
              if not available: return
            except ProtocolError as error:
              # Only the incomplete body caused by our deliberate local EOF is
              # expected. Invalid wire data and unrelated close errors fail.
              let message = error.msg.split("\nAsync traceback:\n", 1)[0]
              var localEof = message in ["Server terminated connection prematurely",
                "Got disconnected while trying to read body."]
              if not localEof:
                # The standard parser reports a partial Content-Length body
                # with exact declared/received counts. Match the complete
                # diagnostic against this response's valid declared length.
                let declared = resp.headers.getOrDefault("Content-Length")
                let parts = message.split(" got: ", 1)
                if declared.len > 0 and declared.allCharsInSet({'0'..'9'}) and
                    parts.len == 2 and parts[1].len > 0 and
                    parts[1].allCharsInSet({'0'..'9'}):
                  try:
                    let wanted = declared.parseInt()
                    let received = parts[1].parseInt()
                    localEof = wanted > 0 and received > 0 and received < wanted and
                      message == "Received length doesn't match expected length. Wanted " &
                        $wanted & " got: " & $received
                  except ValueError:
                    discard # Invalid/overflowing lengths retain ProtocolError.
              if not localEof:
                raise
              return
            except OSError as error:
              # Windows: the receive we cancelled in shutdownReceive.
              if not isLocalCancel(error): raise
              return
        let settled = drain()
        if not (await asyncdispatch.withTimeout(settled, 1000)):
          raise newException(HarborError, "Harbor event stream reader did not stop")
        await settled
      let request = connection.send(req.url, HttpGet, "",
        requestHeaders(req), followRedirects = not carriesSecret(req))
      if not (await asyncdispatch.withTimeout(request, timeoutMs)):
        shutdownReceive()
        try:
          if not (await asyncdispatch.withTimeout(request, 1000)):
            raise newException(HarborError, "Harbor event stream reader did not stop")
          let response = await request
          await stopReader(response)
        except ProtocolError as error:
          if error.msg.split("\nAsync traceback:\n", 1)[0] !=
              "Connection was closed before full request has been made":
            raise
        except OSError as error:
          # Windows: the headers receive cancelled by shutdownReceive.
          if not isLocalCancel(error): raise
        raise newException(HarborError, "Harbor event stream connection timed out")
      let resp = await request
      var pending = ""
      var reader = initSseReader()
      try:
        if int(resp.code) < 200 or int(resp.code) >= 300:
          raise newException(HarborError, "Harbor event stream refused (HTTP " &
            $int(resp.code) & "): " & (await resp.body))
        while true:
          # The wait for this read: the read timeout, cut short by the
          # moment the stream stops at, if any.
          var wait = timeoutMs
          if untilEpochMs > 0:
            let left = untilEpochMs - int64(epochTime() * 1000)
            if left <= 0: return
            wait = int(min(int64(timeoutMs), left))
          let next = resp.bodyStream.read()
          pendingRead = next
          if not (await asyncdispatch.withTimeout(next, wait)):
            if untilEpochMs > 0 and int64(epochTime() * 1000) >= untilEpochMs:
              return
            raise newException(HarborError, "Harbor event stream timed out")
          let (available, chunk) = await next
          pendingRead = nil
          if not available:
            raise newException(HarborError, "Harbor event stream closed by the server")
          # Lines by index, the consumed prefix cut once per chunk
          # (`feedChunk`); a cut per line re-copied the chunk per line.
          if not reader.feedChunk(pending, chunk, onFrame): return
      finally:
        await stopReader(resp)
    waitFor consume()

proc nativeHarborStream*(timeoutMs = 1_800_000): HarborStreamTransport =
  ## A session's event stream over `nativeHarborFrameStream`: each frame's
  ## data is one Harbor event, and its id the cursor to resume from ("" when
  ## the frame carried none).
  let frames = nativeHarborFrameStream(timeoutMs)
  result = proc(req: nim_everywhere.HttpRequest; onEvent: HarborStreamCallback) =
    frames(req, proc(frame: SseFrame): bool =
      onEvent(eventFromJson(parseJson(frame.data)), frame.id))

proc newNativeHarborClient*(baseUrl: string;
    auth = HarborAuth(kind: akNone)): HarborClient =
  result = newHarborClient(baseUrl, nativeHarborTransport(), auth)
  result.streamTransport = nativeHarborStream()
  result.frameStreamTransport = nativeHarborFrameStream()
