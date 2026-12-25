-- Panel.lua - HadesConnect 1.0.6 overlay panel snapshot builder (pure Lua 5.2).
-- Builds the plain table passed to HC.OverlaySetPanel (see SDS v0.2 / 轮2-A):
--   { generation, players, localPort, targetPort, retryMs, rttMs, state, role,
--     host, room, error, members = { {id,name,reason,hp,maxHp,alive,ttlMs}, ... } }
-- This module never touches native APIs, the network, or disk. Every lookup is
-- pcall-guarded so a partial stub cannot break the panel push.

local Panel = { version = "1.0.6" }

local function loadSibling(name)
  if type(ModRequire) == "function" then
    local ok, mod = pcall(function() return ModRequire(name) end)
    if ok and mod ~= nil then return mod end
  end
  local info = debug and debug.getinfo and debug.getinfo(1, "S")
  local src = info and info.source or ""
  local dir = "./"
  if type(src) == "string" and src:sub(1, 1) == "@" then
    local d = src:sub(2):match("^(.*[\\/])")
    if d ~= nil and d ~= "" then dir = d end
  end
  local f = loadfile(dir .. name)
  if f == nil then return nil end
  local ok, mod = pcall(f)
  if ok then return mod end
  return nil
end

local JoinReason = loadSibling("JoinReason.lua")
if type(JoinReason) ~= "table" then
  JoinReason = {
    text = function(raw) return tostring(raw or "") end,
    code = function(raw) return tostring(raw or "") end,
    effectiveRaw = function(a, b) return tostring(a or b or "") end,
  }
end

local HOST_MAX = 255
local TEXT_MAX = 64
local NAME_MAX = 24
local MAX_MEMBERS = 3
local MAX_PLAYERS = 4

-- Last confirmed roster seen while active, keyed by the net table. Loading
-- snapshots reuse it for waiting placeholders without touching net/sync/world.
local rosterCache = setmetatable({}, { __mode = "k" })

-- Failure fields observed when a map load starts, keyed by the runtime table.
-- After resumeAfterLoad the old fields are still present on rt; remembering
-- them here lets Panel avoid re-showing a pre-load failure as a live one.
local loadMemory = setmetatable({}, { __mode = "k" })

local function isFiniteNumber(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function toFinite(v)
  local n = tonumber(v)
  if isFiniteNumber(n) then return n end
  return nil
end

local function validPort(v, allowZero)
  local n = toFinite(v)
  if n == nil or n ~= math.floor(n) then return nil end
  local lo = allowZero and 0 or 1
  if n < lo or n > 65535 then return nil end
  return n
end

local function clampInt(v, lo, hi)
  local n = toFinite(v)
  if n == nil then return lo end
  n = math.floor(n + 0.5)
  if n < lo then n = lo elseif n > hi then n = hi end
  return n
end

-- ---------------------------------------------------------------------------
-- strict UTF-8 helpers (mirror native SanitizePlayerName)
-- ---------------------------------------------------------------------------
local function decodeUtf8(s, i)
  local b1 = s:byte(i)
  if not b1 then return nil end
  if b1 < 0x80 then return b1, i + 1 end
  local need, cp
  if b1 >= 0xC2 and b1 <= 0xDF then
    need, cp = 1, b1 - 0xC0
  elseif b1 >= 0xE0 and b1 <= 0xEF then
    need, cp = 2, b1 - 0xE0
  elseif b1 >= 0xF0 and b1 <= 0xF4 then
    need, cp = 3, b1 - 0xF0
  else
    return nil
  end
  local c1 = s:byte(i + 1)
  if not c1 or c1 < 0x80 or c1 > 0xBF then return nil end
  local c2, c3
  if need >= 2 then
    c2 = s:byte(i + 2)
    if not c2 or c2 < 0x80 or c2 > 0xBF then return nil end
  end
  if need >= 3 then
    c3 = s:byte(i + 3)
    if not c3 or c3 < 0x80 or c3 > 0xBF then return nil end
  end
  if need == 1 then
    cp = (b1 - 0xC0) * 0x40 + (c1 - 0x80)
  elseif need == 2 then
    if b1 == 0xE0 and c1 < 0xA0 then return nil end
    if b1 == 0xED and c1 >= 0xA0 then return nil end
    cp = (b1 - 0xE0) * 0x1000 + (c1 - 0x80) * 0x40 + (c2 - 0x80)
    if cp < 0x800 or (cp >= 0xD800 and cp <= 0xDFFF) then return nil end
  else
    if b1 == 0xF0 and c1 < 0x90 then return nil end
    if b1 == 0xF4 and c1 >= 0x90 then return nil end
    cp = (b1 - 0xF0) * 0x40000 + (c1 - 0x80) * 0x1000
      + (c2 - 0x80) * 0x40 + (c3 - 0x80)
    if cp < 0x10000 or cp > 0x10FFFF then return nil end
  end
  return cp, i + 1 + need
end

local function encodeUtf8(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + (cp % 0x40))
  end
  if cp < 0x10000 then
    return string.char(
      0xE0 + math.floor(cp / 0x1000),
      0x80 + (math.floor(cp / 0x40) % 0x40),
      0x80 + (cp % 0x40))
  end
  return string.char(
    0xF0 + math.floor(cp / 0x40000),
    0x80 + (math.floor(cp / 0x1000) % 0x40),
    0x80 + (math.floor(cp / 0x40) % 0x40),
    0x80 + (cp % 0x40))
end

local function isControlCp(cp)
  return cp < 0x20 or cp == 0x7F or (cp >= 0x80 and cp <= 0x9F)
end

local function isSpaceCp(cp)
  return cp == 0x20 or (cp >= 0x09 and cp <= 0x0D) or cp == 0x85
    or cp == 0xA0 or cp == 0x1680 or (cp >= 0x2000 and cp <= 0x200A)
    or cp == 0x2028 or cp == 0x2029 or cp == 0x202F or cp == 0x205F
    or cp == 0x3000
end

local function fallbackName(id)
  return "玩家 " .. tostring(id)
end

local function sanitizeName(raw, id)
  if type(raw) ~= "string" then return fallbackName(id) end
  local cps, i = {}, 1
  while i <= #raw do
    local cp, ni = decodeUtf8(raw, i)
    if cp == nil then return fallbackName(id) end
    if not isControlCp(cp) then cps[#cps + 1] = cp end
    i = ni
  end
  local a, b = 1, #cps
  while a <= b and isSpaceCp(cps[a]) do a = a + 1 end
  while b >= a and isSpaceCp(cps[b]) do b = b - 1 end
  local out, bytes = {}, 0
  for k = a, b do
    local enc = encodeUtf8(cps[k])
    if bytes + #enc > NAME_MAX then break end
    out[#out + 1] = enc
    bytes = bytes + #enc
  end
  local s = table.concat(out)
  if s == "" then return fallbackName(id) end
  return s
end

local function sanitizeText(raw, maxBytes)
  if type(raw) ~= "string" then return "" end
  local cps, i = {}, 1
  while i <= #raw do
    local cp, ni = decodeUtf8(raw, i)
    if cp == nil then return "" end
    if not isControlCp(cp) then cps[#cps + 1] = cp end
    i = ni
  end
  local a, b = 1, #cps
  while a <= b and isSpaceCp(cps[a]) do a = a + 1 end
  while b >= a and isSpaceCp(cps[b]) do b = b - 1 end
  local out, bytes = {}, 0
  for k = a, b do
    local enc = encodeUtf8(cps[k])
    if bytes + #enc > maxBytes then break end
    out[#out + 1] = enc
    bytes = bytes + #enc
  end
  return table.concat(out)
end

local function trim(s)
  if type(s) ~= "string" then return "" end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function isHiddenMap(name)
  return type(name) == "string" and (name == "DeathArea" or name:sub(1, 9) == "DeathArea")
end

local function resolveNow(rt, now)
  local n = toFinite(now)
  if n ~= nil then return n end
  if type(rt) == "table" then
    if type(rt.nowFn) == "function" then
      local ok, v = pcall(rt.nowFn)
      if ok and isFiniteNumber(toFinite(v)) then return toFinite(v) end
    end
    local tr = rt.transport
    if type(tr) == "table" and type(tr.now) == "function" then
      local ok, v = pcall(tr.now)
      if ok and isFiniteNumber(toFinite(v)) then return toFinite(v) end
    end
    local sync = rt.sync
    if type(sync) == "table" and isFiniteNumber(toFinite(sync.lastNow)) then
      return toFinite(sync.lastNow)
    end
  end
  local hc = rawget(_G, "HC")
  if type(hc) == "table" and type(hc.NetTime) == "function" then
    local ok, v = pcall(hc.NetTime)
    if ok and isFiniteNumber(toFinite(v)) then return toFinite(v) end
  end
  return 0
end

local function callMethod(obj, name, ...)
  if type(obj) ~= "table" or type(obj[name]) ~= "function" then return nil end
  local ok, a, b = pcall(obj[name], obj, ...)
  if not ok then return nil end
  return a, b
end

local function sameId(a, b)
  if a == nil or b == nil then return false end
  return tostring(a) == tostring(b)
end

local function netStateOf(net)
  local v = callMethod(net, "state")
  if type(v) == "string" and v ~= "" then return v end
  return "unknown"
end

-- True only when the local client can be identified in the roster and its own
-- entry explicitly says confirmed == false. Missing fields (legacy peers) and
-- missing local entries stay compatible with the old linked behavior.
local function localClientUnconfirmed(rt, net)
  if type(net) ~= "table" then return false end
  local plist = callMethod(net, "players")
  if type(plist) ~= "table" then return false end
  local sync = type(rt) == "table" and rt.sync or nil
  local peerId = callMethod(net, "peerId")
  local syncSelf = type(sync) == "table" and sync.selfId or nil
  local statusPlayerId = nil
  if type(sync) == "table" and type(sync.status) == "function" then
    local ok, st = pcall(sync.status, sync)
    if ok and type(st) == "table" then statusPlayerId = st.playerId end
  end
  local function confirmedIn(list, want)
    if want == nil then return nil end
    for key, pl in pairs(list) do
      if type(pl) == "table" then
        local id = toFinite(key)
        if id == nil or id ~= math.floor(id) or id < 1 or id > MAX_PLAYERS then
          id = toFinite(pl.playerId)
        end
        if sameId(id, want) or sameId(pl.playerId, want) then
          return pl.confirmed
        end
      end
    end
    return nil
  end
  local c = confirmedIn(plist, peerId)
  if c ~= nil then return c == false end
  c = confirmedIn(plist, syncSelf)
  if c ~= nil then return c == false end
  c = confirmedIn(plist, statusPlayerId)
  if c ~= nil then return c == false end
  for _, pl in pairs(plist) do
    if type(pl) == "table" and pl.self == true then
      return pl.confirmed == false
    end
  end
  return false
end

local function isLiveNetState(netState)
  return netState == "hosting" or netState == "connected"
    or netState == "connecting" or netState == "reconnecting"
end

-- True when the runtime still carries the failure fields captured at the
-- start of the last load and no new attempt (intent / activeTarget / reasons)
-- has replaced them. Used only to suppress that stale failure after resume.
local function staleAfterLoad(rt, netState)
  if type(rt) ~= "table" or rt.phase == "loading" then return false end
  if type(rt.intent) == "table" then return false end
  if isLiveNetState(netState) then return false end
  local mem = loadMemory[rt]
  if type(mem) ~= "table" or mem.target == nil then return false end
  if rt.activeTarget ~= mem.target then return false end
  if rt.lastRejectCode ~= mem.reject then return false end
  if rt.lastClosedReason ~= mem.closed then return false end
  return true
end

local function deriveState(rt, netState)
  local phase = rt.phase
  if phase == "stopped" then return "closed" end
  if phase == "loading" then
    -- Main.start starts with loadGen=0 before the first walkable map exists:
    -- that is waiting for the map (等待进图), not a room transition. Ordinary
    -- doors increment loadGen in pauseForLoad and show the 正在换房 state.
    if rt.loadGen == 0 then return "waiting_map" end
    return "loading"
  end
  local intent = type(rt.intent) == "table" and rt.intent or nil
  local mapReady = (phase == nil or phase == "ready") and rt.inMap ~= false
  if intent ~= nil and not mapReady then return "waiting_map" end
  if rt.uiPhase == "waiting_map" then return "waiting_map" end
  if not mapReady then return "loading" end
  if staleAfterLoad(rt, netState) then return "idle" end
  if netState == "hosting" then return "hosting" end
  if netState == "connected" then
    if localClientUnconfirmed(rt, rt.net) then return "connecting" end
    return "connected"
  end
  local ui = rt.uiPhase
  if ui == "rate_limited" or ui == "retry_wait" then return "reconnecting" end
  if netState == "reconnecting" then return "reconnecting" end
  if netState == "connecting" or ui == "connecting" then return "connecting" end
  if ui == "disconnected" then return "disconnected" end
  if netState == "closed" then return "closed" end
  if type(rt.activeTarget) == "table"
    and (rt.lastRejectCode ~= nil or rt.lastClosedReason ~= nil) then
    return "disconnected"
  end
  if ui == "connected" then return "connected" end
  if ui == "off" then return "idle" end
  if netState == "idle" then return "idle" end
  return "idle"
end

local function deriveRole(rt, cfg, net, state, target)
  if state == "closed" or state == "idle" then return "off" end
  local netRole = net.role
  if netRole == "host" then return "host" end
  if netRole == "client" or netRole == "join" then return "join" end
  if state == "hosting" then return "host" end
  local kind = type(target) == "table" and target.kind or nil
  if kind == "host" then return "host" end
  if kind == "join" then return "join" end
  if state == "connecting" or state == "connected" or state == "reconnecting" then
    return "join"
  end
  local cr = cfg.role
  if cr == "host" then return "host" end
  if cr == "join" or cr == "client" then return "join" end
  return "off"
end

local function deriveError(rt, state, netState)
  if state == "connected" or state == "hosting" or state == "waiting_map"
    or state == "loading" or state == "idle" then
    return ""
  end
  -- A new dial with intent is in flight: do not show the previous dial's
  -- failure. Connected-but-local-unconfirmed also counts as connecting and
  -- must hide the old reason. A bare netState=connecting without either keeps
  -- the legacy error surface used by the candidate panel tests.
  if state == "connecting" then
    if type(rt.intent) == "table" or netState == "connected" then return "" end
  end
  local code = rt.lastRejectCode
  if code == nil or tostring(code) == "" then
    local cr = rt.lastClosedReason
    if cr ~= nil and tostring(cr) ~= "" then
      local s = tostring(cr)
      if s:sub(1, 9) == "rejected:" then s = s:sub(10) end
      if s == "local_close" or s == "stop" or s == "running_false" then s = "" end
      if s == "rate_limit_exhausted" then s = "RATE_LIMITED" end
      code = s
    end
  end
  if code == nil or tostring(code) == "" then return "" end
  return sanitizeText(tostring(code), TEXT_MAX)
end

local function deriveRetryMs(rt, state, t)
  local intent = type(rt.intent) == "table" and rt.intent or nil
  if intent == nil then return 0 end
  local ui = rt.uiPhase
  local untilMs
  if ui == "rate_limited" then
    untilMs = toFinite(intent.cooldownUntil) or toFinite(intent.nextAttemptAt)
  elseif ui == "retry_wait" then
    untilMs = toFinite(intent.nextAttemptAt)
  elseif state == "reconnecting" then
    untilMs = toFinite(intent.nextAttemptAt) or toFinite(intent.cooldownUntil)
  end
  if untilMs == nil then return 0 end
  local diff = untilMs - t
  if diff <= 0 then return 0 end
  local ms = math.ceil(diff)
  if ms < 0 then ms = 0 end
  return ms
end

local function deriveTarget(rt, cfg, net, state)
  local target = type(rt.activeTarget) == "table" and rt.activeTarget
    or (type(rt.intent) == "table" and rt.intent or nil)
  local kind = type(target) == "table" and target.kind or nil
  local host, port
  if kind == "join" then
    host = trim(target.host)
    port = validPort(target.port, false)
  elseif target == nil and (net.role == "client")
    and (state == "connecting" or state == "connected" or state == "reconnecting") then
    host = trim(cfg.host)
    port = validPort(cfg.port, false)
  end
  if type(host) ~= "string" or host == "" or port == nil then return "", 0 end
  host = sanitizeText(host, HOST_MAX)
  if host == "" then return "", 0 end
  return host, port
end

local function localPortOf(net)
  local v = callMethod(net, "observedPort")
  local p = validPort(v, false)
  if p ~= nil then return p end
  local hc = rawget(_G, "HC")
  if type(hc) == "table" and type(hc.NetPort) == "function" then
    local ok, n = pcall(hc.NetPort)
    if ok then
      p = validPort(n, false)
      if p ~= nil then return p end
    end
  end
  return 0
end

local function rttOf(net)
  local v = callMethod(net, "rttMs")
  local n = toFinite(v)
  if n == nil or n < 0 then return -1 end
  return n
end

local function normalizeVitals(hp, maxHp)
  local h, m = toFinite(hp), toFinite(maxHp)
  if h == nil or m == nil or h < 0 or m <= 0 or h > m then
    return 0, 0, false
  end
  return h, m, true
end

-- Ask Sync for the freshest real receive timestamp (never interpolated time).
local function memberState(sync, pid, t)
  if type(sync) == "table" then
    if type(sync.panelState) == "function" then
      local ok, st = pcall(sync.panelState, sync, pid, t)
      if ok and type(st) == "table" then return st end
    end
    if type(sync.remoteState) == "function" then
      local ok, r = pcall(sync.remoteState, sync, pid, t)
      if ok and type(r) == "table" then
        local out = { reason = "waiting", hp = 0, maxHp = 0, alive = true,
          ttlMs = 0, room = r.room, recvMs = r.recvMs }
        if r.stale == true then return out end
        local room = r.room
        if type(room) ~= "string" or room == "" then return out end
        if isHiddenMap(room) then out.reason = "hidden"; return out end
        local recvMs = toFinite(r.recvMs)
        if recvMs == nil then return out end
        local staleMs = toFinite(sync.staleMs) or 500
        local age = t - recvMs
        if age > staleMs then return out end
        local ttl = recvMs + staleMs - t
        if ttl < 0 then ttl = 0 elseif ttl > 500 then ttl = 500 end
        ttl = math.floor(ttl + 0.5)
        if ttl <= 0 then ttl = 1 end
        out.ttlMs = ttl
        if sync.hostRoom ~= nil and sync.hostRoom ~= "" and room ~= sync.hostRoom then
          out.reason = "other"; return out
        end
        local hp, maxHp, valid = normalizeVitals(r.hp, r.maxHp)
        if valid then
          out.reason = "ok"; out.hp = hp; out.maxHp = maxHp
          out.alive = r.alive ~= false
        else
          out.reason = "unknown"; out.alive = true
        end
        return out
      end
    end
  end
  return { reason = "waiting", hp = 0, maxHp = 0, alive = true, ttlMs = 0, room = "" }
end

local function collectMembers(rt, net, sync, state, t, active, localHidden, statusRoom)
  local snapMembers = {}
  if type(net) ~= "table" then return snapMembers end
  local plist = callMethod(net, "players")
  if type(plist) ~= "table" then return snapMembers end
  local peerId = callMethod(net, "peerId")
  local syncSelf = type(sync) == "table" and sync.selfId or nil
  local statusPlayerId = nil
  if type(sync) == "table" and type(sync.status) == "function" then
    local ok, st = pcall(sync.status, sync)
    if ok and type(st) == "table" then statusPlayerId = st.playerId end
  end
  local ids, seen = {}, {}
  for key, pl in pairs(plist) do
    if type(pl) == "table" then
      local id = toFinite(key)
      if id ~= nil and id == math.floor(id) and id >= 1 and id <= MAX_PLAYERS then
        id = math.floor(id)
        if not seen[id] then
          seen[id] = true
          ids[#ids + 1] = id
        end
      end
    end
  end
  table.sort(ids)
  for i = 1, #ids do
    local id = ids[i]
    local pl = plist[id]
    if pl == nil then pl = plist[tostring(id)] end
    if type(pl) == "table" and pl.connected ~= false and pl.confirmed ~= false then
      local self = pl.self == true or sameId(id, peerId) or sameId(id, syncSelf)
        or sameId(id, statusPlayerId)
      if not self then
        local name = sanitizeName(pl.name, id)
        local m = { id = id, name = name, reason = "waiting",
          hp = 0, maxHp = 0, alive = true, ttlMs = 0 }
        if active then
          if localHidden then
            m.reason = "hidden"
          else
            local st = memberState(sync, id, t)
            local reason = tostring(st.reason or "waiting")
            local ttl = clampInt(st.ttlMs, 0, 500)
            if (reason == "ok" or reason == "unknown" or reason == "other")
              and ttl <= 0 then
              reason = "waiting"
            end
            if reason == "ok" or reason == "unknown" then
              local hp, maxHp, valid = normalizeVitals(st.hp, st.maxHp)
              local room = type(st.room) == "string" and st.room or ""
              if statusRoom ~= nil and statusRoom ~= "" and room ~= ""
                and room ~= statusRoom then
                reason = "other"
                m.hp, m.maxHp = 0, 0
              elseif reason == "ok" and valid then
                m.hp, m.maxHp = hp, maxHp
                m.alive = st.alive ~= false
              else
                reason = "unknown"
                m.hp, m.maxHp = 0, 0
                m.alive = true
              end
            end
            if reason == "other" then
              m.hp, m.maxHp, m.alive = 0, 0, true
              m.ttlMs = ttl
            elseif reason == "hidden" then
              m.hp, m.maxHp, m.alive, m.ttlMs = 0, 0, true, 0
            elseif reason == "unknown" then
              m.ttlMs = ttl
            elseif reason == "ok" then
              m.ttlMs = ttl
            else
              m.reason = "waiting"
              m.hp, m.maxHp, m.alive, m.ttlMs = 0, 0, true, 0
            end
            m.reason = reason
          end
        elseif localHidden then
          m.reason = "hidden"
        end
        snapMembers[#snapMembers + 1] = m
        if #snapMembers >= MAX_MEMBERS then break end
      end
    end
  end
  return snapMembers
end

local function playerCountOf(net, plist)
  local cc = callMethod(net, "confirmedCount")
  local n = toFinite(cc)
  if n ~= nil then return clampInt(n, 0, MAX_PLAYERS) end
  if type(plist) ~= "table" then return 0 end
  local count = 0
  for _, pl in pairs(plist) do
    if type(pl) == "table" and pl.connected ~= false and pl.confirmed ~= false then
      count = count + 1
    end
  end
  if count < 0 then count = 0 elseif count > MAX_PLAYERS then count = MAX_PLAYERS end
  return count
end

function Panel.build(rt, now)
  rt = type(rt) == "table" and rt or {}
  local t = resolveNow(rt, now)
  local cfg = type(rt.cfg) == "table" and rt.cfg or {}
  local net = type(rt.net) == "table" and rt.net or {}
  local sync = type(rt.sync) == "table" and rt.sync or nil
  local netState = netStateOf(net)
  local state = deriveState(rt, netState)
  local intent = type(rt.intent) == "table" and rt.intent or nil
  local targetForRole = type(rt.activeTarget) == "table" and rt.activeTarget or intent
  local role = deriveRole(rt, cfg, net, state, targetForRole)

  local loadingGate = rt.phase == "loading"
  if loadingGate then
    loadMemory[rt] = {
      target = rt.activeTarget,
      reject = rt.lastRejectCode,
      closed = rt.lastClosedReason,
    }
  end

  -- While the game is loading, refresh only static state: never call
  -- net:players() / sync.status() or any world API. Confirmed names come from
  -- the last active roster cache and stay as waiting placeholders. The
  -- startup wait-for-map snapshot (phase loading, loadGen 0) uses the same
  -- gated branch so it never reads the not-yet-created world.
  if state == "loading" or (loadingGate and state == "waiting_map") then
    local cached = rosterCache[net]
    local players = cached and cached.players or 0
    local members = {}
    local src = cached and cached.members or {}
    for i = 1, #src do
      if i > MAX_MEMBERS then break end
      members[i] = { id = src[i].id, name = src[i].name, reason = "waiting",
        hp = 0, maxHp = 0, alive = true, ttlMs = 0 }
    end
    -- Loading is an invalidation snapshot: drop the old connection target
    -- and keep only the role plus confirmed roster placeholders.
    local host, targetPort = "", 0
    local generation = toFinite(rt.gen)
    if generation == nil or generation < 0 then generation = 0 end
    generation = math.floor(generation)
    return {
      generation = generation,
      players = players,
      localPort = 0,
      targetPort = targetPort,
      retryMs = 0,
      rttMs = -1,
      state = state,
      role = role,
      host = host,
      room = "",
      error = "",
      errorText = "",
      reasonCode = "",
      members = members,
    }
  end

  local status, st = nil, nil
  if sync ~= nil and type(sync.status) == "function" then
    local ok, v = pcall(sync.status, sync)
    if ok and type(v) == "table" then status = v; st = v end
  end
  local localRoom = nil
  if st ~= nil then
    local rm = st.mapName
    if type(rm) ~= "string" or rm == "" then rm = st.room end
    if type(rm) == "string" and rm ~= "" then localRoom = rm end
  end
  local localHidden = (st ~= nil and st.isHidden == true) or isHiddenMap(localRoom)
  local statusRoom = nil
  if localRoom ~= nil and not isHiddenMap(localRoom) then
    localRoom = sanitizeText(localRoom, TEXT_MAX)
    if localRoom ~= "" then statusRoom = localRoom end
  end

  local mapReady = (rt.phase == nil or rt.phase == "ready") and rt.inMap ~= false
  local active = (state == "hosting" or state == "connected") and mapReady

  local plist = callMethod(net, "players")
  local players = playerCountOf(net, plist)
  local members = collectMembers(rt, net, sync, state, t, active, localHidden, statusRoom)
  if active and type(rt.net) == "table" then
    local saved = { players = players, members = {} }
    for i = 1, #members do
      saved.members[i] = { id = members[i].id, name = members[i].name }
    end
    rosterCache[rt.net] = saved
  end

  local host, targetPort = "", 0
  if state ~= "closed" and state ~= "idle" then
    host, targetPort = deriveTarget(rt, cfg, net, state)
  end
  local localPort = 0
  if state ~= "closed" then localPort = localPortOf(net) end
  local rttMs = -1
  if state == "hosting" or state == "connected"
    or state == "connecting" or state == "reconnecting" then
    rttMs = rttOf(net)
  end
  local retryMs = deriveRetryMs(rt, state, t)
  local errorCode = deriveError(rt, state, netState)
  local errorText = ""
  local reasonCode = ""
  if errorCode ~= "" then
    local raw = JoinReason.effectiveRaw(rt.lastRejectCode, rt.lastClosedReason)
    if raw == "" then raw = errorCode end
    errorText = sanitizeText(tostring(JoinReason.text(raw) or ""), TEXT_MAX)
    reasonCode = sanitizeText(tostring(JoinReason.code(raw) or ""), TEXT_MAX)
  end
  local room = ""
  if (state == "hosting" or state == "connected") and statusRoom ~= nil then
    room = statusRoom
  end
  local generation = toFinite(rt.gen)
  if generation == nil or generation < 0 then generation = 0 end
  generation = math.floor(generation)

  return {
    generation = generation,
    players = players,
    localPort = localPort,
    targetPort = targetPort,
    retryMs = retryMs,
    rttMs = rttMs,
    state = state,
    role = role,
    host = host,
    room = room,
    error = errorCode,
    errorText = errorText,
    reasonCode = reasonCode,
    members = members,
  }
end

function Panel.validPort(v, allowZero)
  return validPort(v, allowZero)
end

function Panel.sanitizeName(name, id)
  return sanitizeName(name, id)
end

function Panel.sanitizeText(raw, maxBytes)
  return sanitizeText(raw, maxBytes or TEXT_MAX)
end

return Panel
