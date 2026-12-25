-- tests/test_beta102.lua - regression tests for beta 1.0.2 fixes:
--   * client room_change is passive (no CreateRoom/StartRoom/Teleport)
--   * peer_left / close drop ghost history and presence
--   * client enemy intents are gated while host and local rooms differ
--   * host bad-room intent log is throttled per peer
local H = dofile("tests/harness.lua")
local Sync, err = H.loadModule("Sync.lua")
if not Sync then H.skip("B102-000", "Sync.lua load failed: " .. tostring(err)); H.finish() end

local function makeNet(role, stateVal, pid)
  local handlers, sent = {}, {}
  local n = { role = role, handlers = handlers, sent = sent }
  function n:on(name, fn) handlers[name] = handlers[name] or {}; table.insert(handlers[name], fn); return true end
  function n:isHost() return role == "host" end
  function n:isConnected() return stateVal == "hosting" or stateVal == "connected" end
  function n:peerId() return pid end
  function n:state() return stateVal end
  function n:sendEvent(kind, payload) sent[#sent + 1] = { kind = kind, payload = payload }; return #sent end
  function n:players() return { [1] = { playerId = 1, self = pid == 1 }, [pid] = { playerId = pid, self = true } } end
  return n
end

local function fire(net, name, ...)
  local list = net.handlers[name] or {}
  for i = 1, #list do list[i](...) end
end

local function baseHades(room)
  local calls = { CreateRoom = 0, StartRoom = 0, Teleport = 0 }
  local h = {
    calls = calls,
    CurrentRun = { CurrentRoom = { Name = room }, Hero = { ObjectId = 42, Health = 100, MaxHealth = 100, X = 0, Y = 0 }, RunDepthCache = 1 },
    ActiveEnemies = function() return {} end,
    CreateRoom = function() calls.CreateRoom = calls.CreateRoom + 1; return { Name = "Created" } end,
    StartRoom = function() calls.StartRoom = calls.StartRoom + 1; return true end,
    Teleport = function() calls.Teleport = calls.Teleport + 1; return true end,
    GetLocation = function() return { X = 0, Y = 0 } end,
  }
  return h
end

-- B102-001: room_change is passive
do
  local hades = baseHades("RoomOpening")
  local net = makeNet("client", "connected", 2)
  local sync = Sync.new(net, { hades = hades, cfg = { run = "r1" } })
  sync:_applyRoomChange({ run = "r1", from = "RoomOpening", to = "B_Boss01" }, 1)
  H.check("B102-001a-no-room-api", hades.calls.CreateRoom == 0 and hades.calls.StartRoom == 0 and hades.calls.Teleport == 0,
    H.repr(hades.calls))
  H.check("B102-001b-host-room-recorded", sync.hostRoom == "B_Boss01" and hades.CurrentRun.CurrentRoom.Name == "RoomOpening",
    "hostRoom=" .. tostring(sync.hostRoom) .. " local=" .. tostring(hades.CurrentRun.CurrentRoom.Name))
  local st = sync:status()
  H.check("B102-001c-status-sameRoom-false", st.hostRoom == "B_Boss01" and st.sameRoom == false,
    "hostRoom=" .. tostring(st.hostRoom) .. " sameRoom=" .. tostring(st.sameRoom))
end

-- B102-002: peer_left and closed clear ghost history/presence
do
  local hades = baseHades("RoomOpening")
  local net = makeNet("client", "connected", 2)
  local sync = Sync.new(net, { hades = hades, cfg = { run = "r1" } })
  sync.hist[3] = { { x = 1, y = 2, playerId = 3 } }
  sync.ghostPids[3] = true
  fire(net, "peer_left", 3, "friend", "timeout")
  H.check("B102-002a-peer-left-clears", sync.hist[3] == nil and sync.ghostPids[3] == nil,
    "hist=" .. tostring(sync.hist[3]) .. " pid=" .. tostring(sync.ghostPids[3]))
  sync.hist[4] = { { x = 1 } }; sync.ghostPids[4] = true; sync.hostRoom = "X"
  fire(net, "closed", "timeout")
  H.check("B102-002b-closed-clears", sync.hist[4] == nil and sync.ghostPids[4] == nil and sync.hostRoom == nil,
    "hist=" .. tostring(next(sync.hist)) .. " hostRoom=" .. tostring(sync.hostRoom))
end

-- B102-003: client intents paused while rooms differ, resume when equal
do
  local hades = baseHades("RoomOpening")
  local net = makeNet("client", "connected", 2)
  local sync = Sync.new(net, { hades = hades, cfg = { run = "r1" } })
  local cur = { [101] = { hp = 90, maxHp = 100, isBoss = false, phase = 1, dead = false } }
  sync.netByObj[101] = 5001
  sync.prevEnemies[101] = { hp = 100, maxHp = 100, dead = false }
  sync.hostRoom = "B_Boss01"
  sync:_clientEnemyDiff(cur, "RoomOpening")
  H.check("B102-003a-other-room-no-intent", #net.sent == 0 and sync.prevEnemies[101].hp == 90,
    "sent=" .. #net.sent .. " prevHp=" .. tostring(sync.prevEnemies[101].hp))
  cur[101].hp = 80
  sync.hostRoom = "RoomOpening"
  sync:_clientEnemyDiff(cur, "RoomOpening")
  local s = net.sent[1]
  H.check("B102-003b-same-room-intent", #net.sent == 1 and s and s.kind == "hit" and s.payload.amount == 10 and s.payload.enemy == 5001,
    "sent=" .. #net.sent .. " " .. H.repr(s))
  H.check("B102-003c-status-sameRoom-true", sync:status().sameRoom == true, "sameRoom=" .. tostring(sync:status().sameRoom))
end

-- B102-004: host bad-room intent log throttled per peer (5s window)
do
  local hades = baseHades("RoomOpening")
  local net = makeNet("host", "hosting", 1)
  local sync = Sync.new(net, { hades = hades, cfg = { run = "r1" } })
  local function countBad()
    local n = 0
    for i = 1, #sync.logs do if tostring(sync.logs[i]):find("bad room", 1, true) then n = n + 1 end end
    return n
  end
  sync.lastNow = 1000
  sync:_handleIntent("hit", { run = "r1", room = "B_Boss01", enemy = 5001, amount = 5 }, 2, "cid")
  sync.lastNow = 2000
  sync:_handleIntent("hit", { run = "r1", room = "B_Boss01", enemy = 5001, amount = 5 }, 2, "cid")
  H.check("B102-004a-bad-room-throttled", countBad() == 1, "badLogs=" .. countBad())
  sync.lastNow = 7000
  sync:_handleIntent("hit", { run = "r1", room = "B_Boss01", enemy = 5001, amount = 5 }, 2, "cid")
  local last = sync.logs[#sync.logs] or ""
  H.check("B102-004b-bad-room-suppressed-count", countBad() == 2 and last:find("+1 suppressed", 1, true) ~= nil,
    "badLogs=" .. countBad() .. " last=" .. tostring(last))
end

H.finish()
