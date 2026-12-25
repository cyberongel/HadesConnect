-- tests/test_beta105.lua - HadesConnect beta 1.0.5 regression suite (T04).
-- Covers B105-NAT/HOOK/MAP/NET/STATUS plus P6 revision clauses:
-- single update driver, deferred hooks, LoadMap pause/resume, intent supervision,
-- dual independent Main environments for NET-003, and TX/RX trace guards.

local H = dofile("tests/harness.lua")
local Fake = dofile("tests/fake_transport.lua")
local ROOT = H.scriptsDir()
local HC = _G.HC

local function check(id, cond, detail)
  H.check("B105-" .. id, cond and true or false, detail)
end

local function newLog()
  local logs = {}
  return logs, function(msg) logs[#logs + 1] = tostring(msg) end
end

local function hasLog(logs, substr)
  for i = 1, #logs do
    if tostring(logs[i]):find(substr, 1, true) then return true end
  end
  return false
end

local function countLog(logs, pattern)
  local n = 0
  for i = 1, #logs do
    if tostring(logs[i]):find(pattern) then n = n + 1 end
  end
  return n
end

local function findLogMatch(logs, pattern)
  local out = {}
  for i = 1, #logs do
    local m = tostring(logs[i]):match(pattern)
    if m then out[#out + 1] = { line = tostring(logs[i]), cap = m } end
  end
  return out
end

local WATCH = {
  "update", "LoadMap", "OnAnyLoad", "SaveIgnores", "CurrentRun", "GetLocation",
  "SpawnObstacle", "Attach", "CreateTextBox", "ModifyTextBox", "DestroyTextBox",
  "Destroy", "Teleport", "Color", "HOOK_NEW_KEY", "HOOK_NEW_KEY2", "HOOK_INDEX_PROBE",
  "draw", "gotArg",
}

local function snapshotGlobals()
  local s = {}
  for k, v in pairs(_G) do s[k] = v end
  return s
end

local activeRts = {}

local function track(Main, rt)
  if type(rt) == "table" then activeRts[#activeRts + 1] = { Main = Main, rt = rt } end
  return rt
end

local function runCase(name, fn)
  activeRts = {}
  local snap = snapshotGlobals()
  local origMeta = getmetatable(_G)
  local hcSnap = {}
  for k, v in pairs(HC) do hcSnap[k] = v end
  local ok, err = xpcall(fn, debug.traceback)
  for i = #activeRts, 1, -1 do
    local e = activeRts[i]
    if type(e.Main) == "table" and type(e.Main.stop) == "function" then
      pcall(e.Main.stop)
    end
  end
  local hcExtra = {}
  for k in pairs(HC) do if hcSnap[k] == nil then hcExtra[#hcExtra + 1] = k end end
  for i = 1, #hcExtra do rawset(HC, hcExtra[i], nil) end
  for k, v in pairs(hcSnap) do if rawget(HC, k) ~= v then rawset(HC, k, v) end end
  setmetatable(_G, origMeta)
  local gExtra = {}
  for k in pairs(_G) do if snap[k] == nil then gExtra[#gExtra + 1] = k end end
  for i = 1, #gExtra do rawset(_G, gExtra[i], nil) end
  for k, v in pairs(snap) do if rawget(_G, k) ~= v then rawset(_G, k, v) end end
  if not ok then
    H.fail("B105-" .. tostring(name) .. "-EXC", "uncaught: " .. tostring(err))
  end
end

local function loadMain()
  local Main, err = H.loadModule("Main.lua")
  if type(Main) ~= "table" then error("Main.lua load failed: " .. tostring(err)) end
  return Main
end

local NetMod = nil
local function netModule()
  if not NetMod then
    local m, e = H.loadModule("Net.lua")
    if type(m) ~= "table" then error("Net.lua load failed: " .. tostring(e)) end
    NetMod = m
  end
  return NetMod
end

local function baseCfg(over)
  local cfg = {
    autoStart = false, role = "off", host = "127.0.0.1", port = 27777,
    name = "tester", tickMs = 50, uiRefreshMs = 50,
  }
  for k, v in pairs(over or {}) do cfg[k] = v end
  return cfg
end

local function instrumentEndpoint(world, ip)
  local ep = world:newEndpoint(ip or "127.0.0.1")
  local c = { opens = {}, openHost = 0, openClient = 0, closes = 0, sends = 0, failOpenClient = nil }
  local oOpenHost, oOpenClient, oClose, oSend = ep.openHost, ep.openClient, ep.close, ep.send
  ep.openHost = function(...)
    local a1 = ...
    c.openHost = c.openHost + 1
    c.opens[#c.opens + 1] = { kind = "host", t = world.time, port = a1 }
    return oOpenHost(...)
  end
  ep.openClient = function(...)
    local a1, a2 = ...
    c.openClient = c.openClient + 1
    c.opens[#c.opens + 1] = { kind = "join", t = world.time, host = a1, port = a2 }
    if c.failOpenClient == "throw" then error("openClient-boom", 0) end
    if c.failOpenClient == "fail" then return false, "OPEN_TEST_ERR" end
    return oOpenClient(...)
  end
  ep.close = function(...) c.closes = c.closes + 1; return oClose(...) end
  ep.send = function(...) c.sends = c.sends + 1; return oSend(...) end
  return ep, c
end

local function installGameMocks(room)
  local c = { spawn = 0, attach = 0, create = 0, modify = 0, destroyBox = 0, destroy = 0, teleport = 0, getloc = 0 }
  local alive, nextId = {}, 700
  c.alive = alive
  rawset(_G, "Color", { White = { 1, 1, 1, 1 } })
  rawset(_G, "CurrentRun", { Hero = { ObjectId = 42 }, CurrentRoom = { Name = room or "RoomA" } })
  rawset(_G, "GetLocation", function(args)
    c.getloc = c.getloc + 1
    return { X = 10, Y = 20 }
  end)
  rawset(_G, "SpawnObstacle", function(args)
    c.spawn = c.spawn + 1
    nextId = nextId + 1
    alive[nextId] = {
      id = nextId, group = args.Group, x = args.LocationX, y = args.LocationY,
      attachedTo = args.Attach and args.DestinationId or nil,
      offsetX = args.OffsetX, offsetY = args.OffsetY,
    }
    return nextId
  end)
  rawset(_G, "Attach", function(args)
    c.attach = c.attach + 1
    local rec = alive[args.Id]
    if rec ~= nil then
      rec.attached = true
      rec.attachedTo = args.DestinationId
      rec.offsetX = args.OffsetX
      rec.offsetY = args.OffsetY
    end
    return true
  end)
  rawset(_G, "CreateTextBox", function(args)
    c.create = c.create + 1
    if alive[args.Id] == nil then error("CreateTextBox unknown anchor " .. tostring(args.Id)) end
    alive[args.Id].text = args.Text
    return args.Id
  end)
  rawset(_G, "ModifyTextBox", function(args)
    c.modify = c.modify + 1
    if alive[args.Id] == nil then error("ModifyTextBox unknown anchor " .. tostring(args.Id)) end
    alive[args.Id].text = args.Text
  end)
  rawset(_G, "DestroyTextBox", function(args)
    c.destroyBox = c.destroyBox + 1
    if alive[args.Id] ~= nil then alive[args.Id].text = nil end
  end)
  rawset(_G, "Destroy", function(args)
    c.destroy = c.destroy + 1
    if alive[args.Id] ~= nil then alive[args.Id] = nil end
  end)
  rawset(_G, "Teleport", function(args)
    c.teleport = c.teleport + 1
    local rec = alive[args.Id]
    if rec ~= nil then
      rec.x = args.OffsetX
      rec.y = args.OffsetY
      rec.teleports = (rec.teleports or 0) + 1
    end
    return true
  end)
  return c
end

local function aliveBoxCount(c)
  local n = 0
  for _, box in pairs(c.alive) do if box.text ~= nil then n = n + 1 end end
  return n
end

local function liveBoxByText(c, text)
  local found = nil
  for _, rec in pairs(c.alive) do
    if rec.text == text then
      if found ~= nil then return nil, "duplicate live label " .. tostring(text) end
      found = rec
    end
  end
  return found
end

local function near(a, b, tol)
  if type(a) ~= "number" or type(b) ~= "number" then return false end
  if a ~= a or b ~= b then return false end
  return math.abs(a - b) <= (tol or 0.01)
end

local function pump(world, totalMs, step, fns)
  local elapsed = 0
  while elapsed < totalMs do
    local dt = math.min(step, totalMs - elapsed)
    world:advance(dt)
    elapsed = elapsed + dt
    for i = 1, #fns do fns[i](world.time) end
  end
end

local function makePlainHost(world, port, opts)
  local ep = world:newEndpoint("127.0.0.1")
  local opt = { name = "Host" }
  for k, v in pairs(opts or {}) do opt[k] = v end
  local net = netModule().new(ep, opt)
  local ev = { connected = 0, closeds = {}, states = 0, selfId = nil }
  net:on("connected", function(id, roster, cfg, rejoin)
    ev.connected = ev.connected + 1; ev.selfId = id
  end)
  net:on("closed", function(reason) ev.closeds[#ev.closeds + 1] = tostring(reason) end)
  net:on("state", function(snap, pid) ev.states = ev.states + 1; ev.lastSnap = snap; ev.lastPid = pid end)
  local ok, err = net:host(port)
  return net, ep, ev, ok, err
end

local function countPlayers(net)
  local n = 0
  for _, pl in pairs(net:players() or {}) do
    if type(pl) ~= "table" or pl.connected ~= false then n = n + 1 end
  end
  return n
end

-- ===========================================================================
-- NAT: native binding surface / disabled frame hook (T01)
-- ===========================================================================
H.section("NAT native bindings")
check("NAT-000", type(HC) == "table", "HC type=" .. type(HC))
check("NAT-001a", HC.InstallFrameHook() == false, "InstallFrameHook=" .. tostring(HC.InstallFrameHook and HC.InstallFrameHook()))
check("NAT-001b", HC.FrameHookTicks() == 0, "FrameHookTicks=" .. tostring(HC.FrameHookTicks and HC.FrameHookTicks()))
check("NAT-001c", HC.FrameHookStats() == "disabled", "FrameHookStats=" .. tostring(HC.FrameHookStats and HC.FrameHookStats()))
local mwOk, mwRes = pcall(HC.MarkWorldReady)
check("NAT-001d", mwOk and (mwRes == nil), "pcall=" .. tostring(mwOk) .. " res=" .. tostring(mwRes))

local REQ_HC = {
  "NetHost", "NetJoin", "NetClose", "NetSend", "NetPoll", "NetTime", "NetPort", "NetIPs",
  "Log", "ConfigText", "Version",
  "OverlayStart", "OverlayStop", "OverlayShow", "OverlayVisible", "OverlayPoll",
  "OverlaySetStatus", "OverlaySetConfig",
  "InstallFrameHook", "FrameHookTicks", "FrameHookStats", "MarkWorldReady",
}
local missing = {}
for _, n in ipairs(REQ_HC) do
  if type(HC[n]) ~= "function" then missing[#missing + 1] = n end
end
check("NAT-002a", #missing == 0, "missing=" .. table.concat(missing, ","))
local natVer = HC.Version()
check("NAT-002b", type(natVer) == "string" and natVer:find("1.1.0", 1, true) ~= nil, "version=" .. tostring(natVer))
check("NAT-002c", HC.InstallFrameHook() == false and HC.FrameHookTicks() == 0 and HC.FrameHookStats() == "disabled",
  "second call disabled")

-- ===========================================================================
-- HOOK: production hooks, metatable, ownership restore (T02)
-- ===========================================================================
H.section("HOOK production hooks")

runCase("HOOK-001", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local rt, err = Main.start({ cfg = baseCfg(), transport = ep, now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("HOOK-001a", type(rt) == "table", "start err=" .. tostring(err))
  if type(rt) ~= "table" then return end
  check("HOOK-001b", rt.phase == "loading" and rt.inMap == false and rt.manual == false,
    "phase=" .. tostring(rt.phase) .. " inMap=" .. tostring(rt.inMap))
  check("HOOK-001c", rt.meta ~= nil and getmetatable(_G) == rt.meta, "meta installed=" .. tostring(getmetatable(_G) == rt.meta))
  check("HOOK-001d", hasLog(logs, "deferred hook armed on _G.__newindex"), "log missing deferred")
  local origUpd, origMap = 0, 0
  _G.update = function() origUpd = origUpd + 1; return "u" end
  _G.LoadMap = function() origMap = origMap + 1; return "m" end
  local gotCb, gotArg
  _G.OnAnyLoad = function(t) gotArg = t; gotCb = type(t) == "table" and t[1] or nil end
  local wUpd, wMap = rawget(_G, "update"), rawget(_G, "LoadMap")
  check("HOOK-001e", type(wUpd) == "function" and wUpd == rt.hookWrappers.update and wUpd ~= rt.hookOrigs.update
    and type(wMap) == "function" and wMap == rt.hookWrappers.LoadMap and wMap ~= rt.hookOrigs.LoadMap,
    "wrapped update/map")
  check("HOOK-001f", hasLog(logs, "hook installed: update gen=1") and hasLog(logs, "hook installed: LoadMap gen=1"),
    "hook logs absent")
  check("HOOK-001g", hasLog(logs, "OnAnyLoad registered") and type(gotCb) == "function" and rt.onAnyLoadFn ~= nil
    and type(gotArg) == "table" and gotArg[1] == gotCb and gotArg.callback == nil,
    "OnAnyLoad registered=" .. tostring(hasLog(logs, "OnAnyLoad registered")) .. " cb=" .. type(gotCb)
      .. " arg=" .. H.repr(gotArg))
  local r1, r2 = wUpd(), wMap()
  check("HOOK-001h", origUpd == 1 and origMap == 1 and r1 == "u" and r2 == "m",
    "origUpd=" .. origUpd .. " origMap=" .. origMap .. " r1=" .. tostring(r1) .. " r2=" .. tostring(r2))
end)

runCase("HOOK-002", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local origUpd = 0
  local regCalls = 0
  local regCb
  rawset(_G, "update", function() origUpd = origUpd + 1 end)
  local onLoad = function(t) regCalls = regCalls + 1; regCb = type(t) == "table" and t[1] or nil end
  rawset(_G, "OnAnyLoad", onLoad)
  local rt, err = Main.start({ cfg = baseCfg(), transport = ep, now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("HOOK-002a", type(rt) == "table", "start err=" .. tostring(err))
  if type(rt) ~= "table" then return end
  local wUpd = rawget(_G, "update")
  local rt2, err2 = Main.start({ cfg = baseCfg(), transport = ep, now = function() return world.time end, log = logFn })
  check("HOOK-002b", rt2 == rt and hasLog(logs, "start ignored: already running (singleton)"),
    "singleton same=" .. tostring(rt2 == rt) .. " err2=" .. tostring(err2))
  for _ = 1, 5 do wUpd() end
  check("HOOK-002c", origUpd == 5 and rt.frameSeq == 5, "orig=" .. origUpd .. " frameSeq=" .. tostring(rt.frameSeq))
  check("HOOK-002d", rawget(_G, "update") == wUpd and rt.hookWrappers.update == wUpd, "no double wrapper")
  rawset(_G, "OnAnyLoad", nil)
  _G.OnAnyLoad = onLoad
  check("HOOK-002e", regCalls == 1 and rt.onAnyLoadFn == onLoad and type(regCb) == "function",
    "regCalls=" .. regCalls .. " sameFn=" .. tostring(rt.onAnyLoadFn == onLoad))
  check("HOOK-002f", countLog(logs, "OnAnyLoad registered") == 1, "registered logs=" .. countLog(logs, "OnAnyLoad registered"))
end)

runCase("HOOK-003", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  local indexTbl = { HOOK_INDEX_PROBE = 777 }
  local prevCalls, prevTable = {}, {}
  local function prevFn(t, k, v) prevCalls[#prevCalls + 1] = { k = k, v = v } end
  local origMt = { __index = indexTbl, __newindex = prevFn }
  setmetatable(_G, origMt)
  local origUpd = 0
  rawset(_G, "update", function() origUpd = origUpd + 1 end)
  local rt = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("HOOK-003a", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  local mt = getmetatable(_G)
  check("HOOK-003b", mt ~= nil and mt ~= origMt and mt.__index == indexTbl,
    "index preserved=" .. tostring(mt and mt.__index == indexTbl))
  check("HOOK-003c", HOOK_INDEX_PROBE == 777, "index lookup=" .. tostring(HOOK_INDEX_PROBE))
  check("HOOK-003d", rawget(_G, "update") == rt.hookWrappers.update and rt.hookWrappers.update ~= nil, "update wrapped")
  _G.HOOK_NEW_KEY = "abc"
  check("HOOK-003e", #prevCalls == 1 and prevCalls[1].k == "HOOK_NEW_KEY" and rawget(_G, "HOOK_NEW_KEY") == "abc",
    "prevFn calls=" .. #prevCalls)
  _G.SaveIgnores = { debug = true }
  check("HOOK-003f", type(rawget(_G, "SaveIgnores")) == "table" and _G.SaveIgnores.HC == true,
    "SaveIgnores.HC=" .. tostring(_G.SaveIgnores and _G.SaveIgnores.HC))
  check("HOOK-003g", #prevCalls == 2 and prevCalls[2].k == "SaveIgnores", "SaveIgnores forwarded")
  -- table-form previous __newindex
  local okStop = Main.stop()
  check("HOOK-003h", okStop == true and getmetatable(_G) == origMt, "stop restores orig mt")
  rawset(_G, "HOOK_NEW_KEY", nil); rawset(_G, "SaveIgnores", nil)
  local origMt2 = { __index = indexTbl, __newindex = prevTable }
  setmetatable(_G, origMt2)
  rawset(_G, "update", function() origUpd = origUpd + 1 end)
  local rt2 = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt2)
  check("HOOK-003i", type(rt2) == "table" and getmetatable(_G) ~= origMt2, "second start meta installed")
  _G.HOOK_NEW_KEY2 = 99
  check("HOOK-003j", prevTable.HOOK_NEW_KEY2 == 99 and rawget(_G, "HOOK_NEW_KEY2") == 99,
    "prev table newindex=" .. tostring(prevTable.HOOK_NEW_KEY2))
end)

runCase("HOOK-004", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  local origMeta = getmetatable(_G)
  local origUpdCount, origMapCount = 0, 0
  local origUpd = function() origUpdCount = origUpdCount + 1; return "o" end
  local origMap = function() origMapCount = origMapCount + 1; return "m" end
  rawset(_G, "update", origUpd)
  rawset(_G, "LoadMap", origMap)
  local rt = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("HOOK-004a", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  local wUpd = rt.hookWrappers.update
  local ok = Main.stop()
  check("HOOK-004b", ok == true and rawget(_G, "update") == origUpd and rawget(_G, "LoadMap") == origMap
    and getmetatable(_G) == origMeta and hasLog(logs, "stopped"), "clean restore")
  local netU, syncU, uiT = 0, 0, 0
  rt.net.update = function() netU = netU + 1 end
  rt.sync.update = function() syncU = syncU + 1 end
  rt.ui.tick = function() uiT = uiT + 1 end
  local logsBefore = #logs
  local ret = wUpd()
  local errAfter = 0
  for i = logsBefore + 1, #logs do if tostring(logs[i]):find("error", 1, true) then errAfter = errAfter + 1 end end
  check("HOOK-004c", origUpdCount == 1 and ret == "o" and netU == 0 and syncU == 0 and uiT == 0 and errAfter == 0,
    "old wrapper passthrough orig=" .. origUpdCount .. " net=" .. netU .. " sync=" .. syncU .. " ui=" .. uiT .. " err=" .. errAfter)
  -- game replaces update before stop -> keep game function, log kept modified global
  logs, logFn = newLog()
  rawset(_G, "update", origUpd)
  rawset(_G, "LoadMap", origMap)
  local rt2 = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt2)
  local w2 = rt2.hookWrappers.update
  local newGame = function() return "newgame" end
  _G.update = newGame
  local ok2 = Main.stop()
  check("HOOK-004d", ok2 == true and rawget(_G, "update") == newGame, "kept new game global")
  check("HOOK-004e", hasLog(logs, "stop: kept modified global update"), "kept log missing")
  check("HOOK-004f", rawget(_G, "LoadMap") == origMap, "unmodified LoadMap restored")
  local before = origUpdCount
  local r3 = w2()
  check("HOOK-004g", r3 == "o" and origUpdCount == before + 1, "stale wrapper after stop runs only orig")
end)

runCase("HOOK-005", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  local origUpdCount = 0
  rawset(_G, "update", function() origUpdCount = origUpdCount + 1; return "orig" end)
  local rt1 = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt1)
  check("HOOK-005a", type(rt1) == "table", "rt1 failed")
  if type(rt1) ~= "table" then return end
  local w1 = rt1.hookWrappers.update
  Main.stop()
  local logs2 = {}
  local rt2 = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = function(m) logs2[#logs2 + 1] = tostring(m) end })
  track(Main, rt2)
  check("HOOK-005b", type(rt2) == "table" and rt2 ~= rt1 and rawget(_G, "update") == rt2.hookWrappers.update, "rt2 wrapped")
  local syncU, uiT = 0, 0
  rt2.sync.update = function() syncU = syncU + 1 end
  rt2.ui.tick = function() uiT = uiT + 1 end
  local before = origUpdCount
  local r = w1()
  check("HOOK-005c", r == "orig" and origUpdCount == before + 1, "old wrapper runs orig")
  check("HOOK-005d", rt2.frameSeq == 0 and syncU == 0 and uiT == 0, "rt2 untouched frameSeq=" .. tostring(rt2.frameSeq) .. " sync=" .. syncU)
  check("HOOK-005e", not hasLog(logs2, "update wrapper error"), "no error log")
  rawget(_G, "update")()
  check("HOOK-005f", rt2.frameSeq == 1 and origUpdCount == before + 2, "new wrapper works frameSeq=" .. tostring(rt2.frameSeq))
end)

runCase("HOOK-006", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  local failFirst = true
  local origCount = 0
  local origUpd = function()
    if failFirst then failFirst = false; error("origin-boom-1", 0) end
    origCount = origCount + 1
    return "ok", 2
  end
  rawset(_G, "update", origUpd)
  local cb
  rawset(_G, "OnAnyLoad", function(t) cb = type(t) == "table" and t[1] or nil end)
  local rt = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("HOOK-006a", type(rt) == "table" and type(cb) == "function", "setup failed")
  if type(rt) ~= "table" then return end
  cb()
  local ok1, err1 = pcall(rawget(_G, "update"))
  check("HOOK-006b", ok1 == false and tostring(err1):find("origin-boom-1", 1, true) ~= nil,
    "err=" .. tostring(err1))
  check("HOOK-006c", rt.inUpdate == false, "inUpdate after throw=" .. tostring(rt.inUpdate))
  check("HOOK-006d", rt.phase == "loading", "phase after throw=" .. tostring(rt.phase))
  cb()
  local ok2, r1, r2 = pcall(rawget(_G, "update"))
  check("HOOK-006e", ok2 == true and r1 == "ok" and r2 == 2 and origCount == 1,
    "retry ok=" .. tostring(ok2) .. " r1=" .. tostring(r1) .. " r2=" .. tostring(r2) .. " orig=" .. origCount)
  check("HOOK-006f", rt.phase == "ready" and rt.inMap == true, "resumed phase=" .. tostring(rt.phase))
  check("HOOK-006g", rt.inUpdate == false, "lock cleared after success")
end)

runCase("HOOK-007", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  local nested = true
  local origCount = 0
  local origUpd
  origUpd = function(...)
    origCount = origCount + 1
    if nested then nested = false; _G.update() end
    return "a", nil, "c"
  end
  rawset(_G, "update", origUpd)
  local cb
  rawset(_G, "OnAnyLoad", function(t) cb = type(t) == "table" and t[1] or nil end)
  local rt = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("HOOK-007a", type(rt) == "table" and type(cb) == "function", "setup failed")
  if type(rt) ~= "table" then return end
  local syncU, netU = 0, 0
  rt.sync.update = function() syncU = syncU + 1 end
  rt.net.update = function() netU = netU + 1 end
  cb()
  local r = table.pack(rawget(_G, "update")("arg1"))
  check("HOOK-007b", r[1] == "a" and r[2] == nil and r[3] == "c" and r.n == 3,
    "returns n=" .. tostring(r.n) .. " r1=" .. tostring(r[1]) .. " r3=" .. tostring(r[3]))
  check("HOOK-007c", origCount == 2, "nested orig calls=" .. origCount)
  check("HOOK-007d", rt.frameSeq == 1, "frameSeq=" .. tostring(rt.frameSeq))
  check("HOOK-007e", syncU == 1 and netU == 1, "Main.update once sync=" .. syncU .. " net=" .. netU)
  check("HOOK-007f", rt.inUpdate == false and not hasLog(logs, "update wrapper error"), "lock/error clean")
end)

runCase("HOOK-008", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  local loadOrig, loadResumed = 0, 0
  local yieldOnce = true
  local origMap = function(...)
    loadOrig = loadOrig + 1
    local args = table.pack(...)
    if yieldOnce then yieldOnce = false; coroutine.yield("pause-door") end
    loadResumed = loadResumed + 1
    return "L", nil, args.n
  end
  rawset(_G, "LoadMap", origMap)
  rawset(_G, "update", function() end)
  local cb
  rawset(_G, "OnAnyLoad", function(t) cb = type(t) == "table" and t[1] or nil end)
  local rt = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("HOOK-008a", type(rt) == "table" and type(cb) == "function", "setup failed")
  if type(rt) ~= "table" then return end
  cb(); rawget(_G, "update")()
  local co = coroutine.create(function(...) return _G.LoadMap(...) end)
  local r1 = table.pack(coroutine.resume(co, "a", "b"))
  check("HOOK-008b", r1[1] == true and r1[2] == "pause-door" and coroutine.status(co) == "suspended",
    "yield r1=" .. tostring(r1[1]) .. " v=" .. tostring(r1[2]) .. " st=" .. coroutine.status(co))
  local genAfterYield = rt.loadGen
  local okMain, m1, m2, m3 = pcall(_G.LoadMap, "main")
  check("HOOK-008c", okMain == true and m1 == "L" and m2 == nil and m3 == 1,
    "other coroutine ok=" .. tostring(okMain) .. " m1=" .. tostring(m1) .. " m3=" .. tostring(m3))
  check("HOOK-008d", rt.loadGen == genAfterYield + 1 and loadOrig == 2,
    "loadGen=" .. tostring(rt.loadGen) .. " (afterYield " .. tostring(genAfterYield) .. ") orig=" .. loadOrig)
  local r2 = table.pack(coroutine.resume(co))
  check("HOOK-008e", r2[1] == true and r2[2] == "L" and r2[3] == nil and r2[4] == 2 and coroutine.status(co) == "dead",
    "resume r2=" .. tostring(r2[1]) .. " v2=" .. tostring(r2[2]) .. " v4=" .. tostring(r2[4]))
  check("HOOK-008f", loadResumed == 2 and loadOrig == 2, "resumed=" .. loadResumed .. " orig=" .. loadOrig)
  local genBefore = rt.loadGen
  local ok3 = pcall(_G.LoadMap, "again")
  check("HOOK-008g", ok3 == true and rt.loadGen == genBefore + 1 and loadOrig == 3,
    "third call gen=" .. tostring(rt.loadGen))
  check("HOOK-008h", hasLog(logs, "LoadMap begin gen="), "LoadMap logs present")
end)

runCase("HOOK-008b", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  local depth, innerCalls = 0, 0
  local origMap = function()
    depth = depth + 1
    local myDepth = depth
    if myDepth == 1 then
      local ok, a, b = pcall(_G.LoadMap)
      if ok then innerCalls = innerCalls + 1 end
      return "outer", myDepth
    end
    return "inner", myDepth
  end
  rawset(_G, "LoadMap", origMap)
  rawset(_G, "update", function() end)
  rawset(_G, "OnAnyLoad", function(t) end)
  local rt = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("HOOK-008b-a", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  local ok, r1, r2 = pcall(_G.LoadMap)
  check("HOOK-008b-b", ok == true and r1 == "outer" and r2 == 1, "outer ok=" .. tostring(ok) .. " r1=" .. tostring(r1))
  check("HOOK-008b-c", rt.loadGen == 1, "loadGen=" .. tostring(rt.loadGen))
  check("HOOK-008b-d", countLog(logs, "LoadMap begin") == 1, "begin logs=" .. countLog(logs, "LoadMap begin"))
end)

runCase("HOOK-009", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  rawset(_G, "update", function() end)
  rawset(_G, "LoadMap", function() end)
  local cb
  rawset(_G, "OnAnyLoad", function(t) cb = type(t) == "table" and t[1] or nil end)
  local rt = Main.start({ cfg = baseCfg({ tickMs = 200 }), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("HOOK-009a", type(rt) == "table" and type(cb) == "function", "setup failed")
  if type(rt) ~= "table" then return end
  cb()
  rawget(_G, "update")()
  check("HOOK-009b", rt.phase == "ready" and rt.lastPump == world.time,
    "phase=" .. tostring(rt.phase) .. " lastPump=" .. tostring(rt.lastPump) .. " now=" .. tostring(world.time))
  local syncU, uiT = 0, 0
  local realUiTick = rt.ui.tick
  rt.sync.update = function() syncU = syncU + 1 end
  rt.ui.tick = function() uiT = uiT + 1 end
  local okMap = pcall(_G.LoadMap)
  world:advance(10)
  check("HOOK-009c", okMap and rt.phase == "loading" and world.time - rt.lastPump < rt.pumpInterval,
    "phase=" .. tostring(rt.phase) .. " dt=" .. tostring(world.time - (rt.lastPump or 0)) .. " interval=" .. tostring(rt.pumpInterval))
  cb()
  rawget(_G, "update")()
  check("HOOK-009d", rt.phase == "ready" and rt.lastPump == world.time,
    "resumed=" .. tostring(rt.phase) .. " lastPump=" .. tostring(rt.lastPump) .. " now=" .. tostring(world.time))
  check("HOOK-009e", syncU == 1 and uiT == 1, "first frame pumped sync=" .. syncU .. " ui=" .. uiT)
  local throttled = Main.update(world.time + 5)
  check("HOOK-009f", throttled == false, "next immediate update throttled=" .. tostring(throttled))
end)

runCase("HOOK-010", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  rawset(_G, "update", function() end)
  local cb
  rawset(_G, "OnAnyLoad", function(t) cb = type(t) == "table" and t[1] or nil end)
  local rt = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("HOOK-010a", type(rt) == "table" and type(cb) == "function", "setup failed")
  if type(rt) ~= "table" then return end
  cb(); rawget(_G, "update")()
  local syncU, uiT = 0, 0
  rt.net.update = function() error("net-boom-once", 0) end
  rt.sync.update = function() syncU = syncU + 1 end
  rt.ui.tick = function() uiT = uiT + 1 end
  local t = world.time + 100
  local ok1, res1 = pcall(Main.update, t)
  local t2 = t + 100
  local ok2, res2 = pcall(Main.update, t2)
  check("HOOK-010b", ok1 == true and res1 == true and ok2 == true and res2 == true,
    "ok=" .. tostring(ok1) .. "," .. tostring(ok2))
  check("HOOK-010c", syncU == 2 and uiT == 2, "other modules still pumped sync=" .. syncU .. " ui=" .. uiT)
  check("HOOK-010d", countLog(logs, "net%-boom%-once") == 1, "error log lines=" .. countLog(logs, "net%-boom%-once"))
  check("HOOK-010e", rt.inUpdate == false, "lock clear")
end)


-- ===========================================================================
-- MAP: map-load gate, pause/resume, late hooks, UI suspend (T02)
-- ===========================================================================
H.section("MAP load gate and pause/resume")

runCase("MAP-001", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local rt, err = Main.start({ cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29201 }),
    transport = ep, now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("MAP-001a", type(rt) == "table", "start err=" .. tostring(err))
  if type(rt) ~= "table" then return end
  pump(world, 65000, 100, { function(now) Main.update(now) end })
  check("MAP-001b", epc.openClient == 0 and epc.openHost == 0, "opens client=" .. epc.openClient .. " host=" .. epc.openHost)
  check("MAP-001c", epc.sends == 0 and world.stats.sent == 0, "sends=" .. epc.sends .. " world.sent=" .. world.stats.sent)
  check("MAP-001d", type(rt.intent) == "table" and rt.intent.key == "join:127.0.0.1:29201" and rt.intent.attempts == 0,
    "intent=" .. H.repr(rt.intent))
  local st = Main.status()
  check("MAP-001e", st.phase == "loading" and st.inMap == false and st.loadGen == 0, "phase=" .. tostring(st.phase) .. " inMap=" .. tostring(st.inMap))
  check("MAP-001f", hasLog(logs, "intent join:127.0.0.1:29201 source=config") and hasLog(logs, "deferred until map ready")
    and not hasLog(logs, "load timeout fallback"), "intent log=" .. tostring(hasLog(logs, "intent join:127.0.0.1:29201 source=config")))
end)

runCase("MAP-002", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local origUpd, cb = 0, nil
  rawset(_G, "update", function() origUpd = origUpd + 1 end)
  rawset(_G, "OnAnyLoad", function(t) cb = type(t) == "table" and t[1] or nil end)
  local rt, err = Main.start({ cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29202 }),
    transport = ep, now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("MAP-002a", type(rt) == "table" and type(cb) == "function", "setup err=" .. tostring(err))
  if type(rt) ~= "table" then return end
  cb()
  check("MAP-002b", rt.phase == "loading" and epc.openClient == 0, "after callback phase=" .. tostring(rt.phase) .. " open=" .. epc.openClient)
  rawget(_G, "update")()
  check("MAP-002c", rt.phase == "ready" and rt.inMap == true, "after update phase=" .. tostring(rt.phase) .. " inMap=" .. tostring(rt.inMap))
  check("MAP-002d", epc.openClient == 1 and epc.openHost == 0, "openClient=" .. epc.openClient)
  check("MAP-002e", world.stats.sent >= 1, "sent=" .. world.stats.sent)
  check("MAP-002f", #findLogMatch(logs, "resume gen=%d+ source=OnAnyLoad") >= 1, "resume log missing")
  check("MAP-002g", #findLogMatch(logs, "intent connect kind=join host=127%.0%.0%.1 port=29202") >= 1, "connect log missing")
end)

runCase("MAP-003", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local origUpd = 0
  rawset(_G, "update", function() origUpd = origUpd + 1 end)
  local rt = Main.start({ cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29203 }),
    transport = ep, now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("MAP-003a", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  local netU, syncU, uiT = 0, 0, 0
  rt.net.update = function() netU = netU + 1 end
  rt.sync.update = function() syncU = syncU + 1 end
  rt.ui.tick = function() uiT = uiT + 1 end
  pump(world, 120000, 100, { function(now) rawget(_G, "update")(now) end })
  check("MAP-003b", rt.phase == "loading" and rt.inMap == false, "phase=" .. tostring(rt.phase))
  check("MAP-003c", netU == 0 and syncU == 0 and uiT == 0, "net=" .. netU .. " sync=" .. syncU .. " ui=" .. uiT)
  check("MAP-003d", epc.openClient == 0 and epc.openHost == 0, "open=" .. epc.openClient .. "/" .. epc.openHost)
  check("MAP-003e", origUpd >= 1000, "orig update calls=" .. origUpd)
  check("MAP-003f", not hasLog(logs, "load timeout fallback"), "fallback log found")
  check("MAP-003g", type(rt.intent) == "table" and rt.intent.attempts == 0, "intent attempts=" .. tostring(rt.intent and rt.intent.attempts))
end)

runCase("MAP-004", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  local cb, outerCalls = nil, 0
  local origUpd
  origUpd = function()
    outerCalls = outerCalls + 1
    if outerCalls == 1 and cb then cb() end
  end
  rawset(_G, "update", origUpd)
  rawset(_G, "OnAnyLoad", function(t) cb = type(t) == "table" and t[1] or nil end)
  local rt = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("MAP-004a", type(rt) == "table" and type(cb) == "function", "setup failed")
  if type(rt) ~= "table" then return end
  local syncU, uiT = 0, 0
  rt.sync.update = function() syncU = syncU + 1 end
  rt.ui.tick = function() uiT = uiT + 1 end
  rawget(_G, "update")()
  check("MAP-004b", outerCalls == 1 and rt.phase == "loading", "phase after callback-in-orig=" .. tostring(rt.phase))
  check("MAP-004c", rt.phase == "loading" and syncU == 0 and uiT == 0, "phase=" .. tostring(rt.phase) .. " sync=" .. syncU .. " ui=" .. uiT)
  rawget(_G, "update")()
  check("MAP-004d", rt.phase == "ready" and rt.inMap == true, "phase next=" .. tostring(rt.phase))
  check("MAP-004e", syncU == 1 and uiT == 1, "first sync/ui after next update sync=" .. syncU .. " ui=" .. uiT)
  check("MAP-004f", rt.readyPending == false, "readyPending=" .. tostring(rt.readyPending))
end)

runCase("MAP-005", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local gc = installGameMocks("RoomA")
  local cb
  rawset(_G, "update", function() end)
  rawset(_G, "LoadMap", function() end)
  rawset(_G, "OnAnyLoad", function(t) cb = type(t) == "table" and t[1] or nil end)
  local rt = Main.start({ cfg = baseCfg({ autoStart = true, role = "host", host = "127.0.0.1", port = 29205 }),
    transport = ep, now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("MAP-005a", type(rt) == "table" and type(cb) == "function", "setup failed")
  if type(rt) ~= "table" then return end
  cb(); rawget(_G, "update")()
  check("MAP-005b", rt.phase == "ready" and epc.openHost == 1, "phase=" .. tostring(rt.phase) .. " openHost=" .. epc.openHost)
  rawget(_G, "LoadMap")()
  check("MAP-005c", rt.phase == "loading" and rt.inMap == false and rt.loadGen == 1,
    "phase=" .. tostring(rt.phase) .. " gen=" .. tostring(rt.loadGen))
  check("MAP-005d", hasLog(logs, "LoadMap begin gen=1"), "LoadMap begin log missing")
  local syncU, uiT = 0, 0
  local realUiTick = rt.ui.tick
  rt.sync.update = function() syncU = syncU + 1 end
  rt.ui.tick = function() uiT = uiT + 1 end
  local snap = { spawn = gc.spawn, attach = gc.attach, create = gc.create, modify = gc.modify, destroy = gc.destroy, destroyBox = gc.destroyBox }
  pump(world, 6000, 100, { function(now) rawget(_G, "update")(now); Main.update(now) end })
  check("MAP-005e", rt.phase == "loading" and syncU == 0 and uiT == 0, "paused phase=" .. tostring(rt.phase) .. " sync=" .. syncU .. " ui=" .. uiT)
  check("MAP-005f", gc.spawn == snap.spawn and gc.create == snap.create and gc.modify == snap.modify and gc.attach == snap.attach,
    "engine calls while paused spawn=" .. (gc.spawn - snap.spawn) .. " create=" .. (gc.create - snap.create))
  check("MAP-005g", not hasLog(logs, "load timeout fallback"), "fallback found")
  cb(); rawget(_G, "update")()
  check("MAP-005h", rt.phase == "ready" and rt.lastReadyGen == 1 and syncU == 1 and uiT == 1,
    "resume phase=" .. tostring(rt.phase) .. " sync=" .. syncU .. " ui=" .. uiT)
  check("MAP-005i", hasLog(logs, "resume gen=1 source=OnAnyLoad"), "resume log missing")
  rt.ui.tick = realUiTick
  rt.ui.tick(world.time)
  local ui5 = rt.ui.status()
  local self5 = liveBoxByText(gc, "player1")
  check("MAP-005j", type(ui5.boxes) == "number" and ui5.boxes == 1 and ui5.ghosts == 0
    and aliveBoxCount(gc) == 1 and self5 ~= nil and self5.group == "Combat_UI_World"
    and self5.attachedTo == 42 and self5.attached == true and near(self5.offsetY, 200)
    and gc.spawn >= 1 and gc.create >= 1,
    "boxes=" .. tostring(ui5.boxes) .. " ghosts=" .. tostring(ui5.ghosts)
      .. " alive=" .. aliveBoxCount(gc) .. " self=" .. H.repr(self5))
end)

runCase("MAP-006", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  rawset(_G, "update", function() end)
  local cb
  _G.OnAnyLoad = function(t) cb = type(t) == "table" and t[1] or nil end
  local rt = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("MAP-006a", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  check("MAP-006b", hasLog(logs, "hook installed: update gen=1") and not hasLog(logs, "hook installed: LoadMap"),
    "initial hooks update log=" .. tostring(hasLog(logs, "hook installed: update gen=1")))
  local loadCalls = 0
  local origMap = function(...) loadCalls = loadCalls + 1; return "m", select("#", ...) end
  rawset(_G, "LoadMap", origMap)
  check("MAP-006c", rawget(_G, "LoadMap") == origMap and not hasLog(logs, "hook installed: LoadMap"), "late LoadMap not yet wrapped")
  cb()
  local wMap = rawget(_G, "LoadMap")
  check("MAP-006d", type(cb) == "function" and type(wMap) == "function" and wMap ~= origMap and wMap == rt.hookWrappers.LoadMap,
    "LoadMap wrapped at OnAnyLoad")
  check("MAP-006e", hasLog(logs, "hook installed: LoadMap gen=1"), "LoadMap install log missing")
  rawget(_G, "update")()
  check("MAP-006f", rt.phase == "ready", "phase=" .. tostring(rt.phase))
  local ok, r1, r2 = pcall(_G.LoadMap, "x")
  check("MAP-006g", ok and r1 == "m" and r2 == 1 and loadCalls == 1 and rt.loadGen == 1
    and hasLog(logs, "LoadMap begin gen=1"), "first LoadMap ok=" .. tostring(ok) .. " calls=" .. loadCalls .. " gen=" .. tostring(rt.loadGen))
  cb(); cb()
  check("MAP-006h", rt.loadGen == 1 and #findLogMatch(logs, "OnAnyLoad gen=1 armed") >= 1,
    "same gen callbacks gen=" .. tostring(rt.loadGen) .. " armed=" .. #findLogMatch(logs, "OnAnyLoad gen=1 armed"))
  rawget(_G, "update")()
  check("MAP-006i", rt.phase == "ready" and rt.lastReadyGen == 1 and hasLog(logs, "resume gen=1 source=OnAnyLoad"),
    "resume gen=" .. tostring(rt.lastReadyGen) .. " phase=" .. tostring(rt.phase))
  local ok3 = pcall(_G.LoadMap, "y")
  check("MAP-006j", ok3 and loadCalls == 2 and rt.loadGen == 2 and rawget(_G, "LoadMap") == wMap and rt.hookWrappers.LoadMap == wMap,
    "second call loadCalls=" .. loadCalls .. " gen=" .. tostring(rt.loadGen))
end)

runCase("MAP-007", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local gc = installGameMocks("RoomA")
  local cb
  rawset(_G, "update", function() end)
  rawset(_G, "LoadMap", function() end)
  rawset(_G, "OnAnyLoad", function(t) cb = type(t) == "table" and t[1] or nil end)
  local rt = Main.start({ cfg = baseCfg({ autoStart = true, role = "host", host = "127.0.0.1", port = 29207 }),
    transport = ep, now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("MAP-007a", type(rt) == "table" and type(cb) == "function", "setup failed")
  if type(rt) ~= "table" then return end
  cb(); rawget(_G, "update")()
  pump(world, 600, 50, { function(now) rawget(_G, "update")(now) end })
  local ui1 = rt.ui.status()
  local self1 = liveBoxByText(gc, "player1")
  check("MAP-007b", type(ui1.boxes) == "number" and ui1.boxes == 1 and ui1.ghosts == 0
    and aliveBoxCount(gc) == 1 and self1 ~= nil and self1.attachedTo == 42
    and self1.attached == true and near(self1.offsetY, 200) and gc.spawn >= 1 and gc.create >= 1,
    "boxes=" .. tostring(ui1.boxes) .. " ghosts=" .. tostring(ui1.ghosts)
      .. " alive=" .. aliveBoxCount(gc) .. " self=" .. H.repr(self1))
  local gnet = netModule().new(world:newEndpoint("127.0.0.1"), { name = "Guest" })
  gnet:join("127.0.0.1", 29207)
  pump(world, 3000, 50, { function(now) rawget(_G, "update")(now) end, function(now) gnet:update(now) end })
  check("MAP-007c", rt.net:state() == "hosting" and countPlayers(rt.net) == 2 and gnet:state() == "connected",
    "host=" .. tostring(rt.net:state()) .. " players=" .. countPlayers(rt.net) .. " guest=" .. tostring(gnet:state()))
  gnet:sendState({ room = "RoomA", x = 123.5, y = 456.25, alive = true })
  pump(world, 1200, 50, { function(now) rawget(_G, "update")(now) end, function(now) gnet:update(now) end })
  local ui2 = rt.ui.status()
  local self2 = liveBoxByText(gc, "player1")
  local ghost2 = liveBoxByText(gc, "player2")
  local selfAnchor2 = self2 ~= nil and self2.id or nil
  local ghostAnchor2 = ghost2 ~= nil and ghost2.id or nil
  check("MAP-007d", ghost2 ~= nil and ghost2.group == "Combat_UI_World"
    and near(ghost2.x, 123.5, 0.6) and near(ghost2.y, 456.25, 0.6),
    "ghost=" .. H.repr(ghost2))
  check("MAP-007e", type(ui2.boxes) == "number" and ui2.boxes == 2 and ui2.ghosts == 1
    and aliveBoxCount(gc) == 2 and self2 ~= nil and ghost2 ~= nil and self2.id ~= ghost2.id,
    "boxes=" .. tostring(ui2.boxes) .. " ghosts=" .. tostring(ui2.ghosts)
      .. " alive=" .. aliveBoxCount(gc) .. " self=" .. H.repr(self2) .. " ghost=" .. H.repr(ghost2))
  rawget(_G, "LoadMap")()
  local ui3 = rt.ui.status()
  local selfAnchor3 = selfAnchor2 ~= nil and gc.alive[selfAnchor2] or nil
  check("MAP-007f", rt.phase == "loading" and type(ui3.boxes) == "number" and ui3.boxes == 0 and ui3.ghosts == 0
    and aliveBoxCount(gc) == 0 and ghostAnchor2 ~= nil and gc.alive[ghostAnchor2] == nil
    and selfAnchor3 ~= nil and selfAnchor3.text == nil and hasLog(logs, "LoadMap begin gen=1"),
    "after suspend phase=" .. tostring(rt.phase) .. " boxes=" .. tostring(ui3.boxes)
      .. " ghosts=" .. tostring(ui3.ghosts) .. " alive=" .. aliveBoxCount(gc)
      .. " ghostAnchorGone=" .. tostring(ghostAnchor2 ~= nil and gc.alive[ghostAnchor2] == nil)
      .. " selfAnchor=" .. H.repr(selfAnchor3))
  local snap = { spawn = gc.spawn, attach = gc.attach, create = gc.create, modify = gc.modify,
    destroy = gc.destroy, destroyBox = gc.destroyBox, getloc = gc.getloc, teleport = gc.teleport }
  rt.ui.tick(world.time)
  pump(world, 3000, 50, { function(now) rawget(_G, "update")(now); rt.ui.tick(now) end, function(now) gnet:update(now) end })
  check("MAP-007g", rt.phase == "loading" and gc.spawn == snap.spawn and gc.attach == snap.attach and gc.create == snap.create
    and gc.modify == snap.modify and gc.destroyBox == snap.destroyBox and gc.destroy == snap.destroy
    and gc.getloc == snap.getloc and gc.teleport == snap.teleport,
    "engine calls while paused spawn=" .. (gc.spawn - snap.spawn) .. " create=" .. (gc.create - snap.create)
      .. " teleport=" .. (gc.teleport - snap.teleport) .. " getloc=" .. (gc.getloc - snap.getloc))
  cb(); rawget(_G, "update")()
  check("MAP-007h", rt.phase == "ready" and hasLog(logs, "resume gen=1 source=OnAnyLoad"), "resume phase=" .. tostring(rt.phase))
  pump(world, 800, 50, { function(now) rawget(_G, "update")(now) end, function(now) gnet:update(now) end })
  local ui4 = rt.ui.status()
  local self4 = liveBoxByText(gc, "player1")
  local ghost4 = liveBoxByText(gc, "player2")
  check("MAP-007i", type(ui4.boxes) == "number" and ui4.boxes == 2 and ui4.ghosts == 1
    and aliveBoxCount(gc) == 2 and self4 ~= nil and selfAnchor2 ~= nil and self4.id ~= selfAnchor2
    and self4.attachedTo == 42 and self4.attached == true and near(self4.offsetY, 200),
    "boxes=" .. tostring(ui4.boxes) .. " ghosts=" .. tostring(ui4.ghosts)
      .. " alive=" .. aliveBoxCount(gc) .. " oldSelf=" .. tostring(selfAnchor2) .. " self=" .. H.repr(self4))
  check("MAP-007j", ghost4 ~= nil and ghostAnchor2 ~= nil and ghost4.id ~= ghostAnchor2
    and ghost4.group == "Combat_UI_World"
    and near(ghost4.x, 123.5, 0.6) and near(ghost4.y, 456.25, 0.6),
    "oldGhost=" .. tostring(ghostAnchor2) .. " ghost=" .. H.repr(ghost4))
end)

runCase("MAP-008", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  local cb
  rawset(_G, "update", function() end)
  local first = true
  rawset(_G, "LoadMap", function()
    if first then first = false; error("map-boom-1", 0) end
    return "okm"
  end)
  rawset(_G, "OnAnyLoad", function(t) cb = type(t) == "table" and t[1] or nil end)
  local rt = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("MAP-008a", type(rt) == "table" and type(cb) == "function", "setup failed")
  if type(rt) ~= "table" then return end
  cb(); rawget(_G, "update")()
  local ok1, err1 = pcall(_G.LoadMap)
  check("MAP-008b", ok1 == false and tostring(err1):find("map-boom-1", 1, true) ~= nil and rt.loadGen == 1,
    "err=" .. tostring(err1) .. " gen=" .. tostring(rt.loadGen))
  local ok2, r2 = pcall(_G.LoadMap)
  check("MAP-008c", ok2 == true and r2 == "okm" and rt.loadGen == 2 and hasLog(logs, "LoadMap begin gen=2"),
    "retry ok=" .. tostring(ok2) .. " r2=" .. tostring(r2) .. " gen=" .. tostring(rt.loadGen))
  check("MAP-008d", rt.phase == "loading", "phase=" .. tostring(rt.phase))
end)

runCase("MAP-009", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs, logFn = newLog()
  local cb, origUpd = nil, 0
  rawset(_G, "update", function() origUpd = origUpd + 1 end)
  local rt = Main.start({ cfg = baseCfg(), transport = instrumentEndpoint(world), now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("MAP-009a", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  check("MAP-009b", rawget(_G, "OnAnyLoad") == nil and not hasLog(logs, "OnAnyLoad registered"), "no OnAnyLoad yet")
  local firstCb
  _G.OnAnyLoad = function(t) firstCb = type(t) == "table" and t[1] or nil end
  check("MAP-009c", type(firstCb) == "function" and hasLog(logs, "OnAnyLoad registered"), "late OnAnyLoad registered=" .. tostring(hasLog(logs, "OnAnyLoad registered")))
  local sameFn = rawget(_G, "OnAnyLoad")
  rawset(_G, "OnAnyLoad", nil)
  _G.OnAnyLoad = sameFn
  check("MAP-009d", countLog(logs, "OnAnyLoad registered") == 1 and firstCb == rt.onAnyLoadCallback,
    "dedupe registered count=" .. countLog(logs, "OnAnyLoad registered"))
end)

runCase("MAP-010", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep = instrumentEndpoint(world)
  local logs, logFn = newLog()
  rawset(_G, "update", function() end)
  rawset(_G, "OnAnyLoad", nil)
  local rt = Main.start({ cfg = baseCfg(), transport = ep,
    now = function() return world.time end, log = logFn })
  track(Main, rt)
  check("MAP-010a", type(rt) == "table" and rawget(_G, "OnAnyLoad") == nil, "start failed")
  if type(rt) ~= "table" then return end
  local attempts, gotArg, gotCb = 0, nil, nil
  local regFn = function(t)
    attempts = attempts + 1
    if attempts == 1 then error("reg-boom", 0) end
    gotArg = t
    gotCb = type(t) == "table" and t[1] or nil
  end
  rawset(_G, "OnAnyLoad", nil)
  _G.OnAnyLoad = regFn
  check("MAP-010b", attempts == 1 and hasLog(logs, "OnAnyLoad registration failed:")
    and hasLog(logs, "reg-boom") and rt.onAnyLoadFn == nil and rt.onAnyLoadCallback == nil
    and not hasLog(logs, "OnAnyLoad registered"),
    "after throw attempts=" .. attempts .. " fn=" .. tostring(rt.onAnyLoadFn ~= nil)
      .. " cb=" .. tostring(rt.onAnyLoadCallback ~= nil) .. " logs=" .. table.concat(logs, " | "))
  rawset(_G, "OnAnyLoad", nil)
  _G.OnAnyLoad = regFn
  check("MAP-010c", attempts == 2 and type(gotCb) == "function" and type(gotArg) == "table"
    and gotArg[1] == gotCb and gotArg.callback == nil
    and rt.onAnyLoadFn == regFn and rt.onAnyLoadCallback == gotCb
    and countLog(logs, "OnAnyLoad registration failed") == 1
    and countLog(logs, "OnAnyLoad registered") == 1,
    "retry attempts=" .. attempts .. " cb=" .. type(gotCb) .. " arg=" .. H.repr(gotArg)
      .. " registered=" .. countLog(logs, "OnAnyLoad registered"))
  rawset(_G, "OnAnyLoad", nil)
  _G.OnAnyLoad = regFn
  check("MAP-010d", attempts == 2 and countLog(logs, "OnAnyLoad registered") == 1,
    "dedupe attempts=" .. attempts .. " registered=" .. countLog(logs, "OnAnyLoad registered"))
  if type(gotCb) == "function" then gotCb(); rawget(_G, "update")(world.time) end
  check("MAP-010e", rt.phase == "ready" and rt.inMap == true
    and hasLog(logs, "resume gen=0 source=OnAnyLoad"),
    "phase=" .. tostring(rt.phase) .. " inMap=" .. tostring(rt.inMap))
end)

runCase("TIME-001", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local nowMode, nowCalls = "throw", 0
  local rt = Main.start({ cfg = baseCfg(), transport = ep,
    now = function()
      nowCalls = nowCalls + 1
      if nowMode == "throw" then error("now-boom", 0) end
      if nowMode == "nan" then return 0/0 end
      return 5000
    end,
    log = logFn })
  track(Main, rt)
  check("TIME-001a", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  local seen = {}
  rt.overlay = { update = function(_, now, force) if now ~= nil then seen[#seen + 1] = now end end }
  nowMode = "throw"
  local okA, rA = pcall(Main.update, 0/0)
  check("TIME-001b", okA and rA == true and rt.lastPump == 0 and rt.startedAt == 0
    and #seen == 1 and seen[1] == 0,
    "ok=" .. tostring(okA) .. " r=" .. tostring(rA) .. " lastPump=" .. tostring(rt.lastPump)
      .. " startedAt=" .. tostring(rt.startedAt) .. " seen=" .. H.repr(seen))
  rt.pumpInterval = 0
  nowMode = "nan"
  rt.lastPump = 1234
  rt.startedAt = 0
  local okB, rB = pcall(Main.update, math.huge)
  check("TIME-001c", okB and rB == true and rt.lastPump == 1234 and seen[#seen] == 1234,
    "ok=" .. tostring(okB) .. " r=" .. tostring(rB) .. " lastPump=" .. tostring(rt.lastPump)
      .. " seen=" .. H.repr(seen))
  nowMode = "throw"
  rt.lastPump = 2345
  local okC, rC = pcall(Main.update, -math.huge)
  check("TIME-001d", okC and rC == true and rt.lastPump == 2345 and seen[#seen] == 2345,
    "ok=" .. tostring(okC) .. " r=" .. tostring(rC) .. " lastPump=" .. tostring(rt.lastPump)
      .. " seen=" .. H.repr(seen))
  nowMode = "nan"
  rt.lastPump = 3456
  local okE, rE = pcall(Main.update, nil)
  check("TIME-001e", okE and rE == true and rt.lastPump == 3456 and seen[#seen] == 3456,
    "ok=" .. tostring(okE) .. " r=" .. tostring(rE) .. " lastPump=" .. tostring(rt.lastPump)
      .. " seen=" .. H.repr(seen))
  nowMode = "finite"
  rt.lastPump = 100
  local okF, rF = pcall(Main.update, 0/0)
  check("TIME-001f", okF and rF == true and rt.lastPump == 5000 and seen[#seen] == 5000,
    "ok=" .. tostring(okF) .. " r=" .. tostring(rF) .. " lastPump=" .. tostring(rt.lastPump)
      .. " seen=" .. H.repr(seen))
  nowMode = "throw"
  rt.phase, rt.inMap, rt.intent = "ready", true, nil
  rt.lastPump = 4567
  local down = {}
  rt.overlay = { update = function(_, now) down.overlay = now end }
  rt.net = { state = function() return "idle" end, update = function(_, now) down.net = now end }
  rt.sync = { update = function(_, now) down.sync = now end }
  rt.ui = { tick = function(now) down.ui = now end }
  local okG, rG = pcall(Main.update, math.huge)
  check("TIME-001g", okG and rG == true and rt.lastPump == 4567
    and down.overlay == 4567 and down.net == 4567 and down.sync == 4567 and down.ui == 4567,
    "ok=" .. tostring(okG) .. " r=" .. tostring(rG) .. " lastPump=" .. tostring(rt.lastPump)
      .. " down=" .. H.repr(down))
  rt.pumpInterval = 50
  local callsBefore = nowCalls
  local okH, rH = pcall(Main.update, 6000)
  check("TIME-001h", okH and rH == true and rt.lastPump == 6000 and nowCalls == callsBefore
    and down.overlay == 6000 and down.net == 6000 and down.sync == 6000 and down.ui == 6000,
    "ok=" .. tostring(okH) .. " r=" .. tostring(rH) .. " lastPump=" .. tostring(rt.lastPump)
      .. " nowCalls=" .. (nowCalls - callsBefore) .. " down=" .. H.repr(down))
end)

-- ===========================================================================
-- Dual independent Main environments (own _G / modules / callbacks / HC;
-- shared fake transport wire and virtual clock) for NET-003.
-- ===========================================================================
local function makeEnv(world, name)
  local env = {}
  env._G = env
  local logs = {}
  local logFn = function(m) logs[#logs + 1] = tostring(m) end
  env.logs = logs
  env.logFn = logFn
  env.world = world
  env.name = name
  env.HC = { Log = function(m) logs[#logs + 1] = tostring(m) end }
  env.SaveIgnores = {}
  local std = {
    "type", "pairs", "ipairs", "next", "pcall", "xpcall", "error", "assert",
    "tostring", "tonumber", "select", "unpack", "setmetatable", "getmetatable",
    "rawget", "rawset", "rawequal", "load", "loadfile", "dofile",
  }
  for _, k in ipairs(std) do env[k] = _G[k] end
  local function copyLib(t)
    local o = {}
    for k, v in pairs(t) do o[k] = v end
    return o
  end
  env.table, env.string, env.math, env.coroutine, env.debug, env.os, env.io =
    copyLib(table), copyLib(string), copyLib(math), copyLib(coroutine), copyLib(debug), copyLib(os), copyLib(io)
  local cache = {}
  env.ModRequire = function(file)
    if cache[file] ~= nil then return cache[file] end
    local chunk, err = loadfile(ROOT .. "/" .. file, "t", env)
    if not chunk then error("env load " .. tostring(file) .. ": " .. tostring(err)) end
    local mod = chunk()
    cache[file] = mod
    return mod
  end
  local gc = { spawn = 0, attach = 0, create = 0, modify = 0, destroyBox = 0, destroy = 0, teleport = 0, getloc = 0, alive = {} }
  env.game = gc
  local nextId = 800
  env.Color = { White = { 1, 1, 1, 1 } }
  env.CurrentRun = { Hero = { ObjectId = 42 }, CurrentRoom = { Name = "RoomA" } }
  env.GetLocation = function()
    gc.getloc = gc.getloc + 1
    return { X = 10, Y = 20 }
  end
  env.SpawnObstacle = function()
    gc.spawn = gc.spawn + 1
    nextId = nextId + 1
    gc.alive[nextId] = {}
    return nextId
  end
  env.Attach = function() gc.attach = gc.attach + 1; return true end
  env.CreateTextBox = function(a)
    gc.create = gc.create + 1
    if gc.alive[a.Id] == nil then error("env CreateTextBox unknown anchor " .. tostring(a.Id)) end
    gc.alive[a.Id].text = a.Text
    return a.Id
  end
  env.ModifyTextBox = function(a)
    gc.modify = gc.modify + 1
    if gc.alive[a.Id] == nil then error("env ModifyTextBox unknown anchor " .. tostring(a.Id)) end
    gc.alive[a.Id].text = a.Text
  end
  env.DestroyTextBox = function(a)
    gc.destroyBox = gc.destroyBox + 1
    if gc.alive[a.Id] ~= nil then gc.alive[a.Id].text = nil end
  end
  env.Destroy = function(a)
    gc.destroy = gc.destroy + 1
    if gc.alive[a.Id] ~= nil then gc.alive[a.Id] = nil end
  end
  env.Teleport = function() gc.teleport = gc.teleport + 1; return true end
  env.ep, env.epc = instrumentEndpoint(world)
  local chunk, err = loadfile(ROOT .. "/Main.lua", "t", env)
  if not chunk then error("env Main load: " .. tostring(err)) end
  env.Main = chunk()
  return env
end

local function envStart(env, cfgOver)
  local cfg = baseCfg(cfgOver)
  rawset(env, "updCount", 0)
  rawset(env, "update", function() env.updCount = (env.updCount or 0) + 1 end)
  rawset(env, "OnAnyLoad", function(t)
    env.onAnyLoadArg = t
    env.cb = type(t) == "table" and t[1] or nil
  end)
  local rt, err = env.Main.start({
    cfg = cfg, transport = env.ep, now = function() return env.world.time end, log = env.logFn,
  })
  if type(rt) == "table" then
    track(env.Main, rt)
    if type(rt.net) == "table" and type(rt.net.on) == "function" then
      rt.net:on("log", function(msg) env.logs[#env.logs + 1] = tostring(msg) end)
    end
  end
  return rt, err
end

local function envCallUpdate(env, now)
  local fn = rawget(env, "update")
  if type(fn) == "function" then return fn(now) end
  return env.Main.update(now)
end

local function envResume(env, now)
  if type(env.cb) == "function" then env.cb() end
  envCallUpdate(env, now)
end

local function installOverlayFake()
  local calls = { polls = 0, statuses = {}, configs = 0, starts = 0, stops = 0 }
  local queue = {}
  rawset(HC, "OverlayStart", function() calls.starts = calls.starts + 1; return true end)
  rawset(HC, "OverlayStop", function() calls.stops = calls.stops + 1 end)
  rawset(HC, "OverlayShow", function() end)
  rawset(HC, "OverlayVisible", function() return true end)
  rawset(HC, "OverlaySetConfig", function() calls.configs = calls.configs + 1; return true end)
  rawset(HC, "OverlaySetStatus", function(state, role, players, rtt, remote, logLine, port)
    calls.statuses[#calls.statuses + 1] = {
      state = state, role = role, players = players, rtt = rtt,
      remote = remote, logLine = logLine, port = port,
    }
  end)
  rawset(HC, "OverlayPoll", function()
    calls.polls = calls.polls + 1
    if #queue > 0 then return table.remove(queue, 1) end
    return nil
  end)
  return calls, queue
end

-- ===========================================================================
-- NET: intent supervision, reconnect, pause/resume, switch, stop, trace
-- ===========================================================================
H.section("NET intent supervision and reconnect")

runCase("NET-001", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local host, hep, hev = makePlainHost(world, 29301, { name = "HostA" })
  local joins = 0
  host:on("peer_joined", function() joins = joins + 1 end)
  local rt, err = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29301 }),
    transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-001a", type(rt) == "table" and rt.phase == "loading" and rt.intent ~= nil, "start err=" .. tostring(err))
  if type(rt) ~= "table" then return end
  pump(world, 65000, 100, { function(now) Main.update(now) end })
  check("NET-001b", rt.phase == "loading" and epc.openClient == 0 and epc.sends == 0 and joins == 0 and countPlayers(host) == 1,
    "phase=" .. tostring(rt.phase) .. " open=" .. epc.openClient .. " sends=" .. epc.sends .. " joins=" .. joins)
  check("NET-001c", type(rt.intent) == "table" and rt.intent.key == "join:127.0.0.1:29301" and rt.intent.attempts == 0,
    "intent=" .. H.repr(rt.intent))
  local beforeSent, beforeDel = world.stats.sent, world.stats.delivered
  local cb
  _G.update = function() end
  _G.OnAnyLoad = function(t) cb = type(t) == "table" and t[1] or nil end
  check("NET-001d", type(cb) == "function", "OnAnyLoad callback missing")
  cb(); rawget(_G, "update")(world.time)
  check("NET-001e", rt.phase == "ready" and rt.inMap == true and hasLog(logs, "resume gen=0 source=OnAnyLoad"),
    "phase=" .. tostring(rt.phase) .. " logs=" .. H.repr(logs))
  pump(world, 6000, 50, {
    function(now) rawget(_G, "update")(now) end,
    function(now) host:update(now) end,
  })
  check("NET-001f", rt.net:state() == "connected" and countPlayers(rt.net) == 2 and countPlayers(host) == 2 and joins >= 1,
    "client=" .. tostring(rt.net:state()) .. " cp=" .. countPlayers(rt.net) .. " hp=" .. countPlayers(host) .. " joins=" .. joins)
  check("NET-001g", epc.openClient == 1 and world.stats.sent > beforeSent and world.stats.delivered > beforeDel and rt.connectEvents >= 1,
    "open=" .. epc.openClient .. " sent+" .. (world.stats.sent - beforeSent) .. " deliv+" .. (world.stats.delivered - beforeDel) .. " ev=" .. rt.connectEvents)
  check("NET-001h", hasLog(logs, "intent join:127.0.0.1:29301 source=config (deferred until map ready)")
    and hasLog(logs, "intent connect kind=join host=127.0.0.1 port=29301 attempt=0"),
    "logs=" .. H.repr(logs))
end)

runCase("NET-002", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local host, hep, hev = makePlainHost(world, 29302, { name = "HostB" })
  local cb
  rawset(_G, "update", function() end)
  rawset(_G, "LoadMap", nil)
  rawset(_G, "OnAnyLoad", function(t) cb = type(t) == "table" and t[1] or nil end)
  local rt = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29302 }),
    transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-002a", type(rt) == "table" and type(cb) == "function", "setup failed")
  if type(rt) ~= "table" then return end
  cb(); rawget(_G, "update")(world.time)
  pump(world, 5000, 50, {
    function(now) rawget(_G, "update")(now) end,
    function(now) host:update(now) end,
  })
  check("NET-002b", rt.net:state() == "connected" and countPlayers(rt.net) == 2 and countPlayers(host) == 2,
    "pre-load client=" .. tostring(rt.net:state()) .. " cp=" .. countPlayers(rt.net) .. " hp=" .. countPlayers(host))
  local opensBefore = epc.openClient
  local connectsBefore = countLog(logs, "intent connect kind=")
  _G.LoadMap = function() return "mapB" end
  local mapRes = rawget(_G, "LoadMap")()
  check("NET-002c", mapRes == "mapB" and rt.phase == "loading" and rt.loadGen == 1 and hasLog(logs, "LoadMap begin gen=1"),
    "after LoadMap phase=" .. tostring(rt.phase) .. " gen=" .. tostring(rt.loadGen))
  local oNetU, oSyncU, oUiT = rt.net.update, rt.sync.update, rt.ui.tick
  local netU, syncU, uiT = 0, 0, 0
  rt.net.update = function(self, ...) netU = netU + 1; return oNetU(self, ...) end
  rt.sync.update = function(self, ...) syncU = syncU + 1; return oSyncU(self, ...) end
  rt.ui.tick = function(...) uiT = uiT + 1; return oUiT(...) end
  local sentBefore = world.stats.sent
  local epSendsBefore = epc.sends
  pump(world, 65000, 100, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-002d", rt.phase == "loading" and rt.inMap == false and netU == 0 and syncU == 0 and uiT == 0,
    "paused phase=" .. tostring(rt.phase) .. " net=" .. netU .. " sync=" .. syncU .. " ui=" .. uiT)
  check("NET-002e", epc.sends == epSendsBefore and countPlayers(host) == 1 and epc.openClient == opensBefore and not hasLog(logs, "load timeout fallback"),
    "paused clientSends+" .. (epc.sends - epSendsBefore) .. " hostPlayers=" .. countPlayers(host) .. " open=" .. epc.openClient)
  check("NET-002f", rt.intent ~= nil and rt.intent.key == "join:127.0.0.1:29302" and rt.intent.attempts == 0,
    "intent=" .. H.repr(rt.intent))
  cb(); rawget(_G, "update")(world.time)
  check("NET-002g", rt.phase == "ready" and hasLog(logs, "resume gen=1 source=OnAnyLoad"),
    "phase=" .. tostring(rt.phase))
  local t0 = world.time
  local rejoined, delBefore = false, world.stats.delivered
  while world.time - t0 < 30000 do
    world:advance(50)
    rawget(_G, "update")(world.time)
    host:update(world.time)
    if rt.net:state() == "connected" and countPlayers(rt.net) == 2 and countPlayers(host) == 2 then rejoined = true; break end
  end
  check("NET-002h", rejoined and rt.connectEvents >= 2, "rejoined=" .. tostring(rejoined) .. " elapsed=" .. (world.time - t0) .. " ev=" .. rt.connectEvents)
  check("NET-002i", countPlayers(rt.net) == 2 and countPlayers(host) == 2 and epc.openClient == opensBefore,
    "client=" .. tostring(rt.net:state()) .. " cp=" .. countPlayers(rt.net) .. " hp=" .. countPlayers(host) .. " open=" .. epc.openClient)
  check("NET-002j", world.stats.delivered > delBefore and countLog(logs, "intent connect kind=") == connectsBefore
    and countLog(logs, "intent retry in") == 0 and hasLog(logs, "intent join:127.0.0.1:29302 source=config"),
    "deliv+" .. (world.stats.delivered - delBefore) .. " connectLogs=" .. countLog(logs, "intent connect kind=") .. " retryLogs=" .. countLog(logs, "intent retry in"))
  check("NET-002k", hev.connected >= 1 and world.stats.sent > sentBefore, "host connected=" .. hev.connected .. " sent+" .. (world.stats.sent - sentBefore))
end)

runCase("NET-003", function()
  local world = Fake.World.new()
  local hEnv = makeEnv(world, "host")
  local gEnv = makeEnv(world, "guest")
  -- CO1: 使用默认重连节奏（hello 2500ms / reconnect 6000ms）与默认 rateLimitPerSec=20；
  -- 66s 暂停积压约 14 个 HELLO，不得触发 RATE_LIMITED，也不提高限流阈值。
  local hrt, herr = envStart(hEnv, { autoStart = true, role = "host", host = "127.0.0.1", port = 29303 })
  local grt, gerr = envStart(gEnv, { autoStart = true, role = "join", host = "127.0.0.1", port = 29303 })
  check("NET-003a", type(hrt) == "table" and type(grt) == "table", "host err=" .. tostring(herr) .. " guest err=" .. tostring(gerr))
  if type(hrt) ~= "table" or type(grt) ~= "table" then return end
  check("NET-003b", hEnv.HC ~= gEnv.HC and hEnv.Main ~= gEnv.Main and hEnv.logs ~= gEnv.logs and hEnv.ep ~= gEnv.ep and hrt ~= grt,
    "environments not independent")
  local hStates, gStates = 0, 0
  hrt.net:on("state", function() hStates = hStates + 1 end)
  grt.net:on("state", function() gStates = gStates + 1 end)
  envResume(hEnv, world.time)
  envResume(gEnv, world.time)
  pump(world, 6000, 50, {
    function(now) envCallUpdate(hEnv, now) end,
    function(now) envCallUpdate(gEnv, now) end,
  })
  check("NET-003c", hrt.net:state() == "hosting" and grt.net:state() == "connected" and countPlayers(hrt.net) == 2 and countPlayers(grt.net) == 2,
    "host=" .. tostring(hrt.net:state()) .. " guest=" .. tostring(grt.net:state()) .. " hp=" .. countPlayers(hrt.net) .. " gp=" .. countPlayers(grt.net))
  check("NET-003d", hEnv.updCount > 0 and gEnv.updCount > 0 and hrt.phase == "ready" and grt.phase == "ready",
    "host upd=" .. tostring(hEnv.updCount) .. " guest upd=" .. tostring(gEnv.updCount))
  local hMapRet = nil
  hEnv.LoadMap = function() return "host-map" end
  hMapRet = rawget(hEnv, "LoadMap")()
  check("NET-003e", hMapRet == "host-map" and hrt.phase == "loading" and hrt.loadGen == 1 and hasLog(hEnv.logs, "LoadMap begin gen=1"),
    "host after LoadMap phase=" .. tostring(hrt.phase) .. " gen=" .. tostring(hrt.loadGen))
  local hNetU, hSyncU, hUiT = 0, 0, 0
  local oHNet, oHSync, oHUi = hrt.net.update, hrt.sync.update, hrt.ui.tick
  hrt.net.update = function(self, ...) hNetU = hNetU + 1; return oHNet(self, ...) end
  hrt.sync.update = function(self, ...) hSyncU = hSyncU + 1; return oHSync(self, ...) end
  hrt.ui.tick = function(...) hUiT = hUiT + 1; return oHUi(...) end
  local hg = hEnv.game
  local hsnap = { spawn = hg.spawn, attach = hg.attach, create = hg.create, modify = hg.modify, destroy = hg.destroy, destroyBox = hg.destroyBox, getloc = hg.getloc }
  local sentBefore = world.stats.sent
  pump(world, 66000, 100, {
    function(now) hEnv.Main.update(now) end,
    function(now) envCallUpdate(gEnv, now) end,
  })
  check("NET-003f", hrt.phase == "loading" and hrt.inMap == false and hNetU == 0 and hSyncU == 0 and hUiT == 0,
    "host paused phase=" .. tostring(hrt.phase) .. " net=" .. hNetU .. " sync=" .. hSyncU .. " ui=" .. hUiT)
  check("NET-003g", hg.spawn == hsnap.spawn and hg.attach == hsnap.attach and hg.create == hsnap.create and hg.modify == hsnap.modify
    and hg.destroy == hsnap.destroy and hg.destroyBox == hsnap.destroyBox and hg.getloc == hsnap.getloc,
    "host world touched while loading")
  check("NET-003h", grt.phase == "ready" and grt.inMap == true and world.stats.sent > sentBefore and gEnv.updCount > 60,
    "guest phase=" .. tostring(grt.phase) .. " sent+" .. (world.stats.sent - sentBefore) .. " upd=" .. gEnv.updCount)
  check("NET-003i", hasLog(gEnv.logs, "reconnecting cid=") and hasLog(gEnv.logs, "reason=reconnect_timeout"),
    "guest reconnect observations missing logs=" .. H.repr(gEnv.logs))
  check("NET-003j", hasLog(gEnv.logs, "intent retry in 1000ms attempts=1 reason=reconnect_timeout") or hasLog(gEnv.logs, "intent retry in 2000ms"),
    "guest backoff logs=" .. H.repr(gEnv.logs))
  check("NET-003k", type(grt.intent) == "table" and grt.intent.key == "join:127.0.0.1:29303" and hrt.phase == "loading",
    "guest intent=" .. H.repr(grt.intent) .. " hostPhase=" .. tostring(hrt.phase))
  envResume(hEnv, world.time)
  check("NET-003l", hrt.phase == "ready" and hrt.inMap == true and hasLog(hEnv.logs, "resume gen=1 source=OnAnyLoad"),
    "host resume phase=" .. tostring(hrt.phase) .. " logs=" .. H.repr(hEnv.logs))
  local t0 = world.time
  local delBefore = world.stats.delivered
  local okBoth = false
  while world.time - t0 < 30000 do
    world:advance(50)
    envCallUpdate(hEnv, world.time)
    envCallUpdate(gEnv, world.time)
    if hrt.net:state() == "hosting" and grt.net:state() == "connected"
      and countPlayers(hrt.net) == 2 and countPlayers(grt.net) == 2 then okBoth = true; break end
  end
  local hRx0, hTx0 = hrt.net.stat.recv, hrt.net.stat.sent
  local gRx0, gTx0 = grt.net.stat.recv, grt.net.stat.sent
  local hStates0, gStates0 = hStates, gStates
  local afterBoth = false
  if okBoth then
    local deadline = t0 + 30000
    while world.time < deadline do
      world:advance(50)
      envCallUpdate(hEnv, world.time)
      envCallUpdate(gEnv, world.time)
      if hrt.net.stat.recv > hRx0 and hrt.net.stat.sent > hTx0
        and grt.net.stat.recv > gRx0 and grt.net.stat.sent > gTx0
        and hStates > hStates0 and gStates > gStates0 then afterBoth = true; break end
    end
  end
  local gtail, htail = {}, {}
  for i = math.max(1, #gEnv.logs - 14), #gEnv.logs do gtail[#gtail + 1] = gEnv.logs[i] end
  for i = math.max(1, #hEnv.logs - 14), #hEnv.logs do htail[#htail + 1] = hEnv.logs[i] end
  check("NET-003m", okBoth and countPlayers(hrt.net) == 2 and countPlayers(grt.net) == 2 and grt.phase == "ready",
    "rejoin host=" .. tostring(hrt.net:state()) .. " guest=" .. tostring(grt.net:state()) .. " hp=" .. countPlayers(hrt.net) .. " gp=" .. countPlayers(grt.net) .. " elapsed=" .. (world.time - t0)
      .. " gIntent=" .. H.repr(grt.intent) .. " hIntent=" .. H.repr(hrt.intent) .. " gLogs=" .. H.repr(gtail) .. " hLogs=" .. H.repr(htail))
  check("NET-003n", world.stats.delivered > delBefore and afterBoth
    and hrt.net.stat.recv > hRx0 and hrt.net.stat.sent > hTx0 and grt.net.stat.recv > gRx0 and grt.net.stat.sent > gTx0
    and hStates > hStates0 and gStates > gStates0 and (world.time - t0) <= 30000,
    "traffic deliv+" .. (world.stats.delivered - delBefore)
      .. " h rx/tx=" .. H.repr({ hRx0, hrt.net.stat.recv }) .. "/" .. H.repr({ hTx0, hrt.net.stat.sent })
      .. " g rx/tx=" .. H.repr({ gRx0, grt.net.stat.recv }) .. "/" .. H.repr({ gTx0, grt.net.stat.sent })
      .. " stateEvents h/g=" .. hStates0 .. "->" .. hStates .. "/" .. gStates0 .. "->" .. gStates
      .. " elapsed=" .. (world.time - t0))
  check("NET-003o", hasLog(hEnv.logs, "LoadMap begin gen=1") and hasLog(hEnv.logs, "resume gen=1 source=OnAnyLoad") and not hasLog(hEnv.logs, "load timeout fallback"),
    "host logs=" .. H.repr(hEnv.logs))
  check("NET-003p", hrt.net.opts.helloIntervalMs == 2500 and hrt.net.opts.reconnectMinIntervalMs == 6000
    and hrt.net.opts.reconnectMaxIntervalMs == 6000 and hrt.net.opts.rateLimitPerSec == 20
    and grt.net.opts.helloIntervalMs == 2500 and grt.net.opts.reconnectMinIntervalMs == 6000
    and grt.net.opts.reconnectMaxIntervalMs == 6000 and grt.net.opts.rateLimitPerSec == 20,
    "host opts=" .. H.repr({ hrt.net.opts.helloIntervalMs, hrt.net.opts.reconnectMinIntervalMs, hrt.net.opts.reconnectMaxIntervalMs, hrt.net.opts.rateLimitPerSec })
      .. " guest opts=" .. H.repr({ grt.net.opts.helloIntervalMs, grt.net.opts.reconnectMinIntervalMs, grt.net.opts.reconnectMaxIntervalMs, grt.net.opts.rateLimitPerSec }))
  check("NET-003q", not hasLog(hEnv.logs, "RATE_LIMITED") and not hasLog(gEnv.logs, "RATE_LIMITED")
    and not hasLog(hEnv.logs, "join rejected") and not hasLog(gEnv.logs, "join rejected"),
    "host rejected=" .. tostring(hasLog(hEnv.logs, "RATE_LIMITED")) .. "/" .. tostring(hasLog(hEnv.logs, "join rejected"))
      .. " guest rejected=" .. tostring(hasLog(gEnv.logs, "RATE_LIMITED")) .. "/" .. tostring(hasLog(gEnv.logs, "join rejected")))
end)

runCase("NET-015", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep1 = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local rt, err = Main.start({ cfg = baseCfg(), hook = false, transport = ep1, now = function() return world.time end, log = logFn })
  check("NET-015a", type(rt) == "table" and rt.net.opts.helloIntervalMs == 2500 and rt.net.opts.reconnectMinIntervalMs == 6000
    and rt.net.opts.reconnectMaxIntervalMs == 6000 and rt.net.opts.rateLimitPerSec == 20,
    "err=" .. tostring(err) .. " opts=" .. H.repr(type(rt) == "table" and { rt.net.opts.helloIntervalMs, rt.net.opts.reconnectMinIntervalMs, rt.net.opts.reconnectMaxIntervalMs, rt.net.opts.rateLimitPerSec } or nil))
  if type(rt) == "table" then track(Main, rt); Main.stop() end
  local ep2 = instrumentEndpoint(world)
  local logs2, logFn2 = newLog()
  local rt2, err2 = Main.start({
    cfg = baseCfg(), hook = false, transport = ep2, now = function() return world.time end, log = logFn2,
    netOpts = { helloIntervalMs = 1234, reconnectMinIntervalMs = 2345, reconnectMaxIntervalMs = 3456, rateLimitPerSec = 30 },
  })
  check("NET-015b", type(rt2) == "table" and rt2.net.opts.helloIntervalMs == 1234 and rt2.net.opts.reconnectMinIntervalMs == 2345
    and rt2.net.opts.reconnectMaxIntervalMs == 3456 and rt2.net.opts.rateLimitPerSec == 30,
    "err=" .. tostring(err2) .. " opts=" .. H.repr(type(rt2) == "table" and { rt2.net.opts.helloIntervalMs, rt2.net.opts.reconnectMinIntervalMs, rt2.net.opts.reconnectMaxIntervalMs, rt2.net.opts.rateLimitPerSec } or nil))
  if type(rt2) == "table" then track(Main, rt2); Main.stop() end
end)

runCase("NET-004", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local rt, err = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29304 }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-004a", type(rt) == "table" and rt.phase == "ready" and rt.intent ~= nil and epc.openClient == 1,
    "start err=" .. tostring(err) .. " opens=" .. epc.openClient)
  if type(rt) ~= "table" then return end
  local t0 = world.time
  local rtOpen = epc.opens[1] and epc.opens[1].t or -1
  pump(world, 65000, 100, { function(now) Main.update(now) end })
  check("NET-004b", rt.intent ~= nil and rt.intent.key == "join:127.0.0.1:29304" and epc.openClient == 5,
    "intent=" .. H.repr(rt.intent) .. " opens=" .. epc.openClient)
  local delays = {}
  for _, item in ipairs(findLogMatch(logs, "intent retry in (%d+)ms attempts=(%d+) reason=hello_timeout")) do
    delays[#delays + 1] = item.cap
  end
  check("NET-004c", hasLog(logs, "intent retry in 1000ms attempts=1 reason=hello_timeout")
    and hasLog(logs, "intent retry in 2000ms attempts=2 reason=hello_timeout")
    and hasLog(logs, "intent retry in 4000ms attempts=3 reason=hello_timeout")
    and hasLog(logs, "intent retry in 5000ms attempts=4 reason=hello_timeout")
    and hasLog(logs, "intent retry in 5000ms attempts=5 reason=hello_timeout"),
    "retry logs=" .. H.repr(delays))
  check("NET-004d", countLog(logs, "intent retry in") == 5 and (rt.intent.attempts or 0) == 5,
    "retry count=" .. countLog(logs, "intent retry in") .. " attempts=" .. tostring(rt.intent and rt.intent.attempts))
  local prev = rtOpen
  local notBusy = true
  for i = 2, #epc.opens do
    local gap = epc.opens[i].t - prev
    if gap < 10000 then notBusy = false end
    prev = epc.opens[i].t
  end
  check("NET-004e", notBusy and (epc.opens[5].t - t0) <= 53000, "open times busy-loop or unexpected gap")
  local host, hep = makePlainHost(world, 29304, { name = "LateHost" })
  pump(world, 30000, 100, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-004f", rt.net:state() == "connected" and countPlayers(rt.net) == 2 and countPlayers(host) == 2,
    "state=" .. tostring(rt.net:state()) .. " cp=" .. countPlayers(rt.net) .. " hp=" .. countPlayers(host))
  check("NET-004g", epc.openClient == 6 and epc.opens[6].t >= t0 + 65000 and epc.opens[6].t <= t0 + 68000,
    "opens=" .. epc.openClient .. " last_t=" .. tostring(epc.opens[epc.openClient] and epc.opens[epc.openClient].t) .. " t0=" .. tostring(t0))
  check("NET-004h", type(rt.intent) == "table" and rt.intent.attempts == 0 and rt.intent.nextAttemptAt == nil and rt.connectEvents >= 1,
    "intent=" .. H.repr(rt.intent) .. " ev=" .. rt.connectEvents)
  check("NET-004i", world.stats.sent > 0 and world.stats.delivered > 0 and not hasLog(logs, "load timeout fallback"),
    "traffic sent=" .. world.stats.sent .. " delivered=" .. world.stats.delivered)
end)

runCase("NET-005", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local host, hep = makePlainHost(world, 29305, { name = "HostE" })
  local rt, err = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29305 }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-005a", type(rt) == "table", "start err=" .. tostring(err))
  if type(rt) ~= "table" then return end
  local closeds = {}
  rt.net:on("closed", function(reason) closeds[#closeds + 1] = tostring(reason) end)
  pump(world, 5000, 50, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-005b", rt.net:state() == "connected" and countPlayers(host) == 2, "pre-blackhole state=" .. tostring(rt.net:state()) .. " hp=" .. countPlayers(host))
  world.blackhole = true
  pump(world, 65000, 50, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  local waited = 0
  while #closeds == 0 and waited < 3000 do
    world:advance(50); waited = waited + 50
    Main.update(world.time); host:update(world.time)
  end
  local gotGiveup = false
  for _, c in ipairs(closeds) do if c == "reconnect_timeout" then gotGiveup = true end end
  check("NET-005c", gotGiveup and rt.lastClosedReason == "reconnect_timeout" and type(rt.intent) == "table" and rt.intent.key == "join:127.0.0.1:29305",
    "closeds=" .. H.repr(closeds) .. " last=" .. tostring(rt.lastClosedReason) .. " intent=" .. H.repr(rt.intent))
  check("NET-005d", hasLog(logs, "intent retry in 1000ms attempts=1 reason=reconnect_timeout"),
    "logs=" .. H.repr(logs))
  local opensBefore = epc.openClient
  world.blackhole = false
  local delBefore = world.stats.delivered
  local t0 = world.time
  local okBack = false
  while world.time - t0 < 30000 do
    world:advance(50)
    Main.update(world.time)
    host:update(world.time)
    if rt.net:state() == "connected" and countPlayers(rt.net) == 2 and countPlayers(host) == 2 then okBack = true; break end
  end
  check("NET-005e", okBack and rt.connectEvents >= 2, "recovered=" .. tostring(okBack) .. " elapsed=" .. (world.time - t0) .. " ev=" .. rt.connectEvents)
  check("NET-005f", countPlayers(rt.net) == 2 and countPlayers(host) == 2 and world.stats.delivered > delBefore and epc.openClient > opensBefore,
    "cp=" .. countPlayers(rt.net) .. " hp=" .. countPlayers(host) .. " deliv+" .. (world.stats.delivered - delBefore) .. " open=" .. opensBefore .. "->" .. epc.openClient)
end)

runCase("NET-006", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local host, hep = makePlainHost(world, 29306, { name = "HostF" })
  local calls, queue = installOverlayFake()
  local rt = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29306 }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-006a", type(rt) == "table" and rt.overlay ~= nil, "start failed")
  if type(rt) ~= "table" then return end
  pump(world, 5000, 50, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-006b", rt.net:state() == "connected" and countPlayers(host) == 2, "preclose state=" .. tostring(rt.net:state()) .. " hp=" .. countPlayers(host))
  queue[#queue + 1] = { cmd = "close" }
  world:advance(100); Main.update(world.time); host:update(world.time)
  check("NET-006c", rt.intent == nil and rt.net:state() == "closed" and hasLog(logs, "disconnected reason=overlay_close (auto-retry cancelled)")
    and hasLog(logs, "overlay: disconnected") and hasLog(logs, "overlay: disconnected"),
    "intent=" .. H.repr(rt.intent) .. " state=" .. tostring(rt.net:state()) .. " logs=" .. H.repr(logs))
  local sendsAfterClose, opensAfterClose = epc.sends, epc.openClient
  local connLogsAfterClose = countLog(logs, "intent connect kind=")
  pump(world, 90000, 100, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-006d", rt.intent == nil and rt.net:state() == "closed" and epc.openClient == opensAfterClose and epc.sends == sendsAfterClose,
    "open=" .. opensAfterClose .. "->" .. epc.openClient .. " sends=" .. sendsAfterClose .. "->" .. epc.sends)
  check("NET-006e", not hasLog(logs, "intent retry in") and countLog(logs, "intent connect kind=") == connLogsAfterClose and countPlayers(host) == 1,
    "retry=" .. tostring(hasLog(logs, "intent retry in")) .. " connLogs=" .. connLogsAfterClose .. "->" .. countLog(logs, "intent connect kind=") .. " hostPlayers=" .. countPlayers(host))
end)

runCase("NET-006B", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local host, hep = makePlainHost(world, 29316, { name = "HostFB" })
  local rt = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29316 }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-006Ba", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  pump(world, 5000, 50, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-006Bb", rt.net:state() == "connected" and rt.requestDisconnect("overlay_close") == true,
    "state=" .. tostring(rt.net:state()))
  check("NET-006Bc", rt.intent == nil and rt.net:state() == "closed" and hasLog(logs, "disconnected reason=overlay_close (auto-retry cancelled)"),
    "state=" .. tostring(rt.net:state()) .. " logs=" .. H.repr(logs))
  local opens, sends = epc.openClient, epc.sends
  pump(world, 90000, 100, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-006Bd", epc.openClient == opens and epc.sends == sends and rt.intent == nil and not hasLog(logs, "intent retry in"),
    "open=" .. opens .. "->" .. epc.openClient .. " sends=" .. sends .. "->" .. epc.sends)
end)

runCase("NET-007", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local host, hep = makePlainHost(world, 29307, { name = "HostG" })
  local origCnt = 0
  local function origUpd() origCnt = origCnt + 1 end
  local cb
  rawset(_G, "update", origUpd)
  rawset(_G, "LoadMap", nil)
  rawset(_G, "OnAnyLoad", function(t) cb = type(t) == "table" and t[1] or nil end)
  local rt = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29307 }),
    transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-007a", type(rt) == "table" and type(cb) == "function", "setup failed")
  if type(rt) ~= "table" then return end
  cb(); rawget(_G, "update")(world.time)
  local oldWrap = rawget(_G, "update")
  pump(world, 5000, 50, {
    function(now) rawget(_G, "update")(now) end,
    function(now) host:update(now) end,
  })
  check("NET-007b", rt.net:state() == "connected" and countPlayers(host) == 2, "prestop state=" .. tostring(rt.net:state()))
  check("NET-007c", Main.stop() == true and Main.status().running == false and Main.getRuntime() == nil,
    "stop failed status=" .. H.repr(Main.status()))
  check("NET-007d", hasLog(logs, "stopped") and rawget(_G, "update") == origUpd,
    "stopped log=" .. tostring(hasLog(logs, "stopped")) .. " restored=" .. tostring(rawget(_G, "update") == origUpd))
  local opensAfter, sendsAfter, origAfter = epc.openClient, epc.sends, origCnt
  pump(world, 90000, 100, {
    function(now) oldWrap(now) end,
    function(now) host:update(now) end,
  })
  check("NET-007e", origCnt > origAfter and epc.openClient == opensAfter and epc.sends == sendsAfter and rt.net:state() == "closed",
    "orig+" .. (origCnt - origAfter) .. " open=" .. opensAfter .. "->" .. epc.openClient .. " sends=" .. sendsAfter .. "->" .. epc.sends .. " state=" .. tostring(rt.net:state()))
  check("NET-007f", not hasLog(logs, "intent retry in") and not hasLog(logs, "update wrapper error") and not hasLog(logs, "supervise error"),
    "error/retry logs after stop")
end)

runCase("NET-008", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local hostA, hepA = makePlainHost(world, 29308, { name = "HostA" })
  local hostB, hepB = makePlainHost(world, 29309, { name = "HostB" })
  local leftA = {}
  hostA:on("peer_left", function(pid, name, reason) leftA[#leftA + 1] = tostring(reason) end)
  local rt = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29308 }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-008a", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  pump(world, 5000, 50, {
    function(now) Main.update(now) end,
    function(now) hostA:update(now) end,
    function(now) hostB:update(now) end,
  })
  check("NET-008b", rt.net:state() == "connected" and countPlayers(hostA) == 2 and epc.openClient == 1
    and epc.opens[1].port == 29308, "pre-switch state=" .. tostring(rt.net:state()) .. " A=" .. countPlayers(hostA) .. " opens=" .. epc.openClient)
  rt.sync.pending = { { kind = "stale1", payload = {} }, { kind = "stale2", payload = {} } }
  local okSwitch = rt.requestConnection("join", "127.0.0.1", 29309, "overlay")
  check("NET-008c", okSwitch == true and rt.intent ~= nil and rt.intent.key == "join:127.0.0.1:29309" and #rt.sync.pending == 0,
    "switch=" .. tostring(okSwitch) .. " intent=" .. H.repr(rt.intent) .. " pending=" .. #rt.sync.pending)
  local t0 = world.time
  local joinedB = false
  while world.time - t0 < 10000 do
    world:advance(50)
    Main.update(world.time); hostA:update(world.time); hostB:update(world.time)
    if rt.net:state() == "connected" and countPlayers(hostB) == 2 and #leftA >= 1 then joinedB = true; break end
  end
  local gotBye = false
  for _, r in ipairs(leftA) do if r == "bye" then gotBye = true end end
  check("NET-008d", joinedB and gotBye and countPlayers(hostA) == 1 and countPlayers(hostB) == 2,
    "joinedB=" .. tostring(joinedB) .. " leftA=" .. H.repr(leftA) .. " A=" .. countPlayers(hostA) .. " B=" .. countPlayers(hostB))
  check("NET-008e", epc.openClient == 2 and epc.opens[2].port == 29309 and rt.net:state() == "connected" and countPlayers(rt.net) == 2,
    "opens=" .. epc.openClient .. " port2=" .. tostring(epc.opens[2] and epc.opens[2].port))
  pump(world, 90000, 100, {
    function(now) Main.update(now) end,
    function(now) hostA:update(now) end,
    function(now) hostB:update(now) end,
  })
  check("NET-008f", epc.openClient == 2 and countPlayers(rt.net) == 2 and countPlayers(hostB) == 2 and countPlayers(hostA) == 1,
    "after 90s opens=" .. epc.openClient .. " cp=" .. countPlayers(rt.net) .. " A=" .. countPlayers(hostA) .. " B=" .. countPlayers(hostB))
end)

runCase("NET-009", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local host, hep = makePlainHost(world, 29319, { name = "HostSame" })
  local lefts = 0
  host:on("peer_left", function() lefts = lefts + 1 end)
  local rt = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29319 }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-009a", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  pump(world, 5000, 50, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-009b", rt.net:state() == "connected" and rt.intent ~= nil and epc.openClient == 1 and epc.closes == 0,
    "state=" .. tostring(rt.net:state()) .. " opens=" .. epc.openClient .. " closes=" .. epc.closes)
  local it = rt.intent
  local cAt, aAt, nAt = it.createdAt, it.attempts, it.nextAttemptAt
  local key = it.key
  for i = 1, 5 do
    local r = rt.requestConnection("join", "127.0.0.1", 29319, "overlay")
    if r ~= true then key = "FAIL" end
  end
  check("NET-009c", key == "join:127.0.0.1:29319" and rt.intent == it and rt.net:state() == "connected",
    "key=" .. tostring(key) .. " sameIntent=" .. tostring(rt.intent == it) .. " state=" .. tostring(rt.net:state()))
  check("NET-009d", epc.openClient == 1 and epc.closes == 0 and it.createdAt == cAt and it.attempts == aAt and it.nextAttemptAt == nAt and lefts == 0,
    "opens=" .. epc.openClient .. " closes=" .. epc.closes .. " attempts=" .. tostring(it.attempts) .. " next=" .. tostring(it.nextAttemptAt))
  check("NET-009e", countLog(logs, "intent join:127.0.0.1:29319 source=") == 1 and rt.intent.source == "overlay" and countPlayers(host) == 2,
    "intent logs=" .. countLog(logs, "intent join:127.0.0.1:29319 source=") .. " source=" .. tostring(rt.intent.source))
end)

runCase("NET-010", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local host, hep = makePlainHost(world, 29310, { name = "HostFull", maxPlayers = 1 })
  local rt = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29310 }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-010a", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  local closeds = {}
  rt.net:on("closed", function(r) closeds[#closeds + 1] = tostring(r) end)
  local t0 = world.time
  while world.time - t0 < 3000 and rt.net:state() ~= "closed" do
    world:advance(50); Main.update(world.time); host:update(world.time)
  end
  check("NET-010b", rt.net:state() == "closed" and closeds[1] ~= nil and tostring(closeds[1]):find("rejected:", 1, true) ~= nil,
    "state=" .. tostring(rt.net:state()) .. " closeds=" .. H.repr(closeds))
  check("NET-010c", rt.intent == nil and rt.lastClosedReason ~= nil and tostring(rt.lastClosedReason):find("rejected:", 1, true) ~= nil,
    "intent=" .. H.repr(rt.intent) .. " last=" .. tostring(rt.lastClosedReason))
  local opens, sends = epc.openClient, epc.sends
  local connLogs = countLog(logs, "intent connect kind=")
  pump(world, 90000, 100, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-010d", epc.openClient == opens and epc.sends == sends and rt.intent == nil and not hasLog(logs, "intent retry in") and countLog(logs, "intent connect kind=") == connLogs,
    "opens=" .. opens .. "->" .. epc.openClient .. " sends=" .. sends .. "->" .. epc.sends .. " retry=" .. tostring(hasLog(logs, "intent retry in")) .. " connLogs=" .. connLogs .. "->" .. countLog(logs, "intent connect kind="))
end)

runCase("NET-011", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local host, hep = makePlainHost(world, 29311, { name = "HostClose" })
  local rt = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29311 }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-011a", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  local closeds = {}
  rt.net:on("closed", function(r) closeds[#closeds + 1] = tostring(r) end)
  pump(world, 5000, 50, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-011b", rt.net:state() == "connected" and countPlayers(host) == 2, "preclose state=" .. tostring(rt.net:state()))
  host:close()
  pump(world, 500, 50, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-011c", rt.net:state() == "closed" and closeds[1] == "host_closed" and rt.lastClosedReason == "host_closed" and rt.intent == nil,
    "state=" .. tostring(rt.net:state()) .. " closeds=" .. H.repr(closeds) .. " last=" .. tostring(rt.lastClosedReason) .. " intent=" .. H.repr(rt.intent))
  local opens, sends = epc.openClient, epc.sends
  local connLogs = countLog(logs, "intent connect kind=")
  pump(world, 90000, 100, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-011d", epc.openClient == opens and epc.sends == sends and rt.intent == nil and not hasLog(logs, "intent retry in") and countLog(logs, "intent connect kind=") == connLogs,
    "opens=" .. opens .. "->" .. epc.openClient .. " sends=" .. sends .. "->" .. epc.sends .. " retry=" .. tostring(hasLog(logs, "intent retry in")) .. " connLogs=" .. connLogs .. "->" .. countLog(logs, "intent connect kind="))
end)

runCase("NET-012", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  epc.failOpenClient = "fail"
  local rt, err = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29312 }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-012a", type(rt) == "table" and epc.openClient == 1 and rt.intent == nil,
    "start err=" .. tostring(err) .. " opens=" .. epc.openClient .. " intent=" .. H.repr(rt and rt.intent))
  if type(rt) ~= "table" then return end
  check("NET-012b", rt.lastClosedReason == "open_failed:OPEN_TEST_ERR" and hasLog(logs, "intent connect failed kind=join host=127.0.0.1 port=29312 err=OPEN_TEST_ERR"),
    "last=" .. tostring(rt.lastClosedReason) .. " logs=" .. H.repr(logs))
  local badOk, badErr = rt.requestConnection("join", "", 29312, "test")
  check("NET-012c", badOk == false and badErr == "BAD_HOST" and rt.intent == nil, "bad=" .. tostring(badOk) .. "/" .. tostring(badErr))
  pump(world, 90000, 100, { function(now) Main.update(now) end })
  check("NET-012d", epc.openClient == 1 and rt.intent == nil and not hasLog(logs, "intent retry in") and not hasLog(logs, "intent connect kind="),
    "opens=" .. epc.openClient .. " retry=" .. tostring(hasLog(logs, "intent retry in")))
end)

runCase("NET-012B", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  epc.failOpenClient = "throw"
  local rt, err = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29317 }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-012Ba", type(rt) == "table" and epc.openClient == 1 and rt.intent == nil,
    "start err=" .. tostring(err) .. " opens=" .. epc.openClient)
  if type(rt) ~= "table" then return end
  check("NET-012Bb", type(rt.lastClosedReason) == "string" and rt.lastClosedReason:find("open_failed:", 1, true) ~= nil
    and rt.lastClosedReason:find("openClient-boom", 1, true) ~= nil
    and hasLog(logs, "intent connect failed kind=join host=127.0.0.1 port=29317 err=openClient-boom"),
    "last=" .. tostring(rt.lastClosedReason) .. " logs=" .. H.repr(logs))
  pump(world, 90000, 100, { function(now) Main.update(now) end })
  check("NET-012Bc", epc.openClient == 1 and rt.intent == nil and not hasLog(logs, "intent retry in") and not hasLog(logs, "intent connect kind="),
    "opens=" .. epc.openClient .. " retry=" .. tostring(hasLog(logs, "intent retry in")))
end)

runCase("NET-013", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local gc = installGameMocks("RoomLoading")
  local calls, queue = installOverlayFake()
  local rt = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29313 }),
    transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-013a", type(rt) == "table" and rt.phase == "loading" and rt.overlay ~= nil,
    "start failed")
  if type(rt) ~= "table" then return end
  check("NET-013b", calls.starts >= 1 and calls.configs >= 1 and #calls.statuses >= 1,
    "overlay native calls starts=" .. calls.starts .. " configs=" .. calls.configs .. " statuses=" .. #calls.statuses)
  local syncStatusReads, playersCalls = 0, 0
  rt.sync.status = function() syncStatusReads = syncStatusReads + 1; error("sync-status-touched") end
  local origPlayers = rt.net.players
  rt.net.players = function(...) playersCalls = playersCalls + 1; return origPlayers(...) end
  local snap = { spawn = gc.spawn, attach = gc.attach, create = gc.create, modify = gc.modify, destroy = gc.destroy, destroyBox = gc.destroyBox, getloc = gc.getloc, teleport = gc.teleport }
  queue[#queue + 1] = { cmd = "join", host = "127.0.0.1", port = 29314 }
  pump(world, 2000, 100, { function(now) Main.update(now) end })
  check("NET-013c", rt.phase == "loading" and rt.intent ~= nil and rt.intent.key == "join:127.0.0.1:29314" and rt.intent.source == "overlay",
    "phase=" .. tostring(rt.phase) .. " intent=" .. H.repr(rt.intent))
  check("NET-013d", hasLog(logs, "overlay: join(127.0.0.1:29314) requested") and hasLog(logs, "intent join:127.0.0.1:29314 source=overlay (deferred until map ready)"),
    "logs=" .. H.repr(logs))
  check("NET-013e", epc.openClient == 0 and epc.openHost == 0 and world.stats.sent == 0 and syncStatusReads == 0 and playersCalls == 0,
    "open=" .. epc.openClient .. "/" .. epc.openHost .. " sent=" .. world.stats.sent .. " syncStatus=" .. syncStatusReads .. " players=" .. playersCalls)
  check("NET-013f", gc.spawn == snap.spawn and gc.attach == snap.attach and gc.create == snap.create and gc.modify == snap.modify
    and gc.destroy == snap.destroy and gc.destroyBox == snap.destroyBox and gc.getloc == snap.getloc and gc.teleport == snap.teleport,
    "world touched while loading")
  check("NET-013g", #calls.statuses >= 2, "overlay static status pushes=" .. #calls.statuses)
end)

runCase("NET-014", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local host, hep = makePlainHost(world, 29315, { name = "HostIntent" })
  local hostB, hepB = makePlainHost(world, 29325, { name = "HostIntentB" })
  local rt = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29315 }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("NET-014a", type(rt) == "table", "start failed")
  if type(rt) ~= "table" then return end
  pump(world, 5000, 50, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
  })
  check("NET-014b", rt.net:state() == "connected" and countPlayers(host) == 2, "not connected")
  local key = rt.intent and rt.intent.key
  local createdAt = rt.intent and rt.intent.createdAt
  local pending = rt.sync.pending
  pending[1] = { kind = "stale", payload = {} }
  local ok = rt.requestConnection("join", "127.0.0.1", 29325, "overlay")
  check("NET-014c", ok == true and rt.intent ~= nil and rt.intent.key == "join:127.0.0.1:29325"
    and key ~= rt.intent.key and rt.intent.createdAt >= createdAt and #pending == 0,
    "intent=" .. H.repr(rt.intent) .. " pending=" .. #pending)
  local opens, sends = epc.openClient, epc.sends
  pump(world, 90000, 100, {
    function(now) Main.update(now) end,
    function(now) host:update(now) end,
    function(now) hostB:update(now) end,
  })
  check("NET-014d", epc.openClient == opens + 1 and epc.opens[#epc.opens].port == 29325 and countPlayers(host) == 1 and countPlayers(hostB) == 2 and rt.net:state() == "connected",
    "opens=" .. opens .. "->" .. epc.openClient .. " lastPort=" .. tostring(epc.opens[#epc.opens] and epc.opens[#epc.opens].port) .. " oldHost=" .. countPlayers(host) .. " newHost=" .. countPlayers(hostB))
end)

H.section("TX/RX trace guards")

runCase("TX-001", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local rt = Main.start({
    cfg = baseCfg({ autoStart = false, role = "off" }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("TX-001a", type(rt) == "table" and rt.phase == "ready", "start failed")
  if type(rt) ~= "table" then return end
  check("TX-001b", rt.txWrapped == true and rt.txNet == rt.net and type(rt.txWrapper) == "function" and type(rt.txOrig) == "function",
    "sendState wrapper not installed")
  check("TX-001c", rt.net:host(29320) == true and rt.net:state() == "hosting" and countPlayers(rt.net) == 1, "host open failed")
  local sentBefore = rt.net.stat.sent
  local allTrue = true
  for i = 1, 45 do
    local r = rt.net:sendState({ room = "ZeroRoom", x = 1.5, y = 2.5 })
    if r ~= true then allTrue = false end
  end
  check("TX-001d", allTrue and rt.net.stat.sent == sentBefore and world.stats.sent == 0 and epc.sends == 0,
    "sendState returned true=" .. tostring(allTrue) .. " stat.sent=" .. tostring(rt.net.stat.sent) .. " world.sent=" .. world.stats.sent)
  check("TX-001e", countLog(logs, "state TX") == 0 and countLog(logs, "state RX") == 0,
    "zero-receiver trace lines TX=" .. countLog(logs, "state TX") .. " RX=" .. countLog(logs, "state RX"))
end)

runCase("TX-002", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  local gc = installGameMocks("RoomTrace")
  local rt = Main.start({
    cfg = baseCfg({ autoStart = false, role = "off" }),
    hook = false, transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("TX-002a", type(rt) == "table" and rt.phase == "ready", "start failed")
  if type(rt) ~= "table" then return end
  check("TX-002b", rt.net:host(29321) == true, "host open failed")
  local guestNet = netModule().new(world:newEndpoint("127.0.0.1"), { name = "GuestTX" })
  local gstate = {}
  guestNet:on("connected", function(id) gstate.connected = (gstate.connected or 0) + 1; gstate.selfId = id end)
  guestNet:on("closed", function(r) gstate.closed = tostring(r) end)
  rt.sync.update = function() end
  local realUiTick = rt.ui.tick
  rt.ui.tick = function() end
  local okJ = guestNet:join("127.0.0.1", 29321)
  local oGUpd = guestNet.update
  pump(world, 4000, 50, {
    function(now) Main.update(now) end,
    function(now) oGUpd(guestNet, now) end,
  })
  check("TX-002c", okJ == true and guestNet:state() == "connected" and rt.net:state() == "hosting" and countPlayers(rt.net) == 2 and countPlayers(guestNet) == 2,
    "host=" .. tostring(rt.net:state()) .. " guest=" .. tostring(guestNet:state()) .. " hp=" .. countPlayers(rt.net) .. " gp=" .. countPlayers(guestNet))
  local snaps = { spawn = gc.spawn, attach = gc.attach, create = gc.create, modify = gc.modify, destroy = gc.destroy, destroyBox = gc.destroyBox, getloc = gc.getloc, teleport = gc.teleport }
  local t0 = world.time
  for i = 1, 45 do
    local r = rt.net:sendState({ room = "TXRoom", x = 111.5, y = 222.5 })
    if r ~= true then error("host sendState failed") end
  end
  for i = 1, 45 do
    local r = guestNet:sendState({ room = "RXRoom", x = 12.5, y = 34.5 })
    if r ~= true then error("guest sendState failed") end
  end
  world:advance(50)
  Main.update(world.time)
  oGUpd(guestNet, world.time)
  local tx1 = findLogMatch(logs, "state TX gen=(%d+) pid=(%d+) seq=(%d+) room=(%S+) x=([%d%.%-]+) y=([%d%.%-]+)")
  local rx1 = findLogMatch(logs, "state RX gen=(%d+) pid=(%d+) seq=(%d+) room=(%S+) x=([%d%.%-]+) y=([%d%.%-]+)")
  check("TX-002d", #tx1 == 1 and tx1[1].cap == "1", "first-second TX logs=" .. H.repr(tx1))
  check("TX-002e", #tx1 == 1 and tx1[1].line == "state TX gen=" .. tostring(rt.gen) .. " pid=1 seq=20 room=TXRoom x=111.5 y=222.5",
    "first TX line=" .. tostring(tx1[1] and tx1[1].line))
  check("TX-002f", #rx1 == 1 and rx1[1].line == "state RX gen=" .. tostring(rt.gen) .. " pid=2 seq=20 room=RXRoom x=12.5 y=34.5",
    "first RX line=" .. tostring(rx1[1] and rx1[1].line) .. " all=" .. H.repr(rx1))
  pump(world, 1100, 50, {
    function(now) Main.update(now) end,
    function(now) oGUpd(guestNet, now) end,
  })
  for i = 1, 20 do
    local r = rt.net:sendState({ room = "TXRoom2", x = 333.5, y = 444.5 })
    if r ~= true then error("host sendState batch2 failed") end
  end
  for i = 1, 20 do
    local r = guestNet:sendState({ room = "RXRoom2", x = 56.5, y = 78.5 })
    if r ~= true then error("guest sendState batch2 failed") end
  end
  world:advance(50)
  Main.update(world.time)
  oGUpd(guestNet, world.time)
  local txAll = findLogMatch(logs, "state TX gen=(%d+) pid=(%d+) seq=(%d+) room=(%S+) x=([%d%.%-]+) y=([%d%.%-]+)")
  local rxAll = findLogMatch(logs, "state RX gen=(%d+) pid=(%d+) seq=(%d+) room=(%S+) x=([%d%.%-]+) y=([%d%.%-]+)")
  check("TX-002g", #txAll == 2 and #rxAll == 2, "sampled TX=" .. #txAll .. " RX=" .. #rxAll)
  check("TX-002h", txAll[2] and txAll[2].line == "state TX gen=" .. tostring(rt.gen) .. " pid=1 seq=60 room=TXRoom2 x=333.5 y=444.5",
    "second TX line=" .. tostring(txAll[2] and txAll[2].line))
  check("TX-002i", rxAll[2] and rxAll[2].line == "state RX gen=" .. tostring(rt.gen) .. " pid=2 seq=60 room=RXRoom2 x=56.5 y=78.5",
    "second RX line=" .. tostring(rxAll[2] and rxAll[2].line))
  check("TX-002j", txAll[1].line:find(" seq=20 ", 1, true) and rxAll[1].line:find(" seq=20 ", 1, true)
    and txAll[2].line:find(" seq=60 ", 1, true) and rxAll[2].line:find(" seq=60 ", 1, true)
    and txAll[1].line:find("gen=" .. tostring(rt.gen) .. " ", 1, true) and rxAll[1].line:find("gen=" .. tostring(rt.gen) .. " ", 1, true),
    "seq/gen mismatch TX=" .. H.repr(txAll) .. " RX=" .. H.repr(rxAll))
  check("TX-002k", gc.spawn == snaps.spawn and gc.attach == snaps.attach and gc.create == snaps.create and gc.modify == snaps.modify
    and gc.destroy == snaps.destroy and gc.destroyBox == snaps.destroyBox and gc.getloc == snaps.getloc and gc.teleport == snaps.teleport,
    "trace touched engine APIs")
  rt.ui.tick = realUiTick
end)

runCase("TX-003", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local logs1, logFn1 = newLog()
  local ep1, epc1 = instrumentEndpoint(world)
  local rt1 = Main.start({
    cfg = baseCfg({ autoStart = false, role = "off" }),
    hook = false, transport = ep1, now = function() return world.time end, log = logFn1,
  })
  track(Main, rt1)
  check("TX-003a", type(rt1) == "table", "rt1 start failed")
  if type(rt1) ~= "table" then return end
  local w1 = rt1.net.sendState
  rt1.net:host(29322)
  local g1 = netModule().new(world:newEndpoint("127.0.0.1"), { name = "G1" })
  g1:join("127.0.0.1", 29322)
  local oG1 = g1.update
  pump(world, 3000, 50, {
    function(now) Main.update(now) end,
    function(now) oG1(g1, now) end,
  })
  check("TX-003b", rt1.net:state() == "hosting" and g1:state() == "connected", "rt1 link not connected")
  for i = 1, 20 do rt1.net:sendState({ room = "OldRoom", x = 1, y = 2 }) end
  world:advance(50); Main.update(world.time); oG1(g1, world.time)
  check("TX-003c", hasLog(logs1, "state TX gen=" .. tostring(rt1.gen) .. " pid=1 seq=20 room=OldRoom"), "rt1 baseline TX missing")
  check("TX-003d", Main.stop() == true, "stop rt1 failed")
  local logs2, logFn2 = newLog()
  local ep2, epc2 = instrumentEndpoint(world)
  local rt2 = Main.start({
    cfg = baseCfg({ autoStart = false, role = "off" }),
    hook = false, transport = ep2, now = function() return world.time end, log = logFn2,
  })
  track(Main, rt2)
  check("TX-003e", type(rt2) == "table" and rt2.net ~= rt1.net, "rt2 start failed")
  if type(rt2) ~= "table" then return end
  local logs1Snapshot = #logs1
  local oldRet, oldErr = w1(rt1.net, { room = "OldAfterStop", x = 9, y = 9 })
  check("TX-003f", oldRet == nil and oldErr ~= nil and #logs1 == logs1Snapshot and countLog(logs2, "state TX") == 0,
    "old wrapper ret=" .. tostring(oldRet) .. "/" .. tostring(oldErr) .. " log1 delta=" .. (#logs1 - logs1Snapshot) .. " log2 TX=" .. countLog(logs2, "state TX"))
  rt2.net:host(29323)
  local g2 = netModule().new(world:newEndpoint("127.0.0.1"), { name = "G2" })
  g2:join("127.0.0.1", 29323)
  local oG2 = g2.update
  pump(world, 3000, 50, {
    function(now) Main.update(now) end,
    function(now) oG2(g2, now) end,
  })
  check("TX-003g", rt2.net:state() == "hosting" and g2:state() == "connected", "rt2 link not connected")
  for i = 1, 20 do rt2.net:sendState({ room = "NewRoom", x = 3, y = 4 }) end
  world:advance(50); Main.update(world.time); oG2(g2, world.time)
  local tx2 = findLogMatch(logs2, "state TX gen=(%d+) pid=(%d+) seq=(%d+) room=(%S+)")
  check("TX-003h", #tx2 == 1 and tx2[1].line == "state TX gen=" .. tostring(rt2.gen) .. " pid=1 seq=20 room=NewRoom x=3 y=4",
    "rt2 TX lines=" .. H.repr(tx2))
  check("TX-003i", countLog(logs1, "state TX") == 1 and countLog(logs2, "state TX gen=" .. tostring(rt1.gen) .. " ") == 0,
    "old instance isolation broken log1 TX=" .. countLog(logs1, "state TX") .. " log2 oldGen=" .. countLog(logs2, "state TX gen=" .. tostring(rt1.gen) .. " "))
  check("TX-003j", rt2.txWrapped == true and rt2.net.sendState ~= w1 and rt2.net.sendState == rt2.txWrapper,
    "rt2 wrapper state wrong")
end)

H.section("STATUS public status and global footprint")

runCase("STATUS-001", function()
  local Main = loadMain()
  local world = Fake.World.new()
  local ep, epc = instrumentEndpoint(world)
  local logs, logFn = newLog()
  installGameMocks("RoomStatus")
  rawset(_G, "SaveIgnores", {})
  rawset(_G, "update", nil)
  rawset(_G, "LoadMap", nil)
  rawset(_G, "OnAnyLoad", nil)
  check("STATUS-001a", Main.version == "1.0.5" and Main.tick == Main.update and type(Main.status) == "function"
    and type(Main.getRuntime) == "function" and type(Main._ensureSaveIgnores) == "function",
    "version=" .. tostring(Main.version) .. " tick=" .. tostring(Main.tick == Main.update))
  local st0 = Main.status()
  check("STATUS-001b", type(st0) == "table" and st0.running == false and Main.getRuntime() == nil,
    "stopped status=" .. H.repr(st0))
  local baseKeys = {}
  for k in pairs(_G) do baseKeys[k] = true end
  local host, hep = makePlainHost(world, 29330, { name = "StatusHost" })
  local rt, startErr = Main.start({
    cfg = baseCfg({ autoStart = true, role = "join", host = "127.0.0.1", port = 29330 }),
    transport = ep, now = function() return world.time end, log = logFn,
  })
  track(Main, rt)
  check("STATUS-001c", type(rt) == "table", "start failed err=" .. tostring(startErr))
  if type(rt) ~= "table" then return end
  local newTables = {}
  for k, v in pairs(_G) do
    if not baseKeys[k] and type(v) == "table" then newTables[#newTables + 1] = k end
  end
  check("STATUS-001d", #newTables == 0, "stray top-level tables after start: " .. table.concat(newTables, ","))
  local st1 = Main.status()
  check("STATUS-001e", st1.running == true and st1.version == "1.0.5" and st1.phase == "loading" and st1.inMap == false
    and st1.manual == false and st1.loadGen == 0 and st1.frameSeq == 0 and st1.lastReadyGen == nil and st1.coro == false
    and st1.netState == "idle" and st1.hookDegraded == false and st1.hookDeferred == true and st1.hooked == false
    and st1.tickMs == 50 and st1.pumpInterval == 50 and st1.lastPump == nil and type(st1.cfg) == "table",
    "loading status=" .. H.repr(st1))
  check("STATUS-001f", type(st1.intent) == "table" and st1.intent ~= rt.intent and st1.intent.kind == "join"
    and st1.intent.host == "127.0.0.1" and st1.intent.port == 29330 and st1.intent.key == "join:127.0.0.1:29330"
    and st1.intent.source == "config" and st1.intent.attempts == 0,
    "loading intent status=" .. H.repr(st1.intent))
  local cb
  local assignedUpdate = function() end
  local assignedOnAnyLoad = function(t) cb = type(t) == "table" and t[1] or nil end
  _G.update = assignedUpdate
  _G.OnAnyLoad = assignedOnAnyLoad
  check("STATUS-001g", type(cb) == "function", "OnAnyLoad callback missing")
  cb(); rawget(_G, "update")(world.time)
  local st2 = Main.status()
  check("STATUS-001h", st2.phase == "ready" and st2.inMap == true and st2.hooked == true and st2.hookName == "update"
    and st2.lastReadyGen == 0 and st2.frameSeq == 1 and st2.netState == "connecting" and st2.hookDegraded == false,
    "ready status=" .. H.repr(st2))
  local t0 = world.time
  while world.time - t0 < 5000 and not (rt.net:state() == "connected" and countPlayers(host) == 2) do
    world:advance(50)
    rawget(_G, "update")(world.time)
    host:update(world.time)
  end
  local st3 = Main.status()
  check("STATUS-001i", st3.running == true and st3.phase == "ready" and st3.inMap == true and st3.netState == "connected"
    and st3.connectEvents >= 1 and type(st3.sync) == "table" and type(st3.overlay) == "table" and st3.manual == false,
    "connected status=" .. H.repr(st3))
  check("STATUS-001j", type(st3.intent) == "table" and st3.intent.key == "join:127.0.0.1:29330" and st3.intent.attempts == 0
    and st3.intent.nextAttemptAt == nil and st3.tickMs == 50 and st3.pumpInterval == 50 and type(st3.lastPump) == "number"
    and st3.loadGen == 0 and st3.lastReadyGen == 0 and st3.frameSeq >= 1,
    "connected details=" .. H.repr(st3))
  local newTables2 = {}
  for k, v in pairs(_G) do
    if not baseKeys[k] and type(v) == "table" then newTables2[#newTables2 + 1] = k end
  end
  local allowed = { update = true, LoadMap = true, OnAnyLoad = true, SaveIgnores = true }
  local stray2 = {}
  for _, k in ipairs(newTables2) do if not allowed[k] then stray2[#stray2 + 1] = k end end
  check("STATUS-001k", #stray2 == 0, "stray top-level tables after ready: " .. table.concat(stray2, ","))
  check("STATUS-001l", Main.stop() == true and Main.status().running == false and Main.getRuntime() == nil
    and rawget(_G, "update") == assignedUpdate and rawget(_G, "OnAnyLoad") == assignedOnAnyLoad and hasLog(logs, "stopped"),
    "stop status=" .. H.repr(Main.status()) .. " updateRestored=" .. tostring(rawget(_G, "update") == assignedUpdate)
      .. " onAnyLoadRestored=" .. tostring(rawget(_G, "OnAnyLoad") == assignedOnAnyLoad) .. " stoppedLog=" .. tostring(hasLog(logs, "stopped")))
  local newTables3 = {}
  for k, v in pairs(_G) do
    if not baseKeys[k] and type(v) == "table" then newTables3[#newTables3 + 1] = k end
  end
  local stray3 = {}
  for _, k in ipairs(newTables3) do if not allowed[k] then stray3[#stray3 + 1] = k end end
  check("STATUS-001m", #stray3 == 0 and rawget(_G, "update") == assignedUpdate, "stray tables after stop: " .. table.concat(stray3, ",") .. " updateRestored=" .. tostring(rawget(_G, "update") == assignedUpdate))
end)

H.finish()
