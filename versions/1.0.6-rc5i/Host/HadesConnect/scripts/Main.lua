-- Main.lua - HadesConnect 1.0.6 launcher (pure Lua 5.2).
-- Single update-driven pump. Production waits for LoadMap/OnAnyLoad and only
-- connects from the ready map.

local Main = { version = "1.0.6" }

-- Bounded join retry policy: hello/reconnect retries stop after this many
-- scheduled retries (the initial dial is not counted; 20 attempts with the
-- 5s backoff cap gives roughly a 5 minute ceiling while still surviving a
-- long host pause in the existing rejoin regression). Transient local-open
-- failures get their own smaller retry budget. Rate-limit retries keep their
-- existing separate limit of 3.
local MAX_JOIN_AUTO_RETRIES = 20
local MAX_JOIN_OPEN_RETRIES = 3
local TRANSIENT_OPEN_ERRORS = {
  OPEN_TIMEOUT = true, OPEN_BUSY = true, SOCKET_TIMEOUT = true,
  CONNECT_TIMEOUT = true, NO_ROUTE = true, NETWORK_UNREACHABLE = true,
}
Main.joinRetryPolicy = {
  maxAutoRetries = MAX_JOIN_AUTO_RETRIES,
  maxOpenRetries = MAX_JOIN_OPEN_RETRIES,
}

local runtime = nil
local featuresMod = nil
local genCounter = 0
local wrapperInfo = setmetatable({}, { __mode = "k" })

local function isFiniteNumber(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function loadOneSibling(name)
  local ok, mod = pcall(function() return ModRequire(name) end)
  if not ok then
    error("ModRequire(" .. tostring(name) .. "): " .. tostring(mod), 0)
  end
  if mod == nil then
    -- Loader swallows runtime errors and returns no values: pcall is ok=true,
    -- mod=nil. Never re-run the module via loadfile (double side effects);
    -- surface the swallowed failure instead.
    error("ModRequire(" .. tostring(name) .. ") returned nil (module runtime error swallowed by loader)", 0)
  end
  return mod
end

local function loadSibling(name)
  if type(ModRequire) == "function" then
    return loadOneSibling(name)
  end
  -- Legacy hosts without ModRequire: resolve next to this script via loadfile.
  local src = ""
  local dbg = rawget(_G, "debug")
  if type(dbg) == "table" and type(dbg.getinfo) == "function" then
    for lvl = 2, 4 do
      local ok, info = pcall(dbg.getinfo, lvl, "S")
      if ok and type(info) == "table" and type(info.source) == "string"
        and info.source ~= "" and info.source:sub(1, 1) ~= "=" then
        src = info.source
        break
      end
    end
  end
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  src = src:gsub("\\", "/")
  local dir = src:match("^(.*)/[^/]*$") or "."
  local chunk, err = loadfile(dir .. "/" .. name)
  if not chunk then error("HadesConnect Main: load " .. tostring(name) .. " failed: " .. tostring(err)) end
  return chunk()
end

-- Kept for Features.lua: same strict ModRequire rule as loadSibling (no
-- re-execution, original error propagated).
local function loadSiblingStrict(name)
  return loadSibling(name)
end

-- Shared Chinese reason table (optional at load time for old installs; the
-- module ships in the same scripts directory). Never creates a global.
local okJoinReason, JoinReasonMod = pcall(loadSibling, "JoinReason.lua")
local JoinReason = (okJoinReason and type(JoinReasonMod) == "table") and JoinReasonMod or {
  text = function() return "" end,
  code = function() return "" end,
  line = function() return "" end,
  effectiveRaw = function(a, b) return tostring(a or b or "") end,
  textFor = function() return "" end,
  codeFor = function() return "" end,
}

-- Clears the native panel snapshot (load / stop). Prefers the Overlay module
-- hook `clear(rt, reason)` (1.0.6 Panel); when the module has none (old
-- bridge / old Overlay) this is a harmless no-op and the legacy 7-arg status
-- path keeps working.
local function clearOverlayPanel(rt, reason)
  if type(rt) ~= "table" then return false end
  local ov = rt.overlay
  if type(ov) == "table" and type(ov.clear) == "function" then
    local ok, res = pcall(ov.clear, rt, reason)
    if ok then return res ~= false end
    if not rt.clearOverlayErrLogged then
      rt.clearOverlayErrLogged = true
      local lg = rt.log
      if type(lg) == "function" then
        pcall(lg, "overlay clear error reason=" .. tostring(reason) .. ": " .. tostring(res))
      end
    end
    return false
  end
  return false
end

local function hcCall(name, ...)
  local hc = rawget(_G, "HC")
  if type(hc) ~= "table" then return nil, "NO_HC" end
  local fn = hc[name]
  if type(fn) ~= "function" then return nil, "NO_HC_" .. tostring(name) end
  local r = table.pack(pcall(fn, ...))
  if r[1] then return table.unpack(r, 2, r.n) end
  return nil, tostring(r[2])
end

function Main.defaultTransport()
  return {
    openHost = function(port)
      local ok, err = hcCall("NetHost", port or 0)
      if ok == nil then return false, err or "OPEN_FAILED" end
      return ok == true, err
    end,
    openClient = function(ip, port)
      local ok, err = hcCall("NetJoin", ip, port)
      if ok == nil then return false, err or "OPEN_FAILED" end
      return ok == true, err
    end,
    close = function()
      hcCall("NetClose")
    end,
    send = function(data, ip, port)
      local ok
      if ip ~= nil and port ~= nil then
        ok = hcCall("NetSend", data, ip, port)
      else
        ok = hcCall("NetSend", data)
      end
      return ok == true
    end,
    poll = function()
      local res = hcCall("NetPoll")
      if type(res) == "table" then return res end
      return nil
    end,
    now = function()
      local v = hcCall("NetTime")
      if type(v) == "number" then return v end
      return 0
    end,
    localPort = function()
      local v = hcCall("NetPort")
      if type(v) == "number" then return v end
      return 0
    end,
    localIps = function()
      local v = hcCall("NetIPs")
      if type(v) == "table" then return v end
      return {}
    end,
  }
end

local function ensureSaveIgnores(rt)
  local si = rawget(_G, "SaveIgnores")
  if type(si) == "table" and rawget(si, "HC") == nil then
    local okSet = pcall(function() si.HC = true end)
    if okSet and rawget(si, "HC") == true and type(rt) == "table" and rt.saveIgnoresDegraded then
      rt.saveIgnoresDegraded = false
      rt.saveIgnoresRecovered = true
      if type(rt.log) == "function" then
        pcall(rt.log, "save ignores recovered: SaveIgnores.HC=true")
      end
    end
  end
  return type(si) == "table" and rawget(si, "HC") == true
end

local function makeLogger(opts)
  local sink = type(opts.log) == "function" and opts.log or nil
  local recent = {}
  local function log(msg)
    msg = tostring(msg)
    recent[#recent + 1] = msg
    if #recent > 60 then table.remove(recent, 1) end
    local rtCur = runtime
    local d = type(rtCur) == "table" and rtCur.remoteLog or nil
    if type(d) == "table" and type(d.log) == "function" then
      local low = msg:lower()
      local level, critical = "INFO", false
      if low:find("error", 1, true) or low:find("fail", 1, true) or low:find("exception", 1, true) then
        level, critical = "ERROR", true
      end
      pcall(d.log, d, level, "Main", msg, critical)
    end
    if sink then
      if pcall(sink, msg) then return end
    end
    local hc = rawget(_G, "HC")
    if type(hc) == "table" and type(hc.Log) == "function" then
      pcall(hc.Log, "[HadesConnect] " .. msg)
    end
  end
  return log, recent
end

local function rtLog(rt, msg)
  if type(rt) == "table" and type(rt.log) == "function" then
    pcall(rt.log, msg)
  end
end

local function resolveNow(rt)
  if type(rt) == "table" then
    if type(rt.nowFn) == "function" then
      local ok, v = pcall(rt.nowFn)
      if ok and isFiniteNumber(v) then return v end
    end
    local tr = rt.transport
    if type(tr) == "table" and type(tr.now) == "function" then
      local ok, v = pcall(tr.now)
      if ok and isFiniteNumber(v) then return v end
    end
    if isFiniteNumber(rt.lastPump) then return rt.lastPump end
  end
  return 0
end

local function trim(s)
  s = tostring(s == nil and "" or s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function clearSyncPending(rt)
  local sync = type(rt) == "table" and rt.sync or nil
  local pending = type(sync) == "table" and sync.pending or nil
  if type(pending) == "table" then
    for i = #pending, 1, -1 do pending[i] = nil end
  end
end

local function makeIntentKey(kind, host, port)
  if kind == "host" then return "host:" .. tostring(port) end
  return "join:" .. tostring(host) .. ":" .. tostring(port)
end

local function netStateOf(rt)
  local net = type(rt) == "table" and rt.net or nil
  if type(net) == "table" and type(net.state) == "function" then
    local ok, v = pcall(net.state, net)
    if ok then return v end
  end
  return nil
end

local function refreshReasonText(rt)
  if type(rt) ~= "table" then return "" end
  local netState = netStateOf(rt)
  local connected = netState == "hosting" or netState == "connected"
  local raw = ""
  if not connected then
    raw = JoinReason.effectiveRaw(rt.lastRejectCode, rt.lastClosedReason)
  end
  rt.lastReasonRaw = raw
  rt.lastReasonText = raw ~= "" and JoinReason.text(raw) or ""
  rt.lastReasonCode = raw ~= "" and JoinReason.code(raw) or ""
  return rt.lastReasonText
end

local function deriveUiPhase(rt, now)
  if runtime ~= rt or type(rt) ~= "table" or rt.phase == "stopped" then return "off" end
  if not isFiniteNumber(now) then now = resolveNow(rt) end
  local netState = netStateOf(rt)
  if netState == "hosting" or netState == "connected" then return "connected" end
  local intent = rt.intent
  if intent ~= nil then
    if rt.phase ~= "ready" or not rt.inMap then return "waiting_map" end
    if intent.cooldownUntil ~= nil and now < intent.cooldownUntil
      and (rt.lastRejectCode == "RATE_LIMITED" or intent.lastRejectCode == "RATE_LIMITED") then
      return "rate_limited"
    end
    if now < (tonumber(intent.nextAttemptAt) or 0) then return "retry_wait" end
    if netState == "connecting" then return "connecting" end
    if netState == "reconnecting" then return "reconnecting" end
    return "connecting"
  end
  if rt.activeTarget ~= nil and (rt.lastClosedReason ~= nil or rt.lastRejectCode ~= nil) then
    return "disconnected"
  end
  return "off"
end

local function refreshUiPhase(rt, now)
  if type(rt) ~= "table" then return "off" end
  local phase = deriveUiPhase(rt, now)
  rt.uiPhase = phase
  return phase
end

local function throttledIntentLog(rt, key, msg, intervalMs, now)
  rt.logThrottle = rt.logThrottle or {}
  intervalMs = intervalMs or 1000
  if not isFiniteNumber(now) then now = resolveNow(rt) end
  local last = rt.logThrottle[key]
  if type(last) == "number" and now >= last and (now - last) < intervalMs then return false end
  rt.logThrottle[key] = now
  rtLog(rt, msg)
  return true
end

local function scheduleRetry(rt, now, reason)
  local intent = rt.intent
  if intent == nil then return 0 end
  local nextAttempt = (intent.attempts or 0) + 1
  if nextAttempt > MAX_JOIN_AUTO_RETRIES then
    -- Bounded retry: stop scheduling after the last allowed retry instead of
    -- entering an endless reconnect storm. Keep the target for display only.
    rt.intent = nil
    rt.lastRetryCause = reason
    rt.lastClosedReason = "join_retry_exhausted"
    rtLog(rt, "intent cancelled reason=join_retry_exhausted retries="
      .. tostring(MAX_JOIN_AUTO_RETRIES) .. " last=" .. tostring(reason)
      .. " key=" .. tostring(intent.key)
      .. " reasonText=" .. JoinReason.text("join_retry_exhausted"))
    refreshReasonText(rt)
    return 0
  end
  intent.attempts = nextAttempt
  local exp = math.min(intent.attempts - 1, 3)
  local delay = math.min(5000, 1000 * (2 ^ exp))
  intent.nextAttemptAt = now + delay
  rt.lastClosedReason = reason
  rtLog(rt, "intent retry in " .. tostring(delay) .. "ms attempts=" .. tostring(intent.attempts)
    .. " reason=" .. tostring(reason)
    .. " reasonText=" .. JoinReason.text(reason))
  refreshReasonText(rt)
  return delay
end

local function requestConnection(rt, kind, host, port, source)
  if runtime ~= rt or type(rt) ~= "table" or rt.phase == "stopped" then return false, "STOPPED" end
  if kind ~= "host" and kind ~= "join" then return false, "BAD_KIND" end
  local p = tonumber(port)
  if not isFiniteNumber(p) or p ~= math.floor(p) then return false, "BAD_PORT" end
  if kind == "host" then
    if p < 0 or p > 65535 then return false, "BAD_PORT" end
    host = nil
  else
    if p < 1 or p > 65535 then return false, "BAD_PORT" end
    host = trim(host)
    if host == "" then return false, "BAD_HOST" end
  end
  source = source ~= nil and tostring(source) or nil
  local key = makeIntentKey(kind, host, p)
  local netState = netStateOf(rt)
  local liveState = netState == "connected" or netState == "reconnecting" or netState == "connecting"
  if (rt.intent ~= nil and rt.intent.key == key)
    or (rt.activeTarget ~= nil and rt.activeTarget.key == key and liveState) then
    if rt.intent ~= nil and source ~= nil then rt.intent.source = source end
    rt.duplicateClicks = (rt.duplicateClicks or 0) + 1
    local now = resolveNow(rt)
    throttledIntentLog(rt, "dup:" .. key,
      "intent duplicate key=" .. tostring(key) .. " state=" .. tostring(netState ~= nil and netState or "nil"),
      1000, now)
    refreshUiPhase(rt, now)
    return true, "duplicate"
  end

  local net = rt.net
  if type(net) == "table" and type(net.close) == "function"
    and netState ~= "idle" and netState ~= "closed" and netState ~= nil then
    rt.ignoreNextClose = true
    pcall(net.close, net)
    rt.ignoreNextClose = false
  end
  pcall(clearOverlayPanel, rt, "disconnect")
  rt.intent = nil
  clearSyncPending(rt)
  rt.lastClosedReason = nil
  rt.lastRejectCode = nil
  rt.lastRetryCause = nil
  rt.activeTarget = { kind = kind, host = host, port = p, key = key }
  local intent = {
    kind = kind, host = host, port = p, key = key,
    source = source or "manual",
    createdAt = resolveNow(rt),
    attempts = 0, lastAttemptAt = nil, nextAttemptAt = 0,
    openFailures = 0,
    rateLimitRetries = 0, cooldownUntil = nil, lastRejectCode = nil,
  }
  rt.intent = intent
  refreshReasonText(rt)
  local ready = rt.phase == "ready" and rt.inMap == true
  rtLog(rt, "intent " .. key .. " source=" .. tostring(intent.source)
    .. (ready and " (map ready)" or " (deferred until map ready)"))
  refreshUiPhase(rt, intent.createdAt)
  return true
end

local function requestDisconnect(rt, reason)
  if runtime ~= rt or type(rt) ~= "table" or rt.phase == "stopped" then return false, "STOPPED" end
  reason = tostring(reason == nil and "manual" or reason)
  rt.intent = nil
  rt.activeTarget = nil
  rt.lastRejectCode = nil
  rt.lastClosedReason = nil
  rt.lastRetryCause = nil
  refreshReasonText(rt)
  clearSyncPending(rt)
  local net = rt.net
  local netState = netStateOf(rt)
  if type(net) == "table" and type(net.close) == "function"
    and netState ~= "idle" and netState ~= "closed" and netState ~= nil then
    rt.ignoreNextClose = true
    pcall(net.close, net)
    rt.ignoreNextClose = false
  end
  rt.intent = nil
  rt.activeTarget = nil
  rt.lastRejectCode = nil
  rt.lastClosedReason = nil
  pcall(clearOverlayPanel, rt, "disconnect")
  rtLog(rt, "disconnected reason=" .. reason .. " (auto-retry cancelled)")
  refreshUiPhase(rt)
  return true
end

local function connectIntent(rt, now)
  local intent = rt.intent
  if intent == nil then return false, "NO_INTENT" end
  local net = rt.net
  local ok, res, err
  if intent.kind == "host" then
    if type(net) ~= "table" or type(net.host) ~= "function" then
      ok, res, err = true, false, "NO_NET"
    else
      ok, res, err = pcall(net.host, net, intent.port)
    end
  else
    if type(net) ~= "table" or type(net.join) ~= "function" then
      ok, res, err = true, false, "NO_NET"
    else
      ok, res, err = pcall(net.join, net, intent.host, intent.port)
    end
  end
  local hostText = intent.host ~= nil and tostring(intent.host) or "-"
  if not ok or res ~= true then
    local e
    if not ok then e = tostring(res)
    else e = tostring(err or (res == false and "OPEN_FAILED") or res or "OPEN_FAILED") end
    intent.lastAttemptAt = now
    rt.lastClosedReason = "open_failed:" .. e
    rt.lastRejectCode = nil
    rtLog(rt, "intent connect failed kind=" .. tostring(intent.kind) .. " host=" .. hostText
      .. " port=" .. tostring(intent.port) .. " err=" .. e)
    local transient = TRANSIENT_OPEN_ERRORS[string.upper(e)] == true
    if transient and rt.intent == intent then
      local n = (tonumber(intent.openFailures) or 0) + 1
      intent.openFailures = n
      if n <= MAX_JOIN_OPEN_RETRIES then
        local delay = math.min(4000, 1000 * (2 ^ (n - 1)))
        intent.nextAttemptAt = now + delay
        rtLog(rt, "intent open retry in " .. tostring(delay) .. "ms attempts=" .. tostring(n)
          .. "/" .. tostring(MAX_JOIN_OPEN_RETRIES) .. " err=" .. e
          .. " reasonText=" .. JoinReason.text(rt.lastClosedReason))
        refreshReasonText(rt)
        refreshUiPhase(rt, now)
        return false, e
      end
      rt.intent = nil
      rt.lastRetryCause = "open_failed:" .. e
      rt.lastClosedReason = "join_retry_exhausted"
      rtLog(rt, "intent cancelled reason=join_retry_exhausted retries="
        .. tostring(MAX_JOIN_OPEN_RETRIES) .. " last=open_failed:" .. e
        .. " key=" .. tostring(intent.key)
        .. " reasonText=" .. JoinReason.text("join_retry_exhausted"))
      refreshReasonText(rt)
      refreshUiPhase(rt, now)
      return false, e
    end
    rt.intent = nil
    refreshReasonText(rt)
    refreshUiPhase(rt, now)
    return false, e
  end
  intent.lastAttemptAt = now
  intent.openFailures = 0
  rtLog(rt, "intent connect kind=" .. tostring(intent.kind) .. " host=" .. hostText
    .. " port=" .. tostring(intent.port) .. " attempt=" .. tostring(intent.attempts or 0))
  refreshReasonText(rt)
  refreshUiPhase(rt, now)
  return true
end

local function superviseConnection(rt, now)
  if runtime ~= rt or type(rt) ~= "table" or rt.phase ~= "ready" or not rt.inMap then return false end
  local intent = rt.intent
  if intent == nil then return false end
  local net = rt.net
  local state = nil
  if type(net) == "table" and type(net.state) == "function" then
    local ok, v = pcall(net.state, net)
    if ok then state = v end
  end
  if state ~= "idle" and state ~= "closed" then return false end
  if now < (intent.nextAttemptAt or 0) then return false end
  return connectIntent(rt, now)
end

local function traceState(rt, dir, gen, pid, seq, snap)
  if rt.phase ~= "ready" or not rt.inMap then return end
  seq = tonumber(seq)
  if seq == nil or seq % 20 ~= 0 then return end
  local now = resolveNow(rt)
  rt.trace = rt.trace or { tx = {}, rx = {} }
  local bucket = dir == "TX" and rt.trace.tx or rt.trace.rx
  local key = tostring(pid)
  local last = bucket[key]
  if last ~= nil and now >= last and (now - last) < 1000 then return end
  bucket[key] = now
  local room = type(snap) == "table" and snap.room or nil
  local x = type(snap) == "table" and snap.x or nil
  local y = type(snap) == "table" and snap.y or nil
  local line = "state " .. dir .. " gen=" .. tostring(gen) .. " pid=" .. tostring(pid)
    .. " seq=" .. tostring(seq) .. " room=" .. tostring(room)
    .. " x=" .. tostring(x) .. " y=" .. tostring(y)
  -- O72: append the local engine simulation clock (G:Main.lua:611-614
  -- _worldTime, seconds) for live background/ESC-menu verification. Log only,
  -- never part of snap/packets; omit when the engine value is not finite.
  local world = rawget(_G, "_worldTime")
  if isFiniteNumber(world) then
    line = line .. " world=" .. tostring(world)
  end
  rtLog(rt, line)
end

local function installStateTrace(rt)
  if runtime ~= rt or type(rt) ~= "table" or rt.phase == "stopped" then return false end
  local net = rt.net
  if type(net) ~= "table" or type(net.sendState) ~= "function" then return false end
  if rt.txNet == net and rt.txWrapper ~= nil and net.sendState == rt.txWrapper then return true end
  local orig = net.sendState
  local gen = rt.gen
  local wrapper = function(netSelf, snap, ...)
    if netSelf ~= net then return orig(netSelf, snap, ...) end
    local active = runtime == rt and rt.gen == gen and rt.phase == "ready" and rt.inMap == true
    if not active then return orig(netSelf, snap, ...) end
    local stat = type(netSelf.stat) == "table" and netSelf.stat or nil
    local before = stat and (tonumber(stat.sent) or 0) or 0
    local r = table.pack(orig(netSelf, snap, ...))
    local after = stat and (tonumber(stat.sent) or 0) or 0
    if r[1] == true and after > before then
      local seq = netSelf.snapSeq
      local pid = netSelf.selfId
      if pid == nil then pid = netSelf.playerId end
      pcall(traceState, rt, "TX", gen, pid, seq, snap)
    end
    return table.unpack(r, 1, r.n)
  end
  net.sendState = wrapper
  rt.txWrapped = true
  rt.txWrapper = wrapper
  rt.txNet = net
  rt.txOrig = orig
  return true
end

local resumeAfterLoad, pauseForLoad, scheduleReady, ensureGlobalMetatable
local tryWrapGameHooks, registerOnAnyLoad, installGameHooks
local readPauseMenuApi, observePauseMenu

local function wrapGlobal(rt, name, orig)
  local gen = rt.gen
  local wrapper
  if name == "update" then
    wrapper = function(...)
      if runtime ~= rt or rt.gen ~= gen or rt.phase == "stopped" then
        return orig(...)
      end
      if rt.inUpdate then
        return orig(...)
      end
      rt.inUpdate = true
      rt.frameSeq = (rt.frameSeq or 0) + 1
      local function onModError(err)
        local trace = tostring(err)
        if type(debug) == "table" and type(debug.traceback) == "function" then
          local okTb, tb = pcall(debug.traceback, trace)
          if okTb and tb ~= nil then trace = tb end
        end
        local d = rt.remoteLog
        if type(d) == "table" and type(d.log) == "function" then
          pcall(d.log, d, "ERROR", "Update", trace, true)
        end
        return err
      end
      local packed = table.pack(xpcall(orig, onModError, ...))
      if not packed[1] then
        rt.inUpdate = false
        rtLog(rt,"game update error: "..tostring(packed[2]))
        error(packed[2], 0)
      end
      local okMod, errMod = xpcall(function()
        if runtime == rt and rt.gen == gen then
          if rt.readyPending and rt.readyToken ~= nil and rt.frameSeq >= rt.readyToken then
            resumeAfterLoad(rt, resolveNow(rt), "OnAnyLoad")
          end
          Main.update()
          if not rt.combat and type(HadesConnectCombat)=="function" and type(NetUnitInput)=="function"
              and type(NetSetReplayCharge)=="function" and type(SetupEnemyObject)=="function" then
            rt.combat=HadesConnectCombat(rt)
            rt.sync.combat=rt.combat
            rtLog(rt,"combat248: native bridge ready")
          end
          if rt.combat then rt.combat:frame(resolveNow(rt)) end
          if rt.inMap and rt.phase=="ready" and rt.ghostView and rt.ghostView.present then
            rt.ghostView:present(resolveNow(rt))
          end
        end
      end, onModError)
      if rt.remoteLog then pcall(rt.remoteLog.update, rt.remoteLog, resolveNow(rt)) end
      rt.inUpdate = false
      if not okMod and not rt.updateErrLogged then
        rt.updateErrLogged = true
        rtLog(rt, "update wrapper error: " .. tostring(errMod))
      end
      return table.unpack(packed, 2, packed.n)
    end
  elseif name == "LoadMap" then
    wrapper = function(...)
      if runtime ~= rt or rt.gen ~= gen or rt.phase == "stopped" then
        return orig(...)
      end
      local co = coroutine.running()
      if co == nil then co = rt.mainThreadKey end
      local map = rt.inLoadMap
      if type(map) ~= "table" then
        map = setmetatable({}, { __mode = "k" })
        rt.inLoadMap = map
      end
      if map[co] then
        return orig(...)
      end
      map[co] = true
      local okPause, errPause = pcall(pauseForLoad, rt)
      if not okPause and not rt.loadMapErrLogged then
        rt.loadMapErrLogged = true
        rtLog(rt, "LoadMap wrapper pause error: " .. tostring(errPause))
      end
      local packed = table.pack(pcall(orig, ...))
      map[co] = nil
      if not packed[1] then
        error(packed[2], 0)
      end
      return table.unpack(packed, 2, packed.n)
    end
  else
    return orig
  end
  wrapperInfo[wrapper] = { rt = rt, gen = gen, name = name, orig = orig }
  return wrapper
end

ensureGlobalMetatable = function(rt)
  local getmt = rawget(_G, "getmetatable")
  local setmt = rawget(_G, "setmetatable")
  if type(getmt) ~= "function" or type(setmt) ~= "function" then
    rt.hookDegraded = true
    rtLog(rt, "hook degraded: getmetatable/setmetatable unavailable")
    return false
  end
  local okMt, prevMt = pcall(getmt, _G)
  if not okMt or (prevMt ~= nil and type(prevMt) ~= "table") then
    rt.hookDegraded = true
    rtLog(rt, "hook degraded: _G metatable is not a table")
    return false
  end
  if rt.meta ~= nil and prevMt == rt.meta then
    return true
  end
  local mt = {}
  if type(prevMt) == "table" then
    for k, v in pairs(prevMt) do mt[k] = v end
  end
  rt.prevMt = prevMt
  rt.prevNewIndex = type(prevMt) == "table" and rawget(prevMt, "__newindex") or nil
  local prevNewIndex = rt.prevNewIndex
  mt.__newindex = function(t, k, v)
    rawset(t, k, v)
    if k == "SaveIgnores" and type(v) == "table" then
      pcall(function() v.HC = true end)
    end
    if prevNewIndex ~= nil then
      if type(prevNewIndex) == "function" then
        pcall(prevNewIndex, t, k, v)
      elseif type(prevNewIndex) == "table" then
        rawset(prevNewIndex, k, v)
      end
    end
    if runtime == rt and rt.phase ~= "stopped" then
      if (k == "update" or k == "LoadMap") and type(v) == "function" then
        pcall(tryWrapGameHooks, rt, "deferred:" .. tostring(k))
      elseif k == "OnAnyLoad" and type(v) == "function" then
        pcall(registerOnAnyLoad, rt, v)
      end
    end
  end
  local okSet, errSet = pcall(setmt, _G, mt)
  if okSet then
    rt.meta = mt
    rt.hookDeferred = true
    rtLog(rt, "deferred hook armed on _G.__newindex")
    return true
  end
  rt.hookDegraded = true
  -- SaveIgnores is assigned later by the game; without the __newindex
  -- interceptor only Main.update/tryWrapGameHooks can add HC=true afterwards.
  rt.saveIgnoresDegraded = true
  ensureSaveIgnores(rt)
  rtLog(rt, "hook degraded: setmetatable failed: " .. tostring(errSet)
    .. "; SaveIgnores.HC pending later update/hook retry")
  return false
end

tryWrapGameHooks = function(rt, reason)
  if runtime ~= rt or type(rt) ~= "table" or rt.phase == "stopped" then return false end
  rt.hookWrappers = rt.hookWrappers or {}
  rt.hookOrigs = rt.hookOrigs or {}
  local any = false
  for _, name in ipairs({ "update", "LoadMap" }) do
    local fn = rawget(_G, name)
    if type(fn) == "function" then
      local info = wrapperInfo[fn]
      local skip = false
      local orig = fn
      if type(info) == "table" then
        if info.rt == rt then
          skip = true
        elseif type(info.rt) == "table" and info.rt.phase ~= "stopped" then
          -- Never stack a second wrapper over a live runtime's hook.
          skip = true
          rtLog(rt, "hook skipped: " .. tostring(name) .. " owned by another runtime")
        else
          orig = info.orig
        end
      end
      if not skip and type(orig) == "function" then
        local wrapper = wrapGlobal(rt, name, orig)
        rawset(_G, name, wrapper)
        rt.hookWrappers[name] = wrapper
        rt.hookOrigs[name] = orig
        if name == "update" then
          if not rt.hooked then
            rt.hooked = true
            rt.hookName = "update"
            rt.hookWrapper = wrapper
            rt.hookOrig = orig
            rtLog(rt, "hook installed: update gen=" .. tostring(rt.gen))
          end
        else
          rtLog(rt, "hook installed: LoadMap gen=" .. tostring(rt.gen))
        end
        any = true
      end
    end
  end
  if any then pcall(ensureSaveIgnores, rt) end
  return any
end

scheduleReady = function(rt, source)
  if runtime ~= rt or type(rt) ~= "table" or rt.phase == "stopped" then return false end
  if rt.phase == "ready" and not rt.readyPending then
    rtLog(rt, "OnAnyLoad ignored: already ready gen=" .. tostring(rt.loadGen))
    return false
  end
  rt.readyPending = true
  rt.readyToken = (rt.frameSeq or 0) + 1
  rtLog(rt, "OnAnyLoad gen=" .. tostring(rt.loadGen) .. " armed")
  return true
end

registerOnAnyLoad = function(rt, fn)
  if type(fn) ~= "function" or runtime ~= rt or rt.phase == "stopped" then return false end
  if rt.onAnyLoadFn == fn and rt.onAnyLoadCallback ~= nil then return true end
  local gen = rt.gen
  local callback = function(...)
    if runtime ~= rt or rt.gen ~= gen or rt.phase == "stopped" then return end
    pcall(tryWrapGameHooks, rt, "OnAnyLoad")
    scheduleReady(rt, "OnAnyLoad")
  end
  rt.onAnyLoadFn = fn
  rt.onAnyLoadCallback = callback
  local ok, err = pcall(fn, { callback })
  if not ok then
    if rt.onAnyLoadFn == fn then rt.onAnyLoadFn = nil end
    if rt.onAnyLoadCallback == callback then rt.onAnyLoadCallback = nil end
    rtLog(rt, "OnAnyLoad registration failed: " .. tostring(err))
    return false
  end
  rtLog(rt, "OnAnyLoad registered")
  return true
end

pauseForLoad = function(rt)
  if runtime ~= rt or type(rt) ~= "table" or rt.phase == "stopped" then return end
  if rt.combat and rt.combat.online then
    local ok,err=pcall(rt.combat.reset,rt.combat)
    if not ok then rtLog(rt,"combat248: map reset "..tostring(err)) end
  end
  rt.loadGen = (rt.loadGen or 0) + 1
  rt.phase = "loading"
  rt.inMap = false
  rt.readyPending = false
  rt.readyToken = nil
  rt.lastReadyGen = nil
  if type(rt.ui) == "table" and type(rt.ui.suspend) == "function" then
    pcall(rt.ui.suspend)
  end
  if type(rt.ghostView) == "table" and type(rt.ghostView.suspend) == "function" then
    pcall(rt.ghostView.suspend, rt.ghostView)
  end
  pcall(clearOverlayPanel, rt, "load")
  rtLog(rt, "LoadMap begin gen=" .. tostring(rt.loadGen))
end

resumeAfterLoad = function(rt, now, source)
  if runtime ~= rt or type(rt) ~= "table" or rt.phase == "stopped" then return false end
  if rt.phase == "ready" and rt.inMap then return false end
  rt.phase = "ready"
  rt.inMap = true
  rt.readyPending = false
  rt.readyToken = nil
  rt.lastReadyGen = rt.loadGen
  rt.lastPump = nil
  local okIns, errIns = pcall(installStateTrace, rt)
  if not okIns and not rt.traceErrLogged then
    rt.traceErrLogged = true
    rtLog(rt, "state trace install failed: " .. tostring(errIns))
  end
  if type(rt.ui) == "table" and type(rt.ui.resume) == "function" then
    pcall(rt.ui.resume, now)
  end
  if type(rt.ghostView) == "table" and type(rt.ghostView.resume) == "function" then
    pcall(rt.ghostView.resume, rt.ghostView, now)
  end
  rtLog(rt, "resume gen=" .. tostring(rt.loadGen) .. " source=" .. tostring(source))
  return true
end

installGameHooks = function(rt)
  ensureGlobalMetatable(rt)
  tryWrapGameHooks(rt, "start")
  local fn = rawget(_G, "OnAnyLoad")
  if type(fn) == "function" then
    registerOnAnyLoad(rt, fn)
  end
end

local function copyDefaults(Config)
  local out = {}
  if type(Config) == "table" and type(Config.defaults) == "table" then
    for k, v in pairs(Config.defaults) do out[k] = v end
  end
  return out
end

local function fillDefaults(cfg, Config)
  local d = copyDefaults(Config)
  for k, v in pairs(d) do
    if cfg[k] == nil then cfg[k] = v end
  end
  return cfg
end

local function restoreGameHooks(rt)
  if type(rt.hookWrappers) == "table" then
    for name, wrapper in pairs(rt.hookWrappers) do
      if rawget(_G, name) == wrapper then
        rawset(_G, name, rt.hookOrigs and rt.hookOrigs[name] or nil)
      else
        rtLog(rt, "stop: kept modified global " .. tostring(name))
      end
    end
  end
  if rt.meta ~= nil then
    local gm = rawget(_G, "getmetatable")
    local sm = rawget(_G, "setmetatable")
    if type(gm) == "function" and type(sm) == "function" then
      local okCur, curMt = pcall(gm, _G)
      if okCur and curMt == rt.meta then
        pcall(sm, _G, rt.prevMt)
      end
    end
  end
end

function Main.start(opts)
  opts = type(opts) == "table" and opts or {}
  ensureSaveIgnores()
  if runtime ~= nil then
    if type(runtime.log) == "function" then
      pcall(runtime.log, "start ignored: already running (singleton)")
    end
    return runtime
  end
  local log, recent = makeLogger(opts)
  local manual = opts.hook == false or opts.installHook == false
  local okLoad, Config = pcall(loadSibling, "Config.lua")
  if not okLoad or type(Config) ~= "table" then
    log("load Config.lua failed: " .. tostring(Config))
    return nil, Config
  end
  local okNetM, Net = pcall(loadSibling, "Net.lua")
  if not okNetM or type(Net) ~= "table" or type(Net.new) ~= "function" then
    log("load Net.lua failed: " .. tostring(Net))
    return nil, Net
  end
  local okSyncM, Sync = pcall(loadSibling, "Sync.lua")
  if not okSyncM or type(Sync) ~= "table" or type(Sync.new) ~= "function" then
    log("load Sync.lua failed: " .. tostring(Sync))
    return nil, Sync
  end
  local okUIM, UI = pcall(loadSibling, "UI.lua")
  if not okUIM or type(UI) ~= "table" or type(UI.install) ~= "function" then
    log("load UI.lua failed: " .. tostring(UI))
    return nil, UI
  end
  local okOvM, Overlay = pcall(loadSibling, "Overlay.lua")
  if not okOvM or type(Overlay) ~= "table" or type(Overlay.install) ~= "function"
    or type(Overlay.update) ~= "function" then
    log("load Overlay.lua failed: " .. tostring(Overlay))
    Overlay = nil
  end

  local Features = nil
  local okFtM, FtMod = pcall(loadSiblingStrict, "Features.lua")
  if okFtM and type(FtMod) == "table" and type(FtMod.install) == "function" then
    Features = FtMod
  else
    log("load Features.lua failed: " .. tostring(FtMod))
  end

  local cfg = opts.cfg
  if type(cfg) ~= "table" then
    local okCfg, loaded, cfgErr = pcall(Config.load)
    if okCfg and type(loaded) == "table" then
      cfg = loaded
    else
      log("Config.load failed (" .. tostring(cfgErr or loaded) .. "); using defaults")
      cfg = copyDefaults(Config)
    end
  else
    cfg = fillDefaults(cfg, Config)
  end

  -- 1.0.7 optional standalone GhostView.lua module (default off; missing
  -- module or install failure is logged and skipped without touching Net).
  local ghostViewEnabled = (cfg.ghostView == true) or (opts.ghostView == true)
  if opts.ghostView ~= nil then ghostViewEnabled = opts.ghostView == true end
  local GhostView = nil
  if ghostViewEnabled then
    local okGvM, GvMod = pcall(loadSiblingStrict, "GhostView.lua")
    if okGvM and type(GvMod) == "table" and type(GvMod.install) == "function" then
      GhostView = GvMod
    else
      log("ghostView: GhostView.lua unavailable (" .. tostring(GvMod) .. "); skipped")
    end
  end

  -- 1.0.6 batch1 optional modules: EscMenu keeps the pause option operable
  -- without touching FocusOwned state; StallWatch tracks update gaps only.
  -- Missing/broken modules are logged and skipped independently of core.
  local EscMenu = nil
  do
    local okM, mod = pcall(loadSiblingStrict, "EscMenu.lua")
    if okM and type(mod) == "table" and type(mod.install) == "function" then
      EscMenu = mod
    else
      log("escMenu: EscMenu.lua unavailable (" .. tostring(mod) .. "); skipped")
    end
  end
  local StallWatch = nil
  do
    local okM, mod = pcall(loadSiblingStrict, "StallWatch.lua")
    if okM and type(mod) == "table" and type(mod.install) == "function" then
      StallWatch = mod
    else
      log("stallWatch: StallWatch.lua unavailable (" .. tostring(mod) .. "); skipped")
    end
  end

  local tickMs = tonumber(cfg.tickMs) or 50
  if tickMs <= 0 then tickMs = 50 end
  local pumpInterval = math.min(50, tickMs)

  local netOpts = {}
  if type(Net.DEFAULT_OPTS) == "table" then
    for k in pairs(Net.DEFAULT_OPTS) do
      if cfg[k] ~= nil then netOpts[k] = cfg[k] end
    end
  end
  netOpts.name = tostring(cfg.name or "Player")
  netOpts.sendRateHz = tonumber(cfg.sendRateHz) or netOpts.sendRateHz
  netOpts.staleMs = tonumber(cfg.staleMs) or netOpts.staleMs
  netOpts.interpDelayMs = tonumber(cfg.interpDelayMs) or netOpts.interpDelayMs
  -- CO1 (2026-12-22): default reconnect pacing keeps a 66s paused-host HELLO backlog
  -- below Net's 20-per-second per-source limit. Explicit opts.netOpts still overrides.
  netOpts.helloIntervalMs = 2500
  netOpts.reconnectMinIntervalMs = 6000
  netOpts.reconnectMaxIntervalMs = 6000
  if type(opts.netOpts) == "table" then
    for k, v in pairs(opts.netOpts) do netOpts[k] = v end
  end

  local transport = opts.transport or Main.defaultTransport()
  local okNew, net, netErr = pcall(Net.new, transport, netOpts)
  if not okNew or type(net) ~= "table" then
    log("Net.new failed: " .. tostring(netErr or net))
    return nil, netErr or net
  end

  local function nowFn()
    if type(opts.now) == "function" then return opts.now() end
    if type(transport) == "table" and type(transport.now) == "function" then return transport.now() end
    return 0
  end
  -- Room-instance safety sees the live runtime loading flag (phase ready +
  -- inMap).  Tests may pass their own predicates in opts.
  local rtHolder = {}
  local function runtimeInMap()
    local cur = rtHolder.rt
    return cur ~= nil and cur.inMap == true
  end
  local syncOpts = {
    cfg = cfg,
    sendRateHz = netOpts.sendRateHz,
    staleMs = netOpts.staleMs,
    interpDelayMs = netOpts.interpDelayMs,
    log = log,
    now = nowFn,
    inMap = type(opts.inMap) == "function" and opts.inMap or runtimeInMap,
  }
  -- Paused is always supplied as a live predicate: caller opts.paused wins,
  -- and an explicit rt.paused=true flag is also honoured.  Loading is still
  -- reported through runtimeInMap/phase independently.
  --
  -- Read-only Esc pause-menu observation (no opts needed, production entry):
  -- EscMenu.menuOpen is refreshed every frame from IsScreenOpen("PauseScreen");
  -- the original read-only screen readers are cross-checked as a fallback.
  -- Focus/RequireFocusToUpdate, AllowPause, Net and world pause state are
  -- never touched here.
  readPauseMenuApi = function()
    local open = nil
    local isOpen = rawget(_G, "IsScreenOpen")
    if type(isOpen) == "function" then
      local ok, v = pcall(isOpen, "PauseScreen")
      if ok and type(v) == "boolean" then open = v end
    end
    local topName = rawget(_G, "GetTopScreenName")
    if type(topName) == "function" then
      local ok, v = pcall(topName, {})
      if ok then
        if v == "PauseScreen" then
          open = true
        elseif open == nil and type(v) == "string" and v ~= "" then
          open = false
        end
      end
    end
    return open == true
  end

  observePauseMenu = function(cur)
    local open = false
    if type(cur) == "table" then
      local em = cur.escMenu
      if type(em) == "table" and em.menuOpen == true then open = true end
    end
    if not open then open = readPauseMenuApi() end
    if type(cur) == "table" then cur.pauseMenuOpen = open end
    return open
  end

  -- O53: menu-only pause observation is ignored only for an online run that
  -- is verifiably paired (host + at least one confirmed peer), ready and
  -- in-map. Hard pause blocks, disconnect, loading, explicit rt.paused and
  -- caller opts.paused keep their original behaviour.
  local menuSoftPauseIgnored = false
  local function pauseMenuHardBlocked()
    local blocked = rawget(_G, "IsPauseBlocked")
    if type(blocked) == "function" then
      local ok, v = pcall(blocked)
      if ok and v == true then return true end
    end
    local run = rawget(_G, "CurrentRun")
    local hero = type(run) == "table" and run.Hero or nil
    if type(hero) == "table" then
      if hero.HandlingDeath == true or hero.FishingStarted == true then return true end
    end
    return false
  end
  local function onlineConfirmedForMenu(cur)
    if type(cur) ~= "table" then return false end
    if cur.phase ~= "ready" or cur.inMap ~= true then return false end
    local net = cur.net
    if type(net) ~= "table" then return false end
    if type(net.isConnected) ~= "function" or type(net.confirmedCount) ~= "function" then
      return false
    end
    local okConn, connected = pcall(net.isConnected, net)
    if not okConn or connected ~= true then return false end
    local okCount, count = pcall(net.confirmedCount, net)
    if not okCount or tonumber(count) == nil or tonumber(count) < 2 then return false end
    if pauseMenuHardBlocked() then return false end
    return true
  end
  local function runtimePaused()
    local cur = rtHolder.rt
    if cur == nil then return false end
    if cur.paused == true then return true end
    if type(opts.paused) == "function" then
      local ok, v = pcall(opts.paused)
      return ok and v == true
    end
    -- Explicit non-function opts.paused keeps the old semantics (false).
    if opts.paused ~= nil then return false end
    local observed = cur.pauseMenuOpen
    if observed == nil then observed = observePauseMenu(cur) end
    local ignored = observed == true and onlineConfirmedForMenu(cur)
    if ignored ~= menuSoftPauseIgnored then
      menuSoftPauseIgnored = ignored
      if ignored then
        log("pause menu: soft pause IGNORED (online confirmed, ready, inMap; menu-only observation)")
      else
        log("pause menu: soft pause ACTIVE (pause gate applies)")
      end
    end
    return observed == true and not ignored
  end
  syncOpts.paused = runtimePaused
  if opts.hades ~= nil then syncOpts.hades = opts.hades end
  if opts.run ~= nil then syncOpts.run = opts.run end
  local okSync, sync, syncErr = pcall(Sync.new, net, syncOpts)
  if not okSync or type(sync) ~= "table" then
    log("Sync.new failed: " .. tostring(syncErr or sync))
    return nil, syncErr or sync
  end

  pcall(UI.install, net, sync, { log = log, cfg = cfg, refreshMs = tonumber(cfg.uiRefreshMs) or 250, fakeGhost = (opts.fakeGhost == true) or (cfg.fakeGhost == true) })

  genCounter = genCounter + 1
  local gen = genCounter
  local rt = {
    version = Main.version, gen = gen, manual = manual,
    cfg = cfg, net = net, sync = sync, ui = UI, overlay = Overlay, transport = transport,
    opts = opts, log = log, logs = recent,
    tickMs = tickMs, pumpInterval = pumpInterval,
    lastPump = nil, nowFn = nowFn,
    phase = manual and "ready" or "loading",
    inMap = manual,
    loadGen = 0, frameSeq = 0,
    readyPending = false, readyToken = nil, lastReadyGen = nil,
    inUpdate = false,
    inLoadMap = setmetatable({}, { __mode = "k" }),
    mainThreadKey = {},
    intent = nil, ignoreNextClose = false, activeTarget = nil,
    lastClosedReason = nil, lastRejectCode = nil,
    lastReasonRaw = "", lastReasonText = "", lastReasonCode = "",
    lastRetryCause = nil,
    duplicateClicks = 0, uiPhase = "off", logThrottle = {},
    connectEvents = 0,
    hooked = false, hookName = nil, hookDegraded = false, coro = false,
    hookDeferred = false, hookWrappers = {}, hookOrigs = {},
    startedAt = nil,
    trace = { tx = {}, rx = {} },
  }
  runtime = rt
  rtHolder.rt = rt
  Main._runtime = rt

  -- remote log: when enabled load sibling RemoteLog.lua and create session; never blocks start
  if cfg.ENABLE_REMOTE_LOG == true then
    local okRl, RlMod = pcall(loadSibling, "RemoteLog.lua")
    if okRl and type(RlMod) == "table" and type(RlMod.new) == "function" then
      local okNew, rl = pcall(RlMod.new, rt)
      if okNew then
        if rl ~= nil then rt.remoteLog = rl end
      else
        log("remoteLog: RemoteLog.new failed (" .. tostring(rl) .. "); skipped")
      end
    else
      log("remoteLog: RemoteLog.lua unavailable (" .. tostring(RlMod) .. "); skipped")
    end
  end

  local hc = rawget(_G, "HC")
  if type(hc) == "table" then
    pcall(function() hc.Runtime = rt; hc.Sync = sync end)
  end

  rt.requestConnection = function(kind, host, port, source)
    return requestConnection(rt, kind, host, port, source)
  end
  rt.requestDisconnect = function(reason)
    return requestDisconnect(rt, reason)
  end

  if type(net.on) == "function" then
    pcall(net.on, net, "connected", function(pid, roster, hostConfig, rejoin)
      if runtime ~= rt or rt.gen ~= gen then return end
      if rt.intent ~= nil then
        -- Keep the current target intent for reconnect supervision, but every
        -- success clears all retry/cooldown/rejection state.
        rt.intent.attempts = 0
        rt.intent.nextAttemptAt = nil
        rt.intent.rateLimitRetries = 0
        rt.intent.cooldownUntil = nil
        rt.intent.lastRejectCode = nil
        rt.intent.openFailures = 0
      end
      rt.lastClosedReason = nil
      rt.lastRejectCode = nil
      rt.lastRetryCause = nil
      rt.connectEvents = (rt.connectEvents or 0) + 1
      refreshReasonText(rt)
      refreshUiPhase(rt)
    end)
    pcall(net.on, net, "state", function(snap, pid)
      if runtime ~= rt or rt.gen ~= gen then return end
      if rt.phase ~= "ready" or not rt.inMap then return end
      if type(snap) ~= "table" then return end
      pcall(traceState, rt, "RX", gen, pid, snap.seq, snap)
    end)
    pcall(net.on, net, "closed", function(reason)
      if runtime ~= rt or rt.gen ~= gen then return end
      if rt.ignoreNextClose then
        rt.ignoreNextClose = false
        return
      end
      local rsn = tostring(reason == nil and "" or reason)
      rt.lastClosedReason = rsn
      if rsn == "local_close" then
        rt.intent = nil
        rt.activeTarget = nil
        rt.lastRejectCode = nil
        rt.lastClosedReason = "local_close"
        rt.lastRetryCause = nil
        clearSyncPending(rt)
        rtLog(rt, "closed local_close: auto-retry cancelled")
        refreshReasonText(rt)
        refreshUiPhase(rt)
        return
      end
      local intent = rt.intent
      if intent == nil then
        if rsn:sub(1, 9) == "rejected:" then
          rt.lastRejectCode = rsn:sub(10)
        end
        refreshReasonText(rt)
        refreshUiPhase(rt)
        return
      end
      if rsn == "hello_timeout" or rsn == "reconnect_timeout" then
        local now = resolveNow(rt)
        rt.lastRejectCode = nil
        rt.lastClosedReason = rsn
        if rt.phase ~= "ready" or not rt.inMap then
          intent.nextAttemptAt = now + 1000
          refreshReasonText(rt)
        else
          scheduleRetry(rt, now, rsn)
        end
        refreshUiPhase(rt, now)
        return
      end
      if rsn == "rejected:RATE_LIMITED" then
        local n = (intent.rateLimitRetries or 0) + 1
        local now = resolveNow(rt)
        intent.rateLimitRetries = n
        intent.lastRejectCode = "RATE_LIMITED"
        rt.lastRejectCode = "RATE_LIMITED"
        if n <= 3 then
          local cooldowns = { 1000, 2000, 4000 }
          local cooldown = cooldowns[n]
          intent.cooldownUntil = now + cooldown
          intent.nextAttemptAt = now + cooldown
          rtLog(rt, "intent rate limited: cooldown " .. tostring(cooldown) .. "ms retry="
            .. tostring(n) .. "/3 key=" .. tostring(intent.key)
            .. " reasonText=" .. JoinReason.text("RATE_LIMITED"))
        else
          rt.intent = nil
          rt.lastClosedReason = "rate_limit_exhausted"
          rtLog(rt, "intent cancelled reason=rate_limit_exhausted retries=3 key="
            .. tostring(intent.key)
            .. " reasonText=" .. JoinReason.text("rate_limit_exhausted"))
        end
        refreshReasonText(rt)
        refreshUiPhase(rt, now)
        return
      end
      if rsn:sub(1, 9) == "rejected:" then
        local code = rsn:sub(10)
        rt.intent = nil
        rt.lastRejectCode = code
        rt.lastClosedReason = rsn
        rtLog(rt, "intent cancelled reason=" .. rsn .. " key=" .. tostring(intent.key)
          .. " reasonText=" .. JoinReason.text(rsn))
        refreshReasonText(rt)
        refreshUiPhase(rt)
        return
      end
      -- Unrecoverable local/protocol close: stop automatic retries, keep the
      -- last target only for status/overlay display.
      rt.intent = nil
      rt.lastClosedReason = rt.lastClosedReason or rsn
      refreshReasonText(rt)
      refreshUiPhase(rt)
    end)
  end

  if Overlay ~= nil then
    local okOvI, errOvI = pcall(Overlay.install, rt)
    if not okOvI then
      log("Overlay.install failed: " .. tostring(errOvI))
      rt.overlay = nil
    end
  end

  ensureSaveIgnores(rt)
  if manual then
    local okTr, errTr = pcall(installStateTrace, rt)
    if not okTr then log("state trace install failed: " .. tostring(errTr)) end
  else
    installGameHooks(rt)
  end

  -- 1.0.6: optional feature lifecycle (Focus -> WorldBus -> WorldRooms -> WorldLoot).
  -- Each module installs in its own pcall inside Features.install; missing or
  -- broken modules are logged and skipped without affecting the core runtime.
  if Features ~= nil and opts.features ~= false then
    local okFi, fiErr = pcall(Features.install, rt)
    if okFi then
      featuresMod = Features
    else
      log("Features.install failed: " .. tostring(fiErr))
      rt.features = nil
      rt.worldBus = nil
      featuresMod = nil
    end
  else
    featuresMod = nil
  end

  -- 1.0.7 optional standalone GhostView module; independent of Features and
  -- of the connection itself. Missing/broken module never blocks start.
  if GhostView ~= nil then
    local okGvI, gvInst = pcall(GhostView.install, rt)
    if okGvI and type(gvInst) == "table" then
      rt.ghostView = gvInst
    else
      log("ghostView install failed: " .. tostring(gvInst) .. "; skipped")
      rt.ghostView = nil
    end
  end

  -- Batch1 optional lifecycle instances; each install is isolated and a
  -- failure leaves the field nil without blocking connection or Focus.
  if EscMenu ~= nil then
    local okEI, eInst = pcall(EscMenu.install, rt)
    if okEI and type(eInst) == "table" then
      rt.escMenu = eInst
    else
      log("escMenu install failed: " .. tostring(eInst) .. "; skipped")
      rt.escMenu = nil
    end
  end
  if StallWatch ~= nil then
    local okSI, sInst = pcall(StallWatch.install, rt)
    if okSI and type(sInst) == "table" then
      rt.stallWatch = sInst
    else
      log("stallWatch install failed: " .. tostring(sInst) .. "; skipped")
      rt.stallWatch = nil
    end
  end

  local autoStart = cfg.autoStart ~= false
  if opts.autoStart ~= nil then autoStart = opts.autoStart and true or false end
  local role = opts.role or cfg.role or "off"
  if autoStart and (role == "host" or role == "join") then
    local okR, rc, rcErr = pcall(requestConnection, rt, role,
      role == "join" and cfg.host or nil, cfg.port, "config")
    if not okR then
      log("requestConnection config error: " .. tostring(rc))
    elseif rc ~= true then
      log("requestConnection config failed: " .. tostring(rcErr))
    end
  end
  if manual and rt.intent ~= nil then
    local okS, errS = pcall(superviseConnection, rt, resolveNow(rt))
    if not okS then log("superviseConnection error: " .. tostring(errS)) end
  end

  if rt.overlay ~= nil then
    local okOvU, errOvU = pcall(rt.overlay.update, rt, nil, true)
    if not okOvU then log("Overlay.update failed: " .. tostring(errOvU)) end
  end
  log("start role=" .. tostring(role) .. " autoStart=" .. tostring(autoStart) .. " tickMs=" .. tostring(tickMs))
  return rt
end

function Main.update(nowMs)
  local rt = runtime
  if rt == nil then return false end
  ensureSaveIgnores(rt)
  local now = tonumber(nowMs)
  if not isFiniteNumber(now) then
    if type(rt.nowFn) == "function" then
      local ok, v = pcall(rt.nowFn)
      if ok and isFiniteNumber(v) then now = v end
    end
    if not isFiniteNumber(now) then now = isFiniteNumber(rt.lastPump) and rt.lastPump or 0 end
  end
  if rt.lastPump ~= nil and now >= rt.lastPump and (now - rt.lastPump) < rt.pumpInterval then
    return false
  end
  rt.lastPump = now
  if rt.startedAt == nil then rt.startedAt = now end
  refreshUiPhase(rt, now)

  if type(rt.overlay) == "table" and type(rt.overlay.update) == "function" then
    local okOv, errOv = pcall(rt.overlay.update, rt, now)
    if not okOv and not rt.overlayErrLogged then
      rt.overlayErrLogged = true
      rtLog(rt, "overlay update error: " .. tostring(errOv))
    end
  end

  -- Batch1 watchdogs tick in every phase (also loading/disconnected) so they
  -- can observe menu/network restoration and update gaps. Errors are isolated.
  if type(rt.escMenu) == "table" and type(rt.escMenu.update) == "function" then
    local okEc, errEc = pcall(rt.escMenu.update, rt.escMenu, now)
    if not okEc and not rt.escMenuErrLogged then
      rt.escMenuErrLogged = true
      rtLog(rt, "escMenu update error: " .. tostring(errEc))
    end
  end
  -- Once per frame, after EscMenu refreshed menuOpen and before world modules
  -- read sync.opts.paused(): safe read-only Esc pause-menu observation.
  observePauseMenu(rt)
  if type(rt.stallWatch) == "table" and type(rt.stallWatch.update) == "function" then
    local okSw, errSw = pcall(rt.stallWatch.update, rt.stallWatch, now)
    if not okSw and not rt.stallWatchErrLogged then
      rt.stallWatchErrLogged = true
      rtLog(rt, "stallWatch update error: " .. tostring(errSw))
    end
  end

  -- Feature tick runs before the ready gate: Focus ticks in every phase;
  -- WorldBus/WorldRooms/WorldLoot tick only when rt.phase=="ready" and rt.inMap
  -- (gated inside Features.update).
  if featuresMod ~= nil and type(rt.features) == "table" then
    local okFt, errFt = pcall(featuresMod.update, rt, now)
    if not okFt and not rt.featuresErrLogged then
      rt.featuresErrLogged = true
      rtLog(rt, "features update error: " .. tostring(errFt))
    end
  end

  if rt.phase ~= "ready" or not rt.inMap then
    return true
  end

  local okSup, errSup = pcall(superviseConnection, rt, now)
  if not okSup and not rt.superviseErrLogged then
    rt.superviseErrLogged = true
    rtLog(rt, "supervise error: " .. tostring(errSup))
  end

  if type(rt.net) == "table" and type(rt.net.update) == "function" then
    local okNet, errNet = pcall(rt.net.update, rt.net, now)
    if not okNet and not rt.netErrLogged then
      rt.netErrLogged = true
      rtLog(rt, "net update error: " .. tostring(errNet))
    end
  end
  refreshUiPhase(rt, now)
  if type(rt.sync) == "table" and type(rt.sync.update) == "function" then
    local okSync, errSync = pcall(rt.sync.update, rt.sync, now)
    if not okSync and not rt.syncErrLogged then
      rt.syncErrLogged = true
      rtLog(rt, "sync update error: " .. tostring(errSync))
    end
  end
  if type(rt.ui) == "table" and type(rt.ui.tick) == "function" then
    local okUi, errUi = pcall(rt.ui.tick, now)
    if not okUi and not rt.uiErrLogged then
      rt.uiErrLogged = true
      rtLog(rt, "ui tick error: " .. tostring(errUi))
    end
  end
  if type(rt.ghostView) == "table" and type(rt.ghostView.update) == "function" then
    local okGv, errGv = pcall(rt.ghostView.update, rt.ghostView, now)
    if not okGv and not rt.ghostViewErrLogged then
      rt.ghostViewErrLogged = true
      rtLog(rt, "ghostView update error: " .. tostring(errGv))
    end
  end
  refreshUiPhase(rt, now)
  return true
end
Main.tick = Main.update

function Main.stop()
  local rt = runtime
  if rt == nil then return false end
  runtime = nil
  Main._runtime = nil
  rt.phase = "stopped"
  rt.intent = nil
  rt.activeTarget = nil
  rt.lastRejectCode = nil
  rt.lastClosedReason = nil
  rt.lastReasonRaw = ""
  rt.lastReasonText = ""
  rt.lastReasonCode = ""
  rt.lastRetryCause = nil
  rt.uiPhase = "off"
  clearSyncPending(rt)
  pcall(clearOverlayPanel, rt, "stop")
  if featuresMod ~= nil and type(featuresMod.close) == "function" then
    local okFc, errFc = pcall(featuresMod.close, rt)
    if not okFc then rtLog(rt, "features close error: " .. tostring(errFc)) end
  end
  featuresMod = nil
  rt.worldBus = nil
  if type(rt.overlay) == "table" and type(rt.overlay.stop) == "function" then
    pcall(rt.overlay.stop)
  end
  if type(rt.escMenu) == "table" and type(rt.escMenu.close) == "function" then
    local okEc, errEc = pcall(rt.escMenu.close, rt.escMenu)
    if not okEc then rtLog(rt, "escMenu close error: " .. tostring(errEc)) end
  end
  rt.escMenu = nil
  if type(rt.stallWatch) == "table" and type(rt.stallWatch.close) == "function" then
    local okSw, errSw = pcall(rt.stallWatch.close, rt.stallWatch)
    if not okSw then rtLog(rt, "stallWatch close error: " .. tostring(errSw)) end
  end
  rt.stallWatch = nil
  if type(rt.ghostView) == "table" and type(rt.ghostView.close) == "function" then
    pcall(rt.ghostView.close, rt.ghostView)
  end
  rt.ghostView = nil
  if type(rt.remoteLog) == "table" and type(rt.remoteLog.close) == "function" then
    pcall(rt.remoteLog.close, rt.remoteLog)
  end
  rt.remoteLog = nil
  local hc = rawget(_G, "HC")
  if type(hc) == "table" then
    pcall(function()
      if hc.Runtime == rt then hc.Runtime = nil end
      if hc.Sync == rt.sync then hc.Sync = nil end
    end)
  end
  if rt.combat then rt.combat:close() end
  restoreGameHooks(rt)
  local kt = rawget(_G, "killTaggedThreads")
  if type(kt) == "function" then
    pcall(kt, "HadesConnectSync")
  end
  if type(rt.ui) == "table" and type(rt.ui.uninstall) == "function" then pcall(rt.ui.uninstall) end
  if type(rt.sync) == "table" and type(rt.sync.close) == "function" then pcall(rt.sync.close, rt.sync) end
  if type(rt.net) == "table" and type(rt.net.close) == "function" then pcall(rt.net.close, rt.net) end
  rt.ignoreNextClose = false
  rtLog(rt, "stopped")
  return true
end

function Main.status()
  local rt = runtime
  if rt == nil then return { running = false } end
  local st = nil
  if rt.phase == "ready" and rt.inMap and type(rt.sync) == "table"
    and type(rt.sync.status) == "function" then
    local ok, res = pcall(rt.sync.status, rt.sync)
    if ok then st = res end
  end
  local netState = nil
  if type(rt.net) == "table" and type(rt.net.state) == "function" then
    local ok, res = pcall(rt.net.state, rt.net)
    if ok then netState = res end
  end
  local overlayState = nil
  if type(rt.overlay) == "table" and type(rt.overlay.status) == "function" then
    local ok, res = pcall(rt.overlay.status)
    if ok then overlayState = res end
  end
  local intentCopy = nil
  if type(rt.intent) == "table" then
    local x = rt.intent
    intentCopy = {
      kind = x.kind, host = x.host, port = x.port, key = x.key, source = x.source,
      attempts = x.attempts, nextAttemptAt = x.nextAttemptAt,
      lastAttemptAt = x.lastAttemptAt, createdAt = x.createdAt,
      openFailures = x.openFailures or 0,
      rateLimitRetries = x.rateLimitRetries or 0,
      cooldownUntil = x.cooldownUntil, lastRejectCode = x.lastRejectCode,
      retryLimit = MAX_JOIN_AUTO_RETRIES,
      retryRemaining = math.max(0, MAX_JOIN_AUTO_RETRIES - (tonumber(x.attempts) or 0)),
    }
  end
  local activeCopy = nil
  if type(rt.activeTarget) == "table" then
    local x = rt.activeTarget
    activeCopy = { kind = x.kind, host = x.host, port = x.port, key = x.key }
  end
  local confirmedPlayers = 0
  local net = rt.net
  if type(net) == "table" then
    local got = false
    if type(net.confirmedCount) == "function" then
      local ok, v = pcall(net.confirmedCount, net)
      if ok and isFiniteNumber(v) and v >= 0 then
        confirmedPlayers = math.floor(v)
        got = true
      end
    end
    if not got and type(net.players) == "function" then
      local ok, plist = pcall(net.players, net)
      if ok and type(plist) == "table" then
        local count = 0
        for _, pl in pairs(plist) do
          if type(pl) == "table" and pl.connected ~= false and pl.confirmed ~= false then
            count = count + 1
          end
        end
        confirmedPlayers = count
      end
    end
  end
  local now = resolveNow(rt)
  local ghostViewStatus = nil
  if type(rt.ghostView) == "table" and type(rt.ghostView.status) == "function" then
    local okGvS, resGvS = pcall(rt.ghostView.status, rt.ghostView)
    if okGvS then ghostViewStatus = resGvS end
  end
  local escMenuStatus = nil
  if type(rt.escMenu) == "table" and type(rt.escMenu.status) == "function" then
    local okEs, resEs = pcall(rt.escMenu.status, rt.escMenu)
    if okEs then escMenuStatus = resEs end
  end
  local stallWatchStatus = nil
  if type(rt.stallWatch) == "table" and type(rt.stallWatch.status) == "function" then
    local okSw, resSw = pcall(rt.stallWatch.status, rt.stallWatch, now)
    if okSw then stallWatchStatus = resSw end
  end
  local featuresStatus = nil
  if featuresMod ~= nil and type(featuresMod.status) == "function" then
    local okFs, resFs = pcall(featuresMod.status, rt)
    if okFs then featuresStatus = resFs end
  end
  local uiPhase = deriveUiPhase(rt, now)
  rt.uiPhase = uiPhase
  refreshReasonText(rt)
  local reasonText = rt.lastReasonText or ""
  local reasonCode = rt.lastReasonCode or ""
  local reasonRaw = rt.lastReasonRaw or ""
  local retryRemaining = 0
  if type(rt.intent) == "table" then
    retryRemaining = math.max(0, MAX_JOIN_AUTO_RETRIES - (tonumber(rt.intent.attempts) or 0))
  end
  return {
    running = true, netState = netState, hooked = rt.hooked, hookName = rt.hookName,
    coro = false, hookDegraded = rt.hookDegraded, hookDeferred = rt.hookDeferred,
    tickMs = rt.tickMs, pumpInterval = rt.pumpInterval, lastPump = rt.lastPump,
    cfg = rt.cfg, sync = st, overlay = overlayState,
    version = Main.version, phase = rt.phase, inMap = rt.inMap == true,
    uiPhase = uiPhase, activeTarget = activeCopy,
    duplicateClicks = rt.duplicateClicks or 0,
    confirmedPlayers = confirmedPlayers, playersCount = confirmedPlayers,
    loadGen = rt.loadGen, lastReadyGen = rt.lastReadyGen, frameSeq = rt.frameSeq,
    manual = rt.manual == true, intent = intentCopy,
    lastRejectCode = rt.lastRejectCode,
    lastClosedReason = rt.lastClosedReason, lastRetryCause = rt.lastRetryCause,
    connectEvents = rt.connectEvents or 0,
    lastReasonRaw = reasonRaw,
    lastReasonText = reasonText,
    lastReasonCode = reasonCode,
    errorText = reasonText,
    reasonCode = reasonCode,
    retryLimit = MAX_JOIN_AUTO_RETRIES,
    retryRemaining = retryRemaining,
    joinRetryPolicy = Main.joinRetryPolicy,
    features = featuresStatus, worldBus = rt.worldBus ~= nil,
    ghostView = ghostViewStatus,
    escMenu = escMenuStatus,
    stallWatch = stallWatchStatus,
  }
end

function Main.getRuntime()
  return runtime
end

Main._ensureSaveIgnores = ensureSaveIgnores

return Main
