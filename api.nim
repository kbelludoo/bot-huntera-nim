import std/[asyncdispatch, asyncnet, net, json, strutils, uri]
import types

type
  SessionTicket* = object
    ticket*: string
    cookie*: string
    wsUrl*: string
    characterName*: string

  BoundHttpResponse* = object
    statusCode*: int
    statusLine*: string
    setCookies*: seq[string]
    body*: string

when defined(ssl):
  var sharedSslCtx {.threadvar.}: SslContext
  proc getSharedSslCtx(): SslContext =
    if sharedSslCtx.isNil:
      sharedSslCtx = newContext(verifyMode = CVerifyNone)
    return sharedSslCtx

proc boundHttpRequest*(
  bindIp: string,
  httpMethod: string,
  urlStr: string,
  headersList: seq[(string, string)],
  body: string = ""
): Future[BoundHttpResponse] {.async.} =
  let u = parseUri(urlStr)
  let isSsl = u.scheme.toLowerAscii() == "https"
  let host = u.hostname
  let portNum = if u.port.len > 0: parseInt(u.port) elif isSsl: 443 else: 80
  var pathQuery = if u.path.len > 0: u.path else: "/"
  if u.query.len > 0:
    pathQuery.add("?" & u.query)

  let sock = newAsyncSocket()
  defer:
    try:
      if not sock.isClosed: sock.close()
    except CatchableError:
      discard

  if bindIp.len > 0:
    sock.bindAddr(Port(0), bindIp)

  when defined(ssl):
    if isSsl:
      wrapSocket(getSharedSslCtx(), sock)

  await sock.connect(host, Port(portNum))

  var req = httpMethod.toUpperAscii() & " " & pathQuery & " HTTP/1.1\r\n"
  req.add("Host: " & host & "\r\n")
  req.add("Connection: close\r\n")
  for (k, v) in headersList:
    if k.toLowerAscii() notin ["host", "connection", "content-length"]:
      req.add(k & ": " & v & "\r\n")
  if body.len > 0 or httpMethod.toUpperAscii() in ["POST", "PUT", "PATCH"]:
    req.add("Content-Length: " & $body.len & "\r\n")
  req.add("\r\n")
  if body.len > 0:
    req.add(body)

  await sock.send(req)

  let statusLine = (await sock.recvLine()).strip(chars = {'\r', '\n'})
  result.statusLine = statusLine
  let statusParts = statusLine.splitWhitespace()
  if statusParts.len >= 2:
    try: result.statusCode = parseInt(statusParts[1])
    except ValueError: result.statusCode = 0

  var contentLength = -1
  var isChunked = false
  while true:
    let line = (await sock.recvLine()).strip(chars = {'\r', '\n'})
    if line.len == 0:
      break
    let colon = line.find(':')
    if colon > 0:
      let hName = line[0 ..< colon].strip().toLowerAscii()
      let hVal = line[colon + 1 .. ^1].strip()
      if hName == "set-cookie":
        result.setCookies.add(hVal)
      elif hName == "content-length":
        try: contentLength = parseInt(hVal)
        except ValueError: discard
      elif hName == "transfer-encoding" and "chunked" in hVal.toLowerAscii():
        isChunked = true

  if isChunked:
    var fullBody = ""
    while true:
      let sizeLine = (await sock.recvLine()).strip(chars = {'\r', '\n'})
      if sizeLine.len == 0:
        break
      let semi = sizeLine.find(';')
      let hexStr = (if semi >= 0: sizeLine[0 ..< semi] else: sizeLine).strip()
      var chunkSize = 0
      try: chunkSize = parseHexInt(hexStr)
      except ValueError: break
      if chunkSize == 0:
        discard await sock.recvLine()
        break
      var rem = chunkSize
      while rem > 0:
        let part = await sock.recv(rem)
        if part.len == 0: break
        fullBody.add(part)
        rem -= part.len
      discard await sock.recvLine()
    result.body = fullBody
  elif contentLength > 0:
    var fullBody = ""
    var rem = contentLength
    while rem > 0:
      let part = await sock.recv(rem)
      if part.len == 0: break
      fullBody.add(part)
      rem -= part.len
    result.body = fullBody
  elif contentLength < 0:
    var fullBody = ""
    while true:
      let part = await sock.recv(4096)
      if part.len == 0: break
      fullBody.add(part)
    result.body = fullBody

proc loginAndGetTicket*(config: AccountConfig): Future[SessionTicket] {.async.} =
  let origin = if config.credentials.origin.len > 0: config.credentials.origin.strip(chars = {'/'}) else: "https://huntera.com.br"
  let email = config.credentials.email
  let password = config.credentials.password
  let charName = if config.credentials.characterName.len > 0: config.credentials.characterName else: config.name
  let bindIp = config.settings.bindIp

  if email.len == 0 or password.len == 0:
    raise newException(IOError, "Credenciais vazias (email ou password)")

  let baseHeaders = @[
    ("Content-Type", "application/json"),
    ("Origin", origin),
    ("Referer", origin & "/"),
    ("Accept", "application/json, text/plain, */*"),
    ("Accept-Encoding", "identity"),
    ("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
  ]

  # 1. Login
  let loginUrl = origin & "/api/auth/login"
  let loginPayload = %*{"email": email, "password": password}
  let loginResp = await boundHttpRequest(bindIp, "POST", loginUrl, baseHeaders, $loginPayload)

  var sessionCookie = ""
  for sc in loginResp.setCookies:
    let idx = sc.find("tw_session=")
    if idx >= 0:
      let endIdx = sc.find(';', idx)
      sessionCookie = if endIdx >= 0: sc[idx ..< endIdx] else: sc[idx..^1]
      break

  if sessionCookie.len == 0:
    raise newException(IOError, "Login falhou: sem cookie tw_session (" & loginResp.statusLine & ") - " & loginResp.body)

  var authHeaders = baseHeaders
  authHeaders.add(("Cookie", sessionCookie))

  # 2. Get characters
  let charsUrl = origin & "/api/characters"
  let charsResp = await boundHttpRequest(bindIp, "GET", charsUrl, authHeaders)
  if charsResp.statusCode != 200:
    raise newException(IOError, "GET /api/characters falhou (" & charsResp.statusLine & "): " & charsResp.body)
  let charsJson = parseJson(charsResp.body)

  var charId = ""
  var charsArr = if charsJson.kind == JArray: charsJson
                 elif charsJson.hasKey("characters") and charsJson["characters"].kind == JArray: charsJson["characters"]
                 else: newJArray()

  for c in charsArr:
    let n = c{"name"}.getStr()
    if cmpIgnoreCase(n, charName) == 0:
      if c.hasKey("id"):
        charId = if c["id"].kind == JInt: $c["id"].getInt() else: c["id"].getStr()
      break

  if charId.len == 0 and charsArr.len > 0:
    let first = charsArr[0]
    if first.hasKey("id"):
      charId = if first["id"].kind == JInt: $first["id"].getInt() else: first["id"].getStr()

  if charId.len == 0:
    raise newException(IOError, "Personagem '" & charName & "' não encontrado em /api/characters")

  # 3. Game tickets
  let ticketUrl = origin & "/api/game-tickets"
  let ticketPayload = %*{"characterId": charId}
  let ticketResp = await boundHttpRequest(bindIp, "POST", ticketUrl, authHeaders, $ticketPayload)
  if ticketResp.statusCode notin [200, 201]:
    raise newException(IOError, "POST /api/game-tickets falhou (" & ticketResp.statusLine & "): " & ticketResp.body)

  let ticketJson = parseJson(ticketResp.body)
  let ticket = ticketJson{"ticket"}.getStr()
  if ticket.len == 0:
    raise newException(IOError, "Campo 'ticket' não encontrado na resposta de game-tickets: " & ticketResp.body)

  let wsUrl = ticketJson{"websocketUrl"}.getStr("wss://huntera.com.br/game-socket")

  result = SessionTicket(
    ticket: ticket,
    cookie: sessionCookie,
    wsUrl: wsUrl,
    characterName: charName
  )
