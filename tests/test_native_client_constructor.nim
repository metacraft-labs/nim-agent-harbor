## Every asynchronous HTTP client of this library is made by one constructor,
## `native_http.newHarborHttpClient`: std/httpclient's own checks that a
## server's certificate chains to a trusted CA and not that it names the host.
##
## Reads every Nim source under `src`. It must name the files it read, so a
## check that found no sources fails; and it must report a line planted in a
## copy of the tree, so a check that sees nothing fails too. It reads text, not
## Nim: it catches a client made in passing, not one hidden on purpose.

import std/[os, strutils, tempfiles, unittest]

const
  Root = currentSourcePath().parentDir.parentDir
  Constructor = "nim_agent_harbor/native_http.nim"
  Refused = ["newasynchttpclient", "wrapsocket", "wrapconnectedsocket",
             "newcontext(", "cverifynone", "sslcverifymode",
             "nimdisablecertificatevalidation"]

proc clientsMade(src: string): tuple[files: int; elsewhere, inConstructor: seq[string]] =
  ## The lines under `src` that name std's constructor, put TLS on a socket
  ## or make a TLS context by hand, or turn certificate checks off. Nim reads
  ## `newAsyncHttpClient`, `new_asynchttpclient` and a quoted
  ## `newAsync HttpClient` as one name, so case, underscores, quotes and
  ## spaces are dropped first. A line is a comment when it starts with `#`,
  ## but not with `#[`, which code may follow.
  for path in walkDirRec(src):
    if not path.endsWith(".nim"): continue
    inc result.files
    let file = path.relativePath(src).replace('\\', '/')
    var n = 0
    for line in lines(path):
      inc n
      if line.strip.startsWith("#") and not line.strip.startsWith("#["): continue
      let text = line.multiReplace(("_", ""), ("`", ""), (" ", "")).toLowerAscii
      var named = false
      for word in Refused:
        if word in text: named = true
      if named:
        let at = file & ":" & $n & ": " & line.strip
        if file == Constructor: result.inConstructor.add at
        else: result.elsewhere.add at

suite "one constructor makes every asynchronous client":
  test "no source makes one elsewhere":
    let made = clientsMade(Root / "src")
    echo "  read ", made.files, " files"
    check made.files >= 14
    check made.elsewhere == newSeq[string]()
    # One client with the host's context, one for a build without TLS.
    check made.inConstructor.len == 2
    check "sslContext = contextForUrl(url, caFile)" in made.inConstructor[0]

  test "a planted line is reported":
    let dir = createTempDir("harbor-clients-", "")
    defer: removeDir(dir)
    copyDir(Root / "src", dir / "src")
    let native = dir / "src" / "nim_agent_harbor" / "native.nim"
    for planted in ["  let http = newAsyncHttpClient()",
                    "  let http = httpclient.new_asyncHTTPclient(maxRedirects = 0)",
                    "  #[ now ]# let http = newAsyncHttpClient()",
                    "  let http = `newAsync HttpClient`()",
                    "  let tls = net.newContext(verifyMode = CVerifyPeer)",
                    "  let mode = CVerifyNone",
                    "  tls.wrapConnectedSocket(socket, handshakeAsClient, host)"]:
      copyFile(Root / "src" / "nim_agent_harbor" / "native.nim", native)
      writeFile(native, readFile(native) & "\nproc planted() =\n" & planted & "\n")
      let made = clientsMade(dir / "src")
      check made.elsewhere.len == 1
      check "native.nim" in made.elsewhere[0]
      check planted.strip in made.elsewhere[0]
