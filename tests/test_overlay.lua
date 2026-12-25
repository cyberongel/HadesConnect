-- tests/test_overlay.lua - unit + integration tests for Overlay.lua (beta 1.0.1).
-- Covers: install config/start/initial 7-arg status (rtt nil kept explicit),
-- field mapping (players/remote/rtt/localPort/role), signature dedupe + 200ms
-- throttle with force override, poll commands (host / join empty / join valid /
-- close / <=4 cap), stop + HC.OverlayState cleanup, old-bridge degradation,
-- and Main.start/Main.stop integration without stray globals.

local H = dofile("tests/harness.lua")

local function loadOverlayFresh()
  local mod, err = H.loadModule("Overlay.lua")
  if not mod then error("Overlay.lua load failed: " .. tostring(err)) end
  return mod
end

local function makeFakeHC(withApi, netPort)
  local rec = { config = {}, start = {}, status = {}, stop = 0, polls = 0, pollQueue = {}, logs = {} }
  local hc = {
    Log = function(msg) rec.logs[#rec.logs + 1] = tostring(msg) end,
    NetPort = function() return netPort or 33333 end,
  }
  if withApi then
    hc.OverlayStart = function(...)
      local a = table.pack(...)
      rec.start[#rec.start + 1] = { visible = a[1], n = a.n }
      return true
    end
    hc.OverlayStop = function(...)
      rec.stop = rec.stop + 1
      rec.stopN = select("#", ...)
    end
    hc.OverlaySetConfig = function(...)
      local a = table.pack(...)
      rec.config[#rec.config + 1] = { host = a[1], port = a[2], name = a[3], n = a.n }
    end
    hc.OverlaySetStatus = function(...)
      rec.status[#rec.status + 1] = table.pack(...)
    end
    hc.OverlayPoll = function(...)
      rec.polls = rec.polls + 1
      local q = rec.pollQueue
      if #q == 0 then return nil end
      return table.remove(q, 1)
    end
  end
  return hc, rec
end

local function makeFakeNet()
  local calls = { host = {}, join = {}, close = 0, update = 0 }
  local net = {
    role = "host",
    _state = "hosting",
    _rtt = nil,
    _observedPort = 0,
    _players = {
      [1] = { playerId = 1, name = "alpha", connected = true, self = true, host = true },
      [2] = { playerId = 2, name = "bravo", connected = true, self = false },
      [3] = { playerId = 3, name = "charlie", connected = false, self = false },
    },
  }
  net.state = function(self) return self._state end
  net.players = function(self) return self._players end
  net.rttMs = function(self) return self._rtt end
  net.observedPort = function(self) return self._observedPort end
  net.host = function(self, port) calls.host[#calls.host + 1] = { port = port }; return true end
  net.join = function(self, host, port) calls.join[#calls.join + 1] = { host = host, port = port }; return true end
  net.close = function(self) calls.close = calls.close + 1 end
  net.update = function(self, now) calls.update = calls.update + 1 end
  return net, calls
end

local function makeTestRT(net, cfg, opts, staticNow)
  local logs = {}
  local rt = {
    cfg = cfg or { host = "127.0.0.1", port = 27015, name = "tester", role = "off", autoStart = false },
    net = net,
    opts = opts or {},
    logs = logs,
    log = function(msg) logs[#logs + 1] = tostring(msg) end,
    nowFn = function() return staticNow or 1000 end,
  }
  return rt, logs
end

local function countWarn(list)
  local n = 0
  for i = 1, #list do
    if tostring(list[i]):find("Overlay", 1, true) then n = n + 1 end
  end
  return n
end

-- ---------------------------------------------------------------------------
H.section("Overlay exports and globals")
local ovA = loadOverlayFresh()
H.check("OVL-001-type", type(ovA) == "table", "type=" .. type(ovA))
for _, fnName in ipairs({ "hcOverlay", "pushOverlay", "OverlayStart", "OverlaySetConfig",
  "OverlaySetStatus", "OverlayStop", "install", "update", "stop", "status" }) do
  H.check("OVL-002-export-" .. fnName, type(ovA[fnName]) == "function", "type=" .. type(ovA[fnName]))
end
H.check("OVL-003-stop-alias", ovA.stop == ovA.OverlayStop, "alias=" .. tostring(ovA.stop == ovA.OverlayStop))
H.check("OVL-004-no-global-overlay", rawget(_G, "Overlay") == nil and rawget(_G, "OverlayState") == nil,
  "Overlay=" .. tostring(rawget(_G, "Overlay")) .. " OverlayState=" .. tostring(rawget(_G, "OverlayState")))

-- ---------------------------------------------------------------------------
H.section("Overlay install config/start/initial status")
local hcA, recA = makeFakeHC(true, 33333)
_G.HC = hcA
local netA, callsA = makeFakeNet()
local cfgA = { host = "10.1.2.3", port = 27016, name = "Cody", role = "join", autoStart = false, uiRefreshMs = 50 }
local rtA, logsA = makeTestRT(netA, cfgA, { overlayRefreshMs = 250 }, 1000)
logsA[#logsA + 1] = "boot line\n  second\tpart"
local okInstA = pcall(ovA.install, rtA)
H.check("OVL-010-install-ok", okInstA and #recA.config == 1 and #recA.start == 1,
  "ok=" .. tostring(okInstA) .. " cfg=" .. #recA.config .. " start=" .. #recA.start)
local cfgCallA = recA.config[1] or {}
H.check("OVL-011-setconfig-args", cfgCallA.host == "10.1.2.3" and cfgCallA.port == 27016
  and cfgCallA.name == "Cody" and cfgCallA.n == 3, H.repr(cfgCallA))
H.check("OVL-012-start-true", recA.start[1] ~= nil and recA.start[1].visible == true and recA.start[1].n == 1,
  H.repr(recA.start[1]))
local stCallA = recA.status[1]
H.check("OVL-013-initial-status-present", #recA.status == 1 and stCallA ~= nil, "count=" .. #recA.status)
H.check("OVL-014-status-7-args-rtt-nil", stCallA ~= nil and stCallA.n == 7 and stCallA[4] == nil,
  "n=" .. tostring(stCallA and stCallA.n) .. " rtt=" .. tostring(stCallA and stCallA[4]))
H.check("OVL-015-status-values", stCallA ~= nil and stCallA[1] == "hosting" and stCallA[2] == "host"
  and stCallA[3] == 2 and stCallA[5] == "bravo" and stCallA[6] == "boot line second part" and stCallA[7] == 33333,
  H.repr(stCallA))
H.check("OVL-016-hc-overlaystate-published", type(hcA.OverlayState) == "table" and hcA.OverlayState.installed == true
  and hcA.OverlayState.available == true and rawget(_G, "OverlayState") == nil, "type=" .. type(hcA.OverlayState))
local stA = ovA.status()
H.check("OVL-017-status-summary", stA.installed == true and stA.available == true and stA.refreshMs == 250
  and stA.lastPushAt == 1000 and stA.lastStatus ~= nil and stA.lastStatus.state == "hosting"
  and stA.lastStatus.rtt == nil and stA.lastStatus.players == 2 and stA.lastStatus.remote == "bravo"
  and stA.lastStatus.localPort == 33333, H.repr(stA))

H.section("Overlay install defaults")
local ovDef = loadOverlayFresh()
local hcDef, recDef = makeFakeHC(true, 33334)
_G.HC = hcDef
local rtDef = makeTestRT(makeFakeNet(), { role = "off" }, {}, 500)
pcall(ovDef.install, rtDef)
local cDef = recDef.config[1] or {}
H.check("OVL-020-default-host-port-name", cDef.host == "127.0.0.1" and cDef.port == 27015
  and cDef.name == "player", H.repr(cDef))
H.check("OVL-021-default-refresh-200", ovDef.status().refreshMs == 200, "refreshMs=" .. tostring(ovDef.status().refreshMs))

local ovUi = loadOverlayFresh()
local hcUi, recUi = makeFakeHC(true, 33335)
_G.HC = hcUi
local rtUi = makeTestRT(makeFakeNet(), { role = "off", uiRefreshMs = 120 }, {}, 500)
pcall(ovUi.install, rtUi)
H.check("OVL-022-refresh-from-uiRefreshMs", ovUi.status().refreshMs == 120, "refreshMs=" .. tostring(ovUi.status().refreshMs))

-- ---------------------------------------------------------------------------
H.section("Overlay pushOverlay field mapping")
_G.HC = hcA
netA.role = "client"
netA._players = {
  [10] = { playerId = 10, name = "zed", connected = true, self = true },
  [2] = { playerId = 2, name = "amy", connected = true, self = false },
  [7] = { playerId = 7, name = "bob", connected = true, self = false },
  [5] = { playerId = 5, name = "off", connected = false, self = false },
}
netA._rtt = 42.5
netA._observedPort = 40000
logsA[#logsA + 1] = "  a\n\n b\t\tc  "
local beforeMap = #recA.status
local okMap1 = pcall(ovA.pushOverlay, rtA, 1001, true)
local stMap1 = recA.status[#recA.status]
H.check("OVL-030-push-ok", okMap1 and #recA.status == beforeMap + 1,
  "ok=" .. tostring(okMap1) .. " n=" .. tostring(#recA.status - beforeMap))
H.check("OVL-031-client-role-join", stMap1 ~= nil and stMap1[2] == "join", "role=" .. tostring(stMap1 and stMap1[2]))
H.check("OVL-032-player-count-and-remote", stMap1 ~= nil and stMap1[3] == 3 and stMap1[5] == "amy,bob",
  "players=" .. tostring(stMap1 and stMap1[3]) .. " remote=" .. tostring(stMap1 and stMap1[5]))
H.check("OVL-033-rtt-number", stMap1 ~= nil and stMap1[4] == 42.5 and stMap1.n == 7,
  "rtt=" .. tostring(stMap1 and stMap1[4]))
H.check("OVL-034-localport-observed", stMap1 ~= nil and stMap1[7] == 40000, "port=" .. tostring(stMap1 and stMap1[7]))
H.check("OVL-035-logline-sanitized", stMap1 ~= nil and stMap1[6] == "a b c", "log=" .. tostring(stMap1 and stMap1[6]))

logsA[#logsA + 1] = string.rep("x", 300)
pcall(ovA.pushOverlay, rtA, 1002, true)
local stMap2 = recA.status[#recA.status]
H.check("OVL-036-logline-clamped", stMap2 ~= nil and type(stMap2[6]) == "string" and #stMap2[6] == 160,
  "len=" .. tostring(stMap2 and stMap2[6] and #stMap2[6]))

netA.role = nil
cfgA.role = nil
netA._rtt = "bad"
pcall(ovA.pushOverlay, rtA, 1003, true)
local stMap3 = recA.status[#recA.status]
H.check("OVL-037-role-off-default", stMap3 ~= nil and stMap3[2] == "off", "role=" .. tostring(stMap3 and stMap3[2]))
H.check("OVL-038-rtt-nonnumeric-nil-explicit7", stMap3 ~= nil and stMap3.n == 7 and stMap3[4] == nil,
  "n=" .. tostring(stMap3 and stMap3.n) .. " rtt=" .. tostring(stMap3 and stMap3[4]))

netA.role = nil
cfgA.role = "join"
pcall(ovA.pushOverlay, rtA, 1004, true)
local stMap4 = recA.status[#recA.status]
H.check("OVL-039-role-cfg-fallback", stMap4 ~= nil and stMap4[2] == "join", "role=" .. tostring(stMap4 and stMap4[2]))

netA._observedPort = 0
local savedNetPortA = hcA.NetPort
hcA.NetPort = nil
cfgA.role = "off"
pcall(ovA.pushOverlay, rtA, 1005, true)
local stMap5 = recA.status[#recA.status]
H.check("OVL-040-localport-cfg-fallback", stMap5 ~= nil and stMap5[7] == 27016,
  "port=" .. tostring(stMap5 and stMap5[7]))
hcA.NetPort = savedNetPortA

netA.state = function() error("state boom") end
netA.players = function() error("players boom") end
netA.rttMs = function() error("rtt boom") end
netA.observedPort = function() error("port boom") end
local okMap6, resMap6 = pcall(ovA.pushOverlay, rtA, 1006, true)
local stMap6 = recA.status[#recA.status]
H.check("OVL-041-net-errors-safe", okMap6 and resMap6 == true and stMap6 ~= nil and stMap6[1] == "unknown"
  and stMap6[3] == 0 and stMap6[5] == "" and stMap6[4] == nil and stMap6[7] == 33333 and stMap6.n == 7,
  "ok=" .. tostring(okMap6) .. " res=" .. tostring(resMap6) .. " status=" .. H.repr(stMap6))

-- ---------------------------------------------------------------------------
H.section("Overlay signature dedupe and 200ms throttle")
local ovB = loadOverlayFresh()
local hcB, recB = makeFakeHC(true, 33336)
_G.HC = hcB
local netB = makeFakeNet()
local cfgB = { host = "127.0.0.1", port = 27015, name = "throttle", role = "off", uiRefreshMs = 50 }
local rtB = makeTestRT(netB, cfgB, { overlayRefreshMs = 200 }, 1000)
pcall(ovB.install, rtB)
H.check("OVL-050-install-initial-push", #recB.status == 1 and ovB.status().lastPushAt == 1000,
  "count=" .. #recB.status .. " at=" .. tostring(ovB.status().lastPushAt))
netB._state = "connected"
local okTh1, resTh1 = pcall(ovB.pushOverlay, rtB, 1100, false)
H.check("OVL-051-throttled-under-200ms", okTh1 and resTh1 == false and #recB.status == 1,
  "ok=" .. tostring(okTh1) .. " res=" .. tostring(resTh1) .. " count=" .. #recB.status)
local okTh2, resTh2 = pcall(ovB.pushOverlay, rtB, 1200, false)
H.check("OVL-052-push-at-200ms", okTh2 and resTh2 == true and #recB.status == 2
  and ovB.status().lastPushAt == 1200 and ovB.status().lastStatus.state == "connected",
  "res=" .. tostring(resTh2) .. " count=" .. #recB.status)
local okTh3, resTh3 = pcall(ovB.pushOverlay, rtB, 1300, false)
H.check("OVL-053-throttled-again", okTh3 and resTh3 == false and #recB.status == 2, "res=" .. tostring(resTh3))
local okTh4, resTh4 = pcall(ovB.pushOverlay, rtB, 5000, false)
H.check("OVL-054-same-signature-skipped", okTh4 and resTh4 == false and #recB.status == 2,
  "res=" .. tostring(resTh4) .. " count=" .. #recB.status)
local sigB = ovB.status().lastSig
H.check("OVL-055-lastsig-recorded", type(sigB) == "string" and #sigB > 0, "sigType=" .. type(sigB))
local okTh5, resTh5 = pcall(ovB.pushOverlay, rtB, 5001, true)
H.check("OVL-056-force-ignores-sig-and-throttle", okTh5 and resTh5 == true and #recB.status == 3
  and ovB.status().lastPushAt == 5001, "res=" .. tostring(resTh5) .. " count=" .. #recB.status)
netB._state = "closed"
local okTh6, resTh6 = pcall(ovB.pushOverlay, rtB, 5050, false)
H.check("OVL-057-throttle-after-force", okTh6 and resTh6 == false and #recB.status == 3, "res=" .. tostring(resTh6))
local okTh7, resTh7 = pcall(ovB.pushOverlay, rtB, 5201, false)
H.check("OVL-058-new-sig-after-window", okTh7 and resTh7 == true and #recB.status == 4
  and ovB.status().lastStatus.state == "closed", "res=" .. tostring(resTh7) .. " count=" .. #recB.status)
local okTh8, resTh8 = pcall(ovB.pushOverlay, rtB, 9000, false)
H.check("OVL-059-dedupe-long-after-window", okTh8 and resTh8 == false and #recB.status == 4, "res=" .. tostring(resTh8))

-- ---------------------------------------------------------------------------
H.section("Overlay update poll commands")
local ovC = loadOverlayFresh()
local hcC, recC = makeFakeHC(true, 33337)
_G.HC = hcC
local netC, callsC = makeFakeNet()
local cfgC = { host = "127.0.0.1", port = 27015, name = "polltester", role = "off", autoStart = false }
local rtC = makeTestRT(netC, cfgC, {}, 1000)
pcall(ovC.install, rtC)
H.check("OVL-060-install-no-poll", #recC.status == 1 and recC.polls == 0 and ovC.status().refreshMs == 200,
  "status=" .. #recC.status .. " polls=" .. recC.polls .. " refresh=" .. tostring(ovC.status().refreshMs))

recC.pollQueue = { { cmd = "host", port = 28000 } }
local pollsBefore = recC.polls
local cmdsBefore = ovC.status().cmdCount
local okU1 = pcall(ovC.update, rtC, 1050, false)
H.check("OVL-061-host-cmd-net-and-cfg", okU1 and cfgC.role == "host" and cfgC.port == 28000
  and #callsC.host == 1 and callsC.host[1].port == 28000,
  "role=" .. tostring(cfgC.role) .. " port=" .. tostring(cfgC.port) .. " hosts=" .. #callsC.host)
H.check("OVL-062-host-cmd-log", rtC.logs[#rtC.logs] == "overlay: host(28000) -> true",
  "log=" .. tostring(rtC.logs[#rtC.logs]))
H.check("OVL-063-poll-one-cmd-plus-nil", recC.polls == pollsBefore + 2, "delta=" .. tostring(recC.polls - pollsBefore))
H.check("OVL-064-cmd-handled-forces-push", #recC.status == 2 and ovC.status().cmdCount == cmdsBefore + 1,
  "statusCalls=" .. #recC.status .. " cmdCount=" .. tostring(ovC.status().cmdCount))

recC.pollQueue = { { cmd = "host", port = 0 } }
pcall(ovC.update, rtC, 1060, false)
H.check("OVL-065-host-invalid-port-cfg-fallback", #callsC.host == 2 and callsC.host[2].port == 28000
  and cfgC.port == 28000, "port=" .. tostring(callsC.host[2] and callsC.host[2].port))
cfgC.port = 99999
recC.pollQueue = { { cmd = "host", port = -5 } }
pcall(ovC.update, rtC, 1070, false)
H.check("OVL-066-host-invalid-port-27015-fallback", #callsC.host == 3 and callsC.host[3].port == 27015
  and cfgC.port == 27015, "port=" .. tostring(callsC.host[3] and callsC.host[3].port)
  .. " cfg=" .. tostring(cfgC.port))

recC.pollQueue = { { cmd = "join", host = "   ", port = 28003 } }
local hitsBefore = #callsC.join
pcall(ovC.update, rtC, 1080, false)
H.check("OVL-067-join-empty-host-ignored", #callsC.join == hitsBefore and cfgC.role == "host"
  and cfgC.port == 27015 and rtC.logs[#rtC.logs] == "overlay: join ignored (empty host)",
  "joinCalls=" .. #callsC.join .. " role=" .. tostring(cfgC.role) .. " log=" .. tostring(rtC.logs[#rtC.logs]))

recC.pollQueue = { { cmd = "join", host = " 10.0.0.9 ", port = 28004 } }
pcall(ovC.update, rtC, 1090, false)
H.check("OVL-068-join-valid-trimmed", #callsC.join == hitsBefore + 1
  and callsC.join[#callsC.join].host == "10.0.0.9" and callsC.join[#callsC.join].port == 28004
  and cfgC.role == "join" and cfgC.host == "10.0.0.9" and cfgC.port == 28004,
  H.repr(callsC.join[#callsC.join]))
H.check("OVL-069-join-valid-log", rtC.logs[#rtC.logs] == "overlay: join(10.0.0.9:28004) -> true",
  "log=" .. tostring(rtC.logs[#rtC.logs]))

recC.pollQueue = { { cmd = "join", host = "host.example", port = 70000 } }
pcall(ovC.update, rtC, 1100, false)
H.check("OVL-070-join-invalid-port-cfg-fallback", #callsC.join == hitsBefore + 2
  and callsC.join[#callsC.join].port == 28004 and cfgC.port == 28004 and cfgC.host == "host.example",
  H.repr(callsC.join[#callsC.join]))

recC.pollQueue = { { cmd = "close" } }
pcall(ovC.update, rtC, 1110, false)
H.check("OVL-071-close-disconnects", callsC.close == 1 and cfgC.role == "off"
  and rtC.logs[#rtC.logs] == "overlay: disconnected",
  "close=" .. callsC.close .. " role=" .. tostring(cfgC.role) .. " log=" .. tostring(rtC.logs[#rtC.logs]))

recC.pollQueue = {
  { cmd = "host", port = 29001 }, { cmd = "host", port = 29002 }, { cmd = "host", port = 29003 },
  { cmd = "host", port = 29004 }, { cmd = "host", port = 29005 },
}
local pollCap0, hostCap0, cmdCap0 = recC.polls, #callsC.host, ovC.status().cmdCount
pcall(ovC.update, rtC, 9000, true)
H.check("OVL-072-poll-capped-at-4", recC.polls == pollCap0 + 4 and #callsC.host == hostCap0 + 4
  and cfgC.port == 29004 and ovC.status().cmdCount == cmdCap0 + 4 and #recC.pollQueue == 1,
  "polls=" .. tostring(recC.polls - pollCap0) .. " hosts=" .. #callsC.host
  .. " port=" .. tostring(cfgC.port) .. " left=" .. #recC.pollQueue)
local pollCap1 = recC.polls
pcall(ovC.update, rtC, 9001, true)
H.check("OVL-073-fifth-cmd-next-update", recC.polls == pollCap1 + 2 and cfgC.port == 29005
  and #recC.pollQueue == 0, "polls=" .. tostring(recC.polls - pollCap1) .. " port=" .. tostring(cfgC.port))

recC.pollQueue = { { cmd = "bogus" } }
local cmdB0, pollB0 = ovC.status().cmdCount, recC.polls
local okBogus = pcall(ovC.update, rtC, 9100, true)
H.check("OVL-074-unknown-cmd-ignored", okBogus and ovC.status().cmdCount == cmdB0 + 1
  and recC.polls == pollB0 + 2, "cmdCount=" .. tostring(ovC.status().cmdCount - cmdB0))

netC.host = function() error("boom host") end
recC.pollQueue = { { cmd = "host", port = 29100 } }
local okErrHost = pcall(ovC.update, rtC, 9200, true)
local errLog = rtC.logs[#rtC.logs] or ""
H.check("OVL-075-nethost-pcall-safe", okErrHost and cfgC.role == "host" and cfgC.port == 29100
  and errLog:find("overlay: host raised:", 1, true) ~= nil and errLog:find("boom host", 1, true) ~= nil,
  "log=" .. tostring(errLog))

-- ---------------------------------------------------------------------------
H.section("Overlay stop")
H.check("OVL-080-pre-stop-state", hcC.OverlayState ~= nil and ovC.status().installed == true,
  "state=" .. tostring(hcC.OverlayState))
local statusAtStop = #recC.status
local stopRet = ovC.stop()
H.check("OVL-081-stop-calls-native", recC.stop == 1, "nativeStop=" .. recC.stop)
H.check("OVL-082-stop-clears-overlaystate", hcC.OverlayState == nil and rawget(hcC, "OverlayState") == nil,
  "state=" .. tostring(hcC.OverlayState))
H.check("OVL-083-stop-status-uninstalled", ovC.status().installed == false and stopRet == ovC,
  "installed=" .. tostring(ovC.status().installed))
local pollAfterStop = recC.polls
local okUpdStop, resUpdStop = pcall(ovC.update, rtC, 9300, true)
local okPushStop, resPushStop = pcall(ovC.pushOverlay, rtC, 9301, true)
H.check("OVL-084-update-push-noop-after-stop", okUpdStop and resUpdStop == false
  and okPushStop and resPushStop == false and recC.polls == pollAfterStop and #recC.status == statusAtStop,
  "polls=" .. recC.polls .. " statusCalls=" .. #recC.status)

local ovD = loadOverlayFresh()
local hcD, recD = makeFakeHC(true, 33338)
_G.HC = hcD
local rtD = makeTestRT(makeFakeNet(), { role = "off" }, {}, 2000)
pcall(ovD.install, rtD)
H.check("OVL-085-foreign-setup", hcD.OverlayState ~= nil, "state=" .. tostring(hcD.OverlayState))
local foreign = { foreign = true }
hcD.OverlayState = foreign
pcall(ovD.stop)
H.check("OVL-086-foreign-state-preserved", recD.stop == 1 and hcD.OverlayState == foreign
  and hcD.OverlayState.foreign == true, "stop=" .. recD.stop .. " same=" .. tostring(hcD.OverlayState == foreign))
hcD.OverlayState = nil

-- ---------------------------------------------------------------------------
H.section("Overlay old-bridge degradation")
local ovE = loadOverlayFresh()
local hcELogs = {}
local hcE = { Log = function(m) hcELogs[#hcELogs + 1] = tostring(m) end }
_G.HC = hcE
local netE = makeFakeNet()
local rtE, logsE = makeTestRT(netE, { host = "127.0.0.1", port = 27015, name = "old", role = "off" }, {}, 1000)
local okInstE = pcall(ovE.install, rtE)
H.check("OVL-090-old-bridge-install-safe", okInstE and ovE.status().available == false
  and ovE.status().installed == true and countWarn(logsE) == 1,
  "ok=" .. tostring(okInstE) .. " warns=" .. countWarn(logsE))
H.check("OVL-091-old-bridge-no-callable-api", hcE.OverlayStart == nil and hcE.OverlaySetStatus == nil
  and hcE.OverlaySetConfig == nil and type(hcE.OverlayState) == "table",
  "OverlayState=" .. type(hcE.OverlayState))
pcall(ovE.install, rtE)
H.check("OVL-092-old-bridge-warn-once", countWarn(logsE) == 1, "warns=" .. countWarn(logsE))
local okUpdE, resUpdE = pcall(ovE.update, rtE, 1100, true)
local okPushE, resPushE = pcall(ovE.pushOverlay, rtE, 1200, true)
H.check("OVL-093-old-bridge-update-push-safe", okUpdE and resUpdE == false and okPushE and resPushE == false
  and countWarn(logsE) == 1, "upd=" .. tostring(resUpdE) .. " push=" .. tostring(resPushE))
local okStopE = pcall(ovE.stop)
H.check("OVL-094-old-bridge-stop-safe", okStopE and hcE.OverlayState == nil
  and ovE.status().installed == false, "state=" .. tostring(hcE.OverlayState))

local ovF = loadOverlayFresh()
_G.HC = nil
local rtF, logsF = makeTestRT(makeFakeNet(), { role = "off" }, {}, 1000)
local okInstF = pcall(ovF.install, rtF)
H.check("OVL-095-nil-hc-safe", okInstF and ovF.status().available == false and #logsF == 1,
  "ok=" .. tostring(okInstF) .. " logs=" .. #logsF)

-- ---------------------------------------------------------------------------
H.section("Main.start/Main.stop overlay integration")
local hcMain, recMain = makeFakeHC(true, 27777)
local mainHCLogs = {}
hcMain.Log = function(m) mainHCLogs[#mainHCLogs + 1] = tostring(m) end
_G.HC = hcMain
_G.SaveIgnores = { debug = true }
_G.update = nil
_G.draw = nil
_G.CurrentRun = nil
_G.CreateTextBox = nil
_G.SpawnObstacle = nil
_G.Attach = nil
local mainLogs = {}
local trCalls = { openHost = {}, openClient = {}, close = 0 }
local trMain = {
  openHost = function(port) trCalls.openHost[#trCalls.openHost + 1] = port; return true end,
  openClient = function(ip, port) trCalls.openClient[#trCalls.openClient + 1] = { ip = ip, port = port }; return true end,
  close = function() trCalls.close = trCalls.close + 1 end,
  send = function() return true end,
  poll = function() return nil end,
  now = function() return 7000 end,
  localPort = function() return 27777 end,
  localIps = function() return { "127.0.0.1" } end,
}
local Main, mainErr = H.loadModule("Main.lua")
H.check("OVL-100-main-load", type(Main) == "table" and type(Main._ensureSaveIgnores) == "function",
  "err=" .. tostring(mainErr) .. " helper=" .. type(Main and Main._ensureSaveIgnores))
local cfgMain = { role = "off", port = 27015, host = "127.0.0.1", name = "main-tester", autoStart = false, tickMs = 50 }
local okStartMain, rtMain, errStartMain = pcall(Main.start, {
  cfg = cfgMain, transport = trMain, autoStart = false, hook = false, role = "off",
  log = function(t) mainLogs[#mainLogs + 1] = tostring(t) end,
})
H.check("OVL-101-main-start", okStartMain and type(rtMain) == "table",
  "ok=" .. tostring(okStartMain) .. " err=" .. tostring(errStartMain))
H.check("OVL-102-main-hc-runtime-sync", _G.HC.Runtime == rtMain and _G.HC.Sync == rtMain.sync and rtMain.sync ~= nil,
  "runtime=" .. tostring(_G.HC.Runtime == rtMain) .. " sync=" .. tostring(_G.HC.Sync == rtMain.sync))
H.check("OVL-103-main-ui-overlay-state", type(_G.HC.UIState) == "table" and type(_G.HC.OverlayState) == "table"
  and _G.HC.OverlayState.installed == true and _G.HC.OverlayState.available == true,
  "ui=" .. type(_G.HC.UIState) .. " overlay=" .. type(_G.HC.OverlayState))
H.check("OVL-104-main-saveignores", _G.SaveIgnores.HC == true, "HC=" .. tostring(_G.SaveIgnores.HC))
local mCfg = recMain.config[1] or {}
H.check("OVL-105-main-native-config-start", mCfg.host == "127.0.0.1" and mCfg.port == 27015
  and mCfg.name == "main-tester" and recMain.start[1] ~= nil and recMain.start[1].visible == true, H.repr(mCfg))
local lastMainSt = recMain.status[#recMain.status]
H.check("OVL-106-main-initial-and-refresh-status", #recMain.status >= 2 and lastMainSt ~= nil and lastMainSt.n == 7,
  "statusCalls=" .. #recMain.status .. " n=" .. tostring(lastMainSt and lastMainSt.n))
local stMain = Main.status()
H.check("OVL-107-main-status-overlay-field", type(stMain) == "table" and stMain.running == true
  and type(stMain.overlay) == "table" and stMain.overlay.installed == true
  and stMain.overlay.available == true and stMain.overlay.lastStatus ~= nil,
  "overlay=" .. H.repr(stMain.overlay))
H.check("OVL-108-no-stray-globals", rawget(_G, "Overlay") == nil and rawget(_G, "OverlayState") == nil
  and rawget(_G, "Runtime") == nil and rawget(_G, "Sync") == nil and rawget(_G, "UIState") == nil,
  "globals leaked")

recMain.pollQueue = { { cmd = "host", port = 29000 } }
local statusBeforeMainUpdate = #recMain.status
local okMainUpd = pcall(Main.update, 7050)
H.check("OVL-109-main-update-pumps-overlay", okMainUpd and #trCalls.openHost == 1
  and trCalls.openHost[1] == 29000 and cfgMain.role == "host" and cfgMain.port == 29000
  and #recMain.status == statusBeforeMainUpdate + 1,
  "upd=" .. tostring(okMainUpd) .. " hosts=" .. #trCalls.openHost .. " role=" .. tostring(cfgMain.role)
  .. " port=" .. tostring(cfgMain.port) .. " status=" .. #recMain.status)

local okMainStop = pcall(Main.stop)
H.check("OVL-110-main-stop-clean", okMainStop and recMain.stop == 1 and _G.HC.Runtime == nil
  and _G.HC.Sync == nil and _G.HC.OverlayState == nil and _G.HC.UIState == nil,
  "ok=" .. tostring(okMainStop) .. " nativeStop=" .. recMain.stop .. " rt=" .. tostring(_G.HC.Runtime)
  .. " sync=" .. tostring(_G.HC.Sync) .. " overlay=" .. tostring(_G.HC.OverlayState)
  .. " ui=" .. tostring(_G.HC.UIState))
H.check("OVL-111-main-stop-overlay-and-globals", rtMain.overlay.status().installed == false
  and Main.status().running == false and rawget(_G, "Overlay") == nil
  and rawget(_G, "OverlayState") == nil and _G.SaveIgnores.HC == true,
  "installed=" .. tostring(rtMain.overlay.status().installed) .. " running=" .. tostring(Main.status().running))

H.section("Main.start/Main.stop old bridge")
local hcOldLogs = {}
local hcOld = { Log = function(m) hcOldLogs[#hcOldLogs + 1] = tostring(m) end }
_G.HC = hcOld
_G.SaveIgnores = { debug = true }
local oldLogs = {}
local trOld = {
  openHost = function() return true end,
  openClient = function() return true end,
  close = function() end,
  send = function() return true end,
  poll = function() return nil end,
  now = function() return 8000 end,
  localPort = function() return 27778 end,
  localIps = function() return { "127.0.0.1" } end,
}
local MainOld = H.loadModule("Main.lua")
local cfgOld = { role = "off", port = 27015, host = "127.0.0.1", name = "old-tester", autoStart = false, tickMs = 50 }
local okStartOld, rtOld, errStartOld = pcall(MainOld.start, {
  cfg = cfgOld, transport = trOld, autoStart = false, hook = false, role = "off",
  log = function(t) oldLogs[#oldLogs + 1] = tostring(t) end,
})
local sawOldWarn = false
for i = 1, #oldLogs do
  if tostring(oldLogs[i]):find("old bridge", 1, true) then sawOldWarn = true end
end
H.check("OVL-120-old-bridge-main-start", okStartOld and type(rtOld) == "table" and sawOldWarn
  and _G.HC.Runtime == rtOld and _G.HC.Sync == rtOld.sync,
  "ok=" .. tostring(okStartOld) .. " err=" .. tostring(errStartOld) .. " warn=" .. tostring(sawOldWarn))
local stMainOld = MainOld.status()
H.check("OVL-121-old-bridge-main-status", type(stMainOld.overlay) == "table" and stMainOld.overlay.available == false
  and hcOld.OverlayState ~= nil and hcOld.OverlayState.available == false, H.repr(stMainOld.overlay))
local okOldUpd = pcall(MainOld.update, 8050)
H.check("OVL-122-old-bridge-main-update", okOldUpd, "ok=" .. tostring(okOldUpd))
local okStopOld = pcall(MainOld.stop)
H.check("OVL-123-old-bridge-main-stop", okStopOld and _G.HC.Runtime == nil and _G.HC.Sync == nil
  and _G.HC.OverlayState == nil and _G.HC.UIState == nil and _G.SaveIgnores.HC == true,
  "ok=" .. tostring(okStopOld) .. " rt=" .. tostring(_G.HC.Runtime) .. " overlay=" .. tostring(_G.HC.OverlayState))

H.check("OVL-130-final-no-global-overlay", rawget(_G, "Overlay") == nil and rawget(_G, "OverlayState") == nil
  and rawget(_G, "Runtime") == nil and rawget(_G, "Sync") == nil and rawget(_G, "UIState") == nil,
  "leaked global state")

H.finish()
