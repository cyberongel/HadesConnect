-- Overlay.lua - HadesConnect beta 1.0.1 native overlay bridge (pure Lua 5.2).
-- Owns the overlay state machine that used to live inside Main.lua:
--   * install(rt) records rt/cfg, registers the native config and starts the
--     overlay window;
--   * update(rt, now, force) drains <=4 UI commands from HC.OverlayPoll, applies
--     host/join/close to rt.net, then pushes a throttled status line;
--   * pushOverlay collects net state and calls the 7-argument native
--     HC.OverlaySetStatus(state, role, players, rttMs|nil, remote, logLine, port);
--   * stop()/OverlayStop() tears down the native window and HC.OverlayState.
-- Module state lives in S, published as HC.OverlayState while installed. No new
-- globals are created (only fields on the existing HC table). Every native / net
-- call is pcall-guarded so an old bridge without Overlay* functions degrades.

local Overlay = { version = "1.0.6" }

local LOG_LINE_MAX = 160
local DEFAULT_REFRESH_MS = 200
local PANEL_REFRESH_MS = 100
local DEFAULT_PORT = 27015
local DEFAULT_HOST = "127.0.0.1"
local DEFAULT_NAME = "player"

local S = {
  installed = false, available = false, rt = nil, cfg = nil,
  host = DEFAULT_HOST, port = DEFAULT_PORT, name = DEFAULT_NAME,
  refreshMs = DEFAULT_REFRESH_MS,
  lastSig = nil, lastPushAt = nil, lastUpdate = nil, lastStatus = nil,
  cmdCount = 0, warned = false, pushWarned = false, fallbackNow = 0,
  cmdLogAt = {},
  -- 1.0.6 panel state: once a new snapshot succeeds the panel source is
  -- locked to Panel.lua; the legacy 7-arg cache is kept separately and is
  -- never read back into the panel snapshot.
  panelLocked = false, compat = nil, lastPanel = nil, lastPanelAt = nil,
  lastPanelKey = nil, lastPanelPushAt = nil, panelWarned = false, hcRef = nil,
  loadingSnapshot = nil,
}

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

local Panel = loadSibling("Panel.lua")
local GamePanel = loadSibling("GamePanel.lua")
local JoinReason = loadSibling("JoinReason.lua")
if type(JoinReason) ~= "table" then
  JoinReason = {
    text = function(raw) return tostring(raw or "") end,
    code = function(raw) return tostring(raw or "") end,
    effectiveRaw = function(a, b) return tostring(a or b or "") end,
  }
end

local function truncateUtf8(s, maxBytes)
  s = tostring(s or "")
  if #s <= maxBytes then return s end
  local cut = maxBytes
  while cut > 0 do
    local b = s:byte(cut + 1)
    if b == nil or b < 0x80 or b >= 0xC0 then break end
    cut = cut - 1
  end
  if cut < 1 then return "" end
  return s:sub(1, cut)
end

local function reasonRawFor(rt, phase)
  if type(rt) ~= "table" then return "" end
  local raw = JoinReason.effectiveRaw(rt.lastRejectCode, rt.lastClosedReason)
  if raw == "" and (phase == "rate_limited" or phase == "retry_wait") then
    if phase == "rate_limited" then raw = "RATE_LIMITED" end
  end
  return raw
end

local function hasPanelApi(hc)
  return type(hc) == "table" and type(hc.OverlaySetPanel) == "function"
    and type(Panel) == "table" and type(Panel.build) == "function"
end

local function hcOverlay()
  local hc = rawget(_G, "HC")
  if type(hc) ~= "table" then return nil end
  return hc
end

local function hasOverlayApi(hc)
  if type(hc) ~= "table" then return false end
  return type(hc.OverlayStart) == "function"
    and type(hc.OverlaySetConfig) == "function"
    and type(hc.OverlaySetStatus) == "function"
    and type(hc.OverlayStop) == "function"
end

local olog

local function gpInstall(rt)
  if type(GamePanel) ~= "table" or type(GamePanel.install) ~= "function" then return false end
  local ok, res = pcall(GamePanel.install, rt)
  if not ok then
    if not S.gpWarned then
      S.gpWarned = true
      olog(rt, "game panel install failed: " .. tostring(res))
    end
    return false
  end
  return res == true
end

local function gpUpdate(rt, t, force)
  if type(GamePanel) ~= "table" or type(GamePanel.update) ~= "function" then return false end
  local ok, res = pcall(GamePanel.update, rt, t, force and true or false)
  if not ok then
    if not S.gpWarned then
      S.gpWarned = true
      olog(rt, "game panel update failed: " .. tostring(res))
    end
    return false
  end
  return res == true
end

local function gpClear(reason)
  if type(GamePanel) ~= "table" or type(GamePanel.clear) ~= "function" then return false end
  local ok, res = pcall(GamePanel.clear, reason)
  if not ok then
    if not S.gpWarned then
      S.gpWarned = true
      olog(S.rt, "game panel clear failed: " .. tostring(res))
    end
    return false
  end
  return res == true
end

local function gpStop()
  if type(GamePanel) ~= "table" then return false end
  local fn = GamePanel.stop or GamePanel.uninstall or GamePanel.clear
  if type(fn) ~= "function" then return false end
  local ok, res = pcall(fn)
  if not ok then
    if not S.gpWarned then
      S.gpWarned = true
      olog(S.rt, "game panel stop failed: " .. tostring(res))
    end
    return false
  end
  return res == true
end

function olog(rt, msg)
  msg = tostring(msg)
  if type(rt) == "table" and type(rt.log) == "function" then
    pcall(rt.log, msg)
    return
  end
  local hc = hcOverlay()
  if type(hc) == "table" and type(hc.Log) == "function" then
    pcall(hc.Log, "[HadesConnect][Overlay] " .. msg)
  end
end

local function validPort(v, allowZero)
  local n = tonumber(v)
  if n == nil or n ~= n or n == math.huge or n == -math.huge then return nil end
  if n ~= math.floor(n) then return nil end
  local lo = allowZero and 0 or 1
  if n < lo or n > 65535 then return nil end
  return n
end

local function fallbackPort(rt)
  local cfg = type(rt) == "table" and type(rt.cfg) == "table" and rt.cfg or nil
  local p = cfg and validPort(cfg.port, false) or nil
  if p ~= nil then return p end
  return DEFAULT_PORT
end

local function trim(s)
  s = tostring(s or "")
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function isNewRuntime(rt)
  if type(rt) ~= "table" then return false end
  if rt.co2Overlay == true then return true end
  return rt.uiPhase ~= nil or rt.intent ~= nil or rt.activeTarget ~= nil
    or rt.lastRejectCode ~= nil or rt.lastClosedReason ~= nil or rt.duplicateClicks ~= nil
end

local function throttleLog(rt, t, key, msg, intervalMs)
  local map = S.cmdLogAt
  if type(map) ~= "table" then map = {}; S.cmdLogAt = map end
  local last = map[key]
  intervalMs = tonumber(intervalMs) or 1000
  if type(last) == "number" and type(t) == "number" and t >= last and (t - last) < intervalMs then
    return false
  end
  map[key] = t
  olog(rt, msg)
  return true
end

local function resolveNow(rt, now)
  local n = tonumber(now)
  if n ~= nil and n == n and n ~= math.huge and n ~= -math.huge then return n end
  if type(rt) == "table" then
    if type(rt.nowFn) == "function" then
      local ok, v = pcall(rt.nowFn)
      if ok then
        n = tonumber(v)
        if n ~= nil and n == n and n ~= math.huge and n ~= -math.huge then return n end
      end
    end
    local tr = rt.transport
    if type(tr) == "table" and type(tr.now) == "function" then
      local ok, v = pcall(tr.now)
      if ok then
        n = tonumber(v)
        if n ~= nil and n == n and n ~= math.huge and n ~= -math.huge then return n end
      end
    end
  end
  local hc = hcOverlay()
  if type(hc) == "table" and type(hc.NetTime) == "function" then
    local ok, v = pcall(hc.NetTime)
    if ok then
      n = tonumber(v)
      if n ~= nil and n == n then return n end
    end
  end
  S.fallbackNow = (S.fallbackNow or 0) + (S.refreshMs or DEFAULT_REFRESH_MS)
  return S.fallbackNow
end

local function OverlayStart(visible)
  local hc = hcOverlay()
  if type(hc) ~= "table" or type(hc.OverlayStart) ~= "function" then
    return nil, "NO_OVERLAY_API"
  end
  if visible == nil then visible = true end
  local r = table.pack(pcall(hc.OverlayStart, visible and true or false))
  if r[1] then return r[2], r[3] end
  return nil, tostring(r[2])
end

local function OverlaySetConfig(host, port, name)
  local hc = hcOverlay()
  if type(hc) ~= "table" or type(hc.OverlaySetConfig) ~= "function" then
    return false, "NO_OVERLAY_API"
  end
  host = tostring(host or DEFAULT_HOST)
  if host == "" then host = DEFAULT_HOST end
  local p = validPort(port, true) or DEFAULT_PORT
  name = tostring(name or DEFAULT_NAME)
  local ok, err = pcall(hc.OverlaySetConfig, host, p, name)
  if ok then return true end
  return false, tostring(err)
end

local function OverlaySetStatus(state, role, players, rttMs, remote, logLine, localPort)
  local hc = hcOverlay()
  if type(hc) ~= "table" or type(hc.OverlaySetStatus) ~= "function" then
    return false, "NO_OVERLAY_API"
  end
  -- Exactly 7 arguments; rttMs keeps an explicit nil slot when unknown.
  local ok, err = pcall(hc.OverlaySetStatus, state, role, players, rttMs, remote, logLine, localPort)
  if ok then return true end
  return false, tostring(err)
end

local function pushOverlayLegacy(rt, now, force)
  rt = type(rt) == "table" and rt or S.rt
  if not S.installed or not S.available or type(rt) ~= "table" then return false end
  local hc = hcOverlay()
  if type(hc) ~= "table" or type(hc.OverlaySetStatus) ~= "function" then return false end
  local net = type(rt.net) == "table" and rt.net or {}
  local cfg = type(rt.cfg) == "table" and rt.cfg or (type(S.cfg) == "table" and S.cfg or {})
  local gated = type(rt.phase) == "string" and (rt.phase ~= "ready" or rt.inMap == false)
  local t = resolveNow(rt, now)

  local state = "unknown"
  if type(net.state) == "function" then
    local ok, v = pcall(net.state, net)
    if ok and v ~= nil then state = tostring(v) end
  end

  local role
  if net.role == "host" then role = "host"
  elseif net.role == "client" then role = "join"
  else role = tostring(cfg.role or "off") end

  local playerCount, remotes = 0, {}
  if not gated then
    if type(net.players) == "function" then
      local ok, plist = pcall(net.players, net)
      if ok and type(plist) == "table" then
        local ids = {}
        for id, pl in pairs(plist) do
          if type(pl) == "table" then ids[#ids + 1] = id end
        end
        table.sort(ids, function(a, b) return tostring(a) < tostring(b) end)
        for i = 1, #ids do
          local id = ids[i]
          local pl = plist[id]
          -- confirmed==false peers are not in the session yet; a missing
          -- field is an old stub and counts as confirmed (OVL-015/032).
          if pl.connected ~= false and pl.confirmed ~= false then
            playerCount = playerCount + 1
            if not pl.self then
              local nm = pl.name
              if nm == nil or tostring(nm) == "" then nm = "player" .. tostring(id) end
              remotes[#remotes + 1] = tostring(nm)
            end
          end
        end
      end
    end
    if type(net.confirmedCount) == "function" then
      local okc, cc = pcall(net.confirmedCount, net)
      if okc and type(cc) == "number" and cc == cc and cc >= 0 then
        playerCount = math.floor(cc)
      end
    end
  end
  local remote = table.concat(remotes, ",")

  -- Lightweight room hint: when the host and this client stand in different
  -- rooms, show it in the status panel so the player knows it is not a
  -- disconnect, just separate rooms (enemy intents are paused meanwhile).
  local roomInfo = ""
  local myRoomName, hostRoomName = nil, nil
  local sync = type(rt.sync) == "table" and rt.sync or nil
  if not gated and sync ~= nil and type(sync.status) == "function" then
    local ok, st = pcall(sync.status, sync)
    if ok and type(st) == "table" then
      local rm = st.mapName
      if type(rm) ~= "string" or rm == "" then rm = st.room end
      if type(rm) == "string" and rm ~= "" then myRoomName = rm end
      if type(st.hostRoom) == "string" and st.hostRoom ~= "" then
        hostRoomName = st.hostRoom
      elseif st.sameRoom == true and myRoomName ~= nil then
        hostRoomName = myRoomName
      end
      if type(st.hostRoom) == "string" and st.hostRoom ~= ""
        and st.sameRoom == false then
        roomInfo = "room host=" .. tostring(st.hostRoom) .. " you=" .. tostring(st.room or "?")
      end
    end
  end
  if roomInfo ~= "" then
    if remote ~= "" then remote = remote .. " | " .. roomInfo else remote = roomInfo end
  end

  local rtt = nil
  if not gated and type(net.rttMs) == "function" then
    local ok, v = pcall(net.rttMs, net)
    if ok and type(v) == "number" and v == v then rtt = v end
  end

  local localPort = nil
  if not gated and type(net.observedPort) == "function" then
    local ok, v = pcall(net.observedPort, net)
    if ok and type(v) == "number" and v == v and v > 0 then localPort = math.floor(v) end
  end
  if localPort == nil and type(hc.NetPort) == "function" then
    local ok, v = pcall(hc.NetPort)
    if ok and type(v) == "number" and v == v and v > 0 then localPort = math.floor(v) end
  end
  if localPort == nil then
    local cp = validPort(cfg.port, false)
    if cp == nil then cp = S.port or DEFAULT_PORT end
    localPort = cp
  end

  local logLine = ""
  local reasonText = ""
  if isNewRuntime(rt) then
    local phase = tostring(rt.uiPhase or "off")
    local intent = type(rt.intent) == "table" and rt.intent or nil
    local target = intent or (type(rt.activeTarget) == "table" and rt.activeTarget or nil)
    local function renderTarget(tb)
      if type(tb) ~= "table" then return nil, nil end
      local k = tostring(tb.kind or "")
      if k == "host" then
        local p = validPort(tb.port, false) or validPort(cfg.port, false)
        if p == nil then return "host", nil end
        return "host", tostring(p)
      elseif k == "join" then
        local h = trim(tb.host)
        if h == "" then h = trim(cfg.host) end
        if h == "" then h = "?" end
        local p = validPort(tb.port, false) or validPort(cfg.port, false)
        return "join", h .. ":" .. tostring(p or "?")
      end
      return nil, nil
    end
    if phase == "rate_limited" then
      local cd = 0
      if intent ~= nil and tonumber(intent.cooldownUntil) ~= nil then
        cd = (tonumber(intent.cooldownUntil) - t) / 1000
      end
      if cd < 0 then cd = 0 end
      local nretry = 0
      if intent ~= nil and tonumber(intent.rateLimitRetries) ~= nil then
        nretry = tonumber(intent.rateLimitRetries)
      end
      logLine = string.format("rate_limited cooldown %.1fs retry %d/3", cd, nretry)
    elseif phase == "connected" then
      local bits = { "connected", "players", tostring(playerCount) }
      if myRoomName ~= nil then bits[#bits + 1] = "room"; bits[#bits + 1] = myRoomName end
      if hostRoomName ~= nil then bits[#bits + 1] = "host"; bits[#bits + 1] = hostRoomName end
      logLine = table.concat(bits, " ")
    elseif phase == "disconnected" or phase == "off" then
      local code = rt.lastRejectCode
      if code == nil and rt.lastClosedReason ~= nil then
        code = tostring(rt.lastClosedReason)
        if code:sub(1, 9) == "rejected:" then code = code:sub(10) end
        if code == "local_close" or code == "stop" or code == "running_false" then code = nil end
      end
      if code ~= nil and tostring(code) ~= "" then
        logLine = phase .. " " .. tostring(code)
      else
        logLine = phase
      end
    else
      local k, tv = renderTarget(target)
      if k ~= nil then
        logLine = phase .. " " .. k
        if tv ~= nil then logLine = logLine .. " " .. tv end
      else
        logLine = phase
      end
    end
  else
    if type(rt.logs) == "table" and #rt.logs > 0 then
      logLine = tostring(rt.logs[#rt.logs])
    end
  end
  if isNewRuntime(rt) then
    local phaseNow = tostring(rt.uiPhase or "off")
    if phaseNow ~= "connected" then
      local raw = reasonRawFor(rt, phaseNow)
      reasonText = raw ~= "" and tostring(JoinReason.text(raw) or "") or ""
      if reasonText ~= "" and not logLine:find(reasonText, 1, true) then
        logLine = logLine .. (logLine ~= "" and " | " or "") .. reasonText
      end
    end
  end
  logLine = logLine:gsub("[\r\n\t]+", " "):gsub("%s+", " ")
  logLine = trim(logLine)
  logLine = truncateUtf8(logLine, LOG_LINE_MAX)

  -- The legacy 7-arg values live in their own cache; after the panel source
  -- is locked they are never fed back into Panel.build.
  S.compat = {
    state = state, role = role, players = playerCount, rtt = rtt,
    remote = remote, logLine = logLine, localPort = localPort, at = t,
  }

  local sig = table.concat({
    state, role, tostring(playerCount),
    rtt ~= nil and tostring(rtt) or "",
    remote, logLine, tostring(localPort),
  }, "\0")

  if gated then force = true end
  if not force then
    if S.lastPushAt ~= nil and t >= S.lastPushAt
      and (t - S.lastPushAt) < (S.refreshMs or DEFAULT_REFRESH_MS) then
      return false
    end
    if S.lastSig == sig then return false end
  end

  local ok, err = OverlaySetStatus(state, role, playerCount, rtt, remote, logLine, localPort)
  if not ok then
    if not S.pushWarned then
      S.pushWarned = true
      olog(rt, "overlay: status push failed: " .. tostring(err))
    end
    return false
  end
  S.lastSig = sig
  S.lastPushAt = t
  S.lastStatus = {
    state = state, role = role, players = playerCount, rtt = rtt,
    remote = remote, logLine = logLine, localPort = localPort, roomInfo = roomInfo,
    reasonText = reasonText, errorText = reasonText,
  }
  return true
end

local function panelKey(snap)
  local parts = {
    tostring(snap.generation), tostring(snap.state), tostring(snap.role),
    tostring(snap.players), tostring(snap.localPort), tostring(snap.host),
    tostring(snap.targetPort), tostring(snap.error), tostring(snap.room),
    tostring(snap.errorText), tostring(snap.reasonCode),
  }
  local members = type(snap.members) == "table" and snap.members or {}
  for i = 1, #members do
    local m = members[i]
    parts[#parts + 1] = tostring(m.id) .. ":" .. tostring(m.name)
      .. ":" .. tostring(m.reason) .. ":" .. tostring(m.alive)
  end
  return table.concat(parts, "\0")
end

local function pushPanelBridge(rt, t, force, hc)
  local snap
  if S.loadingSnapshot ~= nil and rt.phase == "loading" then
    snap = S.loadingSnapshot
  else
    S.loadingSnapshot = nil
    snap = Panel.build(rt, t)
  end
  local key = panelKey(snap)
  local immediate = force == true or S.lastPanelPushAt == nil or S.lastPanelKey ~= key
  local canPush = immediate
  if not immediate then
    if S.lastPanelPushAt == nil or t < S.lastPanelPushAt
      or (t - S.lastPanelPushAt) >= PANEL_REFRESH_MS then
      canPush = true
    end
  end
  local success = false
  if canPush then
    local ok, ret, err = pcall(hc.OverlaySetPanel, snap)
    success = ok and ret == true
    S.lastPanelPushAt = t
    if success then
      S.panelLocked = true
      S.lastPanelKey = key
      S.lastPanel = snap
      S.lastPanelAt = t
      S.panelWarned = false
    else
      -- Remember the attempted key so a failing bridge is retried at the
      -- 100ms cadence instead of once per update tick.
      S.lastPanelKey = key
      if not S.panelWarned then
        S.panelWarned = true
        local why = not ok and ret or (err or ret or "BAD_PANEL")
        olog(rt, "overlay: panel push failed: " .. tostring(why))
      end
    end
  end
  -- Old 7-arg API stays alive (with its own cache/cadence); once locked its
  -- values never flow back into the new snapshot.
  pcall(pushOverlayLegacy, rt, t, force and true or false)
  return success
end

local function pushOverlay(rt, now, force)
  rt = type(rt) == "table" and rt or S.rt
  if not S.installed or not S.available or type(rt) ~= "table" then return false end
  local hc = hcOverlay()
  if type(hc) ~= "table" or type(hc.OverlaySetStatus) ~= "function" then return false end
  if S.hcRef ~= hc then
    -- Bridge rebuilt/replaced: negotiate the panel source from scratch.
    S.hcRef = hc
    S.panelLocked = false
    S.compat = nil
    S.lastPanel = nil
    S.lastPanelAt = nil
    S.lastPanelKey = nil
    S.lastPanelPushAt = nil
    S.panelWarned = false
  end
  if hasPanelApi(hc) then
    return pushPanelBridge(rt, resolveNow(rt, now), force, hc)
  end
  if S.panelLocked then
    -- Same HC table lost the panel function: treat it as an old bridge.
    S.panelLocked = false
    S.compat = nil
    S.lastPanel = nil
    S.lastPanelAt = nil
    S.lastPanelKey = nil
    S.lastPanelPushAt = nil
  end
  return pushOverlayLegacy(rt, now, force)
end

local function clear(rt, reason)
  rt = type(rt) == "table" and rt or S.rt
  local gpCleared = gpClear(reason)
  if not S.installed or not S.available or type(rt) ~= "table" then return gpCleared == true end
  local hc = hcOverlay()
  if not hasPanelApi(hc) then return gpCleared == true end
  local t = resolveNow(rt, nil)
  local rsn = tostring(reason or "clear")
  local snap = Panel.build(rt, t)
  local legacyRole = snap.role
  if rsn == "stop" then
    S.loadingSnapshot = nil
    legacyRole = nil
    snap.state = "closed"
    snap.role = "off"
    snap.players = 0
    snap.localPort = 0
    snap.targetPort = 0
    snap.host = ""
    snap.room = ""
    snap.error = ""
    snap.errorText = ""
    snap.reasonCode = ""
    snap.retryMs = 0
    snap.rttMs = -1
    snap.members = {}
  elseif rsn == "load" then
    -- Canonical loading snapshot: decouple target/host/ports/RTT/room/error
    -- from the previous connection; keep role and confirmed roster as waiting
    -- placeholders (same contract as Panel.build loading branch).
    snap.state = "loading"
    -- Keep the role, player count and confirmed roster produced by the
    -- gated Panel.build loading branch; only invalidate target/ports/RTT/room
    -- and the failure fields.
    snap.host = ""
    snap.targetPort = 0
    snap.localPort = 0
    snap.rttMs = -1
    snap.room = ""
    snap.error = ""
    snap.errorText = ""
    snap.reasonCode = ""
    snap.retryMs = 0
    local members = type(snap.members) == "table" and snap.members or {}
    for i = 1, #members do
      local m = members[i]
      m.reason = "waiting"
      m.hp = 0
      m.maxHp = 0
      m.alive = true
      m.ttlMs = 0
    end
    snap.members = members
    S.loadingSnapshot = snap
  elseif rsn == "disconnect" then
    S.loadingSnapshot = nil
    legacyRole = nil
    -- requestDisconnect clears intent/target and closes the net; make the
    -- invalidation atomic even if the net state has not refreshed yet.
    snap.state = "disconnected"
    snap.role = "off"
    snap.players = 0
    snap.localPort = 0
    snap.targetPort = 0
    snap.host = ""
    snap.room = ""
    snap.error = ""
    snap.errorText = ""
    snap.reasonCode = ""
    snap.retryMs = 0
    snap.rttMs = -1
    snap.members = {}
  else
    local members = type(snap.members) == "table" and snap.members or {}
    for i = 1, #members do
      local m = members[i]
      m.reason = "waiting"
      m.hp = 0
      m.maxHp = 0
      m.alive = true
      m.ttlMs = 0
    end
    snap.members = members
    snap.room = ""
  end
  local ok, ret, err = pcall(hc.OverlaySetPanel, snap)
  local success = ok and ret == true
  if success then
    S.lastPanel = snap
    S.lastPanelAt = t
    S.lastPanelKey = panelKey(snap)
    S.lastPanelPushAt = t
    S.panelWarned = false
  elseif not S.panelWarned then
    S.panelWarned = true
    local why = not ok and ret or (err or ret or "BAD_PANEL")
    olog(rt, "overlay: clear panel push failed: " .. tostring(why))
  end
  local okL = OverlaySetStatus(snap.state, legacyRole or snap.role, snap.players, nil, "",
    snap.state, snap.localPort)
  if okL then
    S.compat = {
      state = snap.state, role = snap.role, players = snap.players, rtt = nil,
      remote = "", logLine = snap.state, localPort = snap.localPort, at = t,
    }
    S.lastStatus = {
      state = snap.state, role = snap.role, players = snap.players, rtt = nil,
      remote = "", logLine = snap.state, localPort = snap.localPort, roomInfo = "",
    }
  end
  if rsn == "stop" then
    S.panelLocked = false
    S.compat = nil
    S.lastPanel = nil
    S.lastPanelAt = nil
    S.lastPanelKey = nil
    S.lastPanelPushAt = nil
  elseif success then
    S.panelLocked = true
  end
  return success
end

local function install(rt)
  if type(rt) ~= "table" then return Overlay end
  local cfg = type(rt.cfg) == "table" and rt.cfg or {}
  local opts = type(rt.opts) == "table" and rt.opts or {}
  S.rt = rt
  S.cfg = cfg
  S.host = tostring(cfg.host or DEFAULT_HOST)
  if S.host == "" then S.host = DEFAULT_HOST end
  local port = validPort(cfg.port, true)
  if port == nil then port = DEFAULT_PORT end
  S.port = port
  local name = cfg.name
  if name == nil or tostring(name) == "" then name = DEFAULT_NAME end
  S.name = tostring(name)
  local refresh = tonumber(opts.overlayRefreshMs) or tonumber(cfg.uiRefreshMs) or DEFAULT_REFRESH_MS
  if refresh == nil or refresh ~= refresh or refresh <= 0 then refresh = DEFAULT_REFRESH_MS end
  S.refreshMs = refresh
  S.installed = true
  S.loadingSnapshot = nil
  S.cmdCount = 0
  S.cmdLogAt = {}
  S.lastSig = nil
  S.lastPushAt = nil
  S.lastUpdate = nil
  S.lastStatus = nil
  S.fallbackNow = 0
  S.pushWarned = false
  S.panelLocked = false
  S.compat = nil
  S.lastPanel = nil
  S.lastPanelAt = nil
  S.lastPanelKey = nil
  S.lastPanelPushAt = nil
  S.panelWarned = false
  S.gpWarned = nil
  S.hcRef = nil

  local hc = hcOverlay()
  S.hcRef = hc
  if type(hc) == "table" then
    pcall(function() hc.OverlayState = S end)
  end
  S.available = hasOverlayApi(hc)
  gpInstall(rt)
  if not S.available then
    if not S.warned then
      S.warned = true
      olog(rt, "overlay: native Overlay* API unavailable (old bridge); overlay disabled")
    end
    return Overlay
  end
  local okC, errC = OverlaySetConfig(S.host, S.port, S.name)
  if not okC then olog(rt, "overlay: OverlaySetConfig failed: " .. tostring(errC)) end
  local okS, errS = OverlayStart(true)
  if not okS then olog(rt, "overlay: OverlayStart failed: " .. tostring(errS)) end
  pushOverlay(rt, nil, true)
  gpUpdate(rt, resolveNow(rt, nil), true)
  return Overlay
end

-- Only a real door transition (phase=loading with loadGen>0) is held back in
-- the overlay layer; this prevents duplicate host/join right after the old
-- room's form was still visible. Startup waiting_map (loadGen==0) is the
-- pre-game panel: its commands must stay queueable through
-- Main.requestConnection (which owns duplicate/re-target semantics), and
-- phase=stopped already rejects there.
local function connectBlocked(rt)
  if type(rt) ~= "table" then return nil end
  if rt.phase == "loading" and (tonumber(rt.loadGen) or 0) > 0 then return "loading" end
  return nil
end

local function update(rt, now, force)
  rt = type(rt) == "table" and rt or S.rt
  if type(rt) ~= "table" or not S.installed then return false end
  if S.rt ~= nil and rt ~= S.rt then return false end
  local t = resolveNow(rt, now)
  S.lastUpdate = t
  local gpChanged = gpUpdate(rt, t, force)
  local hc = hcOverlay()
  if not S.available or type(hc) ~= "table" then return gpChanged == true end
  local handled = false
  if type(hc.OverlayPoll) == "function" then
    for _ = 1, 4 do
      local ok, cmd = pcall(hc.OverlayPoll)
      if not ok or type(cmd) ~= "table" then break end
      S.cmdCount = (S.cmdCount or 0) + 1
      local name = tostring(cmd.cmd or "")
      if name == "host" then
        local port = validPort(cmd.port, false) or fallbackPort(rt)
        local blocked = connectBlocked(rt)
        if blocked ~= nil then
          throttleLog(rt, t, "blocked:host:" .. tostring(port) .. ":" .. blocked,
            "overlay: host(" .. tostring(port) .. ") ignored (" .. blocked .. ")")
        elseif type(rt.requestConnection) == "function" then
          local okReq, rc, err = pcall(rt.requestConnection, "host", nil, port, "overlay")
          local dup = okReq and (rc == "duplicate" or err == "duplicate")
          if dup then
            throttleLog(rt, t, "dup:host:" .. tostring(port),
              "overlay: host(" .. tostring(port) .. ") duplicate ignored")
          elseif okReq and rc == true then
            if type(rt.cfg) ~= "table" then rt.cfg = {} end
            rt.cfg.role = "host"
            rt.cfg.port = port
            olog(rt, "overlay: host(" .. tostring(port) .. ") requested")
          else
            local e = not okReq and rc or (err or rc or "REJECTED")
            olog(rt, "overlay: host(" .. tostring(port) .. ") rejected: " .. tostring(e))
          end
        else
          if type(rt.cfg) ~= "table" then rt.cfg = {} end
          rt.cfg.role = "host"
          rt.cfg.port = port
          local net = rt.net
          if type(net) == "table" and type(net.host) == "function" then
            local okH, res, err = pcall(net.host, net, port)
            olog(rt, "overlay: host(" .. tostring(port) .. ") -> " .. tostring(res) ..
              (err and (" err=" .. tostring(err)) or ""))
            if not okH then olog(rt, "overlay: host raised: " .. tostring(res)) end
          else
            olog(rt, "overlay: host(" .. tostring(port) .. ") skipped (no net.host)")
          end
        end
        handled = true
      elseif name == "join" then
        local host = trim(cmd.host)
        if host == "" then
          olog(rt, "overlay: join ignored (empty host)")
          handled = true
        else
          local port = validPort(cmd.port, false) or fallbackPort(rt)
          local blocked = connectBlocked(rt)
          if blocked ~= nil then
            throttleLog(rt, t, "blocked:join:" .. host .. ":" .. tostring(port) .. ":" .. blocked,
              "overlay: join(" .. host .. ":" .. tostring(port) .. ") ignored (" .. blocked .. ")")
          elseif type(rt.requestConnection) == "function" then
            local okReq, rc, err = pcall(rt.requestConnection, "join", host, port, "overlay")
            local dup = okReq and (rc == "duplicate" or err == "duplicate")
            if dup then
              throttleLog(rt, t, "dup:join:" .. host .. ":" .. tostring(port),
                "overlay: join(" .. host .. ":" .. tostring(port) .. ") duplicate ignored")
            elseif okReq and rc == true then
              if type(rt.cfg) ~= "table" then rt.cfg = {} end
              rt.cfg.role = "join"
              rt.cfg.host = host
              rt.cfg.port = port
              olog(rt, "overlay: join(" .. host .. ":" .. tostring(port) .. ") requested")
            else
              local e = not okReq and rc or (err or rc or "REJECTED")
              olog(rt, "overlay: join(" .. host .. ":" .. tostring(port) .. ") rejected: " .. tostring(e))
            end
          else
            if type(rt.cfg) ~= "table" then rt.cfg = {} end
            rt.cfg.role = "join"
            rt.cfg.host = host
            rt.cfg.port = port
            local net = rt.net
            if type(net) == "table" and type(net.join) == "function" then
              local okJ, res, err = pcall(net.join, net, host, port)
              olog(rt, "overlay: join(" .. host .. ":" .. tostring(port) .. ") -> " .. tostring(res) ..
                (err and (" err=" .. tostring(err)) or ""))
              if not okJ then olog(rt, "overlay: join raised: " .. tostring(res)) end
            else
              olog(rt, "overlay: join(" .. host .. ":" .. tostring(port) .. ") skipped (no net.join)")
            end
          end
          handled = true
        end
      elseif name == "close" then
        if type(rt.cfg) ~= "table" then rt.cfg = {} end
        rt.cfg.role = "off"
        if type(rt.requestDisconnect) == "function" then
          pcall(rt.requestDisconnect, "overlay_close")
        else
          local net = rt.net
          if type(net) == "table" and type(net.close) == "function" then pcall(net.close, net) end
        end
        olog(rt, "overlay: disconnected")
        handled = true
      end
    end
  end
  local pushed = pushOverlay(rt, t, force and true or handled)
  return handled or pushed or gpChanged == true
end

local function OverlayStop()
  local hc = hcOverlay()
  if type(hc) == "table" and type(hc.OverlayStop) == "function" then
    pcall(hc.OverlayStop)
  end
  gpStop()
  S.installed = false
  S.rt = nil
  S.panelLocked = false
  S.compat = nil
  S.lastPanel = nil
  S.lastPanelAt = nil
  S.lastPanelKey = nil
  S.lastPanelPushAt = nil
  S.panelWarned = false
  S.hcRef = nil
  S.loadingSnapshot = nil
  if type(hc) == "table" and rawget(hc, "OverlayState") == S then
    pcall(function() hc.OverlayState = nil end)
  end
  return Overlay
end

local function status()
  local last = nil
  if type(S.lastStatus) == "table" then
    local x = S.lastStatus
    last = {
      state = x.state, role = x.role, players = x.players, rtt = x.rtt,
      remote = x.remote, logLine = x.logLine, localPort = x.localPort,
      reasonText = x.reasonText, errorText = x.errorText,
    }
  end
  local panel = nil
  if type(S.lastPanel) == "table" then
    local x = S.lastPanel
    local ms = {}
    if type(x.members) == "table" then
      for i = 1, #x.members do
        local m = x.members[i]
        ms[i] = {
          id = m.id, name = m.name, reason = m.reason, hp = m.hp,
          maxHp = m.maxHp, alive = m.alive, ttlMs = m.ttlMs,
        }
      end
    end
    panel = {
      generation = x.generation, players = x.players, localPort = x.localPort,
      targetPort = x.targetPort, retryMs = x.retryMs, rttMs = x.rttMs,
      state = x.state, role = x.role, host = x.host, room = x.room,
      error = x.error, errorText = x.errorText, reasonCode = x.reasonCode,
      members = ms,
    }
  end
  local gamePanel = nil
  if type(GamePanel) == "table" and type(GamePanel.status) == "function" then
    local okG, vG = pcall(GamePanel.status)
    if okG and type(vG) == "table" then gamePanel = vG end
  end
  return {
    installed = S.installed, available = S.available,
    gamePanel = gamePanel,
    cmdCount = S.cmdCount or 0,
    lastSig = S.lastSig, lastPushAt = S.lastPushAt,
    lastStatus = last,
    refreshMs = S.refreshMs, host = S.host, port = S.port, name = S.name,
    panelLocked = S.panelLocked == true, panel = panel,
    compat = S.compat, lastPanelAt = S.lastPanelAt,
  }
end

Overlay.hcOverlay = hcOverlay
Overlay.pushOverlay = pushOverlay
Overlay.OverlayStart = OverlayStart
Overlay.OverlaySetConfig = OverlaySetConfig
Overlay.OverlaySetStatus = OverlaySetStatus
Overlay.OverlayStop = OverlayStop
Overlay.install = install
Overlay.update = update
Overlay.clear = clear
Overlay.stop = OverlayStop
Overlay.status = status

return Overlay
