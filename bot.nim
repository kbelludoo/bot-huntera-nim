import std/[asyncdispatch, asyncnet, base64, json, monotimes, net, random, times, strutils, uri]
import ws
import types, packet, api
import mini_ia

type
  BotInstance* = ref object
    config*: AccountConfig
    kills*: int64
    gold*: int64
    exp*: int64
    running*: bool
    connected*: bool
    inHunt*: bool
    cbState*: string
    fatigue*: float
    ws*: WebSocket
    currentHunt*: string
    lastFollow*: Time
    lastInvite*: Time
    lastDaily*: Time
    lastConnectTime*: float
    startDelayMs*: int
    reconnectAttempts*: int
    lastErrorWas429*: bool
    loggedSync*: bool
    sendingWs*: bool
    partySize*: int
    syncTime*: float
    lastProgressTime*: float
    lastHuntStartTime*: float
    transferring*: bool

when defined(ssl):
  var sharedWsSslCtx {.threadvar.}: SslContext
  proc getSharedWsSslCtx(): SslContext =
    if sharedWsSslCtx.isNil:
      sharedWsSslCtx = newContext(verifyMode = CVerifyNone)
    return sharedWsSslCtx

proc newBotInstance*(config: AccountConfig): BotInstance =
  new(result)
  result.config = config
  result.kills = 0
  result.gold = 0
  result.exp = 0
  result.running = false
  result.connected = false
  result.inHunt = false
  result.cbState = "Closed"
  result.fatigue = 71.4
  result.ws = nil
  result.currentHunt = config.settings.huntTarget
  result.lastFollow = getTime()
  result.lastInvite = fromUnix(0)
  result.lastDaily = fromUnix(0)
  result.lastConnectTime = 0.0
  result.startDelayMs = 0
  result.reconnectAttempts = 0
  result.lastErrorWas429 = false
  result.lastProgressTime = 0.0
  result.lastHuntStartTime = 0.0
  result.transferring = false

proc newWebSocketWithHeaders*(
  url: string,
  customHeaders: seq[(string, string)],
  bindIp: string = ""
): Future[WebSocket] {.async.} =
  var u = parseUri(url)
  let isSsl = case u.scheme.toLowerAscii()
    of "wss": true
    of "ws": false
    else: raise newException(WebSocketError, "Scheme " & u.scheme & " not supported yet")

  let host = u.hostname
  let portNum = if u.port.len > 0: parseInt(u.port) elif isSsl: 443 else: 80
  var pathQuery = if u.path.len > 0: u.path else: "/"
  if u.query.len > 0:
    pathQuery.add("?" & u.query)

  let sock = newAsyncSocket()
  var upgraded = false
  defer:
    if not upgraded:
      try:
        if not sock.isClosed: sock.close()
      except CatchableError:
        discard

  if bindIp.len > 0:
    sock.bindAddr(Port(0), bindIp)

  when defined(ssl):
    if isSsl:
      wrapSocket(getSharedWsSslCtx(), sock)

  await sock.connect(host, Port(portNum))

  var secStr = newString(16)
  for i in 0 ..< secStr.len:
    secStr[i] = char rand(255)
  let secKey = base64.encode(secStr)

  var req = "GET " & pathQuery & " HTTP/1.1\r\n"
  req.add("Host: " & host & "\r\n")
  req.add("Connection: Upgrade\r\n")
  req.add("Upgrade: websocket\r\n")
  req.add("Sec-WebSocket-Version: 13\r\n")
  req.add("Sec-WebSocket-Key: " & secKey & "\r\n")
  for pair in customHeaders:
    if pair[0].toLowerAscii() notin ["host", "connection", "upgrade", "sec-websocket-version", "sec-websocket-key"]:
      req.add(pair[0] & ": " & pair[1] & "\r\n")
  req.add("\r\n")

  await sock.send(req)

  let statusLine = (await sock.recvLine()).strip(chars = {'\r', '\n'})
  var isUpgrade = false
  while true:
    let line = (await sock.recvLine()).strip(chars = {'\r', '\n'})
    if line.len == 0:
      break
    let colon = line.find(':')
    if colon > 0:
      let hName = line[0 ..< colon].strip().toLowerAscii()
      let hVal = line[colon + 1 .. ^1].strip().toLowerAscii()
      if hName == "upgrade" and hVal == "websocket":
        isUpgrade = true

  if not (" 101 " in statusLine or statusLine.endsWith(" 101")) or not isUpgrade:
    raise newException(
      WebSocketFailedUpgradeError,
      "Failed to Upgrade (" & statusLine & ", non-WebSocket url)"
    )

  var ws = WebSocket()
  ws.masked = true
  ws.tcpSocket = sock
  ws.readyState = Open
  upgraded = true
  return ws

proc closeWs(self: BotInstance) =
  self.connected = false
  self.inHunt = false
  self.loggedSync = false
  self.sendingWs = false
  self.partySize = 0
  self.syncTime = 0.0
  self.lastProgressTime = 0.0
  self.lastHuntStartTime = 0.0
  if self.ws != nil:
    try: self.ws.close()
    except CatchableError: discard
    self.ws = nil

proc sendAction*(self: BotInstance, msgType: string, payload: JsonNode): Future[bool] {.async.} =
  while self.sendingWs and self.connected and self.ws != nil:
    await sleepAsync(5)
  if self.ws == nil or not self.connected: return false
  let raw = encodePacket(msgType, payload)
  if raw.len == 0: return false

  var s = newStringOfCap(raw.len)
  for b in raw: s.add(chr(b))

  self.sendingWs = true
  try:
    await self.ws.send(s, opcode = Opcode.Binary)
    result = true
  except Exception as e:
    echo "[", self.config.id, "] Erro ao enviar WS (", msgType, "): ", e.msg
    self.closeWs()
    result = false
  finally:
    self.sendingWs = false

proc recvExact(sock: AsyncSocket, n: int): Future[string] {.async.} =
  if n == 0: return ""
  result = newStringOfCap(n)
  while result.len < n:
    let chunk = await sock.recv(n - result.len)
    if chunk.len == 0:
      raise newException(IOError, "EOF after " & $result.len & "/" & $n & " bytes")
    result.add(chunk)

proc recvWsFrame(ws: WebSocket): Future[tuple[fin: bool, opcode: Opcode, data: string]] {.async.} =
  if ws == nil or ws.tcpSocket == nil or ws.tcpSocket.isClosed:
    raise newException(WebSocketClosedError, "Socket closed")

  let hdr = await recvExact(ws.tcpSocket, 2)
  let b0 = uint8(hdr[0])
  let b1 = uint8(hdr[1])
  let fin = (b0 and 0x80'u8) != 0
  if (b0 and 0x70'u8) != 0:
    raise newException(WebSocketError, "WebSocket rsv mismatch")
  let opcode = Opcode(b0 and 0x0F'u8)

  let headerLen = int(b1 and 0x7F'u8)
  var finalLen = 0
  if headerLen == 126:
    let lenBytes = await recvExact(ws.tcpSocket, 2)
    finalLen = (int(uint8(lenBytes[0])) shl 8) or int(uint8(lenBytes[1]))
  elif headerLen == 127:
    let lenBytes = await recvExact(ws.tcpSocket, 8)
    var l64: uint64 = 0
    for i in 0 ..< 8:
      l64 = (l64 shl 8) or uint64(uint8(lenBytes[i]))
    if l64 > 32_000_000'u64:
      raise newException(WebSocketError, "WebSocket frame too large: " & $l64)
    finalLen = int(l64)
  else:
    finalLen = headerLen

  let isMasked = (b1 and 0x80'u8) != 0
  var maskKey = ""
  if isMasked:
    maskKey = await recvExact(ws.tcpSocket, 4)

  var payload = await recvExact(ws.tcpSocket, finalLen)
  if isMasked and payload.len > 0:
    for i in 0 ..< payload.len:
      payload[i] = char(uint8(payload[i]) xor uint8(maskKey[i and 3]))

  result = (fin, opcode, payload)

proc recvWsBinary*(ws: WebSocket): Future[seq[byte]] {.async.} =
  while true:
    var frame = await recvWsFrame(ws)
    if frame.opcode == Ping:
      await ws.send(frame.data, Pong)
      continue
    if frame.opcode == Pong:
      continue
    if frame.opcode == Close:
      ws.readyState = Closed
      var code = 0
      var reason = ""
      if frame.data.len >= 2:
        code = (int(uint8(frame.data[0])) shl 8) or int(uint8(frame.data[1]))
        if frame.data.len > 2:
          reason = frame.data[2..^1]
      raise newException(WebSocketClosedError, "Server closed WS (code=" & $code & ", reason=" & reason & ")")

    var buf = frame.data
    var op = frame.opcode
    while not frame.fin:
      frame = await recvWsFrame(ws)
      if frame.opcode == Ping:
        await ws.send(frame.data, Pong)
        continue
      if frame.opcode == Pong:
        continue
      if frame.opcode == Close:
        ws.readyState = Closed
        raise newException(WebSocketClosedError, "Server closed WS mid-frame")
      if frame.opcode != Cont:
        raise newException(WebSocketClosedError, "Unexpected opcode mid-frame")
      buf.add(frame.data)

    if op == Binary:
      return cast[seq[byte]](buf)
    elif op == Text:
      raise newException(WebSocketPacketTypeError, "Expected binary packet, received text: " & buf)

proc handleEvent(self: BotInstance, msgType: string, payload: JsonNode) {.async.} =
  if not self.loggedSync and msgType in ["player-stats", "motd", "instance-enter", "authenticated", "coins", "hunt-portal-entered", "experience-gain"]:
    self.loggedSync = true
    self.syncTime = epochTime()
    echo "[", self.config.id, "] ✅ Autenticado e sincronizado com o servidor (evento: ", msgType, ")"
    discard await self.sendAction("client-ready", %*{})

  case msgType
  of "pong":
    discard
  of "error", "auth-error", "disconnect", "kick", "rate-limit", "authenticated", "hunt-start-warning", "hunt-pending":
    echo "[", self.config.id, "] 📡 Evento WS [", msgType, "]: ", $payload
  of "system-message":
    let text = payload{"text"}.getStr(payload{"template"}.getStr(""))
    if text.len > 0:
      echo "[", self.config.id, "] 💬 [system-message]: ", text
  of "hunt-leave-pending":
    if payload.kind == JObject and payload.hasKey("remainingMs") and payload["remainingMs"].kind != JNull:
      echo "[", self.config.id, "] ⏳ [hunt-leave-pending]: ", $payload
  of "hunt-report":
    if payload.kind == JObject and payload.hasKey("report") and payload["report"].kind == JObject:
      let rep = payload["report"]
      let hId = rep{"huntId"}.getStr("")
      let durMs = rep{"durationMs"}.getBiggestInt(0)
      echo "[", self.config.id, "] 📋 Caçada finalizada (hunt-report: ", hId, ", ", durMs div 1000, "s). Preparando reentrada..."
      self.inHunt = false
  of "player-died":
    echo "[", self.config.id, "] 💀 Evento WS [player-died]: ", $payload
    self.inHunt = false
  of "party-invited":
    let fromName = payload{"fromName"}.getStr("")
    echo "[", self.config.id, "] 🤝 Convite de party recebido de ", fromName, ". Aceitando com followLeader..."
    discard await self.sendAction("party-respond", %*{"accept": true, "followLeader": true})
    discard await self.sendAction("party-follow-leader", %*{"on": true})
  of "party-invite-confirm":
    let tid = payload{"targetId"}
    let tname = payload{"targetName"}.getStr("")
    if tid != nil and tid.kind != JNull:
      echo "[", self.config.id, "] 🤝 Confirmando convite de party (force=true) para ", tname
      discard await self.sendAction("party-invite", %*{"targetId": tid, "force": true})
  of "party-update":
    if payload.kind == JObject and payload.hasKey("members") and payload["members"].kind == JArray:
      let sz = payload["members"].len
      if sz != self.partySize:
        self.partySize = sz
        var names: seq[string] = @[]
        for m in payload["members"]:
          let mn = m{"name"}.getStr("")
          if mn.len > 0: names.add(mn)
        echo "[", self.config.id, "] 👥 Party atualizada: ", sz, " membros (", names.join(", "), ")"
      if self.config.role == "follower" and sz > 1:
        discard await self.sendAction("party-follow-leader", %*{"on": true})
  of "transfer-offer":
    let fromName = payload{"fromName"}.getStr("")
    if fromName.len > 0:
      echo "[", self.config.id, "] ✈️ Oferta de transferência de shard recebida de ", fromName, ". Aceitando..."
      discard await self.sendAction("transfer-respond", %*{"fromName": fromName, "accept": true})
  of "transfer-begin":
    echo "[", self.config.id, "] ✈️ Transferência de shard iniciada (transfer-begin). Reconectando no shard do líder..."
    self.transferring = true
    self.reconnectAttempts = 0
  of "hunt-team-invited":
    echo "[", self.config.id, "] 🏹 Convite hunt-team recebido. Aceitando..."
    discard await self.sendAction("hunt-team-respond", %*{"accept": true})
    discard await self.sendAction("party-follow-leader", %*{"on": true})
    self.inHunt = true
    self.lastProgressTime = epochTime()
  of "hunt-leader-entered":
    echo "[", self.config.id, "] 🏹 Líder entrou na caçada! Aceitando via hunt-leader-respond..."
    discard await self.sendAction("hunt-leader-respond", %*{"accept": true})
    discard await self.sendAction("party-follow-leader", %*{"on": true})
    self.inHunt = true
    self.lastProgressTime = epochTime()
  of "experience-gain":
    let gain = payload{"value"}.getBiggestInt(0)
    if gain > 0:
      self.exp += gain
      self.kills += 1
      self.lastProgressTime = epochTime()
  of "hunt-analyzer-update":
    let k = payload{"kills"}.getBiggestInt(0)
    let e = payload{"experience"}.getBiggestInt(0)
    let g = payload{"lootValue"}.getBiggestInt(0)
    if k > self.kills or e > self.exp:
      self.lastProgressTime = epochTime()
    if k > self.kills: self.kills = k
    if e > self.exp: self.exp = e
    if g > self.gold: self.gold = g
    self.inHunt = true
  of "bestiary-progress":
    self.kills += 1
    self.lastProgressTime = epochTime()
  of "coins":
    if payload.hasKey("gold"): self.gold = payload["gold"].getBiggestInt(self.gold)
    elif payload.hasKey("coins"): self.gold = payload["coins"].getBiggestInt(self.gold)
  of "instance-enter":
    let sc = payload{"scenarioId"}.getStr("")
    if sc in ["main-city", "sandbox", "training-ground"]:
      if self.inHunt:
        echo "[", self.config.id, "] 🏙️ Retornou para ", sc, " — liberando para nova caçada."
      self.inHunt = false
    elif sc.len > 0:
      self.inHunt = true
      self.lastProgressTime = epochTime()
  of "hunt-portal-entered", "hunt-analyzer-session":
    self.inHunt = true
    self.lastProgressTime = epochTime()
  of "daily-reward-offer":
    discard await self.sendAction("claim-daily-reward", %*{})
  else:
    discard

proc readerLoop(self: BotInstance) {.async.} =
  try:
    while self.connected and self.ws != nil:
      let bin = await recvWsBinary(self.ws)
      if bin.len == 0: continue
      let events = decodeFrame(bin)
      for (msgType, payload) in events:
        await self.handleEvent(msgType, payload)
  except CatchableError as e:
    echo "[", self.config.id, "] ⚠️ WS desconectado: ", e.msg
  finally:
    self.closeWs()

proc pingerLoop(self: BotInstance) {.async.} =
  while self.connected and self.running:
    await sleepAsync(5000)
    if not self.connected: break
    if not self.loggedSync: continue
    let t = getTime().toUnix() * 1000
    discard await self.sendAction("ping", %*{"t": t})

proc connectOnce(self: BotInstance): Future[bool] {.async.} =
  self.closeWs()
  try:
    let session = await loginAndGetTicket(self.config)
    let origin = if self.config.credentials.origin.len > 0: self.config.credentials.origin else: "https://huntera.com.br"
    let ipLabel = if self.config.settings.bindIp.len > 0: self.config.settings.bindIp else: "default"
    echo "[", self.config.id, "] Conectando ao WebSocket Huntera: ", session.wsUrl, " [bindIp=", ipLabel, "]"

    let headers: seq[(string, string)] = @[
      ("Origin", origin),
      ("Cookie", session.cookie),
      ("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
    ]
    self.ws = await newWebSocketWithHeaders(session.wsUrl, headers, self.config.settings.bindIp)
    self.connected = true
    self.lastConnectTime = epochTime()
    self.lastErrorWas429 = false
    self.cbState = "Closed"

    discard await self.sendAction("authenticate", %*{
      "clientVersion": ClientVersion,
      "ticket": session.ticket
    })

    asyncCheck self.readerLoop()
    asyncCheck self.pingerLoop()
    result = true
  except CatchableError as e:
    self.lastErrorWas429 = e.msg.contains("429")
    inc(self.reconnectAttempts)
    if self.lastErrorWas429:
      self.cbState = "RateLimited"
    echo "[", self.config.id, "] ⚠️ Falha na conexão: ", e.msg
    self.closeWs()
    result = false

proc runLoop*(self: BotInstance) {.async.} =
  self.running = true
  if self.startDelayMs > 0:
    await sleepAsync(self.startDelayMs)
  let ipLabel = if self.config.settings.bindIp.len > 0: self.config.settings.bindIp else: "default"
  echo "🚀 Bot [", self.config.name, "] (Huntera Idle) iniciado (role=", self.config.role, ", bindIp=", ipLabel, ")"

  # Mini IA deste programa ajusta a base do backoff (teto de 120s
  # continua) e aprende com o resultado real da reconexao apos o
  # backoff: bom quando connectOnce conecta, ruim quando falha.
  # Medidas reais: falhas seguidas, latencia do login, sessoes
  # estaveis (>=15s, mesmo limiar que zera as tentativas) e party.
  var cicloIa = novoCicloAprendizadoHuntera()
  var sessoesEstaveis = 0
  var latenciaLoginMs = 0.0

  while self.running:
    if not self.connected:
      if self.transferring:
        self.transferring = false
        self.reconnectAttempts = 0
        self.lastConnectTime = 0.0
        await sleepAsync(2000)
      else:
        if self.lastConnectTime > 0.0:
          let sessionDur = epochTime() - self.lastConnectTime
          if sessionDur >= 15.0:
            self.reconnectAttempts = 0
            sessoesEstaveis = min(3, sessoesEstaveis + 1)
          else:
            inc(self.reconnectAttempts)
          self.lastConnectTime = 0.0

        if self.reconnectAttempts > 0:
          let shift = min(max(self.reconnectAttempts - 1, 0), 4)
          let medidas = MedidasHuntera(
            falhasSeguidas: self.reconnectAttempts.float,
            latenciaLoginMs: latenciaLoginMs,
            sessoesEstaveis: sessoesEstaveis.float,
            membrosParty: self.partySize.float)
          let baseIa = cicloIa.ajusteDoCiclo(medidas)
          let baseMs = if self.lastErrorWas429: max(25_000, baseIa) else: baseIa
          let backoffMs = min(baseMs shl shift, 120_000) + rand(5_000)
          echo "[", self.config.id, "] ⏳ Aguardando ", backoffMs div 1000, "s antes de reconectar (tentativa #", self.reconnectAttempts, ")..."
          await sleepAsync(backoffMs)

      let inicioLogin = getMonoTime()
      let ok = await self.connectOnce()
      latenciaLoginMs = (getMonoTime() - inicioLogin).inMilliseconds.float
      # Fecha o aprendizado do backoff com o sinal real da
      # reconexao (sem backoff anterior, nao aprende nada).
      cicloIa.fecharCiclo(ok)
      if not ok:
        continue

    if not self.loggedSync:
      await sleepAsync(500)
      continue

    # Ações do loop
    try:
      let nowTime = getTime()
      if self.config.role == "leader" or self.config.role == "solo":
        let nowSec = epochTime()
        if self.config.role == "leader":
          let expectedParty = self.config.partyMembers.len + 1
          if self.partySize < expectedParty and (nowTime - self.lastInvite).inSeconds >= 15:
            self.lastInvite = nowTime
            for member in self.config.partyMembers:
              discard await self.sendAction("party-invite-name", %*{"name": member})

        if self.inHunt and self.lastProgressTime > 0.0 and (nowSec - self.lastProgressTime) >= 180.0:
          echo "[", self.config.id, "] ⚠️ Sem kills/exp há 180s em caçada — forçando reentrada em ", self.currentHunt
          self.inHunt = false

        if not self.inHunt and (self.lastHuntStartTime == 0.0 or (nowSec - self.lastHuntStartTime) >= 15.0):
          let expectedParty = if self.config.role == "leader": self.config.partyMembers.len + 1 else: 1
          let partyReady = (self.partySize >= expectedParty) or (expectedParty <= 1)
          let waitedSync = self.syncTime > 0.0 and (nowSec - self.syncTime) >= 35.0
          if partyReady or waitedSync:
            var huntPayload = %*{
              "huntId": self.currentHunt,
              "tier": self.config.tier
            }
            if self.config.role == "leader" and self.partySize > 1:
              huntPayload["withTeam"] = %true
            discard await self.sendAction("start-hunt", huntPayload)
            self.inHunt = true
            self.lastProgressTime = nowSec
            self.lastHuntStartTime = nowSec
            echo "[", self.config.id, "] 🗡️ Caçada iniciada em [", self.currentHunt, "] (partySize=", self.partySize, ")"
      elif self.config.role == "follower":
        if (nowTime - self.lastFollow).inSeconds >= 10:
          self.lastFollow = nowTime
          discard await self.sendAction("party-follow-leader", %*{"on": true})

      if self.config.settings.autoDaily and (nowTime - self.lastDaily).inSeconds >= 1800:
        self.lastDaily = nowTime
        discard await self.sendAction("claim-daily-reward", %*{})
    except Exception as e:
      echo "[", self.config.id, "] Aviso no loop de caça: ", e.msg

    let jitter = 1500 + rand(700)
    await sleepAsync(jitter)
