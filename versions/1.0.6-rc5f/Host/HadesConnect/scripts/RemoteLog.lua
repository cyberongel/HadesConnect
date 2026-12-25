local makeProbe
-- HadesConnect RC5b RemoteLog.lua (Lua 5.2)
-- Best-effort diagnostics over the existing socket (Net:debugSend / net.onDebug;
-- Net.lua adds the HD1|session| wire prefix) and the local loopback writer
-- (HC.NetSend(line, "127.0.0.1", 38471)). No disk IO, no new sockets, no
-- secrets, no gameplay changes. Remote records are untrusted data only.

local M = {
  ENABLE_REMOTE_LOG = true,
  LOOPBACK_HOST = "127.0.0.1",
  LOOPBACK_PORT = 38471,
  RING_MAX = 128,
  BATCH_MS = 200,
  MAX_BATCH = 20,
  MAX_LINE = 512,
  MAX_RECORD = 508,
  PAYLOAD_MAX = 1100,
  WIRE_MAX = 1200,
  RATE_MAX = 12,
  RATE_WINDOW_MS = 1000,
  TICK_MS = 500,
  C_FRESH_MS = 2000,
  FOLD_MS = 200,
  HOST_HISTORY_MAX = 8,
}

local floor = math.floor
local huge = math.huge
local LEVELS = { debug = true, info = true, warn = true, error = true, critical = true }

local function finite(n)
  return type(n) == "number" and n == n and n ~= huge and n ~= -huge
end

local function clampInt(n, lo, hi)
  if not finite(n) then n = lo end
  n = floor(n)
  if n < lo then n = lo elseif n > hi then n = hi end
  return n
end

local function truncateBytes(s, maxBytes)
  if type(s) ~= "string" or maxBytes <= 0 then return "" end
  if #s <= maxBytes then return s end
  local cut = maxBytes
  while cut > 0 do
    local b = s:byte(cut + 1)
    if not b or b < 0x80 or b >= 0xC0 then break end
    cut = cut - 1
  end
  if cut <= 0 then cut = maxBytes end
  return s:sub(1, cut)
end

local function sanitizeToken(v, maxLen)
  local s = tostring(v == nil and "" or v)
  s = s:gsub("[^%w_.:%-]", "_")
  if maxLen and #s > maxLen then s = truncateBytes(s, maxLen) end
  return s
end

local function validToken(s, maxLen)
  if type(s) ~= "string" or #s > maxLen then return false end
  if #s == 0 then return true end
  return s:find("[^%w_.:%-]") == nil
end

local function ciPattern(word)
  local out = {}
  for i = 1, #word do
    local c = word:sub(i, i)
    local u, l = c:upper(), c:lower()
    if u == l then out[#out + 1] = c else out[#out + 1] = "[" .. u .. l .. "]" end
  end
  return table.concat(out)
end

local REDACT = {
  { ciPattern("password") .. "%s*[:=]%s*%S+", "password=<redacted>" },
  { ciPattern("passwd") .. "%s*[:=]%s*%S+", "passwd=<redacted>" },
  { ciPattern("secret") .. "%s*[:=]%s*%S+", "secret=<redacted>" },
  { ciPattern("token") .. "%s*[:=]%s*%S+", "token=<redacted>" },
  { ciPattern("session") .. "%s*[:=]%s*%S+", "session=<redacted>" },
  { ciPattern("auth") .. "%s*[:=]%s*%S+", "auth=<redacted>" },
  { ciPattern("key") .. "%s*[:=]%s*%S+", "key=<redacted>" },
  { ciPattern("bearer") .. "%s+%S+", "Bearer <redacted>" },
}

local function sanitizeText(v, maxLen)
  local s = tostring(v == nil and "" or v)
  s = s:gsub("%c", " ")
  for i = 1, #REDACT do
    s = s:gsub(REDACT[i][1], REDACT[i][2])
  end
  s = s:gsub("[%da-fA-F]+", function(tok)
    if #tok >= 24 and tok:find("[a-fA-F]") then return "<redacted>" end
    return tok
  end)
  s = s:gsub("%s+", " ")
  s = s:match("^%s*(.-)%s*$") or s
  if maxLen and #s > maxLen then s = truncateBytes(s, maxLen) end
  return s
end

local function sanitizeSnap(v, maxLen)
  local s = tostring(v == nil and "" or v)
  if s:find("%c") then s = s:gsub("%c", " ") end
  if maxLen and #s > maxLen then s = truncateBytes(s, maxLen) end
  return s
end

local function normalizeLevel(level)
  local l = type(level) == "string" and level:lower() or "info"
  if not LEVELS[l] then l = "info" end
  return l
end

local function splitTabs(s)
  local out = {}
  local start = 1
  while true do
    local p = s:find("\t", start, true)
    if not p then
      out[#out + 1] = s:sub(start)
      break
    end
    out[#out + 1] = s:sub(start, p - 1)
    start = p + 1
    if #out > 8 then break end
  end
  return out
end

local function parseRecord(line)
  if type(line) ~= "string" or #line == 0 or #line > M.MAX_LINE then return nil end
  local f = splitTabs(line)
  if #f ~= 8 then return nil end
  local ct, ht, ts = f[1], f[2], f[3]
  if #ct == 0 or #ct > 9 or ct:find("[^%d]") then return nil end
  if #ht == 0 or #ht > 9 or ht:find("[^%d]") then return nil end
  if #ts == 0 or #ts > 15 or ts:find("[^%d]") then return nil end
  if not validToken(f[4], 64) then return nil end
  if not validToken(f[5], 64) then return nil end
  if not LEVELS[f[6]] then return nil end
  if not validToken(f[7], 64) then return nil end
  local rawMsg = f[8]
  if type(rawMsg) ~= "string" or #rawMsg == 0 then return nil end
  local prefix = table.concat({ ct, ht, ts, f[4], f[5], f[6], f[7] }, "\t") .. "\t"
  local budget = M.MAX_RECORD - #prefix
  if budget < 1 then return nil end
  local msg
  if f[7] == "SNAP" then
    msg = sanitizeSnap(rawMsg, budget)
  else
    msg = sanitizeText(rawMsg, budget)
  end
  if msg == "" then return nil end
  local out = prefix .. msg
  if #out > M.MAX_RECORD then return nil end
  return {
    clientTick = tonumber(ct), hostTick = tonumber(ht), timestamp = tonumber(ts),
    room = f[4], instance = f[5], level = f[6], module = f[7],
    message = msg, rawMessage = rawMsg, line = out,
  }
end

local function loopbackSend(prefix, line)
  local hc = rawget(_G, "HC")
  if type(hc) ~= "table" or type(hc.NetSend) ~= "function" then return false end
  local data = prefix .. line
  if #data > M.MAX_LINE then return false end
  local ok, res = pcall(hc.NetSend, data, M.LOOPBACK_HOST, M.LOOPBACK_PORT)
  return ok and res ~= false
end

local function isEnabled(rt)
  local cfg = rt and rt.cfg
  if type(cfg) == "table" and cfg.ENABLE_REMOTE_LOG ~= nil then
    return cfg.ENABLE_REMOTE_LOG ~= false
  end
  return M.ENABLE_REMOTE_LOG ~= false
end

local function netInfo(rt)
  local net = rt and rt.net
  if type(net) ~= "table" then return false, 0, nil, 0 end
  local connected = false
  if type(net.isConnected) == "function" then
    local ok, v = pcall(net.isConnected, net)
    connected = ok and v == true
  end
  local count = 0
  if type(net.confirmedCount) == "function" then
    local ok, v = pcall(net.confirmedCount, net)
    if ok and finite(v) then count = floor(v) end
  end
  local role = net.role
  if role ~= "host" and role ~= "client" then role = nil end
  local session = 0
  if type(net.sessionId) == "function" then
    local ok, v = pcall(net.sessionId, net)
    if ok and finite(v) then session = floor(v) end
  end
  return connected, count, role, session
end

local function currentRoomInstance(rt)
  local sync = rt and rt.sync
  if type(sync) == "table" and type(sync.roomInstance) == "function" then
    local ok, info = pcall(sync.roomInstance, sync)
    if ok and type(info) == "table" and info.confirmed ~= false then
      local room = sanitizeToken(info.room, 64)
      local token = sanitizeToken(info.token ~= nil and info.token or info.instance, 64)
      return room, token
    end
  end
  return "", ""
end

function M.new(rt)
  local rtRef = (type(rt) == "table") and rt or {}
  local d = {
    rt = rtRef,
    closed = false,
    enabled = isEnabled(rtRef),
    tick = 0,
    now = 0,
    lastNow = nil,
    hostTick = 0,
    role = nil,
    connected = false,
    confirmed = 0,
    dropped = 0,
    rxDrop = 0,
    loopbackDrop = 0,
  }

  local probe = nil
  if d.enabled and type(makeProbe) == "function" then
    local okP, p = pcall(makeProbe, rtRef, d)
    if okP and p ~= nil then probe = p end
  end

  local pending = {}
  local ring = {}
  local hostTick = 0
  local lastCAt = nil
  local lastSendAt = nil
  local rateWinAt = 0
  local rateCount = 0
  local forceFlush = false
  local active = false
  local sig = nil
  local inLog = false
  local inDebug = false
  local netRef = nil
  local prevOnDebug = nil
  local hook = nil
  local fold = nil
  local firstPendingAt = nil
  local backlogDue = false

  local function cleanupProbe()
    local p = probe
    probe = nil
    if p then
      if type(p.reset) == "function" then pcall(p.reset, p) end
      if type(p.close) == "function" then pcall(p.close, p) end
    end
  end

  local function clearBuffers()
    pending = {}
    ring = {}
    hostTick = 0
    lastCAt = nil
    lastSendAt = nil
    rateWinAt = 0
    rateCount = 0
    forceFlush = false
    fold = nil
    firstPendingAt = nil
    backlogDue = false
  end

  local function resetAll()
    clearBuffers()
    cleanupProbe()
  end

  local function ensureProbe()
    if probe == nil and type(makeProbe) == "function" then
      local okP, p = pcall(makeProbe, rtRef, d)
      if okP and p ~= nil then probe = p end
    end
  end

  local function bindNet()
    local net = rtRef.net
    if netRef == net then return end
    if type(netRef) == "table" and hook ~= nil and netRef.onDebug == hook then
      netRef.onDebug = prevOnDebug
    end
    netRef = (type(net) == "table") and net or nil
    prevOnDebug = nil
    hook = nil
    if netRef then
      prevOnDebug = netRef.onDebug
      hook = function(payload, pid, nowMs)
        return d:onDebug(payload, pid, nowMs)
      end
      netRef.onDebug = hook
    end
  end

  local function currentRole()
    local r = d.role
    if r ~= "host" and r ~= "client" then
      local net = rtRef.net
      if type(net) == "table" and (net.role == "host" or net.role == "client") then
        r = net.role
      end
    end
    return r
  end

  local function rateAllow(now)
    if now - rateWinAt >= M.RATE_WINDOW_MS or now < rateWinAt then
      rateWinAt = now
      rateCount = 0
    end
    return rateCount < M.RATE_MAX
  end

  local function rateConsume(now)
    if now - rateWinAt >= M.RATE_WINDOW_MS or now < rateWinAt then
      rateWinAt = now
      rateCount = 0
    end
    rateCount = rateCount + 1
  end

  local function debugSend(payload)
    local net = netRef or rtRef.net
    if type(net) ~= "table" or type(net.debugSend) ~= "function" then return false end
    if type(payload) ~= "string" or #payload == 0 or #payload > M.PAYLOAD_MAX then return false end
    local ok, res = pcall(net.debugSend, net, payload)
    return ok and res == true
  end

  local function recomputePendingSince()
    local earliest = nil
    for i = 1, #pending do
      local t = pending[i].ts
      if earliest == nil or t < earliest then earliest = t end
    end
    firstPendingAt = earliest
  end

  local function emitRecord(role, lvl, mod, text, ct, ht, ts, room, instance)
    local prefix = table.concat({ tostring(ct), tostring(ht), tostring(ts), room, instance, lvl, mod }, "\t") .. "\t"
    local budget = M.MAX_RECORD - #prefix
    if budget < 1 then budget = 1 end
    local safe
    if mod == "SNAP" then
      safe = sanitizeSnap(text, budget)
    else
      safe = sanitizeText(text, budget)
    end
    if safe == "" then safe = "-" end
    local line = prefix .. safe
    if #line > M.MAX_RECORD then line = truncateBytes(line, M.MAX_RECORD) end
    ring[#ring + 1] = { line = line, module = mod, level = lvl, timestamp = ts, hostTick = ht }
    if #ring > M.RING_MAX then table.remove(ring, 1) end
    if role == "client" and active then
      if firstPendingAt == nil or ts < firstPendingAt then firstPendingAt = ts end
      pending[#pending + 1] = { line = line, ts = ts }
      if #pending > M.RING_MAX then
        table.remove(pending, 1)
        d.dropped = (d.dropped or 0) + 1
        recomputePendingSince()
      end
    end
    if role == "host" then
      if not loopbackSend("H|", line) then
        d.loopbackDrop = (d.loopbackDrop or 0) + 1
      end
    end
    return line
  end

  local function flushFold()
    local f = fold
    if not f then return end
    fold = nil
    local text = f.text
    if f.count > 1 then text = "x" .. tostring(f.count) .. " " .. text end
    emitRecord(f.role, f.level, f.module, text, f.ct, f.ht, f.ts, f.room, f.instance)
  end

  local function maybeFlushFold(now)
    if not fold then return end
    if now - fold.startedAt >= M.FOLD_MS or (#pending + 1 >= M.MAX_BATCH) then
      flushFold()
    end
  end

  local function flushB(now)
    if #pending == 0 then return false end
    if not rateAllow(now) then return false end
    local lines = {}
    local total = 2
    local n = 0
    for i = 1, #pending do
      if n >= M.MAX_BATCH then break end
      local line = pending[i].line
      local add = #line + (n > 0 and 1 or 0)
      if total + add > M.PAYLOAD_MAX then break end
      lines[#lines + 1] = line
      total = total + add
      n = n + 1
    end
    if n == 0 then return false end
    local payload = "B|" .. table.concat(lines, "\n")
    if #payload > M.PAYLOAD_MAX then return false end
    local sent = debugSend(payload)
    rateConsume(now)
    for _ = 1, n do table.remove(pending, 1) end
    lastSendAt = now
    forceFlush = false
    recomputePendingSince()
    backlogDue = (#pending > 0)
    if not sent then
      d.dropped = (d.dropped or 0) + n
      return false
    end
    return true
  end

  local function handleDebug(self, payload, pid, nowMs)
    if type(payload) ~= "string" or #payload == 0 or #payload > M.PAYLOAD_MAX then
      self.rxDrop = (self.rxDrop or 0) + 1
      return
    end
    local t = tonumber(nowMs)
    if finite(t) then
      if self.lastNow and t < self.lastNow then t = self.lastNow end
      if t > self.now then self.now = t end
      if not self.lastNow or t > self.lastNow then self.lastNow = t end
    else
      t = self.now or 0
    end
    local role = self.role
    if role == "host" then
      if payload:sub(1, 2) ~= "B|" then return end
      local body = payload:sub(3)
      if #body == 0 then return end
      local count = 0
      for line in (body .. "\n"):gmatch("([^\n]*)\n") do
        count = count + 1
        if count > M.MAX_BATCH then break end
        if #line > 0 then
          local rec = parseRecord(line)
          if rec then
            if rec.module == "SNAP" and probe and type(probe.receive) == "function" then
              pcall(probe.receive, probe, rec.hostTick, rec.room, rec.instance, rec.rawMessage)
            end
            if not loopbackSend("R|", rec.line) then
              self.loopbackDrop = (self.loopbackDrop or 0) + 1
            end
          else
            self.rxDrop = (self.rxDrop or 0) + 1
          end
        end
      end
    elseif role == "client" then
      if payload:sub(1, 2) ~= "C|" then return end
      local tickStr = payload:match("^C|(%d+)$")
      if tickStr == nil or #tickStr == 0 or #tickStr > 9 then return end
      local tick = tonumber(tickStr)
      if not finite(tick) then return end
      tick = clampInt(tick, 0, 999999999)
      hostTick = tick
      self.hostTick = tick
      lastCAt = t
      if probe and type(probe.capture) == "function" then
        pcall(probe.capture, probe, tick)
      end
    end
  end

  function d:onDebug(payload, pid, nowMs)
    if self.closed or not self.enabled or inDebug then return end
    inDebug = true
    local ok = pcall(handleDebug, self, payload, pid, nowMs)
    inDebug = false
    if not ok then self.rxDrop = (self.rxDrop or 0) + 1 end
  end

  function d:update(nowMs)
    if self.closed then return end
    local now = tonumber(nowMs)
    if not finite(now) then now = self.lastNow or 0 end
    if self.lastNow and now < self.lastNow then now = self.lastNow end
    self.lastNow = now
    self.now = now
    if not self.enabled then return end
    bindNet()
    local connected, count, nrole, session = netInfo(rtRef)
    local isActive = connected and count >= 2 and (nrole == "host" or nrole == "client")
    local newsig = tostring(nrole) .. ":" .. tostring(session)
    if active and (not isActive or newsig ~= sig) then
      resetAll()
    elseif (not active) and isActive then
      clearBuffers()
    end
    active = isActive
    sig = newsig
    self.role = nrole
    self.connected = connected
    self.confirmed = count
    local tick = floor(tonumber(rtRef.frameSeq) or 0)
    if not finite(tick) or tick < 0 then tick = 0 end
    if tick > 999999999 then tick = 999999999 end
    self.tick = tick
    maybeFlushFold(now)
    if isActive then
      ensureProbe()
      if probe and type(probe.update) == "function" then
        pcall(probe.update, probe, now)
      end
      if nrole == "host" then
        local due = (lastCAt == nil) or (now - lastCAt >= M.TICK_MS) or (now < lastCAt)
        if due and rateAllow(now) then
          local ht = clampInt(tick, 0, 999999999)
          if debugSend("C|" .. tostring(ht)) then
            rateConsume(now)
            lastCAt = now
            if probe and type(probe.capture) == "function" then
              pcall(probe.capture, probe, ht)
            end
          end
        end
      elseif nrole == "client" then
        local fresh = lastCAt ~= nil and now >= lastCAt and (now - lastCAt) <= M.C_FRESH_MS
        if fresh and #pending > 0 then
          if firstPendingAt == nil then firstPendingAt = now end
          local batchDue = backlogDue or (now - firstPendingAt >= M.BATCH_MS)
            or (#pending >= M.MAX_BATCH) or forceFlush
          if batchDue then flushB(now) end
        end
      end
    else
      if probe and type(probe.update) == "function" then
        pcall(probe.update, probe, now)
      end
    end
  end

  function d:log(level, module, msg, critical)
    if self.closed or not self.enabled or inLog then return end
    inLog = true
    local isCritical = critical == true
    local shouldProbeCritical = false
    local ok = pcall(function()
      local lvl = normalizeLevel(level)
      local mod = sanitizeToken(module, 48)
      if mod == "" then mod = "Main" end
      local text = tostring(msg == nil and "" or msg)
      local role = currentRole()
      local room, instance = currentRoomInstance(rtRef)
      local ct = clampInt(self.tick or 0, 0, 999999999)
      local ht = (role == "host") and ct or clampInt(hostTick, 0, 999999999)
      local ts = clampInt(floor(self.now or 0), 0, 999999999999999)
      if mod == "STATE" then
        emitRecord(role, lvl, mod, text, ct, ht, ts, room, instance)
        return
      end
      local key = lvl .. "\0" .. mod .. "\0" .. (isCritical and "1" or "0")
        .. ((mod == "SNAP") and ("\0" .. tostring(ht)) or "") .. "\0" .. text
      if fold and fold.key == key then
        fold.count = fold.count + 1
        return
      end
      flushFold()
      local stack = ""
      if isCritical then
        shouldProbeCritical = true
        if type(debug) == "table" and type(debug.traceback) == "function" then
          local okT, t = pcall(debug.traceback, "", 2)
          if okT and type(t) == "string" then stack = t end
        end
      end
      local full = text
      if stack ~= "" then full = text .. " | " .. stack end
      fold = {
        key = key, level = lvl, module = mod, text = full, critical = isCritical,
        count = 1, ct = ct, ht = ht, ts = ts, room = room, instance = instance,
        startedAt = self.now or 0, role = role,
      }
    end)
    inLog = false
    if not ok then self.dropped = (self.dropped or 0) + 1 end
    if shouldProbeCritical and probe and type(probe.critical) == "function" then
      pcall(probe.critical, probe)
    end
  end

  function d:close()
    if self.closed then return end
    flushFold()
    self.closed = true
    resetAll()
    if type(netRef) == "table" and hook ~= nil and netRef.onDebug == hook then
      netRef.onDebug = prevOnDebug
    end
    netRef = nil
    hook = nil
  end

  return d
end

makeProbe=function(rt,d)
  local HOST_HISTORY=8
  local CHUNK_MAX=260
  local CHUNK_BUDGET=200
  local PENDING_MAX=16
  local PENDING_TTL=5000
  local EPS=0.001
  local SLOW_MS=100
  local floor=math.floor
  local HP_F={"Health","hp"}
  local HB_F={"HealthBuffer","healthBuffer","HealthBufferAmount","armor","Armor"}
  local HS_F={"HitShields","hitShields","Shield","shield","ShieldHealth"}
  local DEAD_F={"IsDead","isDead","dead"}
  local OID_F={"ObjectId","objectId"}

  local function finite(n)
    return type(n)=="number" and n==n and n~=math.huge and n~=-math.huge
  end

  local function num(v)
    v=tonumber(v)
    if not v or v~=v or v==math.huge or v==-math.huge then return 0 end
    return v
  end

  local function isTrue(v)
    return v==true or v==1 or v=="true" or v=="1"
  end

  local function getField(t,names)
    if type(t)~="table" then return nil end
    for i=1,#names do
      local v=t[names[i]]
      if v~=nil then return v end
    end
    return nil
  end

  local function truncateBytes(s,maxBytes)
    if type(s)~="string" then s=tostring(s==nil and "" or s) end
    if maxBytes<=0 then return "" end
    if #s<=maxBytes then return s end
    local cut=maxBytes
    while cut>0 do
      local b=s:byte(cut+1)
      if not b or b<128 or b>=192 then break end
      cut=cut-1
    end
    if cut<=0 then cut=maxBytes end
    return s:sub(1,cut)
  end

  local function sanitizeToken(v,maxLen)
    local s=tostring(v==nil and "" or v)
    s=s:gsub("[^%w_.:%-]","_")
    if maxLen and #s>maxLen then s=truncateBytes(s,maxLen) end
    return s
  end

  local function clean(v,maxLen)
    local s=tostring(v==nil and "" or v)
    s=s:gsub("[%c]"," "):gsub("%s+"," ")
    s=s:match("^%s*(.-)%s*$") or s
    if maxLen and #s>maxLen then s=truncateBytes(s,maxLen) end
    return s
  end

  local function fmtNum(v)
    v=num(v)
    local r
    if v>=0 then r=floor(v*1000+0.5)/1000 else r=-floor(-v*1000+0.5)/1000 end
    if r==0 then return "0" end
    if r==floor(r) then return string.format("%.0f",r) end
    local s=string.format("%.3f",r)
    s=s:gsub("0+$",""):gsub("%.$","")
    return s
  end

local function escKey(v)
  local s = tostring(v)
  local function esc(str)
    return (str:gsub("[^%w_%-%./:]", function(c)
      return string.format("%%%02X", string.byte(c))
    end))
  end
  local out = esc(s)
  if #out > 100 then
    local h = 0
    for i = 1, #s do
      h = (h * 131 + string.byte(s, i)) % 2147483647
    end
    out = out:sub(1, 40) .. tostring(h) .. out:sub(-40)
  end
  return out
end

  local function currentRoomName()
    local f=rawget(_G,"CurrentRoomName")
    if type(f)=="function" then
      local ok,v=pcall(f)
      if ok and type(v)=="string" and v~="" then return v end
    end
    local run=rawget(_G,"CurrentRun")
    local r=type(run)=="table" and run.CurrentRoom or nil
    if type(r)=="table" then return r.Name end
    if type(r)=="string" then return r end
    return ""
  end

  local function getInstance()
    local sync=type(rt)=="table" and rt.sync or nil
    if type(sync)=="table" and type(sync.roomInstance)=="function" then
      local ok,i=pcall(sync.roomInstance,sync)
      if not ok or type(i)~="table" or i.confirmed==false then return nil end
      local room=sanitizeToken(i.room,64)
      local token=sanitizeToken(i.token~=nil and i.token or i.instance,64)
      if room=="" then return nil end
      return {room=room,token=token}
    end
    local room=sanitizeToken(currentRoomName(),64)
    if room=="" then return nil end
    return {room=room,token=room}
  end

  local function isHost()
    local net=type(rt)=="table" and rt.net or nil
    if type(net)=="table" and type(net.isHost)=="function" then
      local ok,v=pcall(net.isHost,net)
      if ok then return v==true end
    end
    if type(rt)=="table" and rt.isHost~=nil then return rt.isHost==true end
    if type(d)=="table" and d.role~="nil" then return d.role=="host" end
    return false
  end

  local function isConnected()
    local net=type(rt)=="table" and rt.net or nil
    if type(net)=="table" and type(net.isConnected)=="function" then
      local ok,v=pcall(net.isConnected,net)
      if ok then return v==true end
    end
    return true
  end

  local function getHero()
    local run=rawget(_G,"CurrentRun")
    local hero=type(run)=="table" and run.Hero or nil
    return type(hero)=="table" and hero or nil
  end

  local function heroDead()
    local hero=getHero()
    if not hero then return nil,nil end
    local hpRaw=getField(hero,HP_F)
    local deadRaw=getField(hero,DEAD_F)
    local hp=num(hpRaw)
    local dead=isTrue(deadRaw) or (type(hpRaw)=="number" and hpRaw<=0)
    return dead,hp
  end

  local function doorTable()
    local t=rawget(_G,"OfferedExitDoors")
    if type(t)=="table" then return t end
    local run=rawget(_G,"CurrentRun")
    local room=type(run)=="table" and run.CurrentRoom or nil
    if type(room)=="table" then
      local x=room.ExitDoors
      if type(x)=="table" then return x end
      x=room.Doors
      if type(x)=="table" then return x end
    end
    return nil
  end

  local function doorAccessSignature()
    local rtTbl=type(rt)=="table" and rt or nil
    local feats=rtTbl and rtTbl.features or nil
    local byName=type(feats)=="table" and feats.byName or nil
    local wr=type(byName)=="table" and byName.WorldRooms or nil
    local wi=type(wr)=="table" and wr.inst or nil
    local q=type(wi)=="table" and wi.doorQuery or nil
    local nonce=type(wi)=="table" and wi.doorNonce or nil
    local choosing=nil
    if rtTbl~=nil then choosing=rtTbl.coopChoosing end
    local qs="nil"
    if type(q)=="table" then
      local pending={}
      if type(q.pending)=="table" then
        for pid,v in pairs(q.pending) do
          if v then pending[#pending+1]=clean(pid,16) end
        end
        table.sort(pending)
      end
      qs="n="..clean(q.n,16)..",inst="..clean(q.inst,24)..",busy="..(q.busy and "1" or "0")..",pending="..table.concat(pending,"+")
    elseif q~=nil then
      qs=clean(q,24)
    end
    local ns=nonce==nil and "nil" or clean(nonce,16)
    local cs=choosing==nil and "nil" or (choosing and "1" or "0")
    return "nonce="..ns..";query="..qs..";choosing="..cs
  end

  local function doorSignature()
    local t=doorTable()
    if type(t)~="table" then return doorAccessSignature().." offered[]" end
    local list={}
    for k,door in pairs(t) do
      if type(door)=="table" then
        local id=door.ObjectId
        if id==nil then id=k end
        local ready=door.ReadyToUse
        local rs=ready==true and "1" or (ready==false and "0" or "-")
        local locked=door.IsLocked
        local ls=locked==true and "L" or ""
        local target=""
        if type(door.Room)=="table" and door.Room.Name~=nil then
          target=tostring(door.Room.Name)
        elseif type(door.Room)=="string" then
          target=door.Room
        end
        list[#list+1]=clean(id,24)..":"..rs..ls..":"..clean(target,24)
      end
    end
    table.sort(list)
    local s=table.concat(list,",")
    if #s>160 then s=truncateBytes(s,160) end
    return doorAccessSignature().." offered["..s.."]"
  end

  local function boonNames()
    local run=rawget(_G,"CurrentRun")
    local hero=type(run)=="table" and run.Hero or nil
    local t=type(hero)=="table" and (hero.Traits or hero.Boons) or nil
    if type(t)~="table" then return {} end
    local set,list={},{}
    for k,v in pairs(t) do
      local name=nil
      if type(v)=="table" then name=v.Name or v.TraitName or v.BoonName end
      if name==nil and type(v)=="string" then name=v end
      if name==nil and type(k)=="string" then name=k end
      if name==nil then name=tostring(k) end
      name=clean(name,48)
      if name~="" and not set[name] then
        set[name]=true
        list[#list+1]=name
      end
    end
    table.sort(list)
    return list
  end

  local function entityFields(e)
    local deadRaw=getField(e,DEAD_F)
    return {
      h=num(getField(e,HP_F)),
      hb=num(getField(e,HB_F)),
      hs=num(getField(e,HS_F)),
      dead=isTrue(deadRaw),
      oid=num(getField(e,OID_F)),
    }
  end

  local function collect(room)
    local combat=type(rt)=="table" and rt.combat or nil
    local map,raw={},{}
    local function add(key,e)
      if type(e)~="table" then return end
      local ck=escKey(key)
      if ck=="" or map[ck] then return end
      map[ck]=entityFields(e)
      raw[ck]=e
    end
    local owns=nil
    if type(combat)=="table" then
      if type(combat.owns)=="function" then
        local ok,v=pcall(combat.owns,combat,room)
        owns=ok and v==true
      elseif combat.owns~=nil then
        owns=combat.owns==true
      end
    end
    if owns~=false and type(combat)=="table" and type(combat.debugEntities)=="function" then
      local ok,res=pcall(combat.debugEntities,combat)
      if ok and type(res)=="table" then
        local byKey=res
        if type(res.enemyByKey)=="table" then byKey=res.enemyByKey end
        for k,e in pairs(byKey) do add(k,e) end
        return map,raw
      end
    end
    local sync=type(rt)=="table" and rt.sync or nil
    local objByNet=type(sync)=="table" and sync.objByNet or nil
    local active=rawget(_G,"ActiveEnemies")
    local ekey=rawget(_G,"enemyKey")
    if type(objByNet)=="table" and type(active)=="table" then
      for netid,objId in pairs(objByNet) do
        local e=active[objId]
        if type(e)=="table" then
          local key=(type(ekey)=="table" and ekey[objId]) or netid
          add(key,e)
        end
      end
    end
    return map,raw
  end

  local function bossPhase(e)
    local p=getField(e,{"CurrentPhase","currentPhase","BossPhase","bossPhase","Phase","phase"})
    if type(p)=="function" then
      local ok,v=pcall(p,e)
      if ok then p=v end
    end
    if p==nil then return "?" end
    if type(p)=="number" then return fmtNum(p) end
    return clean(p,16)
  end

  local function bossInfo(room)
    local _,raw=collect(room)
    if raw==nil then return nil end
    local out={}
    for k,e in pairs(raw) do
      local flag=getField(e,{"IsBoss","isBoss"})
      if isTrue(flag) then
        local deadRaw=getField(e,DEAD_F)
        out[k]={phase=bossPhase(e),dead=isTrue(deadRaw)}
      end
    end
    return out
  end

  local function buildChunks(entities,tick)
    local tickStr=tostring(floor(num(tick)))
    local keys={}
    for k in pairs(entities) do keys[#keys+1]=k end
    table.sort(keys)
    local groups={}
    local cur=""
    for i=1,#keys do
      local k=keys[i]
      local e=entities[k]
      local rec=k..","..fmtNum(e.h)..","..fmtNum(e.hb)..","..fmtNum(e.hs)..","..(e.dead and "1" or "0")..","..fmtNum(e.oid)
      if #cur==0 then
        cur=rec
      elseif #cur+1+#rec<=CHUNK_BUDGET then
        cur=cur..";"..rec
      else
        groups[#groups+1]=cur
        cur=rec
      end
    end
    if #cur>0 then groups[#groups+1]=cur end
    if #groups==0 then groups[1]="" end
    local n=#groups
    local out={}
    for i=1,n do
      local msg="S1|"..tickStr.."|"..i.."/"..n.."|"..groups[i]
      if #msg>CHUNK_MAX then msg=truncateBytes(msg,CHUNK_MAX) end
      out[i]=msg
    end
    return out
  end

  local function parseChunk(msg)
    if type(msg)~="string" or #msg==0 or #msg>300 then return nil end
    local ts,a,b,payload=msg:match("^S1|(%-?%d+)|(%d+)/(%d+)|(.*)$")
    if not ts or not a or not b or payload==nil then return nil end
    local chunkTick=tonumber(ts)
    local idx=tonumber(a)
    local total=tonumber(b)
    if not chunkTick or not idx or not total then return nil end
    if total<1 or total>256 or idx<1 or idx>total then return nil end
    return idx,total,payload,chunkTick
  end

  local function parseRecords(payload)
    local out={}
    if payload=="" then return out end
    for rec in payload:gmatch("[^;]+") do
      local f={}
      for part in (rec..","):gmatch("([^,]*),") do f[#f+1]=part end
      if #f~=6 then return nil end
      local h=tonumber(f[2])
      local hb=tonumber(f[3])
      local hs=tonumber(f[4])
      local oid=tonumber(f[6])
      if f[1]=="" or not h or not hb or not hs or not oid then return nil end
      out[f[1]]={h=h,hb=hb,hs=hs,dead=(f[5]=="1" or f[5]=="true"),oid=oid}
    end
    return out
  end

  local function sameNum(a,b)
    return math.abs((a or 0)-(b or 0))<=EPS
  end

  local probe={closed=false,inCritical=false,critSeq=0,nowMs=0}

  function probe:reset()
    self.history={}
    self.histOrder={}
    self.pending={}
    self.pendingCount=0
    self.room=nil
    self.token=nil
    self.roomReady=false
    self.doorSig=nil
    self.boss={}
    self.bossDead={}
    self.boonSig=nil
    self.boonSet={}
    self.heroDead=nil
    self.runRef=nil
    self.lastCrit=nil
    self.lastState=nil
    self.diffState={}
    self.slowAt=nil
    self.inCritical=false
  end

  function probe:_log(level,mod,msg,critical)
    local logger=self.d
    if type(logger)~="table" or type(logger.log)~="function" then return false end
    local ok=pcall(logger.log,logger,level,mod,tostring(msg),critical==true)
    return ok
  end

  function probe:_emit(level,mod,msg,critical)
    if self.closed or self.inCritical then return false end
    if critical then self.lastCrit=mod..": "..clean(msg,120) end
    local before=self.critSeq
    local ok=self:_log(level,mod,msg,critical)
    if critical and ok and self.critSeq==before and not self.inCritical then
      self:critical()
    end
    return ok
  end

  function probe:_stateMessage()
    local inst=getInstance()
    local room=inst and inst.room or self.room or ""
    local token=inst and inst.token or self.token or ""
    local hero=getHero()
    local hp,dead=0,false
    if hero then
      local hpRaw=getField(hero,HP_F)
      local deadRaw=getField(hero,DEAD_F)
      hp=num(hpRaw)
      dead=isTrue(deadRaw) or (type(hpRaw)=="number" and hpRaw<=0)
    end
    local entStr=""
    local entCount=0
    local bi=nil
    if inst then
      local map,raw=collect(inst.room)
      if map then
        local keys={}
        for k in pairs(map) do keys[#keys+1]=k end
        table.sort(keys)
        entCount=#keys
        local parts={}
        for i=1,#keys do
          local k=keys[i]
          local e=map[k]
          parts[#parts+1]=k..":"..fmtNum(e.h).."/"..fmtNum(e.hb).."/"..fmtNum(e.hs).."/"..(e.dead and "1" or "0")
          if #parts>=8 then break end
        end
        entStr=table.concat(parts,",")
        if #keys>8 then entStr=entStr..",+"..tostring(#keys-8) end
      end
      if raw~=nil then
        bi={}
        for k,e in pairs(raw) do
          local flag=getField(e,{"IsBoss","isBoss"})
          if isTrue(flag) then
            local deadRaw=getField(e,DEAD_F)
            bi[k]={phase=bossPhase(e),dead=isTrue(deadRaw)}
          end
        end
      end
    end
    if bi==nil then
      bi={}
      for k,p in pairs(self.boss or {}) do bi[k]={phase=p,dead=false} end
    end
    local bkeys={}
    for k in pairs(bi) do bkeys[#bkeys+1]=k end
    table.sort(bkeys)
    local bparts={}
    for i=1,#bkeys do
      local k=bkeys[i]
      local v=bi[k]
      bparts[#bparts+1]=k..":"..tostring(v.phase)..(v.dead and "x" or "")
    end
    local bcount=0
    for _ in pairs(self.boonSet or {}) do bcount=bcount+1 end
    local msg="tick="..tostring(floor(tonumber(rt.frameSeq) or 0))..
      " room="..clean(room,32).." instance="..clean(token,32)..
      " host="..(isHost() and "1" or "0")..
      " hero="..fmtNum(hp).." dead="..(dead and "1" or "0")..
      " doors="..clean(self.doorSig or "",80)..
      " boons="..tostring(bcount)..
      " bosses="..table.concat(bparts,",")..
      " entities="..tostring(entCount).."["..entStr.."]"..
      " crit="..clean(self.lastCrit or "",80)
    if #msg>480 then msg=truncateBytes(msg,477).."..." end
    return msg
  end

  function probe:critical()
    if self.closed or self.inCritical then return false end
    self.inCritical=true
    self.critSeq=self.critSeq+1
    local ok,msg=pcall(function() return self:_stateMessage() end)
    if ok and type(msg)=="string" then
      self.lastState=msg
      self:_log("INFO","STATE",msg,false)
    end
    self.inCritical=false
    return ok
  end

  function probe:update(now)
    if self.closed then return end
    local t=tonumber(now)
    if finite(t) then self.nowMs=t else t=self.nowMs or 0 end
    if not isConnected() then
      self:reset()
      return
    end
    local inst=getInstance()
    if not inst then return end
    local run=rawget(_G,"CurrentRun")
    if self.runRef~=nil and self.runRef~=run then self:reset() end
    if self.runRef==nil then self.runRef=run end
    local room,token=inst.room,inst.token
    local oldRoom,oldToken=self.room,self.token
    local changed=false
    if self.room~=room or self.token~=token then
      self.history={}
      self.histOrder={}
      self.pending={}
      self.pendingCount=0
      self.diffState={}
      self.boss={}
      self.bossDead={}
      self.doorSig=nil
      self.roomReady=false
      self.room=room
      self.token=token
      changed=oldRoom~=nil
    end
    if not self.roomReady then
      self.doorSig=doorSignature()
      local bi=bossInfo(room)
      self.boss={}
      self.bossDead={}
      if bi then
        for k,v in pairs(bi) do
          self.boss[k]=v.phase
          self.bossDead[k]=v.dead
        end
      end
      if self.boonSig==nil then
        local names=boonNames()
        self.boonSig=table.concat(names,",")
        self.boonSet={}
        for i=1,#names do self.boonSet[names[i]]=true end
      end
      if self.heroDead==nil then
        local hd=heroDead()
        if hd~=nil then self.heroDead=hd end
      end
      self.slowAt=t
      self.roomReady=true
      if changed then
        self:_emit("INFO","ROOM","room "..clean(oldRoom,32).." -> "..clean(room,32).." token="..clean(token,32),true)
      end
      return
    end
    if self.slowAt==nil or t-self.slowAt>=SLOW_MS or t<self.slowAt then
    self.slowAt=t
    local ds=doorSignature()
    if ds~=self.doorSig then
      local old=self.doorSig
      self.doorSig=ds
      self:_emit("INFO","DOOR","door access "..clean(old,120).." -> "..clean(ds,120),true)
    end
    local names=boonNames()
    local sig=table.concat(names,",")
    if self.boonSig~=nil and sig~=self.boonSig then
      local oldSet=self.boonSet or {}
      local nowSet={}
      local added={}
      for i=1,#names do
        nowSet[names[i]]=true
        if not oldSet[names[i]] then added[#added+1]=names[i] end
      end
      local removed={}
      for n in pairs(oldSet) do
        if not nowSet[n] then removed[#removed+1]=n end
      end
      table.sort(removed)
      local parts={}
      if #added>0 then parts[#parts+1]="picked "..table.concat(added,",") end
      if #removed>0 then parts[#parts+1]="removed "..table.concat(removed,",") end
      self.boonSig=sig
      self.boonSet=nowSet
      if #parts>0 then self:_emit("INFO","BOON","boon "..table.concat(parts,"; "),true) end
    end
    local bi=bossInfo(room)
    if bi then
      for k,v in pairs(bi) do
        local old=self.boss[k]
        local oldDead=self.bossDead[k]
        self.boss[k]=v.phase
        self.bossDead[k]=v.dead
        if old==nil then
          self:_emit("INFO","BOSS","boss "..k.." spawn phase="..tostring(v.phase),true)
        elseif tostring(old)~=tostring(v.phase) then
          self:_emit("INFO","BOSS","boss "..k.." CurrentPhase "..tostring(old).." -> "..tostring(v.phase),true)
        end
        if v.dead and not oldDead then
          self:_emit("INFO","DEATH","boss dead "..k,true)
        end
      end
      for k in pairs(self.boss) do
        if bi[k]==nil then
          self.boss[k]=nil
          self.bossDead[k]=nil
        end
      end
    end
    end
    local dead,hp=heroDead()
    if dead~=nil then
      local old=self.heroDead
      if old==nil then
        self.heroDead=dead
      elseif dead~=old then
        self.heroDead=dead
        if dead then
          self:_emit("INFO","DEATH","hero dead hp="..fmtNum(hp),true)
        else
          self:_emit("INFO","DEATH","hero revived hp="..fmtNum(hp),true)
        end
      end
    end
  end

  function probe:capture(hostTick)
    if self.closed then return end
    local tick=tonumber(hostTick)
    if not finite(tick) then tick=tonumber(rt and rt.frameSeq) end
    if not finite(tick) then return end
    local inst=getInstance()
    if not inst then return end
    if self.room~=inst.room or self.token~=inst.token then
      self.history={}
      self.histOrder={}
      self.pending={}
      self.pendingCount=0
      self.diffState={}
      self.boss={}
      self.bossDead={}
      self.doorSig=nil
      self.slowAt=nil
      self.roomReady=false
      self.room=inst.room
      self.token=inst.token
    end
    local ents=collect(inst.room)
    if ents==nil then return end
    local chunks=buildChunks(ents,tick)
    if isHost() then
      local snap={tick=tick,room=inst.room,token=inst.token,entities=ents}
      if self.history[tick]==nil then self.histOrder[#self.histOrder+1]=tick end
      self.history[tick]=snap
      while #self.histOrder>HOST_HISTORY do
        local old=table.remove(self.histOrder,1)
        self.history[old]=nil
      end
      for i=1,#chunks do self:_emit("INFO","HOST_SNAP",chunks[i],false) end
    else
      for i=1,#chunks do self:_emit("INFO","SNAP",chunks[i],false) end
    end
  end

  function probe:_diff(snap,guest,tick,room,instance)
    local host=snap.entities or {}
    local items={}
    local function add(k,he,ge,text)
      local ho=he and fmtNum(he.oid) or "-"
      local go=ge and fmtNum(ge.oid) or "-"
      items[#items+1]={key=k,text=k.."(oid "..ho.."/"..go.."):"..text}
    end
    for k,he in pairs(host) do
      local ge=guest[k]
      if ge==nil then
        add(k,he,nil,"missing_on_guest")
      else
        local parts={}
        if not sameNum(he.h,ge.h) then parts[#parts+1]="Health "..fmtNum(he.h).."/"..fmtNum(ge.h) end
        if not sameNum(he.hb,ge.hb) then parts[#parts+1]="HealthBuffer "..fmtNum(he.hb).."/"..fmtNum(ge.hb) end
        if not sameNum(he.hs,ge.hs) then parts[#parts+1]="HitShields "..fmtNum(he.hs).."/"..fmtNum(ge.hs) end
        if he.dead~=ge.dead then parts[#parts+1]="IsDead "..(he.dead and "1" or "0").."/"..(ge.dead and "1" or "0") end
        if #parts>0 then add(k,he,ge,table.concat(parts,",")) end
      end
    end
    for k,ge in pairs(guest) do
      if host[k]==nil then add(k,nil,ge,"missing_on_host") end
    end
    local state=self.diffState
    local sameInst=type(state)=="table" and state.room==room and state.token==instance
    if not sameInst then
      state={room=room,token=instance,lastTick=nil,keys={}}
      self.diffState=state
    end
    local inOrder=state.lastTick==nil or tick>state.lastTick
    local prevKeys=state.keys or {}
    local curKeys={}
    local lines={}
    for i=1,#items do
      local item=items[i]
      curKeys[item.key]=true
      local persistent=inOrder and prevKeys[item.key]==true
      lines[#lines+1]=item.text..(persistent and " persistent" or " transient")
    end
    if inOrder then
      state.lastTick=tick
      state.keys=curKeys
    end
    if #lines==0 then return end
    table.sort(lines)
    local msg="tick="..tostring(tick).." room="..clean(room,32).." instance="..clean(instance,32).." "..table.concat(lines," | ")
    if #msg>460 then msg=truncateBytes(msg,457).."..." end
    self:_emit("WARN","DIFF",msg,false)
  end

  function probe:receive(hostTick,room,instance,message)
    if self.closed then return false end
    if type(hostTick)~="number" or not finite(hostTick) then return false end
    if type(room)~="string" or type(instance)~="string" or type(message)~="string" then return false end
    if not isHost() then return false end
    if #message==0 or #message>300 then return false end
    local inst=getInstance()
    if not inst then return false end
    if room~=inst.room or instance~=inst.token then return false end
    local idx,total,payload,chunkTick=parseChunk(message)
    if not idx or chunkTick~=hostTick then return false end
    local key=tostring(hostTick).."|"..room.."|"..instance
    local now=self.nowMs or 0
    for k,v in pairs(self.pending) do
      if k~=key and now>0 and v.at and now-v.at>PENDING_TTL then
        self.pending[k]=nil
        self.pendingCount=self.pendingCount-1
      end
    end
    local p=self.pending[key]
    if p==nil then
      p={parts={},got=0,total=total,at=now}
      self.pending[key]=p
      self.pendingCount=self.pendingCount+1
      if self.pendingCount>PENDING_MAX then
        local oldestK,oldestAt=nil,nil
        for k,v in pairs(self.pending) do
          if k~=key and (oldestAt==nil or (v.at or 0)<oldestAt) then
            oldestK,oldestAt=k,v.at or 0
          end
        end
        if oldestK then
          self.pending[oldestK]=nil
          self.pendingCount=self.pendingCount-1
        end
      end
    elseif p.total~=total then
      p.parts={}
      p.got=0
      p.total=total
      p.at=now
    end
    if p.parts[idx]==nil then
      p.parts[idx]=payload
      p.got=p.got+1
    end
    if p.got<p.total then return true end
    local parts={}
    for i=1,p.total do
      local part=p.parts[i]
      if part==nil then return true end
      parts[i]=part
    end
    self.pending[key]=nil
    self.pendingCount=self.pendingCount-1
    local guest=parseRecords(table.concat(parts))
    if not guest then return false end
    local snap=self.history[hostTick]
    if not snap or snap.room~=room or snap.token~=instance then return false end
    self:_diff(snap,guest,hostTick,room,instance)
    return true
  end

  function probe:close()
    if self.closed then return end
    self:reset()
    self.closed=true
  end

  probe.d=d
  probe.rt=rt
  probe:reset()
  probe.closed=false
  return probe
end

return M
