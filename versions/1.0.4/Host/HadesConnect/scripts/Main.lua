-- Main.lua - HadesConnect beta 1.0 launcher (pure Lua 5.2).
-- Flow (docs/PROTOCOL.md §9.7): Config.load -> default transport (wraps HC.*) ->
-- Net.new(transport, opts) -> Sync.new(net, {cfg=cfg}) -> UI.install ->
-- net:host/join by role/autoStart. Main.update(nowMs) pumps net/sync/ui at a
-- <=50 ms cadence and is hooked into the game's per-frame update when possible.
-- NOTE: ModRequire is always called inside a closure (loader inspects the
-- immediate caller's source). No io/os dependency; logs go through HC.Log/opts.log.

local Main = { version = "1.0.2" }

local runtime = nil

local function loadSibling(name)
  if type(ModRequire) == "function" then
    local ok, mod = pcall(function() return ModRequire(name) end)
    if ok and mod ~= nil then return mod end
  end
  local src = ""
  local dbg = rawget(_G, "debug")
  if type(dbg) == "table" and type(dbg.getinfo) == "function" then
    -- pcall adds a C frame below getinfo, so probe levels 2..4 and skip "=[C]".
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

-- Default transport: dynamic wrapper around global HC.* (docs/PROTOCOL §9.5.1).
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

-- Hades Save() (Content/Scripts/Main.lua) walks pairs(_G) and serialises every
-- non-function global table with luabins. Our native HC table holds C functions and
-- makes Save() crash with "can't save: unsupported type detected". Add it to the
-- engine's SaveIgnores lookup as soon as that table exists.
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

local function tryWrapUpdate(rt)
  rt.hookWrappers = rt.hookWrappers or {}
  rt.hookOrigs = rt.hookOrigs or {}
  local wrappedAny = false
  for _, candidate in ipairs({ "update", "draw" }) do
    local fn = rawget(_G, candidate)
    if type(fn) == "function" and rt.hookWrappers[candidate] ~= fn then
      local orig = fn
      local name = candidate
      local wrapper = function(...)
        if runtime == rt then
          if not rt.hookFired then
            rt.hookFired = true
            rt.log("frame hook fired on _G." .. name)
          end
          local ok, err = pcall(Main.update)
          if not ok and not rt.hookErrLogged then
            rt.hookErrLogged = true
            rt.log("frame hook Main.update error: " .. tostring(err))
          end
        end
        return orig(...)
      end
      rawset(_G, name, wrapper)
      rt.hookWrappers[name] = wrapper
      rt.hookOrigs[name] = orig
      if not rt.hooked then
        rt.hooked = true
        rt.hookName = name
        rt.hookOrig = orig
        rt.hookWrapper = wrapper
      end
      rt.log("frame hook installed on _G." .. name)
      wrappedAny = true
    end
  end
  if wrappedAny or rt.hooked then
    local threadFn, waitFn = rawget(_G, "thread"), rawget(_G, "wait")
    if not rt.coro and type(threadFn) == "function" and type(waitFn) == "function" then
      local ok, err = pcall(threadFn, function()
        rt.coro = true
        rt.log("coroutine pump started (thread+wait)")
        while runtime == rt do
          local okU, errU = pcall(Main.update)
          if not okU and not rt.hookErrLogged then
            rt.hookErrLogged = true
            rt.log("coroutine Main.update error: " .. tostring(errU))
          end
          pcall(waitFn, 0.01, "HadesConnectSync")
        end
      end)
      if not ok then rt.log("coroutine pump start failed: " .. tostring(err)) end
    end
  end
  return wrappedAny or rt.hooked == true
end

local function installHook(rt)
  if rt.opts.installHook == false then
    rt.log("frame hook disabled by opts.installHook=false; call Main.update(nowMs) manually")
    return
  end
  tryWrapUpdate(rt)
  -- Native per-frame pump: Hades never calls Lua's _G.update while on the main
  -- menu, so the bridge DLL hooks SDL_PumpEvents/SDL_PollEvent and calls HC.Tick.
  local hc = rawget(_G, "HC")
  if type(hc) == "table" then
    hc.Tick = function()
      if runtime ~= rt then return end
      rt.nativeTicks = (rt.nativeTicks or 0) + 1
      if rt.nativeTicks == 1 then rt.log("native tick started") end
      if rt.nativeTicks % 6000 == 0 then
        local st = ""
        if type(hc.FrameHookStats) == "function" then st = " " .. tostring(hc.FrameHookStats()) end
        rt.log("native tick count=" .. rt.nativeTicks .. st)
      end
      local ok, err = pcall(Main.update)
      if not ok and not rt.nativeTickErrLogged then
        rt.nativeTickErrLogged = true
        rt.log("native tick Main.update error: " .. tostring(err))
      end
    end
    if type(hc.InstallFrameHook) == "function" then
      local ok, res = pcall(hc.InstallFrameHook)
      if ok then
        rt.log("native frame hook: " .. tostring(res))
      else
        rt.log("native frame hook failed: " .. tostring(res))
      end
    end
  end
  local OnPre = rawget(_G, "OnPreThingCreation")
  if type(OnPre) == "function" then
    local ok, err = pcall(OnPre, { function() tryWrapUpdate(rt) end })
    if not ok then rt.log("OnPreThingCreation registration failed: " .. tostring(err)) end
  end
  local OnLoad = rawget(_G, "OnAnyLoad")
  if type(OnLoad) == "function" then
    pcall(OnLoad, { func = function() tryWrapUpdate(rt) end })
  end
  local threadFn, waitFn = rawget(_G, "thread"), rawget(_G, "wait")
  if type(threadFn) == "function" and type(waitFn) == "function" then
    local ok, err = pcall(threadFn, function()
      while runtime == rt and not rt.hooked do
        pcall(Main.update)
        pcall(waitFn, 0.01, "HadesConnectSync")
      end
    end)
    if ok then
      rt.coro = true
      rt.log("coroutine fallback pump started (thread+wait)")
    else
      rt.log("coroutine fallback failed: " .. tostring(err))
    end
  end
  if not rt.coro then
    -- HadesModLoader runs init.lua before the game loads Content\Scripts\Main.lua,
    -- so _G.update/_G.draw are still nil at startup. Arm a deferred hook via the
    -- _G metatable: the moment the game defines global update/draw, __newindex
    -- fires and tryWrapUpdate wraps it.
    local getmt = rawget(_G, "getmetatable")
    local setmt = rawget(_G, "setmetatable")
    if type(getmt) == "function" and type(setmt) == "function" then
      local okMt, prevMt = pcall(getmt, _G)
      if okMt and (prevMt == nil or type(prevMt) == "table") then
        local prevNewIndex = nil
        if type(prevMt) == "table" then prevNewIndex = rawget(prevMt, "__newindex") end
        local mt = {}
        mt.__newindex = function(t, k, v)
          rawset(t, k, v)
          if k == "SaveIgnores" and type(v) == "table" then
            pcall(function() v.HC = true end)
          end
          if prevNewIndex ~= nil then
            if type(prevNewIndex) == "function" then
              pcall(prevNewIndex, t, k, v)
            elseif type(prevNewIndex) == "table" then
              prevNewIndex[k] = v
            end
          end
          if type(v) == "function" and (k == "update" or k == "draw") and runtime == rt then
            local before = rt.hookWrappers and rt.hookWrappers[k]
            if pcall(tryWrapUpdate, rt) and rt.hooked and before ~= rt.hookWrappers[k] then
              rt.log("frame hook installed on _G." .. tostring(k) .. " (deferred)")
            end
          end
          if runtime == rt and not rt.coro
            and type(rawget(_G, "thread")) == "function"
            and type(rawget(_G, "wait")) == "function"
            and type(rawget(_G, "NewStack")) == "function" then
            pcall(tryWrapUpdate, rt)
          end
        end
        local okSet, errSet = pcall(setmt, _G, mt)
        if okSet then
          rt.hookDeferred = true
          rt.meta = mt
          rt.prevMt = prevMt
          rt.log("deferred frame hook armed on _G.__newindex")
        else
          rt.hookDegraded = true
          rt.log("deferred hook setmetatable failed: " .. tostring(errSet) .. "; manual Main.update(nowMs) required")
        end
      else
        rt.hookDegraded = true
        rt.log("no frame hook available (update/draw/thread); manual Main.update(nowMs) required")
      end
    else
      rt.hookDegraded = true
      rt.log("no frame hook available (update/draw/thread); manual Main.update(nowMs) required")
    end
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

function Main.start(opts)
  opts = type(opts) == "table" and opts or {}
  ensureSaveIgnores()
  if runtime ~= nil then
    -- Strict singleton: a second start (duplicate init.lua load / ModRequire
    -- cache miss) must reuse the live runtime instead of creating a second
    -- Net instance with a new clientId, which used to make the host see a
    -- storm of peer_left/peer_joined replace events.
    if type(runtime.log) == "function" then
      pcall(runtime.log, "start ignored: already running (singleton)")
    end
    return runtime
  end
  local log, recent = makeLogger(opts)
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
  if type(opts.netOpts) == "table" then
    for k, v in pairs(opts.netOpts) do netOpts[k] = v end
  end

  local transport = opts.transport or Main.defaultTransport()
  local okNew, net, netErr = pcall(Net.new, transport, netOpts)
  if not okNew or type(net) ~= "table" then
    log("Net.new failed: " .. tostring(netErr or net))
    return nil, netErr or net
  end

  local syncOpts = {
    cfg = cfg,
    sendRateHz = netOpts.sendRateHz,
    staleMs = netOpts.staleMs,
    interpDelayMs = netOpts.interpDelayMs,
    log = log,
    now = opts.now or function() return transport.now() end,
  }
  if opts.hades ~= nil then syncOpts.hades = opts.hades end
  if opts.run ~= nil then syncOpts.run = opts.run end
  local okSync, sync, syncErr = pcall(Sync.new, net, syncOpts)
  if not okSync or type(sync) ~= "table" then
    log("Sync.new failed: " .. tostring(syncErr or sync))
    return nil, syncErr or sync
  end

  pcall(UI.install, net, sync, { log = log, cfg = cfg, refreshMs = tonumber(cfg.uiRefreshMs) or 250, fakeGhost = (opts.fakeGhost == true) or (cfg.fakeGhost == true) })

  local rt = {
    cfg = cfg, net = net, sync = sync, ui = UI, overlay = Overlay, transport = transport,
    opts = opts, log = log, logs = recent,
    tickMs = tickMs, pumpInterval = pumpInterval,
    lastPump = nil, nowFn = opts.now or transport.now,
    hooked = false, coro = false, hookDegraded = false,
  }
  runtime = rt
  Main._runtime = rt

  local hc = rawget(_G, "HC")
  if type(hc) == "table" then
    pcall(function() hc.Runtime = rt; hc.Sync = sync end)
  end
  if Overlay ~= nil then
    local okOvI, errOvI = pcall(Overlay.install, rt)
    if not okOvI then
      log("Overlay.install failed: " .. tostring(errOvI))
      rt.overlay = nil
    end
  end

  if opts.hook ~= false then installHook(rt) end

  local autoStart = cfg.autoStart ~= false
  if opts.autoStart ~= nil then autoStart = opts.autoStart and true or false end
  local role = opts.role or cfg.role or "off"
  if autoStart then
    if role == "host" then
      local okH, res, err = pcall(net.host, net, tonumber(cfg.port) or 27777)
      log("net:host(" .. tostring(cfg.port) .. ") -> " .. tostring(res) .. (err and (" err=" .. tostring(err)) or ""))
      if not okH then log("net:host raised: " .. tostring(res)) end
    elseif role == "join" then
      local okJ, res, err = pcall(net.join, net, tostring(cfg.host or "127.0.0.1"), tonumber(cfg.port) or 27777)
      log("net:join(" .. tostring(cfg.host) .. ":" .. tostring(cfg.port) .. ") -> " .. tostring(res) .. (err and (" err=" .. tostring(err)) or ""))
      if not okJ then log("net:join raised: " .. tostring(res)) end
    end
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
  if now == nil or now ~= now then
    if type(rt.nowFn) == "function" then
      local ok, v = pcall(rt.nowFn)
      if ok and type(v) == "number" then now = v end
    end
    if now == nil then now = rt.lastPump or 0 end
  end
  if rt.lastPump ~= nil and now >= rt.lastPump and (now - rt.lastPump) < rt.pumpInterval then
    return false
  end
  rt.lastPump = now
  local net, sync, ui = rt.net, rt.sync, rt.ui
  if net and type(net.update) == "function" then pcall(net.update, net, now) end
  if type(rt.overlay) == "table" and type(rt.overlay.update) == "function" then
    pcall(rt.overlay.update, rt, now)
  end
  if sync and type(sync.update) == "function" then pcall(sync.update, sync, now) end
  if ui and type(ui.tick) == "function" then pcall(ui.tick, ui, now) end
  return true
end
Main.tick = Main.update

function Main.stop()
  local rt = runtime
  if rt == nil then return false end
  runtime = nil
  Main._runtime = nil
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
  if rt.hookWrappers ~= nil then
    for name, wrapper in pairs(rt.hookWrappers) do
      if rawget(_G, name) == wrapper then rawset(_G, name, rt.hookOrigs[name]) end
    end
  end
  if rt.meta ~= nil then
    local gm = rawget(_G, "getmetatable")
    local sm = rawget(_G, "setmetatable")
    if type(gm) == "function" and type(sm) == "function" then
      local okCur, curMt = pcall(gm, _G)
      if okCur and curMt == rt.meta then pcall(sm, _G, rt.prevMt) end
    end
  end
  local kt = rawget(_G, "killTaggedThreads")
  if type(kt) == "function" then pcall(kt, "HadesConnectSync") end
  if type(rt.ui) == "table" and type(rt.ui.uninstall) == "function" then pcall(rt.ui.uninstall) end
  if type(rt.sync) == "table" and type(rt.sync.close) == "function" then pcall(rt.sync.close) end
  if type(rt.net) == "table" and type(rt.net.close) == "function" then pcall(rt.net.close) end
  if type(rt.log) == "function" then rt.log("stopped") end
  return true
end

function Main.status()
  local rt = runtime
  if rt == nil then return { running = false } end
  local st = nil
  if type(rt.sync) == "table" and type(rt.sync.status) == "function" then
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
  return {
    running = true, netState = netState, hooked = rt.hooked, hookName = rt.hookName,
    coro = rt.coro, hookDegraded = rt.hookDegraded, hookDeferred = rt.hookDeferred, tickMs = rt.tickMs,
    pumpInterval = rt.pumpInterval, lastPump = rt.lastPump,
    cfg = rt.cfg, sync = st, overlay = overlayState,
  }
end

function Main.getRuntime()
  return runtime
end

-- internal helper exposed for regression tests (black-screen Save() fix)
Main._ensureSaveIgnores = ensureSaveIgnores

return Main
