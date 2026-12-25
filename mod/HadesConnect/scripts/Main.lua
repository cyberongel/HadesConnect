-- Main.lua - HadesConnect beta 1.0.5 launcher (pure Lua 5.2).
-- Single update-driven pump. Production waits for LoadMap/OnAnyLoad and only
-- connects from the ready map.

local Main = { version = "1.0.5" }

local runtime = nil
local genCounter = 0
local wrapperInfo = setmetatable({}, { __mode = "k" })

local function isFiniteNumber(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function loadSibling(name)
  if type(ModRequire) == "function" then
    local ok, mod = pcall(function() return ModRequire(name) end)
    if ok and mod ~= nil then return mod end
  end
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

local function ensureSaveIgnores()
  local si = rawget(_G, "SaveIgnores")
  if type(si) == "table" and rawget(si, "HC") == nil then
    pcall(function() si.HC = true end)
  end
end

local function makeLogger(opts)
  local sink = type(opts.log) == "function" and opts.log or nil
  local recent = {}
  local function log(msg)
    msg = tostring(msg)
    recent[#recent + 1] = msg
    if #recent > 60 then table.remove(recent, 1) end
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

local function scheduleRetry(rt, now, reason)
  local intent = rt.intent
  if intent == nil then return 0 end
  intent.attempts = (intent.attempts or 0) + 1
  local exp = math.min(intent.attempts - 1, 3)
  local delay = math.min(5000, 1000 * (2 ^ exp))
  intent.nextAttemptAt = now + delay
  rt.lastClosedReason = reason
  rtLog(rt, "intent retry in " .. tostring(delay) .. "ms attempts=" .. tostring(intent.attempts)
    .. " reason=" .. tostring(reason))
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
  if rt.intent ~= nil and rt.intent.key == key then
    if source ~= nil then rt.intent.source = source end
    return true
  end

  rt.intent = nil
  clearSyncPending(rt)
  local net = rt.net
  local netState = nil
  if type(net) == "table" and type(net.state) == "function" then
    local ok, v = pcall(net.state, net)
    if ok then netState = v end
  end
  if type(net) == "table" and type(net.close) == "function"
    and netState ~= "idle" and netState ~= "closed" then
    rt.ignoreNextClose = true
    pcall(net.close, net)
    rt.ignoreNextClose = false
  end

  local intent = {
    kind = kind, host = host, port = p, key = key,
    source = source or "manual",
    createdAt = resolveNow(rt),
    attempts = 0, lastAttemptAt = nil, nextAttemptAt = 0,
  }
  rt.intent = intent
  local ready = rt.phase == "ready" and rt.inMap == true
  rtLog(rt, "intent " .. key .. " source=" .. tostring(intent.source)
    .. (ready and " (map ready)" or " (deferred until map ready)"))
  return true
end

local function requestDisconnect(rt, reason)
  if runtime ~= rt or type(rt) ~= "table" or rt.phase == "stopped" then return false, "STOPPED" end
  reason = tostring(reason == nil and "manual" or reason)
  rt.intent = nil
  clearSyncPending(rt)
  local net = rt.net
  local netState = nil
  if type(net) == "table" and type(net.state) == "function" then
    local ok, v = pcall(net.state, net)
    if ok then netState = v end
  end
  if type(net) == "table" and type(net.close) == "function"
    and netState ~= "idle" and netState ~= "closed" then
    pcall(net.close, net)
  end
  rtLog(rt, "disconnected reason=" .. reason .. " (auto-retry cancelled)")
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
    rt.intent = nil
    rt.lastClosedReason = "open_failed:" .. e
    rtLog(rt, "intent connect failed kind=" .. tostring(intent.kind) .. " host=" .. hostText
      .. " port=" .. tostring(intent.port) .. " err=" .. e)
    return false, e
  end
  intent.lastAttemptAt = now
  rtLog(rt, "intent connect kind=" .. tostring(intent.kind) .. " host=" .. hostText
    .. " port=" .. tostring(intent.port) .. " attempt=" .. tostring(intent.attempts or 0))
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
  rtLog(rt, "state " .. dir .. " gen=" .. tostring(gen) .. " pid=" .. tostring(pid)
    .. " seq=" .. tostring(seq) .. " room=" .. tostring(room)
    .. " x=" .. tostring(x) .. " y=" .. tostring(y))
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
      local packed = table.pack(pcall(orig, ...))
      if not packed[1] then
        rt.inUpdate = false
        error(packed[2], 0)
      end
      local okMod, errMod = pcall(function()
        if runtime == rt and rt.gen == gen then
          if rt.readyPending and rt.readyToken ~= nil and rt.frameSeq >= rt.readyToken then
            resumeAfterLoad(rt, resolveNow(rt), "OnAnyLoad")
          end
          Main.update()
        end
      end)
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
  rtLog(rt, "hook degraded: setmetatable failed: " .. tostring(errSet))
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
  rt.loadGen = (rt.loadGen or 0) + 1
  rt.phase = "loading"
  rt.inMap = false
  rt.readyPending = false
  rt.readyToken = nil
  rt.lastReadyGen = nil
  if type(rt.ui) == "table" and type(rt.ui.suspend) == "function" then
    pcall(rt.ui.suspend)
  end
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
  local syncOpts = {
    cfg = cfg,
    sendRateHz = netOpts.sendRateHz,
    staleMs = netOpts.staleMs,
    interpDelayMs = netOpts.interpDelayMs,
    log = log,
    now = nowFn,
  }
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
    intent = nil, ignoreNextClose = false,
    lastClosedReason = nil, connectEvents = 0,
    hooked = false, hookName = nil, hookDegraded = false, coro = false,
    hookDeferred = false, hookWrappers = {}, hookOrigs = {},
    startedAt = nil,
    trace = { tx = {}, rx = {} },
  }
  runtime = rt
  Main._runtime = rt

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
        rt.intent.attempts = 0
        rt.intent.nextAttemptAt = nil
      end
      rt.connectEvents = (rt.connectEvents or 0) + 1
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
      if rt.intent == nil then return end
      local rsn = tostring(reason == nil and "" or reason)
      rt.lastClosedReason = rsn
      if rsn == "local_close" then
        rt.intent = nil
        rtLog(rt, "closed local_close: auto-retry cancelled")
        return
      end
      if rsn == "hello_timeout" or rsn == "reconnect_timeout" then
        if rt.phase ~= "ready" or not rt.inMap then
          rt.intent.nextAttemptAt = resolveNow(rt) + 1000
        else
          scheduleRetry(rt, resolveNow(rt), rsn)
        end
        return
      end
      rt.intent = nil
    end)
  end

  if Overlay ~= nil then
    local okOvI, errOvI = pcall(Overlay.install, rt)
    if not okOvI then
      log("Overlay.install failed: " .. tostring(errOvI))
      rt.overlay = nil
    end
  end

  if manual then
    local okTr, errTr = pcall(installStateTrace, rt)
    if not okTr then log("state trace install failed: " .. tostring(errTr)) end
  else
    installGameHooks(rt)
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
  ensureSaveIgnores()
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

  if type(rt.overlay) == "table" and type(rt.overlay.update) == "function" then
    local okOv, errOv = pcall(rt.overlay.update, rt, now)
    if not okOv and not rt.overlayErrLogged then
      rt.overlayErrLogged = true
      rtLog(rt, "overlay update error: " .. tostring(errOv))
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
  clearSyncPending(rt)
  if type(rt.overlay) == "table" and type(rt.overlay.stop) == "function" then
    pcall(rt.overlay.stop)
  end
  local hc = rawget(_G, "HC")
  if type(hc) == "table" then
    pcall(function()
      if hc.Runtime == rt then hc.Runtime = nil end
      if hc.Sync == rt.sync then hc.Sync = nil end
    end)
  end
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
    }
  end
  return {
    running = true, netState = netState, hooked = rt.hooked, hookName = rt.hookName,
    coro = false, hookDegraded = rt.hookDegraded, hookDeferred = rt.hookDeferred,
    tickMs = rt.tickMs, pumpInterval = rt.pumpInterval, lastPump = rt.lastPump,
    cfg = rt.cfg, sync = st, overlay = overlayState,
    version = Main.version, phase = rt.phase, inMap = rt.inMap == true,
    loadGen = rt.loadGen, lastReadyGen = rt.lastReadyGen, frameSeq = rt.frameSeq,
    manual = rt.manual == true, intent = intentCopy,
    lastClosedReason = rt.lastClosedReason, connectEvents = rt.connectEvents or 0,
  }
end

function Main.getRuntime()
  return runtime
end

Main._ensureSaveIgnores = ensureSaveIgnores

return Main
