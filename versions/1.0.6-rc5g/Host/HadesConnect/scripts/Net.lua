-- Net.lua - HadesConnect beta 1.0 pure-Lua networking layer (Lua 5.2).
-- Star relay host + clients over an injected UDP-like transport.
-- Implements PROTOCOL.md sections 6-8: handshake, heartbeat/RTT, timeouts,
-- reliable ordered EVENT delivery (seq/ack/ackBits/RTO/fragmentation),
-- unreliable STATE snapshots, host relay, reconnect and reserved slots.

local function loadSibling(name)
  if type(ModRequire) == "function" then
    local ok, mod = pcall(function() return ModRequire(name) end)
    if ok and mod then return mod end
  end
  local src = debug.getinfo(1, "S").source or ""
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  local dir = src:gsub("\\", "/"):match("^(.*)/[^/]*$") or "."
  local chunk, err = loadfile(dir .. "/" .. name)
  if not chunk then error("Net: cannot load " .. name .. ": " .. tostring(err)) end
  return chunk()
end

local Protocol = loadSibling("Protocol.lua")
local Codec = loadSibling("Codec.lua")

local floor = math.floor
local min = math.min
local max = math.max
local P = Protocol
local T = P.T
local U32 = 4294967296
local TWO_PI = 2 * math.pi

local Net = {}

Net.DEFAULT_OPTS = {
  name = "Player",
  clientId = nil,
  protoVersion = 1,
  maxPlayers = 4,
  helloIntervalMs = 500,
  helloTimeoutMs = 10000,
  heartbeatMs = 1000,
  timeoutMs = 5000,
  reconnectWindowMs = 30000,
  reconnectGiveupMs = 60000,
  reconnectMaxIntervalMs = 2000,
  reconnectMinIntervalMs = 1000,
  replaceGuardMs = 1500,
  ackDelayMs = 20,
  rtoInitMs = 300,
  rtoMinMs = 150,
  rtoMaxMs = 2000,
  maxUnacked = 128,
  maxRecvWindow = 64,
  maxPollBatches = 8,
  pauseGapMs = 2000,
  helloDedupMs = 1000,
  helloReplyMinMs = 200,
  maxDatagramsPerUpdate = 64,
  maxDrainOnResume = 2048,
  maxInbox = 512,
  maxHelloDedup = 256,
  sendRateHz = 20,
  interpDelayMs = 100,
  staleMs = 500,
  eventDedupeWindow = 1024,
  rateLimitPerSec = 20,
  rng = function(a, b) return math.random(a, b) end,
  onEvent = nil,
  onLog = nil,
}

-- ---------------------------------------------------------------------------
-- pure helpers
-- ---------------------------------------------------------------------------
local function shallowCopy(t)
  local out = {}
  if type(t) ~= "table" then return out end
  for k, v in pairs(t) do out[k] = v end
  return out
end

local function seqDiff(a, b)
  return (a - b) % U32
end

local function seqNewer(a, b)
  if b == nil then return true end
  local d = seqDiff(a, b)
  return d > 0 and d < 2147483648
end

local function randInt(opts, lo, hi)
  local rng = opts and opts.rng
  if type(rng) == "function" then
    local ok, v = pcall(rng, lo, hi)
    if ok and type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge then
      v = floor(v)
      if v < lo then v = lo elseif v > hi then v = hi end
      return v
    end
  end
  return lo
end
local function randNonce(opts)
  local v = randInt(opts, 1, 2147483647)
  if v == 0 then v = 1 end
  return v
end
local function randHex16(opts)
  local chars = { "0","1","2","3","4","5","6","7","8","9","a","b","c","d","e","f" }
  local out = {}
  for i = 1, 16 do out[i] = chars[randInt(opts, 0, 15) + 1] end
  return table.concat(out)
end

-- UTF-8-safe truncation to a byte budget.
local function truncateUtf8(s, maxBytes)
  if #s <= maxBytes then return s end
  local i = 1
  local good = 0
  local n = #s
  while i <= n do
    local b = s:byte(i)
    local len = 1
    if b >= 0xC2 and b <= 0xDF then len = 2
    elseif b >= 0xE0 and b <= 0xEF then len = 3
    elseif b >= 0xF0 and b <= 0xF4 then len = 4
    elseif b >= 0x80 and b <= 0xBF then len = 1
    end
    if i + len - 1 > maxBytes then break end
    i = i + len
    good = i - 1
  end
  if good == 0 then good = min(#s, maxBytes) end
  return s:sub(1, good)
end

local function cleanName(raw)
  if type(raw) ~= "string" then raw = "" end
  local s = raw:gsub("%c", "")
  s = s:match("^%s*(.-)%s*$") or s
  s = truncateUtf8(s, 24)
  if #s == 0 then s = "Player" end
  return s
end

Net.interpolate = function(a, b, alpha)
  alpha = tonumber(alpha) or 0
  if alpha < 0 then alpha = 0 elseif alpha > 1 then alpha = 1 end
  if a == nil and b == nil then return nil end
  if a == nil then return shallowCopy(b) end
  if b == nil then return shallowCopy(a) end
  local out = shallowCopy(b)
  if a.room ~= b.room then return out end
  local ax, ay = tonumber(a.x) or 0, tonumber(a.y) or 0
  local bx, by = tonumber(b.x) or 0, tonumber(b.y) or 0
  local dx, dy = bx - ax, by - ay
  if dx * dx + dy * dy > 600 * 600 then return out end
  out.x = ax + dx * alpha
  out.y = ay + dy * alpha
  local af = tonumber(a.facing) or 0
  local bf = tonumber(b.facing) or 0
  out.facing = af + Net.shortestAngle(af, bf) * alpha
  return out
end

Net.shortestAngle = function(a, b)
  a = tonumber(a) or 0
  b = tonumber(b) or 0
  local d = (b - a) % TWO_PI
  if d > math.pi then d = d - TWO_PI end
  return d
end

-- ---------------------------------------------------------------------------
-- default transport (dynamically wraps global HC.*)
-- ---------------------------------------------------------------------------
Net.defaultTransport = {
  openHost = function(port)
    if type(HC) ~= "table" or type(HC.NetHost) ~= "function" then return false, "NO_HC" end
    return HC.NetHost(port)
  end,
  openClient = function(ip, port)
    if type(HC) ~= "table" or type(HC.NetJoin) ~= "function" then return false, "NO_HC" end
    return HC.NetJoin(ip, port)
  end,
  close = function()
    if type(HC) == "table" and type(HC.NetClose) == "function" then return HC.NetClose() end
  end,
  send = function(data, ip, port)
    if type(HC) ~= "table" or type(HC.NetSend) ~= "function" then return false end
    return HC.NetSend(data, ip, port)
  end,
  poll = function()
    if type(HC) ~= "table" or type(HC.NetPoll) ~= "function" then return nil end
    return HC.NetPoll()
  end,
  now = function()
    if type(HC) == "table" and type(HC.NetTime) == "function" then return HC.NetTime() end
    return 0
  end,
  localPort = function()
    if type(HC) == "table" and type(HC.NetPort) == "function" then return HC.NetPort() end
    return 0
  end,
  localIps = function()
    if type(HC) == "table" and type(HC.NetIPs) == "function" then return HC.NetIPs() end
    return {}
  end,
}

-- ---------------------------------------------------------------------------
-- reliable stream helpers
-- ---------------------------------------------------------------------------
local function newStat(opts)
  return {
    sent = 0, recv = 0, dropped = 0, retransmits = 0,
    rxDrop = {}, cbErrors = 0, rto = opts and opts.rtoInitMs or 300,
    resumeGaps = 0, droppedDatagrams = 0, helloDuplicates = 0,
    helloCoalescedReplies = 0, peerConfirmedEvents = 0, welcomeResends = 0,
    unconfirmedSuperseded = 0, replaceSuppressed = 0, inboxDropped = 0,
    rateLimitRepliesSuppressed = 0,
  }
end

local function newTx(opts)
  return {
    sendSeq = 0, queue = {}, count = 0,
    srtt = nil, rttvar = nil, rto = opts and opts.rtoInitMs or 300,
    nextFragId = 0,
  }
end

local function newRx()
  return { ack = 0, buffer = {}, ackDirty = false, ackDueAt = nil }
end

local function newLink(opts, ip, port)
  return {
    ip = ip, port = port, session = 0,
    tx = newTx(opts), rx = newRx(), assembler = P.newAssembler(),
    connected = false, lastHeard = 0, lastPingSentAt = 0,
    rtt = nil, pid = nil, clientId = nil, nonce = nil, name = nil,
    welcomeBytes = nil, confirmed = false, bornAt = 0,
    -- O34: absolute wall-clock deadline for the ONE bounded liveness grace
    -- granted to a confirmed peer after a host pause-drain. nil = none.
    resumeGraceUntil = nil,
  }
end

-- O34: a confirmed peer that survived a host pause-drain with dropped
-- backlog keeps a bounded grace (resumeGraceUntil) while waiting for a fresh
-- real packet; lastHeard is never forged. Unconfirmed links never get it.
local function hostLinkStale(self, link, now)
  if not link.connected then return false end
  if now - link.lastHeard < self.opts.timeoutMs then return false end
  local g = link.resumeGraceUntil
  if type(g) == "number" and now < g then return false end
  return true
end

local function computeAckBits(rx)
  local bits = 0
  local base = rx.ack
  for k = 0, 31 do
    local seq = (base + 1 + k) % U32
    if rx.buffer[seq] ~= nil then
      bits = bits + 2 ^ k
    end
  end
  return bits
end

local function updateTxRtt(tx, sample, opts)
  if sample < 0 then sample = 0 end
  if tx.srtt == nil then
    tx.srtt = sample
    tx.rttvar = sample / 2
  else
    tx.rttvar = 0.75 * tx.rttvar + 0.25 * math.abs(tx.srtt - sample)
    tx.srtt = 0.875 * tx.srtt + 0.125 * sample
  end
  local rto = tx.srtt + max(50, 4 * tx.rttvar)
  if rto < opts.rtoMinMs then rto = opts.rtoMinMs end
  if rto > opts.rtoMaxMs then rto = opts.rtoMaxMs end
  tx.rto = rto
end

-- ---------------------------------------------------------------------------
-- module methods
-- ---------------------------------------------------------------------------
Net.__index = Net

local netSerialCounter = 0

-- Per-process salt: prevents fresh processes (where netSerialCounter restarts)
-- from producing the same first hostSessionId. Uses independent entropy
-- sources that are all available in plain Lua 5.2 sandboxes.
local function computeProcessSalt()
  local salt = 0
  local okAddr, rendered = pcall(tostring, {})
  if okAddr and type(rendered) == "string" then
    local hex = rendered:match("0x(%x+)")
    if hex then
      local addr = tonumber(hex, 16)
      if type(addr) == "number" and addr > 0 then
        salt = (salt + (addr % 2147483647)) % 2147483647
      end
    end
  end
  local okTime, wall = pcall(function() return os.time() end)
  if okTime and type(wall) == "number" then
    salt = (salt + (wall % 2147483647) * 7919) % 2147483647
  end
  local okClock, cpu = pcall(function() return os.clock() end)
  if okClock and type(cpu) == "number" then
    local us = math.floor(cpu * 1000000) % 2147483647
    salt = (salt + us * 104729) % 2147483647
  end
  -- Keep reload-to-reload entropy for fresh chunk instances without touching
  -- the global math.random stream (game logic relies on its sequence).
  local okReg, reg = pcall(function() return debug.getregistry() end)
  if okReg and type(reg) == "table" then
    local n = tonumber(reg.__HadesConnectNetLoadSeq) or 0
    n = n + 1
    reg.__HadesConnectNetLoadSeq = n
    salt = (salt + (n % 1000003) * 1299709) % 2147483647
  end
  return salt
end
local PROCESS_SALT = computeProcessSalt()

-- O34: fresh Lua states in the game sandbox (no os, fresh registry, no 0x
-- pointer strings) all start with PROCESS_SALT = 1299709 and would reuse the
-- same first hostSessionId. Mix the existing monotonic ms clock ONLY when a
-- new host room is created; non-finite values are ignored so the id stays a
-- valid positive integer and the global RNG stream is untouched.
local function hostTimeMix(now)
  if type(now) ~= "number" or now ~= now
      or now == math.huge or now == -math.huge then
    return 0
  end
  local ms = floor(now)
  if ms ~= ms or ms == math.huge or ms == -math.huge then return 0 end
  return ((ms % 2147483647) * 104729) % 2147483647
end

function Net.new(transport, opts)
  if transport == nil then transport = Net.defaultTransport end
  local o = {}
  for k, v in pairs(Net.DEFAULT_OPTS) do o[k] = v end
  if type(opts) == "table" then
    for k, v in pairs(opts) do o[k] = v end
  end
  if type(o.clientId) ~= "string" or #o.clientId == 0 then
    o.clientId = randHex16(o)
  end
  if type(o.name) ~= "string" then o.name = "Player" end
  -- Four-player hard ceiling: clamp any caller/config override to 1..4 so a
  -- roster, welcome or state message can never widen the lobby past 4 seats.
  local mp = tonumber(o.maxPlayers)
  if mp == nil or mp ~= mp or mp == math.huge or mp == -math.huge then mp = 4 end
  mp = math.floor(mp)
  if mp < 1 then mp = 1 end
  if mp > 4 then mp = 4 end
  o.maxPlayers = mp
  netSerialCounter = netSerialCounter + 1
  local self = setmetatable({
    transport = transport,
    _netSerial = netSerialCounter,
    _hostSessionSeq = 0,
    hostSessionId = 0,
    opts = o,
    protoVersion = o.protoVersion,
    clientId = o.clientId,
    listeners = {},
    connState = "idle",
    role = nil,
    cidCounter = 0,
    closedEmitted = false,
    stat = newStat(o),
    lastNow = 0,
    lastPeerId = nil,
    rttLast = nil,
    snapSeq = 0,
    nextEventId = 0,
    selfId = nil,
    session = 0,
    nonce = 0,
    prevPlayerId = nil,
    remoteIp = nil,
    remotePort = nil,
    clientLink = nil,
    helloStartAt = 0,
    helloNextAt = 0,
    reconnectStartAt = 0,
    reconnectInterval = 500,
    hostBySession = {},
    hostByClientId = {},
    reservedByClientId = {},
    reservedByPid = {},
    playersMap = {},
    lastSnapSeq = {},
    remoteHist = {},
    lastEventId = 0,
    submitSeen = {},
    submitOrder = {},
    helloRate = {},
    helloDedup = {},
    inbox = {},
    _logThrottle = {},
    _lastNetNow = nil,
    _updateSerial = 0,
    _pauseDraining = false,
    _resumeInfo = nil,
    _resumeDropped = 0,
    _drainCarry = nil,
    roster = nil,
    hostConfig = nil,
  }, Net)
  return self
end

function Net:_now()
  if self.transport and type(self.transport.now) == "function" then
    local ok, v = pcall(self.transport.now)
    if ok and type(v) == "number" then return v end
  end
  return self.lastNow or 0
end

function Net:_send(data, ip, port)
  if type(data) ~= "string" or type(ip) ~= "string" or ip == "" then return false end
  if type(port) ~= "number" then return false end
  if not self.transport or type(self.transport.send) ~= "function" then return false end
  local ok, res = pcall(self.transport.send, data, ip, port)
  if ok and res ~= false and res ~= nil then
    self.stat.sent = self.stat.sent + 1
    return true
  end
  return false
end

function Net:_rxDrop(code)
  code = tostring(code or "DROP")
  self.stat.rxDrop[code] = (self.stat.rxDrop[code] or 0) + 1
end

function Net:on(name, fn)
  if type(name) ~= "string" or type(fn) ~= "function" then return end
  local list = self.listeners[name]
  if not list then list = {}; self.listeners[name] = list end
  list[#list + 1] = fn
end

function Net:_emit(name, ...)
  local list = self.listeners[name]
  if list then
    local snapshot = {}
    for i = 1, #list do snapshot[i] = list[i] end
    for i = 1, #snapshot do
      local ok = pcall(snapshot[i], ...)
      if not ok then self.stat.cbErrors = self.stat.cbErrors + 1 end
    end
  end
  if name == "event" and type(self.opts.onEvent) == "function" then
    local ok = pcall(self.opts.onEvent, ...)
    if not ok then self.stat.cbErrors = self.stat.cbErrors + 1 end
  elseif name == "log" and type(self.opts.onLog) == "function" then
    local ok = pcall(self.opts.onLog, ...)
    if not ok then self.stat.cbErrors = self.stat.cbErrors + 1 end
  end
end

function Net:_log(text)
  if type(text) ~= "string" then text = tostring(text) end
  self:_emit("log", text)
end

-- Rate-limit noisy diagnostics (per key, e.g. one clientId). The next emitted
-- line carries the number of lines suppressed since the previous one.
function Net:_throttledLog(key, intervalMs, text, now)
  if type(key) ~= "string" then key = tostring(key) end
  self._logThrottle = self._logThrottle or {}
  local t = tonumber(now) or self.lastNow or 0
  local rec = self._logThrottle[key]
  if rec ~= nil and (t - rec.at) < (tonumber(intervalMs) or 1000) then
    rec.suppressed = (rec.suppressed or 0) + 1
    return false
  end
  local extra = ""
  if rec ~= nil and (rec.suppressed or 0) > 0 then
    extra = " (+" .. tostring(rec.suppressed) .. " suppressed)"
  end
  self._logThrottle[key] = { at = t, suppressed = 0 }
  self:_log(tostring(text) .. extra)
  return true
end

function Net:_helloDedupPrune(now)
  local ms = tonumber(self.opts.helloDedupMs) or 1000
  local cap = tonumber(self.opts.maxHelloDedup) or 256
  local alive = 0
  for key, rec in pairs(self.helloDedup) do
    if type(rec) ~= "table" or type(rec.at) ~= "number" or now < rec.at or (now - rec.at) >= ms then
      self.helloDedup[key] = nil
    else
      alive = alive + 1
    end
  end
  while alive >= cap do
    local oldestKey, oldestAt = nil, nil
    for key, rec in pairs(self.helloDedup) do
      if oldestAt == nil or rec.at < oldestAt then oldestKey, oldestAt = key, rec.at end
    end
    if oldestKey == nil then break end
    self.helloDedup[oldestKey] = nil
    alive = alive - 1
  end
end

function Net:_inboxPush(dg)
  local maxN = tonumber(self.opts.maxInbox) or 512
  if #self.inbox >= maxN then
    local victim = nil
    for i = 1, #self.inbox do
      local d = self.inbox[i]
      local data = type(d) == "table" and d.data or nil
      local typ = type(data) == "string" and data:byte(4) or nil
      if typ == T.STATE or typ == T.PING or typ == T.HELLO then victim = i; break end
    end
    if victim ~= nil then
      table.remove(self.inbox, victim)
    else
      self.stat.inboxDropped = self.stat.inboxDropped + 1
      return false
    end
    self.stat.inboxDropped = self.stat.inboxDropped + 1
  end
  self.inbox[#self.inbox + 1] = dg
  return true
end

function Net:_countPeers()
  local n = 0
  if self.role == "host" then
    for _, link in pairs(self.hostBySession) do
      if link.connected then n = n + 1 end
    end
  elseif self.role == "client" and self.connState == "connected" and self.clientLink then
    n = 1
  end
  return n
end

function Net:_drainPauseStale(now)
  if not self._pauseDraining then return true end
  local budget = tonumber(self.opts.maxDrainOnResume) or 2048
  if budget < 1 then budget = 1 end
  local consumed = 0
  local info = self._resumeInfo or { dropped = 0 }
  local function dropOne()
    self.stat.droppedDatagrams = self.stat.droppedDatagrams + 1
    info.dropped = info.dropped + 1
    consumed = consumed + 1
  end
  local carry = self._drainCarry
  if carry then
    while carry.idx <= #carry.batch and consumed < budget do
      dropOne()
      carry.idx = carry.idx + 1
    end
    if carry.idx > #carry.batch then self._drainCarry = nil end
  end
  while consumed < budget do
    local ok, batch = pcall(self.transport.poll)
    if not ok or type(batch) ~= "table" or #batch == 0 then
      self:_finishPauseResume(now)
      return true
    end
    local room = budget - consumed
    if #batch <= room then
      for _ = 1, #batch do dropOne() end
    else
      for _ = 1, room do dropOne() end
      self._drainCarry = { batch = batch, idx = room + 1 }
    end
  end
  return false
end

function Net:_finishPauseResume(now)
  if not self._pauseDraining then return end
  local info = self._resumeInfo or { gapMs = 0, dropped = 0 }
  self._pauseDraining = false
  self._resumeInfo = nil
  self._drainCarry = nil
  local st = self.connState
  if st == "idle" or st == "closed" then return end
  if self.role == "host" and st == "hosting" then
    local snap = {}
    for _, link in pairs(self.hostBySession) do snap[#snap + 1] = link end
    for i = 1, #snap do
      local link = snap[i]
      -- O34: stall time is excluded from the liveness clock only up to one
      -- timeout window after resume, only for a confirmed peer with real
      -- backlog drained this resume, and only once per real liveness epoch.
      if link.connected and link.confirmed == true and link.resumeGraceUntil == nil
          and (tonumber(info.dropped) or 0) > 0 then
        local gap = tonumber(info.gapMs) or 0
        if gap < 0 then gap = 0 end
        local deadline = link.lastHeard + self.opts.timeoutMs + gap
        local cap = now + self.opts.timeoutMs
        if deadline > cap then deadline = cap end
        if deadline > now then link.resumeGraceUntil = deadline end
      end
      if hostLinkStale(self, link, now) then
        self:_hostPeerTimeout(link, now)
      end
    end
  elseif self.role == "client" then
    if st == "connected" then
      if not self.clientLink or now - self.clientLink.lastHeard >= self.opts.timeoutMs then
        self:_beginReconnect(now)
      end
    elseif st == "connecting" then
      self.helloStartAt = now
      self.helloNextAt = now
    elseif st == "reconnecting" then
      self.reconnectStartAt = now
      self.helloNextAt = now
    end
  end
  local st2 = self.connState
  if st2 ~= "idle" and st2 ~= "closed" then
    self:_log("pause gap gapMs=" .. tostring(info.gapMs or 0)
      .. " dropped=" .. tostring(info.dropped or 0)
      .. " role=" .. tostring(self.role or "nil")
      .. " state=" .. tostring(st2)
      .. " peers=" .. tostring(self:_countPeers()))
  end
end

function Net:_handlePauseGap(now, gapMs)
  if self.connState == "idle" or self.connState == "closed" then return false end
  self.stat.resumeGaps = self.stat.resumeGaps + 1
  self._pauseDraining = true
  self._resumeInfo = { gapMs = tonumber(gapMs) or 0, dropped = 0 }
  self._drainCarry = nil
  local n = #self.inbox
  if n > 0 then
    self.inbox = {}
    self.stat.inboxDropped = self.stat.inboxDropped + n
    self.stat.droppedDatagrams = self.stat.droppedDatagrams + n
    self._resumeInfo.dropped = self._resumeInfo.dropped + n
  end
  self.helloRate = {}
  self.helloDedup = {}
  self:_drainPauseStale(now)
  return not self._pauseDraining
end

function Net:_bindAck(link, msg)
  msg.ack = link.rx.ack
  msg.ackBits = computeAckBits(link.rx)
  link.rx.ackDirty = false
  link.rx.ackDueAt = nil
  return msg
end

function Net:_sendHello(now)
  local body = {
    proto = self.protoVersion,
    name = cleanName(self.opts.name),
    clientId = self.clientId,
    nonce = self.nonce,
    prevPlayerId = self.prevPlayerId or 0,
    modVersion = "1.0.0",
  }
  local wire = P.encode({
    type = T.HELLO, version = self.protoVersion,
    session = 0, seq = 0, ack = 0, ackBits = 0, flags = 0, body = body,
  })
  if wire then self:_send(wire, self.remoteIp, self.remotePort) end
end

function Net:_sendPing(link, now)
  local msg = { type = T.PING, session = link.session, seq = 0, flags = 0, t0 = now % U32, t1 = 0 }
  self:_bindAck(link, msg)
  local ok, wire = pcall(P.encode, msg)
  if ok and wire then self:_send(wire, link.ip, link.port) end
  link.lastPingSentAt = now
end

function Net:_sendPong(link, seq, t0, now)
  local msg = { type = T.PONG, session = link.session, seq = seq or 0, flags = 0, t0 = t0 or 0, t1 = now % U32 }
  self:_bindAck(link, msg)
  local ok, wire = pcall(P.encode, msg)
  if ok and wire then self:_send(wire, link.ip, link.port) end
end

function Net:_sendEventAck(link, now)
  local msg = { type = T.EVENT_ACK, session = link.session, seq = 0, flags = 0,
    ack = link.rx.ack, ackBits = computeAckBits(link.rx) }
  local ok, wire = pcall(P.encode, msg)
  if ok and wire then
    if self:_send(wire, link.ip, link.port) then
      link.rx.ackDirty = false
      link.rx.ackDueAt = nil
    else
      link.rx.ackDueAt = now + self.opts.ackDelayMs
    end
  else
    link.rx.ackDirty = false
    link.rx.ackDueAt = nil
  end
end

function Net:_sendBye(session, ip, port, reason)
  local wire = P.encode({ type = T.BYE, session = session or 0, seq = 0, flags = 0,
    body = { reason = reason } })
  if wire then
    self:_send(wire, ip, port)
    self:_send(wire, ip, port)
  end
end

function Net:_sendReject(ip, port, code, reason, nonce)
  local wire = P.encode({ type = T.JOIN_REJECT, version = self.protoVersion,
    session = 0, seq = 0, flags = 0,
    body = { code = code, reason = reason, nonce = tonumber(nonce) or 0 } })
  if wire then self:_send(wire, ip, port) end
end

-- ---------------------------------------------------------------------------
-- reliable send/receive
-- ---------------------------------------------------------------------------
function Net:_releaseAcked(link, ack, ackBits, now)
  local tx = link.tx
  if #tx.queue == 0 then return end
  ack = tonumber(ack) or 0
  ackBits = tonumber(ackBits) or 0
  local kept = {}
  local released = false
  for i = 1, #tx.queue do
    local e = tx.queue[i]
    local rel = false
    if e.seq <= ack then
      rel = true
    else
      local d = (e.seq - ack) % U32
      if d >= 1 and d <= 32 then
        local bit = floor(ackBits / (2 ^ (d - 1))) % 2
        if bit == 1 then rel = true end
      end
    end
    if rel then
      released = true
      if e.retries == 0 then
        updateTxRtt(tx, now - e.firstSentAt, self.opts)
      end
    else
      kept[#kept + 1] = e
    end
  end
  if released then
    tx.queue = kept
    tx.count = #kept
  end
end

function Net:_retransmit(link, now)
  local tx = link.tx
  if #tx.queue == 0 then return end
  local opts = self.opts
  for i = 1, #tx.queue do
    local e = tx.queue[i]
    local backoff = min(3, e.retries)
    local wait = min(opts.rtoMaxMs, tx.rto * (2 ^ backoff))
    if now - e.lastSentAt >= wait then
      self:_send(e.packet, link.ip, link.port)
      e.retries = e.retries + 1
      e.lastSentAt = now
      self.stat.retransmits = self.stat.retransmits + 1
    end
  end
end

function Net:_markAckDirty(rx, now)
  rx.ackDirty = true
  if rx.ackDueAt == nil then
    rx.ackDueAt = now + self.opts.ackDelayMs
  end
end

function Net:_enqueueEvent(link, env, now)
  local tx = link.tx
  local okE, json = pcall(Codec.encode, env)
  if not okE or type(json) ~= "string" then return nil, "BAD_PAYLOAD" end
  if #json > P.MAX_EVENT_JSON then return nil, "EVENT_TOO_LARGE" end
  local total = floor((#json + P.MAX_EVENT_CHUNK - 1) / P.MAX_EVENT_CHUNK)
  if total < 1 then total = 1 end
  if total > P.MAX_FRAGMENTS then return nil, "EVENT_TOO_LARGE" end
  if tx.count + total > self.opts.maxUnacked then return nil, "QUEUE_FULL" end
  local baseSeq = tx.sendSeq
  local msg = {
    type = T.EVENT, session = link.session,
    seq = (baseSeq + 1) % U32, seqStart = (baseSeq + 1) % U32,
    flags = P.FLAG_ACK_REQ,
    ack = link.rx.ack, ackBits = computeAckBits(link.rx),
    body = env,
  }
  if total > 1 then
    tx.nextFragId = (tx.nextFragId or 0) + 1
    if tx.nextFragId >= U32 then tx.nextFragId = 1 end
    msg.fragId = tx.nextFragId
  end
  local okF, frags, ferr = pcall(P.encodeFragments, msg)
  if not okF or type(frags) ~= "table" or #frags ~= total then
    return nil, "ENCODE_FAIL"
  end
  link.rx.ackDirty = false
  link.rx.ackDueAt = nil
  for i = 1, #frags do
    local wire = frags[i]
    local seq = (baseSeq + i) % U32
    tx.queue[#tx.queue + 1] = {
      seq = seq, packet = wire, size = #wire,
      firstSentAt = now, lastSentAt = now, retries = 0,
    }
    tx.count = tx.count + 1
    self:_send(wire, link.ip, link.port)
  end
  tx.sendSeq = (baseSeq + #frags) % U32
  return true
end

function Net:_pushRemoteState(pid, snap)
  local list = self.remoteHist[pid]
  if not list then list = {}; self.remoteHist[pid] = list end
  list[#list + 1] = snap
  while #list > 3 do table.remove(list, 1) end
end

function Net:_deliverEnvelopeHost(link, env)
  if type(env) ~= "table" then self:_rxDrop("BAD_EVENT"); return end
  local k = env.k
  if type(k) ~= "string" or #k < 1 or #k > 24 or not k:match("^[a-z_]+$") then
    self:_rxDrop("BAD_EVENT")
    return
  end
  local id, cid = env.id, env.cid
  if type(id) ~= "number" or id ~= 0 then self:_rxDrop("BAD_EVENT"); return end
  if type(cid) ~= "number" or cid <= 0 or cid ~= floor(cid) then self:_rxDrop("BAD_EVENT"); return end
  if env.src ~= nil and env.src ~= link.pid then self:_rxDrop("BAD_EVENT"); return end
  local d = env.d
  if d == nil then d = {} end
  if type(d) ~= "table" or d == Codec.null then self:_rxDrop("BAD_EVENT"); return end
  local key = tostring(link.clientId) .. ":" .. tostring(cid)
  if self.submitSeen[key] then return end
  self.submitSeen[key] = true
  self.submitOrder[#self.submitOrder + 1] = key
  local cap = self.opts.eventDedupeWindow
  if type(cap) ~= "number" or cap < 1 then cap = 1 end
  while #self.submitOrder > cap do
    local old = table.remove(self.submitOrder, 1)
    self.submitSeen[old] = nil
  end
  self:_emit("event", 0, k, d, link.pid, cid)
end

function Net:_deliverEnvelopeClient(env)
  if type(env) ~= "table" then self:_rxDrop("BAD_EVENT"); return end
  local k = env.k
  if type(k) ~= "string" or #k < 1 or #k > 24 or not k:match("^[a-z_]+$") then
    self:_rxDrop("BAD_EVENT")
    return
  end
  local id = env.id
  if type(id) ~= "number" or id <= 0 or id ~= floor(id) then self:_rxDrop("BAD_EVENT"); return end
  if id <= self.lastEventId then return end
  local d = env.d
  if d == nil then d = {} end
  if type(d) ~= "table" or d == Codec.null then self:_rxDrop("BAD_EVENT"); return end
  local from = env.src
  if from == nil then
    from = 1
  elseif type(from) ~= "number" or from ~= floor(from) or from < 1 or from > self.opts.maxPlayers then
    self:_rxDrop("BAD_EVENT")
    return
  end
  self.lastEventId = id
  local cid = env.cid
  if type(cid) ~= "number" then cid = 0 end
  if k == "roster" and type(d.players) == "table" then
    -- A roster snapshot is authoritative: rebuild the map from it so that
    -- players who left (or slots reused by a reconnect) cannot linger and
    -- inflate the player count.
    local old = self.playersMap or {}
    local pm = {}
    for i = 1, #d.players do
      local pl = d.players[i]
      if type(pl) == "table" then
        local pidv = pl.id or pl.playerId
        if type(pidv) ~= "number" or pidv ~= floor(pidv) or pidv < 1 or pidv > self.opts.maxPlayers then
          pidv = nil
        end
        if pidv then
          local prev = old[pidv] or {}
          pm[pidv] = {
            playerId = pidv, name = pl.name or prev.name or "Player",
            connected = pl.connected ~= false,
            -- N3: the client treats a roster entry's confirmation literally.
            -- Missing field stays legacy-compatible (true), but a listed
            -- confirmed=false entry (including the guest itself) is not counted.
            confirmed = pl.confirmed ~= false,
            self = pidv == self.selfId, host = pidv == 1, ping = prev.ping,
          }
        end
      end
    end
    if self.selfId ~= nil and pm[self.selfId] == nil then
      local mine = old[self.selfId] or {
        playerId = self.selfId, name = cleanName(self.opts.name),
        connected = true, confirmed = false, self = true, host = self.selfId == 1, ping = nil,
      }
      mine.self = true
      if self.selfId == 1 then mine.confirmed = true else mine.confirmed = false end
      pm[self.selfId] = mine
    end
    self.playersMap = pm
    if self.role == "client" and self.clientLink and self.selfId ~= nil then
      local mine = pm[self.selfId]
      self.clientLink.confirmed = mine ~= nil and mine.confirmed == true
    end
  end
  self:_emit("event", id, k, d, from, cid)
end

function Net:_deliverReliable(link, pkt, now)
  local ok, res, err = pcall(link.assembler.feed, link.assembler, pkt)
  if not ok then self:_rxDrop("ASSEMBLER"); return end
  if res == nil then
    if err then self:_rxDrop(err) end
    return
  end
  local env = res.body
  if self.role == "host" then
    self:_deliverEnvelopeHost(link, env)
  else
    self:_deliverEnvelopeClient(env)
  end
end

function Net:_onReliable(link, pkt, now)
  local rx = link.rx
  local seq = pkt.seq
  if type(seq) ~= "number" or seq == 0 then self:_rxDrop("BAD_SEQ"); return end
  local d = (seq - rx.ack) % U32
  if d == 0 or d > 2147483648 then
    self:_markAckDirty(rx, now)
    return
  end
  if d > self.opts.maxRecvWindow then
    self:_rxDrop("OUT_OF_WINDOW")
    return
  end
  if rx.buffer[seq] ~= nil then
    self:_markAckDirty(rx, now)
    return
  end
  rx.buffer[seq] = pkt
  self:_markAckDirty(rx, now)
  while true do
    local nextSeq = (rx.ack + 1) % U32
    local np = rx.buffer[nextSeq]
    if not np then break end
    rx.buffer[nextSeq] = nil
    rx.ack = nextSeq
    self:_deliverReliable(link, np, now)
  end
end

-- ---------------------------------------------------------------------------
-- handshake
-- ---------------------------------------------------------------------------
function Net:_resetLinkStreams(link)
  link.tx = newTx(self.opts)
  link.rx = newRx()
  link.assembler = P.newAssembler()
end

function Net:_buildWelcome(link, rejoin)
  local welcomeBody = {
    session = link.session,
    nonce = link.nonce,
    playerId = link.pid,
    hostPlayerId = 1,
    hostName = cleanName(self.opts.name),
    roster = self:_buildRoster(),
    hostConfig = self:_buildHostConfig(),
    rejoin = rejoin == true,
  }
  local wire = P.encode({ type = T.WELCOME, session = link.session, seq = 0, flags = 0, body = welcomeBody })
  link.welcomeBytes = wire
  return wire
end

function Net:_handleHello(pkt, data, ip, port, now)
  local body = pkt.body
  if type(body) ~= "table" then
    self:_sendReject(ip, port, "BAD_HELLO", "malformed HELLO body", 0)
    return
  end
  local cid = body.clientId
  local nonce = body.nonce
  local nonceOk = type(nonce) == "number" and nonce == floor(nonce) and nonce >= 0 and nonce <= 4294967295
  local cidOk = type(cid) == "string" and #cid >= 4 and #cid <= 32 and cid:match("^[%w_-]+$") ~= nil
  if not cidOk or not nonceOk then
    self:_sendReject(ip, port, "BAD_HELLO", "missing or invalid clientId/nonce", nonceOk and nonce or 0)
    return
  end
  local proto = body.proto
  if proto ~= self.protoVersion or self.protoVersion ~= P.PROTO_VERSION then
    self:_sendReject(ip, port, "VERSION_MISMATCH",
      "host proto " .. tostring(self.protoVersion) .. ", client proto " .. tostring(proto), nonce)
    return
  end
  if body.name ~= nil and type(body.name) ~= "string" then
    self:_sendReject(ip, port, "BAD_HELLO", "invalid name", nonce)
    return
  end
  local name = cleanName(body.name)
  local cidShort = tostring(cid):sub(1, 8)
  local replyMin = tonumber(self.opts.helloReplyMinMs) or 200
  local dedupMs = tonumber(self.opts.helloDedupMs) or 1000
  -- Per-source-IP bucket: the same clientId/nonce from another source must not
  -- consume or share this source's dedup/rate-limit bookkeeping.
  local helloKey = tostring(ip) .. "|" .. cid .. ":" .. tostring(nonce)

  -- Dedup identical (source IP, clientId, nonce) handshakes BEFORE the rate
  -- limiter. A duplicate never mutates the live link or its dedup timestamp.
  self:_helloDedupPrune(now)
  local rec = self.helloDedup[helloKey]
  if rec ~= nil and type(rec) == "table" and now >= rec.at and (now - rec.at) < dedupMs then
    self.stat.helloDuplicates = self.stat.helloDuplicates + 1
    self.stat.helloCoalescedReplies = self.stat.helloCoalescedReplies + 1
    local cur = self.hostByClientId[cid]
    local canReply = cur ~= nil and cur.connected and cur.nonce == nonce
      and cur.ip == ip and cur.port == port
      and rec.lastReplyUpdate ~= self._updateSerial
      and (rec.lastReplyAt == nil or now - rec.lastReplyAt >= replyMin)
    if canReply and cur.welcomeBytes then
      self:_send(cur.welcomeBytes, ip, port)
      rec.lastReplyAt = now
      rec.lastReplyUpdate = self._updateSerial
      self.stat.welcomeResends = self.stat.welcomeResends + 1
    end
    return
  end
  rec = { at = now, ip = ip, cid = cid, nonce = nonce }
  self.helloDedup[helloKey] = rec

  -- per-source unique-HELLO rate limit (1 second window)
  local rl = self.helloRate[ip]
  local limit = self.opts.rateLimitPerSec or 20
  if not rl or now - rl.windowStart >= 1000 then
    rl = { windowStart = now, count = 0, rejectSent = false }
    self.helloRate[ip] = rl
  end
  rl.count = rl.count + 1
  if rl.count > limit then
    if not rl.rejectSent then
      rl.rejectSent = true
      self:_sendReject(ip, port, "RATE_LIMITED", "too many HELLO packets", nonce)
    else
      self.stat.rateLimitRepliesSuppressed = self.stat.rateLimitRepliesSuppressed + 1
    end
    return
  end

  local function allocSession()
    for _ = 1, 64 do
      local s = randInt(self.opts, 1, 2147483647)
      if s ~= 0 and self.hostBySession[s] == nil then return s end
    end
    local s = 1
    while self.hostBySession[s] ~= nil do s = (s % 2147483647) + 1 end
    return s
  end

  local rejoin = false
  local pid = nil
  local existing = self.hostByClientId[cid]
  if existing then
    if existing.nonce == nonce then
      -- Idempotent duplicate outside the dedup window: resend the current
      -- WELCOME only when it comes from the link's same source endpoint.
      -- Never mutate endpoint/lastHeard or reward a different source.
      if existing.ip == ip and existing.port == port then
        self.lastPeerId = existing.pid
        local wire = existing.welcomeBytes or self:_buildWelcome(existing, false)
        if wire then self:_send(wire, ip, port) end
        rec.lastReplyAt = now
        rec.lastReplyUpdate = self._updateSerial
      end
      return
    end
    if existing.confirmed ~= true then
      -- Unconfirmed link: a fresh nonce immediately supersedes it in place.
      local oldNonce = existing.nonce
      local oldSession = existing.session
      self.hostBySession[oldSession] = nil
      local newSession = allocSession()
      existing.session = newSession
      existing.nonce = nonce
      existing.ip = ip
      existing.port = port
      existing.name = name
      existing.lastHeard = now
      existing.bornAt = now
      existing.lastPingSentAt = now - self.opts.heartbeatMs
      existing.confirmed = false
      self.hostBySession[newSession] = existing
      self:_resetLinkStreams(existing)
      local pl = self.playersMap[existing.pid]
      if pl then
        pl.name = name
        pl.connected = true
        pl.confirmed = false
      end
      self.lastSnapSeq[existing.pid] = nil
      self.remoteHist[existing.pid] = nil
      self.lastPeerId = existing.pid
      local wire = self:_buildWelcome(existing, false)
      if wire then self:_send(wire, ip, port) end
      rec.lastReplyAt = now
      rec.lastReplyUpdate = self._updateSerial
      self.stat.unconfirmedSuperseded = self.stat.unconfirmedSuperseded + 1
      self:_log("hello superseded unconfirmed pid=" .. tostring(existing.pid)
        .. " cid=" .. cidShort .. " oldNonce=" .. tostring(oldNonce)
        .. " newNonce=" .. tostring(nonce))
      self:_broadcastRoster(now)
      return
    end
    -- Confirmed link: keep the replaceGuardMs flap guard. Inside the guard
    -- window nothing on the live link changes and no WELCOME is sent.
    local guard = tonumber(self.opts.replaceGuardMs) or 1500
    if guard > 0 and existing.bornAt ~= nil and (now - existing.bornAt) < guard then
      self.stat.replaceSuppressed = self.stat.replaceSuppressed + 1
      self:_throttledLog("replace:" .. cid, 1000,
        "hello replace suppressed confirmed pid=" .. tostring(existing.pid)
        .. " cid=" .. cidShort, now)
      return
    end
    -- Outside the guard: normal confirmed replacement, keep playerId.
    self:_log("hello replace pid=" .. tostring(existing.pid) .. " cid=" .. cidShort
      .. " oldNonce=" .. tostring(existing.nonce) .. " newNonce=" .. tostring(nonce)
      .. " from=" .. tostring(ip) .. ":" .. tostring(port)
      .. " ageMs=" .. tostring(existing.bornAt and (now - existing.bornAt) or -1))
    pid = existing.pid
    self.hostBySession[existing.session] = nil
    self.hostByClientId[cid] = nil
    self.playersMap[pid] = nil
    self:_emit("peer_left", pid, existing.name, "replaced")
    self.lastSnapSeq[pid] = nil
    self.remoteHist[pid] = nil
    rejoin = true
  else
    local slot = self.reservedByClientId[cid]
    if slot then
      if now < slot.reservedUntil then
        pid = slot.playerId
        self.reservedByClientId[cid] = nil
        self.reservedByPid[pid] = nil
        rejoin = true
      else
        self.reservedByClientId[cid] = nil
        self.reservedByPid[slot.playerId] = nil
      end
    end
  end

  if pid == nil then
    local used = {}
    for id, pl in pairs(self.playersMap) do
      if id ~= 1 and pl.connected then used[id] = true end
    end
    for id, slot in pairs(self.reservedByPid) do
      if now < slot.reservedUntil then used[id] = true end
    end
    local prev = body.prevPlayerId
    if type(prev) == "number" and prev == floor(prev) and prev >= 2 and prev <= self.opts.maxPlayers and not used[prev] then
      pid = prev
    else
      for id = 2, self.opts.maxPlayers do
        if not used[id] then pid = id; break end
      end
    end
    if pid == nil then
      self:_sendReject(ip, port, "LOBBY_FULL", "lobby is full", nonce)
      return
    end
  end

  local session = allocSession()
  local link = newLink(self.opts, ip, port)
  link.session = session
  link.pid = pid
  link.clientId = cid
  link.nonce = nonce
  link.name = name
  link.connected = true
  link.confirmed = false
  link.bornAt = now
  link.lastHeard = now
  link.lastPingSentAt = now - self.opts.heartbeatMs
  self.hostBySession[session] = link
  self.hostByClientId[cid] = link
  self.playersMap[pid] = {
    playerId = pid, name = name, connected = true, self = false, host = false,
    ping = nil, confirmed = false,
  }
  self.lastSnapSeq[pid] = nil
  self.remoteHist[pid] = nil
  self.lastPeerId = pid

  local wire = self:_buildWelcome(link, rejoin)
  if wire then self:_send(wire, ip, port) end
  rec.lastReplyAt = now
  rec.lastReplyUpdate = self._updateSerial
  self:_log("hello ok pid=" .. tostring(pid) .. " cid=" .. cidShort
    .. " nonce=" .. tostring(nonce) .. " from=" .. tostring(ip) .. ":" .. tostring(port)
    .. " rejoin=" .. tostring(rejoin == true))
  self:_emit("peer_joined", pid, name, rejoin == true)
  self:_broadcastRoster(now)
end

function Net:_tryRawHello(data, ip, port, now)
  if #data < 24 or #data > P.MAX_PACKET_BYTES then return end
  if data:sub(1, 2) ~= P.MAGIC then return end
  local version, typ, flags, reserved = data:byte(3, 6)
  if typ ~= T.HELLO then return end
  if flags ~= 0 and flags ~= 1 then return end
  if reserved ~= 0 then return end
  local bodyLen = P.unpackU16(data, 23)
  if not bodyLen or bodyLen > P.MAX_BODY_BYTES or #data ~= 24 + bodyLen then return end
  local raw = data:sub(25, 24 + bodyLen)
  local ok, body = pcall(Codec.decode, raw)
  local parsed = ok and type(body) == "table" and body ~= Codec.null
  if not parsed then
    self:_sendReject(ip, port, "BAD_HELLO", "malformed HELLO body", 0)
    return
  end
  local nonce = body.nonce
  local nonceOk = type(nonce) == "number" and nonce == floor(nonce) and nonce >= 0 and nonce <= 4294967295
  local cid = body.clientId
  local cidOk = type(cid) == "string" and #cid >= 4 and #cid <= 32 and cid:match("^[%w_-]+$") ~= nil
  if not cidOk or not nonceOk then
    self:_sendReject(ip, port, "BAD_HELLO", "missing or invalid clientId/nonce", nonceOk and nonce or 0)
    return
  end
  if version ~= self.protoVersion or body.proto ~= self.protoVersion then
    self:_sendReject(ip, port, "VERSION_MISMATCH",
      "host proto " .. tostring(self.protoVersion) .. ", client proto " .. tostring(body.proto), nonce)
  end
end

function Net:_clientOnWelcome(pkt, now)
  local body = pkt.body
  if type(body) ~= "table" then return end
  if body.nonce ~= self.nonce then
    self:_rxDrop("STALE_WELCOME")
    self:_throttledLog("welcome:mismatch", 1000,
      "welcome mismatch ignored nonce=" .. tostring(body.nonce)
      .. " expected=" .. tostring(self.nonce), now)
    return
  end
  if pkt.session == 0 or body.session ~= pkt.session then
    self:_rxDrop("BAD_WELCOME")
    self:_throttledLog("welcome:mismatch", 1000,
      "welcome mismatch ignored nonce=" .. tostring(body.nonce)
      .. " session=" .. tostring(pkt.session)
      .. " bodySession=" .. tostring(body.session), now)
    return
  end
  local pid = body.playerId
  if type(pid) ~= "number" or pid < 2 or pid ~= floor(pid) or pid > self.opts.maxPlayers then
    self:_rxDrop("BAD_WELCOME")
    return
  end
  local link = self.clientLink
  if not link then return end
  link.session = pkt.session
  link.connected = true
  link.lastHeard = now
  link.lastPingSentAt = now - self.opts.heartbeatMs
  link.rtt = nil
  self:_resetLinkStreams(link)
  self.session = pkt.session
  self.selfId = pid
  self.lastEventId = 0
  self.lastSnapSeq = {}
  self.remoteHist = {}
  self.rttLast = nil
  self.lastPeerId = 1
  self.connState = "connected"
  local roster = body.roster
  if type(roster) ~= "table" then roster = {} end
  local hostConfig = body.hostConfig
  if type(hostConfig) ~= "table" then hostConfig = {} end
  self.roster = roster
  self.hostConfig = hostConfig
  local pm = {}
  for i = 1, #roster do
    local entry = roster[i]
    if type(entry) == "table" then
      local id = entry.id or entry.playerId
      if type(id) == "number" and id == floor(id) and id >= 1 and id <= self.opts.maxPlayers then
        pm[id] = { playerId = id, name = entry.name or "Player", connected = true,
          confirmed = entry.confirmed ~= false,
          self = id == pid, host = id == 1, ping = nil }
      end
    end
  end
  pm[pid] = pm[pid] or { playerId = pid, name = cleanName(self.opts.name), connected = true,
    confirmed = false, self = true, host = false, ping = nil }
  pm[pid].self = true
  -- N3: do not force the guest's own confirmed flag on WELCOME. The host
  -- confirms the guest only when its roster later reports confirmed=true;
  -- a missing field on an existing entry keeps legacy compatibility (true).
  if not pm[1] then
    pm[1] = { playerId = 1, name = body.hostName or "Host", connected = true, confirmed = true,
      self = false, host = true, ping = nil }
  end
  if pm[1].confirmed == nil then pm[1].confirmed = true end
  link.confirmed = pm[pid].confirmed == true
  self.playersMap = pm
  self:_emit("connected", pid, roster, hostConfig, body.rejoin == true)
end

function Net:_clientOnReject(pkt, now)
  local body = pkt.body
  if type(body) ~= "table" then return end
  if body.nonce ~= self.nonce then self:_rxDrop("STALE_REJECT"); return end
  local code = body.code
  if type(code) ~= "string" or #code == 0 then code = "UNKNOWN" end
  local reason = type(body.reason) == "string" and body.reason or ""
  self:_log("join rejected: " .. code .. (reason ~= "" and (" (" .. reason .. ")") or ""))
  self:_closeInternal("rejected:" .. code)
end

-- ---------------------------------------------------------------------------
-- state snapshots
-- ---------------------------------------------------------------------------
function Net:_buildHostConfig()
  return {
    proto = P.PROTO_VERSION,
    maxPlayers = self.opts.maxPlayers,
    sendRateHz = self.opts.sendRateHz,
    heartbeatMs = self.opts.heartbeatMs,
    timeoutMs = self.opts.timeoutMs,
    interpDelayMs = self.opts.interpDelayMs,
    version = "1.0.0",
  }
end

function Net:_buildRoster()
  local ids = {}
  for id, pl in pairs(self.playersMap) do
    if type(pl) == "table" and pl.connected
      and type(id) == "number" and id == floor(id) and id >= 1 and id <= self.opts.maxPlayers then
      ids[#ids + 1] = id
    end
  end
  table.sort(ids)
  local out = {}
  for i = 1, #ids do
    local id = ids[i]
    local pl = self.playersMap[id]
    out[#out + 1] = {
      id = id, name = pl.name,
      confirmed = (id == 1) or pl.confirmed == true,
    }
  end
  return out
end

function Net:_hostOnState(link, pkt, now)
  local b = pkt.body
  if b.playerId ~= link.pid then
    self.stat.dropped = self.stat.dropped + 1
    self:_rxDrop("STATE_PID")
    return
  end
  local pid = link.pid
  local last = self.lastSnapSeq[pid]
  if last ~= nil and not seqNewer(pkt.seq, last) then
    self:_rxDrop("STALE_STATE")
    return
  end
  self.lastSnapSeq[pid] = pkt.seq
  local snap = shallowCopy(b)
  snap.seq = pkt.seq
  snap.recvMs = now
  self:_pushRemoteState(pid, snap)
  self:_emit("state", snap, pid)
  -- relay to every other connected client with its own session
  for _, other in pairs(self.hostBySession) do
    if other ~= link and other.connected then
      local msg = { type = T.STATE, session = other.session, seq = pkt.seq, flags = 0, body = b }
      self:_bindAck(other, msg)
      local ok, wire = pcall(P.encode, msg)
      if ok and wire then self:_send(wire, other.ip, other.port) end
    end
  end
end

function Net:_clientOnState(pkt, now)
  local b = pkt.body
  local pid = b.playerId
  if type(pid) ~= "number" or pid ~= floor(pid) or pid < 1 or pid > self.opts.maxPlayers then
    self:_rxDrop("STATE_PID")
    return
  end
  if pid == self.selfId then return end
  local last = self.lastSnapSeq[pid]
  if last ~= nil and not seqNewer(pkt.seq, last) then
    self:_rxDrop("STALE_STATE")
    return
  end
  self.lastSnapSeq[pid] = pkt.seq
  local snap = shallowCopy(b)
  snap.seq = pkt.seq
  snap.recvMs = now
  self:_pushRemoteState(pid, snap)
  self:_emit("state", snap, pid)
end

function Net:_sanitizeSnap(snap)
  local s = {}
  if type(snap) == "table" then
    for k, v in pairs(snap) do s[k] = v end
  end
  if type(s.animState) ~= "number" then s.animState = 255 end
  if type(s.room) == "string" then
    s.room = truncateUtf8(s.room, P.MAX_STATE_ROOM)
    s.room = s.room:gsub("%z", "")
    if #s.room > P.MAX_STATE_ROOM then s.room = truncateUtf8(s.room, P.MAX_STATE_ROOM) end
  elseif s.room ~= nil then
    s.room = truncateUtf8(tostring(s.room), P.MAX_STATE_ROOM)
  end
  return s
end

-- ---------------------------------------------------------------------------
-- host roster / events
-- ---------------------------------------------------------------------------
function Net:_hostSendEvent(kind, payload, now)
  if type(kind) ~= "string" or #kind < 1 or #kind > 24 or not kind:match("^[a-z_]+$") then
    return nil, "BAD_KIND"
  end
  if payload == nil then payload = {} end
  if type(payload) ~= "table" or payload == Codec.null then return nil, "BAD_PAYLOAD" end
  local id = self.nextEventId + 1
  local env = { id = id, k = kind, src = 1, cid = 0, d = payload }
  local okE, json = pcall(Codec.encode, env)
  if not okE or type(json) ~= "string" then return nil, "BAD_PAYLOAD" end
  if #json > P.MAX_EVENT_JSON then return nil, "EVENT_TOO_LARGE" end
  self.nextEventId = id
  local links = {}
  for _, link in pairs(self.hostBySession) do
    if link.connected then links[#links + 1] = link end
  end
  for i = 1, #links do
    local ok, err = self:_enqueueEvent(links[i], env, now)
    if not ok then
      self:_log("event " .. tostring(id) .. " skipped for player " .. tostring(links[i].pid) .. ": " .. tostring(err))
    end
  end
  return id
end

function Net:_broadcastRoster(now)
  local r = self:_buildRoster()
  local players = {}
  for i = 1, #r do
    players[i] = { id = r[i].id, name = r[i].name, connected = true, confirmed = r[i].confirmed == true }
  end
  self:_hostSendEvent("roster", { players = players }, now)
end

-- ---------------------------------------------------------------------------
-- packet dispatch
-- ---------------------------------------------------------------------------
function Net:_onPong(link, pkt, now)
  local t0 = pkt.body and pkt.body.t0
  if type(t0) ~= "number" or t0 ~= t0 then return end
  local raw = (now % U32) - t0
  if raw < -100 then raw = raw + U32 end
  if raw < 0 then raw = 0 end
  if raw ~= raw or raw == math.huge or raw > 60000 then return end
  link.rtt = raw
  self.rttLast = raw
  local id = link.pid
  if self.role == "client" then id = 1 end
  if id and self.playersMap[id] then self.playersMap[id].ping = raw end
end

function Net:_hostPacket(pkt, data, ip, port, now)
  if pkt.type == T.HELLO then
    self:_handleHello(pkt, data, ip, port, now)
    return
  end
  local link = self.hostBySession[pkt.session]
  if not link or not link.connected then
    self.stat.dropped = self.stat.dropped + 1
    self:_rxDrop("UNKNOWN_SESSION")
    return
  end
  if ip ~= link.ip then
    self.stat.dropped = self.stat.dropped + 1
    self:_rxDrop("BAD_SOURCE")
    return
  end
  if port ~= link.port and port > 0 then link.port = port end
  link.lastHeard = now
  link.resumeGraceUntil = nil
  self.lastPeerId = link.pid
  self:_releaseAcked(link, pkt.ack, pkt.ackBits, now)
  local t = pkt.type
  if t == T.PING or t == T.PONG or t == T.STATE or t == T.EVENT or t == T.EVENT_ACK then
    if link.confirmed ~= true then
      link.confirmed = true
      local pl = self.playersMap[link.pid]
      if pl then pl.confirmed = true end
      self.stat.peerConfirmedEvents = self.stat.peerConfirmedEvents + 1
      self:_log("peer confirmed pid=" .. tostring(link.pid)
        .. " cid=" .. tostring(link.clientId):sub(1, 8)
        .. " type=" .. tostring(t))
      self:_broadcastRoster(now)
    end
  end
  if t == T.PING then
    self:_sendPong(link, pkt.seq, pkt.body.t0, now)
  elseif t == T.PONG then
    self:_onPong(link, pkt, now)
  elseif t == T.STATE then
    self:_hostOnState(link, pkt, now)
  elseif t == T.EVENT then
    self:_onReliable(link, pkt, now)
  elseif t == T.EVENT_ACK then
    -- header ack already applied
  elseif t == T.BYE then
    self:_hostOnBye(link, now)
  else
    self.stat.dropped = self.stat.dropped + 1
    self:_rxDrop("UNEXPECTED_TYPE")
  end
end

function Net:_clientPacket(pkt, data, ip, port, now)
  local st = self.connState
  if st == "connecting" or st == "reconnecting" then
    if pkt.type == T.WELCOME then
      self:_clientOnWelcome(pkt, now)
      local cl = self.clientLink
      -- NetJoin keeps its DNS name. NetPoll reports the numeric sender.
      if self.connState == "connected" and cl and cl.connected and cl.session == pkt.session
          and pkt.body.nonce == self.nonce and port == cl.port and ip ~= "" then
        cl.debugIp = ip
      end
    elseif pkt.type == T.JOIN_REJECT then self:_clientOnReject(pkt, now)
    else
      self.stat.dropped = self.stat.dropped + 1
      self:_rxDrop("NOT_HANDSHAKEN")
    end
    return
  end
  if st ~= "connected" then return end
  if pkt.type == T.WELCOME then
    if pkt.session == self.session and pkt.body and pkt.body.nonce == self.nonce then return end
    self.stat.dropped = self.stat.dropped + 1
    self:_rxDrop("BAD_SESSION")
    self:_throttledLog("welcome:mismatch", 1000,
      "welcome mismatch ignored nonce=" .. tostring(pkt.body and pkt.body.nonce)
      .. " expected=" .. tostring(self.nonce), now)
    return
  end
  if pkt.type == T.JOIN_REJECT then return end
  if pkt.session ~= self.session then
    self.stat.dropped = self.stat.dropped + 1
    self:_rxDrop("BAD_SESSION")
    return
  end
  local link = self.clientLink
  if not link then return end
  link.lastHeard = now
  self.lastPeerId = 1
  self:_releaseAcked(link, pkt.ack, pkt.ackBits, now)
  local t = pkt.type
  if t == T.PING then
    self:_sendPong(link, pkt.seq, pkt.body.t0, now)
  elseif t == T.PONG then
    self:_onPong(link, pkt, now)
  elseif t == T.STATE then
    self:_clientOnState(pkt, now)
  elseif t == T.EVENT then
    self:_onReliable(link, pkt, now)
  elseif t == T.EVENT_ACK then
  elseif t == T.BYE then
    self:_closeInternal("host_closed")
  else
    self.stat.dropped = self.stat.dropped + 1
    self:_rxDrop("UNEXPECTED_TYPE")
  end
end

-- 插在 function Net:_processDatagram(dg, now) 之前（依赖文件顶部的 floor = math.floor）
-- ---------------------------------------------------------------------------
-- HD1 debug channel (offline diagnostics; 不改心跳/ACK/stat)
-- ---------------------------------------------------------------------------
local DEBUG_PREFIX = "HD1|"
local DEBUG_MAX_PAYLOAD = 1100
local DEBUG_MAX_PACKET = 1200
local DEBUG_RATE_PER_SEC = 12

local function debugOnDebug(self)
  if type(self.onDebug) == "function" then return self.onDebug end
  local o = self.opts
  if type(o) == "table" and type(o.onDebug) == "function" then return o.onDebug end
  return nil
end

local function debugLinkReady(link)
  if type(link) ~= "table" then return false end
  if link.connected ~= true then return false end
  if link.confirmed ~= true then return false end
  if link.resumeGraceUntil ~= nil then return false end
  if type(link.session) ~= "number" or link.session < 1 or link.session ~= floor(link.session) then return false end
  if type(link.ip) ~= "string" or link.ip == "" then return false end
  if type(link.port) ~= "number" then return false end
  return true
end

local function debugTakeToken(link, field, now)
  local rec = link[field]
  if type(rec) ~= "table" or type(rec.at) ~= "number" or now < rec.at or (now - rec.at) >= 1000 then
    rec = { at = now, n = 0 }
    link[field] = rec
  end
  if rec.n >= DEBUG_RATE_PER_SEC then return false end
  rec.n = rec.n + 1
  return true
end

function Net:debugSend(payload)
  if debugOnDebug(self) == nil then return false end
  if type(payload) ~= "string" or #payload < 1 or #payload > DEBUG_MAX_PAYLOAD then return false end
  local tr = self.transport
  if type(tr) ~= "table" or type(tr.send) ~= "function" then return false end
  local targets = {}
  if self.role == "host" then
    if self.connState ~= "hosting" then return false end
    for _, link in pairs(self.hostBySession) do
      if debugLinkReady(link) then targets[#targets + 1] = link end
    end
  elseif self.role == "client" then
    if self.connState ~= "connected" then return false end
    local link = self.clientLink
    if debugLinkReady(link) and link.session == self.session then targets[1] = link end
  else
    return false
  end
  if #targets == 0 then return false end
  local now = self:_now()
  local sent = false
  for i = 1, #targets do
    local link = targets[i]
    local data = DEBUG_PREFIX .. string.format("%d", link.session) .. "|" .. payload
    if #data <= DEBUG_MAX_PACKET and debugTakeToken(link, "_debugTx", now) then
      local ok, result = pcall(tr.send, data, link.debugIp or link.ip, link.port)
      if ok and result == true then sent = true end
    end
  end
  return sent
end

function Net:_debugReceive(dg, now)
  if type(dg) ~= "table" then return false end
  local data = dg.data
  if type(data) ~= "string" then return false end
  if data:sub(1, 4) ~= DEBUG_PREFIX then return false end
  -- 所有 HD1| 开头的包（含无效包）都由调试通道吞掉，不进入正常协议与统计
  if #data > DEBUG_MAX_PACKET then return true end
  local sep = data:find("|", 5, true)
  if sep == nil then return true end
  local sessionStr = data:sub(5, sep - 1)
  local payload = data:sub(sep + 1)
  if sessionStr == "" or sessionStr:match("^%d+$") == nil then return true end
  if #payload < 1 or #payload > DEBUG_MAX_PAYLOAD then return true end
  local session = tonumber(sessionStr)
  if session == nil or session < 1 or session ~= floor(session) or session > 2147483647 then return true end
  local onDebug = debugOnDebug(self)
  if onDebug == nil then return true end
  local ip = type(dg.ip) == "string" and dg.ip or ""
  local port = tonumber(dg.port) or 0
  local link = nil
  if self.role == "host" and self.connState == "hosting" then
    local hl = self.hostBySession[session]
    if hl ~= nil and hl.session == session and hl.ip == ip and hl.port == port then link = hl end
  elseif self.role == "client" and self.connState == "connected" then
    local cl = self.clientLink
    if cl ~= nil and cl.session == session and (cl.debugIp or cl.ip) == ip and cl.port == port then link = cl end
  end
  if not debugLinkReady(link) then return true end
  local t = self:_now()
  if not debugTakeToken(link, "_debugRx", t) then return true end
  local cbNow = tonumber(now)
  if cbNow == nil then cbNow = t end
  pcall(onDebug, payload, link.pid, cbNow)
  return true
end

function Net:_processDatagram(dg, now)
  if self:_debugReceive(dg, now) then return end
  if type(dg) ~= "table" then
    self.stat.dropped = self.stat.dropped + 1
    self:_rxDrop("BAD_DATAGRAM")
    return
  end
  local data = dg.data
  if type(data) ~= "string" then
    self.stat.dropped = self.stat.dropped + 1
    self:_rxDrop("BAD_DATAGRAM")
    return
  end
  self.stat.recv = self.stat.recv + 1
  local ip = type(dg.ip) == "string" and dg.ip or ""
  local port = tonumber(dg.port) or 0
  local len = #data
  if len < P.HEADER_BYTES or len > P.MAX_PACKET_BYTES then
    self.stat.dropped = self.stat.dropped + 1
    self:_rxDrop(len > P.MAX_PACKET_BYTES and "TOO_LARGE" or "SHORT")
    return
  end
  local ok, pkt, err = pcall(P.decodePacket, data)
  if not ok or not pkt then
    local code = ok and err or "DECODE_ERR"
    self.stat.dropped = self.stat.dropped + 1
    self:_rxDrop(code)
    if self.role == "host" and (code == "BAD_VERSION" or code == "BAD_BODY") then
      self:_tryRawHello(data, ip, port, now)
    end
    return
  end
  if self.role == "host" then
    self:_hostPacket(pkt, data, ip, port, now)
  elseif self.role == "client" then
    self:_clientPacket(pkt, data, ip, port, now)
  end
end

function Net:_poll(now)
  local maxB = tonumber(self.opts.maxPollBatches) or 8
  local budget = tonumber(self.opts.maxDatagramsPerUpdate) or 64
  if budget < 1 then budget = 1 end
  local processed = 0
  local batches = 0
  local function deliver(dg)
    processed = processed + 1
    local okd = pcall(self._processDatagram, self, dg, now)
    if not okd then
      self.stat.dropped = self.stat.dropped + 1
      self:_rxDrop("PROCESS_ERR")
    end
  end
  while processed < budget do
    if self.connState == "closed" or self.connState == "idle" then break end
    if #self.inbox > 0 then
      local dg = table.remove(self.inbox, 1)
      deliver(dg)
    else
      if batches >= maxB then break end
      local ok, batch = pcall(self.transport.poll)
      batches = batches + 1
      if not ok or type(batch) ~= "table" or #batch == 0 then break end
      for i = 1, #batch do
        if self.connState == "closed" or self.connState == "idle" then break end
        if processed < budget then
          deliver(batch[i])
        else
          self:_inboxPush(batch[i])
        end
      end
      if self.connState == "closed" or self.connState == "idle" then break end
    end
  end
end

-- ---------------------------------------------------------------------------
-- peer lifecycle
-- ---------------------------------------------------------------------------
function Net:_removeHostLink(link)
  self.hostBySession[link.session] = nil
  if self.hostByClientId[link.clientId] == link then
    self.hostByClientId[link.clientId] = nil
  end
  local pid = link.pid
  if pid then
    self.playersMap[pid] = nil
    self.lastSnapSeq[pid] = nil
    self.remoteHist[pid] = nil
    if self.lastPeerId == pid then self.lastPeerId = nil end
  end
  link.connected = false
  link.resumeGraceUntil = nil
  link.tx.queue = {}
  link.tx.count = 0
  link.rx.buffer = {}
end

function Net:_hostOnBye(link, now)
  local pid, name = link.pid, link.name
  self:_emit("peer_left", pid, name, "bye")
  self:_removeHostLink(link)
  self:_broadcastRoster(now)
end

function Net:_hostPeerTimeout(link, now)
  local pid, name, cid = link.pid, link.name, link.clientId
  self:_emit("peer_left", pid, name, "timeout")
  self:_removeHostLink(link)
  local untilAt = now + self.opts.reconnectWindowMs
  local slot = { playerId = pid, clientId = cid, name = name, reservedUntil = untilAt }
  self.reservedByClientId[cid] = slot
  self.reservedByPid[pid] = slot
  self:_broadcastRoster(now)
end

function Net:_beginReconnect(now)
  self.prevPlayerId = self.selfId or self.prevPlayerId
  self.connState = "reconnecting"
  self.session = 0
  self.selfId = nil
  self.lastEventId = 0
  self.lastSnapSeq = {}
  self.remoteHist = {}
  self.rttLast = nil
  -- Keep the SAME nonce for the whole reconnect cycle and across timeout
  -- cycles of one join(): a host that still has our link treats HELLO as an
  -- idempotent duplicate, and a host that timed us out reuses the reserved
  -- playerId without a replace flap.
  if type(self.nonce) ~= "number" or self.nonce <= 0 then
    self.nonce = randNonce(self.opts)
  end
  local link = newLink(self.opts, self.remoteIp, self.remotePort)
  link.connected = false
  link.lastHeard = now
  self.clientLink = link
  self.reconnectStartAt = now
  self.reconnectInterval = max(tonumber(self.opts.reconnectMinIntervalMs) or 1000,
    tonumber(self.opts.helloIntervalMs) or 500)
  self:_sendHello(now)
  self.helloNextAt = now + self.reconnectInterval
  self.reconnectInterval = min(self.reconnectInterval * 2, self.opts.reconnectMaxIntervalMs)
  self:_log("reconnecting cid=" .. tostring(self.clientId):sub(1, 8)
    .. " nonce=" .. tostring(self.nonce) .. " nextMs=" .. tostring(self.reconnectInterval))
end

function Net:_handshakeTimers(now)
  if self.role ~= "client" then return end
  if self.connState == "connecting" then
    if now - self.helloStartAt >= self.opts.helloTimeoutMs then
      self:_closeInternal("hello_timeout")
      return
    end
    if now >= self.helloNextAt then
      self:_sendHello(now)
      self.helloNextAt = self.helloNextAt + self.opts.helloIntervalMs
      if self.helloNextAt <= now then self.helloNextAt = now + self.opts.helloIntervalMs end
    end
  elseif self.connState == "reconnecting" then
    if now - self.reconnectStartAt >= self.opts.reconnectGiveupMs then
      self:_closeInternal("reconnect_timeout")
      return
    end
    if now >= self.helloNextAt then
      self:_sendHello(now)
      local wait = self.reconnectInterval
      self.helloNextAt = now + wait
      self.reconnectInterval = min(wait * 2, self.opts.reconnectMaxIntervalMs)
    end
  end
end

function Net:_heartbeats(now)
  local hb = self.opts.heartbeatMs
  if self.role == "host" and self.connState == "hosting" then
    for _, link in pairs(self.hostBySession) do
      if link.connected and now - link.lastPingSentAt >= hb then
        self:_sendPing(link, now)
      end
    end
  elseif self.role == "client" and self.connState == "connected" and self.clientLink then
    local link = self.clientLink
    if now - link.lastPingSentAt >= hb then
      self:_sendPing(link, now)
    end
  end
end

function Net:_retransmitAll(now)
  if self.role == "host" and self.connState == "hosting" then
    for _, link in pairs(self.hostBySession) do
      if link.connected then self:_retransmit(link, now) end
    end
  elseif self.role == "client" and self.connState == "connected" and self.clientLink then
    self:_retransmit(self.clientLink, now)
  end
end

function Net:_flushAcks(now)
  if self.role == "host" and self.connState == "hosting" then
    for _, link in pairs(self.hostBySession) do
      if link.connected and link.rx.ackDirty and link.rx.ackDueAt and now >= link.rx.ackDueAt then
        self:_sendEventAck(link, now)
      end
    end
  elseif self.role == "client" and self.connState == "connected" and self.clientLink then
    local link = self.clientLink
    if link.rx.ackDirty and link.rx.ackDueAt and now >= link.rx.ackDueAt then
      self:_sendEventAck(link, now)
    end
  end
end

function Net:_timeouts(now)
  if self.role == "host" and self.connState == "hosting" then
    local snapshot = {}
    for _, link in pairs(self.hostBySession) do snapshot[#snapshot + 1] = link end
    for i = 1, #snapshot do
      local link = snapshot[i]
      if hostLinkStale(self, link, now) then
        self:_hostPeerTimeout(link, now)
      end
    end
    local expired = {}
    for cid, slot in pairs(self.reservedByClientId) do
      if now >= slot.reservedUntil then expired[#expired + 1] = cid end
    end
    for i = 1, #expired do
      local slot = self.reservedByClientId[expired[i]]
      if slot then
        self.reservedByClientId[expired[i]] = nil
        if self.reservedByPid[slot.playerId] == slot then self.reservedByPid[slot.playerId] = nil end
      end
    end
  elseif self.role == "client" and self.connState == "connected" and self.clientLink then
    if now - self.clientLink.lastHeard >= self.opts.timeoutMs then
      self:_beginReconnect(now)
    end
  end
end

function Net:_clearActive()
  self.hostBySession = {}
  self.hostByClientId = {}
  self.reservedByClientId = {}
  self.reservedByPid = {}
  self.playersMap = {}
  self.clientLink = nil
  self.session = 0
  self.selfId = nil
  self.roster = nil
  self.hostConfig = nil
  self.lastSnapSeq = {}
  self.remoteHist = {}
  self.lastEventId = 0
  self.submitSeen = {}
  self.submitOrder = {}
  self.helloRate = {}
  self.helloDedup = {}
  self.inbox = {}
  self._logThrottle = {}
  self._lastNetNow = nil
  self._pauseDraining = false
  self._resumeInfo = nil
  self._resumeDropped = 0
  self._drainCarry = nil
  self.prevPlayerId = nil
  self.helloStartAt = 0
  self.helloNextAt = 0
  self.reconnectStartAt = 0
  self.snapSeq = 0
  self.nextEventId = 0
  self.hostSessionId = 0
end

function Net:_emitClosedOnce(reason)
  if self.closedEmitted then return end
  self.closedEmitted = true
  self:_emit("closed", reason)
end

function Net:_closeInternal(reason)
  if self.connState == "closed" and self.closedEmitted then return end
  if self.transport and type(self.transport.close) == "function" then pcall(self.transport.close) end
  self:_clearActive()
  self.role = nil
  self.connState = "closed"
  self:_emitClosedOnce(reason)
end

-- ---------------------------------------------------------------------------
-- public API
-- ---------------------------------------------------------------------------
function Net:host(port)
  if self.connState ~= "idle" and self.connState ~= "closed" then self:close() end
  local p = port
  if p == nil and self.opts.port ~= nil then p = self.opts.port end
  if p == nil then p = 27777 end
  p = tonumber(p)
  if not p or p ~= floor(p) or p < 0 or p > 65535 then return false, "BAD_PORT" end
  if not self.transport or type(self.transport.openHost) ~= "function" then return false, "NO_TRANSPORT" end
  local ok, res, err = pcall(self.transport.openHost, p)
  if not ok or res == false or res == nil then
    self.connState = "closed"
    return false, err or (not ok and res) or "OPEN_FAILED"
  end
  self:_clearActive()
  self._hostSessionSeq = (self._hostSessionSeq or 0) + 1
  local nowMs = self:_now()
  local hs = (PROCESS_SALT + (self._netSerial or 1) * 2654435761 + self._hostSessionSeq * 40503
    + hostTimeMix(nowMs)) % 2147483647
  self.hostSessionId = hs + 1
  self.closedEmitted = false
  self.role = "host"
  self.connState = "hosting"
  self.selfId = 1
  self.hostName = cleanName(self.opts.name)
  self.rttLast = nil
  self.lastPeerId = nil
  self.snapSeq = 0
  self.nextEventId = 0
  self.lastNow = nowMs
  self._lastNetNow = nil
  self._updateSerial = 0
  self.stat = newStat(self.opts)
  self.hostConfig = self:_buildHostConfig()
  self.playersMap = {
    [1] = { playerId = 1, name = self.hostName, connected = true, confirmed = true,
      self = true, host = true, ping = nil },
  }
  local roster = self:_buildRoster()
  self:_emit("connected", 1, roster, self.hostConfig, false)
  return true
end

function Net:join(ip, port)
  if type(ip) ~= "string" or #ip == 0 then return false, "BAD_ADDRESS" end
  port = tonumber(port)
  if not port or port ~= floor(port) or port < 1 or port > 65535 then return false, "BAD_PORT" end
  if self.connState ~= "idle" and self.connState ~= "closed" then self:close() end
  if not self.transport or type(self.transport.openClient) ~= "function" then return false, "NO_TRANSPORT" end
  local ok, res, err = pcall(self.transport.openClient, ip, port)
  if not ok or res == false or res == nil then
    self.connState = "closed"
    return false, err or (not ok and res) or "OPEN_FAILED"
  end
  self:_clearActive()
  self.closedEmitted = false
  self.role = "client"
  self.connState = "connecting"
  self.remoteIp = ip
  self.remotePort = port
  self.selfId = nil
  self.session = 0
  self.prevPlayerId = nil
  self.nonce = randNonce(self.opts)
  self.rttLast = nil
  self.lastPeerId = nil
  self.lastNow = self:_now()
  self._lastNetNow = nil
  self._updateSerial = 0
  self.stat = newStat(self.opts)
  local link = newLink(self.opts, ip, port)
  link.connected = false
  link.lastHeard = self.lastNow
  self.clientLink = link
  self.helloStartAt = self.lastNow
  self:_sendHello(self.lastNow)
  self.helloNextAt = self.lastNow + self.opts.helloIntervalMs
  return true
end

function Net:close()
  if self.connState == "closed" or self.connState == "idle" then
    if self.connState == "idle" then
      self.connState = "closed"
      self:_emitClosedOnce("local_close")
    end
    return
  end
  if self.role == "host" then
    local links = {}
    for _, link in pairs(self.hostBySession) do links[#links + 1] = link end
    for i = 1, #links do
      local link = links[i]
      if link.connected then
        self:_sendBye(link.session, link.ip, link.port, "host_closing")
      end
    end
  elseif self.role == "client" then
    if self.connState == "connected" or self.connState == "reconnecting" then
      local s = self.connState == "connected" and self.session or 0
      if self.remoteIp and self.remotePort then
        self:_sendBye(s, self.remoteIp, self.remotePort, "client_leaving")
      end
    end
  end
  if self.transport and type(self.transport.close) == "function" then pcall(self.transport.close) end
  self:_clearActive()
  self.role = nil
  self.connState = "closed"
  self:_emitClosedOnce("local_close")
end

function Net:update(nowMs)
  local now = nowMs
  if type(now) ~= "number" or now ~= now then now = self:_now() end
  local st = self.connState
  if st == "idle" or st == "closed" then
    self.lastNow = now
    return
  end
  self._updateSerial = (self._updateSerial or 0) + 1
  local prev = self._lastNetNow
  local gap = nil
  if type(prev) == "number" and now >= prev then
    local d = now - prev
    local pauseMs = tonumber(self.opts.pauseGapMs) or 2000
    if d >= pauseMs then gap = d end
  end
  self._lastNetNow = now
  self.lastNow = now

  if gap ~= nil then
    self:_handlePauseGap(now, gap)
    if self.connState == "idle" or self.connState == "closed" or self._pauseDraining then
      self.lastNow = now
      return
    end
  elseif self._pauseDraining then
    self:_drainPauseStale(now)
    if self.connState == "idle" or self.connState == "closed" or self._pauseDraining then
      self.lastNow = now
      return
    end
  end

  self:_handshakeTimers(now)
  if self.connState == "idle" or self.connState == "closed" then self.lastNow = now; return end
  self:_poll(now)
  if self.connState == "idle" or self.connState == "closed" then self.lastNow = now; return end
  self:_heartbeats(now)
  self:_retransmitAll(now)
  self:_flushAcks(now)
  self:_timeouts(now)
  self.lastNow = now
end
Net.tick = Net.update

function Net:sendState(snap)
  local now = self:_now()
  if self.role == "host" and self.connState == "hosting" then
    local s = self:_sanitizeSnap(snap)
    local newSeq = (self.snapSeq + 1) % U32
    if newSeq == 0 then newSeq = 1 end
    s.playerId = 1
    s.seq = newSeq
    s.t = now % U32
    local sentAny = false
    for _, link in pairs(self.hostBySession) do
      if link.connected then
        local msg = { type = T.STATE, session = link.session, seq = newSeq, flags = 0, body = s }
        self:_bindAck(link, msg)
        local ok, wire = pcall(P.encode, msg)
        if ok and wire then
          self:_send(wire, link.ip, link.port)
          sentAny = true
        end
      end
    end
    self.snapSeq = newSeq
    return true
  elseif self.role == "client" and self.connState == "connected" and self.clientLink then
    local link = self.clientLink
    local s = self:_sanitizeSnap(snap)
    local newSeq = (self.snapSeq + 1) % U32
    if newSeq == 0 then newSeq = 1 end
    s.playerId = self.selfId
    s.seq = newSeq
    s.t = now % U32
    local msg = { type = T.STATE, session = link.session, seq = newSeq, flags = 0, body = s }
    self:_bindAck(link, msg)
    local ok, wire = pcall(P.encode, msg)
    if not ok or not wire then return nil, "ENCODE_FAIL" end
    self:_send(wire, link.ip, link.port)
    self.snapSeq = newSeq
    return true
  end
  return nil, "NOT_CONNECTED"
end

function Net:sendEvent(kind, payload)
  local now = self:_now()
  if self.role == "host" and self.connState == "hosting" then
    return self:_hostSendEvent(kind, payload, now)
  elseif self.role == "client" and self.connState == "connected" and self.clientLink then
    if type(kind) ~= "string" or #kind < 1 or #kind > 24 or not kind:match("^[a-z_]+$") then
      return nil, "BAD_KIND"
    end
    if payload == nil then payload = {} end
    if type(payload) ~= "table" or payload == Codec.null then return nil, "BAD_PAYLOAD" end
    local cid = self.cidCounter + 1
    local env = { id = 0, k = kind, src = self.selfId, cid = cid, d = payload }
    local ok, err = self:_enqueueEvent(self.clientLink, env, now)
    if not ok then return nil, err end
    self.cidCounter = cid
    return cid
  end
  return nil, "NOT_CONNECTED"
end

function Net:sendEventTo(pid, kind, payload)
  if self.role ~= "host" or self.connState ~= "hosting" then return nil, "NOT_HOST" end
  if type(pid) ~= "number" then return nil, "BAD_PID" end
  if type(kind) ~= "string" or #kind < 1 or #kind > 24 or not kind:match("^[a-z_]+$") then
    return nil, "BAD_KIND"
  end
  if payload == nil then payload = {} end
  if type(payload) ~= "table" or payload == Codec.null then return nil, "BAD_PAYLOAD" end
  local link = nil
  for _, l in pairs(self.hostBySession) do
    if l.connected and l.pid == pid then link = l; break end
  end
  if not link then return nil, "NOT_CONNECTED" end
  local id = self.nextEventId + 1
  local env = { id = id, k = kind, src = 1, cid = 0, d = payload }
  local okE, json = pcall(Codec.encode, env)
  if not okE or type(json) ~= "string" then return nil, "BAD_PAYLOAD" end
  if #json > P.MAX_EVENT_JSON then return nil, "EVENT_TOO_LARGE" end
  local ok, err = self:_enqueueEvent(link, env, self:_now())
  if not ok then return nil, err end
  self.nextEventId = id
  return id
end

function Net:sessionId()
  if self.role == "host" then return self.hostSessionId or 0 end
  if self.role == "client" then return self.session or 0 end
  return 0
end

function Net:isHost()
  return self.role == "host"
end

function Net:isConnected()
  if self.role == "host" then return self.connState == "hosting" end
  if self.role == "client" then return self.connState == "connected" end
  return false
end

function Net:peerId()
  return self.selfId
end

function Net:players()
  local out = {}
  for id, pl in pairs(self.playersMap or {}) do
    out[id] = {
      playerId = id, name = pl.name, connected = pl.connected,
      confirmed = pl.confirmed ~= false,
      self = pl.self == true, host = pl.host == true, ping = pl.ping,
    }
  end
  return out
end

function Net:confirmedCount()
  -- N3: count confirmed entries uniformly on both roles, including the
  -- guest's own entry. Before the host confirms the guest its roster has
  -- host=true + self=false, so the guest sees 1 rather than an assumed 2.
  local n = 0
  for _, pl in pairs(self.playersMap or {}) do
    if pl.connected ~= false and pl.confirmed ~= false then
      n = n + 1
    end
  end
  return n
end

function Net:rttMs()
  return self.rttLast
end

function Net:lastPeer()
  return self.lastPeerId
end

function Net:observedPort()
  if self.transport and type(self.transport.localPort) == "function" then
    local ok, v = pcall(self.transport.localPort)
    if ok and type(v) == "number" then return v end
  end
  return 0
end

function Net:state()
  return self.connState
end

function Net:getRemoteState(pid)
  local now = self.lastNow or self:_now()
  local list = nil
  if pid ~= nil then
    list = self.remoteHist[pid]
  else
    local chosenPid, chosenTime = nil, nil
    for id, lst in pairs(self.remoteHist) do
      if id ~= self.selfId and type(lst) == "table" and #lst > 0 then
        local t = lst[#lst].recvMs or 0
        if chosenPid == nil or t > chosenTime then chosenPid = id; chosenTime = t; list = lst end
      end
    end
  end
  if type(list) ~= "table" or #list == 0 then return nil end
  local lastEntry = list[#list]
  if now - (lastEntry.recvMs or now) > self.opts.staleMs then return nil end
  local renderT = now - self.opts.interpDelayMs
  local first = list[1]
  if renderT <= first.recvMs then return shallowCopy(first) end
  if renderT >= lastEntry.recvMs then return shallowCopy(lastEntry) end
  for i = 1, #list - 1 do
    local a, b = list[i], list[i + 1]
    if renderT >= a.recvMs and renderT <= b.recvMs then
      local span = b.recvMs - a.recvMs
      local alpha = span > 0 and ((renderT - a.recvMs) / span) or 1
      return Net.interpolate(a, b, alpha)
    end
  end
  return shallowCopy(lastEntry)
end

function Net:stats()
  local outq = 0
  local tx = nil
  if self.role == "host" then
    for _, link in pairs(self.hostBySession) do
      outq = outq + (link.tx.count or 0)
      if not tx and link.connected then tx = link.tx end
    end
  elseif self.clientLink then
    outq = outq + (self.clientLink.tx.count or 0)
    tx = self.clientLink.tx
  end
  local rxDrop = {}
  for k, v in pairs(self.stat.rxDrop) do rxDrop[k] = v end
  return {
    sent = self.stat.sent,
    recv = self.stat.recv,
    dropped = self.stat.dropped,
    retransmits = self.stat.retransmits,
    rtt = self.rttLast,
    srtt = tx and tx.srtt or nil,
    rto = tx and tx.rto or self.opts.rtoInitMs,
    outQueue = outq,
    rxDrop = rxDrop,
    resumeGaps = self.stat.resumeGaps,
    droppedDatagrams = self.stat.droppedDatagrams,
    helloDuplicates = self.stat.helloDuplicates,
    helloCoalescedReplies = self.stat.helloCoalescedReplies,
    peerConfirmedEvents = self.stat.peerConfirmedEvents,
    welcomeResends = self.stat.welcomeResends,
    unconfirmedSuperseded = self.stat.unconfirmedSuperseded,
    replaceSuppressed = self.stat.replaceSuppressed,
    inboxDropped = self.stat.inboxDropped,
    rateLimitRepliesSuppressed = self.stat.rateLimitRepliesSuppressed,
  }
end

return Net
