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

local Overlay = { version = "1.0.2" }

local LOG_LINE_MAX = 160
local DEFAULT_REFRESH_MS = 200
local DEFAULT_PORT = 27015
local DEFAULT_HOST = "127.0.0.1"
local DEFAULT_NAME = "player"

local S = {
  installed = false, available = false, rt = nil, cfg = nil,
  host = DEFAULT_HOST, port = DEFAULT_PORT, name = DEFAULT_NAME,
  refreshMs = DEFAULT_REFRESH_MS,
  lastSig = nil, lastPushAt = nil, lastUpdate = nil, lastStatus = nil,
  cmdCount = 0, warned = false, pushWarned = false, fallbackNow = 0,
}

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

local function olog(rt, msg)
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

local function pushOverlay(rt, now, force)
  rt = type(rt) == "table" and rt or S.rt
  if not S.installed or not S.available or type(rt) ~= "table" then return false end
  local hc = hcOverlay()
  if type(hc) ~= "table" or type(hc.OverlaySetStatus) ~= "function" then return false end
  local net = type(rt.net) == "table" and rt.net or {}
  local cfg = type(rt.cfg) == "table" and rt.cfg or (type(S.cfg) == "table" and S.cfg or {})
  local gated = type(rt.phase) == "string" and (rt.phase ~= "ready" or rt.inMap == false)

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
  if not gated and type(net.players) == "function" then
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
        if pl.connected ~= false then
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
  local remote = table.concat(remotes, ",")

  -- Lightweight room hint: when the host and this client stand in different
  -- rooms, show it in the status panel so the player knows it is not a
  -- disconnect, just separate rooms (enemy intents are paused meanwhile).
  local roomInfo = ""
  local sync = type(rt.sync) == "table" and rt.sync or nil
  if not gated and sync ~= nil and type(sync.status) == "function" then
    local ok, st = pcall(sync.status, sync)
    if ok and type(st) == "table" and type(st.hostRoom) == "string" and st.hostRoom ~= ""
      and st.sameRoom == false then
      roomInfo = "room host=" .. tostring(st.hostRoom) .. " you=" .. tostring(st.room or "?")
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
  if type(rt.logs) == "table" and #rt.logs > 0 then
    logLine = tostring(rt.logs[#rt.logs])
  end
  logLine = logLine:gsub("[\r\n\t]+", " "):gsub("%s+", " ")
  logLine = trim(logLine)
  if #logLine > LOG_LINE_MAX then logLine = logLine:sub(1, LOG_LINE_MAX) end

  local sig = table.concat({
    state, role, tostring(playerCount),
    rtt ~= nil and tostring(rtt) or "",
    remote, logLine, tostring(localPort),
  }, "\0")

  local t = resolveNow(rt, now)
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
  }
  return true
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
  S.cmdCount = 0
  S.lastSig = nil
  S.lastPushAt = nil
  S.lastUpdate = nil
  S.lastStatus = nil
  S.fallbackNow = 0
  S.pushWarned = false

  local hc = hcOverlay()
  if type(hc) == "table" then
    pcall(function() hc.OverlayState = S end)
  end
  S.available = hasOverlayApi(hc)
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
  return Overlay
end

local function update(rt, now, force)
  rt = type(rt) == "table" and rt or S.rt
  if type(rt) ~= "table" or not S.installed or not S.available then return false end
  if S.rt ~= nil and rt ~= S.rt then return false end
  local hc = hcOverlay()
  if type(hc) ~= "table" then return false end
  local t = resolveNow(rt, now)
  S.lastUpdate = t
  local handled = false
  if type(hc.OverlayPoll) == "function" then
    for _ = 1, 4 do
      local ok, cmd = pcall(hc.OverlayPoll)
      if not ok or type(cmd) ~= "table" then break end
      S.cmdCount = (S.cmdCount or 0) + 1
      local name = tostring(cmd.cmd or "")
      if name == "host" then
        local port = validPort(cmd.port, false) or fallbackPort(rt)
        if type(rt.cfg) ~= "table" then rt.cfg = {} end
        rt.cfg.role = "host"
        rt.cfg.port = port
        if type(rt.requestConnection) == "function" then
          local okReq, rc, err = pcall(rt.requestConnection, "host", nil, port, "overlay")
          if okReq and rc == true then
            olog(rt, "overlay: host(" .. tostring(port) .. ") requested")
          else
            local e = not okReq and rc or (err or rc or "REJECTED")
            olog(rt, "overlay: host(" .. tostring(port) .. ") rejected: " .. tostring(e))
          end
        else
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
        else
          local port = validPort(cmd.port, false) or fallbackPort(rt)
          if type(rt.cfg) ~= "table" then rt.cfg = {} end
          rt.cfg.role = "join"
          rt.cfg.host = host
          rt.cfg.port = port
          if type(rt.requestConnection) == "function" then
            local okReq, rc, err = pcall(rt.requestConnection, "join", host, port, "overlay")
            if okReq and rc == true then
              olog(rt, "overlay: join(" .. host .. ":" .. tostring(port) .. ") requested")
            else
              local e = not okReq and rc or (err or rc or "REJECTED")
              olog(rt, "overlay: join(" .. host .. ":" .. tostring(port) .. ") rejected: " .. tostring(e))
            end
          else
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
  return handled or pushed
end

local function OverlayStop()
  local hc = hcOverlay()
  if type(hc) == "table" and type(hc.OverlayStop) == "function" then
    pcall(hc.OverlayStop)
  end
  S.installed = false
  S.rt = nil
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
    }
  end
  return {
    installed = S.installed, available = S.available,
    cmdCount = S.cmdCount or 0,
    lastSig = S.lastSig, lastPushAt = S.lastPushAt,
    lastStatus = last,
    refreshMs = S.refreshMs, host = S.host, port = S.port, name = S.name,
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
Overlay.stop = OverlayStop
Overlay.status = status

return Overlay
