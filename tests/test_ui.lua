-- tests/test_ui.lua - unit tests for mod/HadesConnect/scripts/UI.lua (beta 1.0.1).
-- Verifies: labels are player1/player2, boxes are not recreated while text is
-- unchanged (no flicker), status logs only on change, ghost add/remove handled,
-- and log-only degradation when the game text API is missing.

local H = dofile("tests/harness.lua")

local counters = { spawn = 0, create = 0, attach = 0, modify = 0, destroy = 0, teleport = 0, texts = {}, spawnArgs = {}, lastSpawn = nil }
local alive = {}
local logs = {}

local function resetGameMocks()
  counters = { spawn = 0, create = 0, attach = 0, modify = 0, destroy = 0, teleport = 0, texts = {}, spawnArgs = {}, lastSpawn = nil }
  alive = {}
  _G.Color = { White = { 1, 1, 1, 1 } }
  _G.CurrentRun = { Hero = { ObjectId = 42 } }
  local nextId = 100
  _G.SpawnObstacle = function(args)
    counters.spawn = counters.spawn + 1
    nextId = nextId + 1
    alive[nextId] = {}
    counters.spawnArgs[counters.spawn] = args
    counters.lastSpawn = args
    return nextId
  end
  _G.Teleport = function(args)
    counters.teleport = counters.teleport + 1
    counters.lastTeleport = args
    return true
  end
  _G.Attach = function(args)
    counters.attach = counters.attach + 1
    return true
  end
  _G.CreateTextBox = function(args)
    counters.create = counters.create + 1
    if not alive[args.Id] then error("CreateTextBox for unknown anchor " .. tostring(args.Id)) end
    alive[args.Id].text = args.Text
    counters.texts[#counters.texts + 1] = args.Text
    return args.Id
  end
  _G.ModifyTextBox = function(args)
    counters.modify = counters.modify + 1
    if not alive[args.Id] then error("ModifyTextBox for unknown anchor " .. tostring(args.Id)) end
    alive[args.Id].text = args.Text
  end
  _G.DestroyTextBox = function(args)
    counters.destroy = counters.destroy + 1
    alive[args.Id] = nil
  end
end

local function makeNet(state, selfId, players)
  return {
    on = function() end,
    state = function() return state end,
    peerId = function() return selfId end,
    rttMs = function() return 12 end,
    players = function() return players end,
  }
end

local UI, loadErr = H.loadModule("UI.lua")
if not UI then
  H.skip("UI-000", "UI.lua not loadable: " .. tostring(loadErr))
  H.finish()
end

-- UI-001: host alone -> exactly one terse label "player1", no flicker across ticks.
resetGameMocks()
logs = {}
local players1 = { [1] = { playerId = 1, name = "yexing", connected = true, self = true, host = true } }
local net = makeNet("hosting", 1, players1)
local ghosts = {}
local sync = { getGhosts = function() return ghosts end }
UI.install(net, sync, { log = function(t) logs[#logs + 1] = t end, refreshMs = 250 })

UI.tick(0)
UI.tick(300)
UI.tick(600)
UI.tick(900)
H.check("UI-001a-one-spawn", counters.spawn == 1, "spawn=" .. counters.spawn)
H.check("UI-001b-one-create", counters.create == 1, "create=" .. counters.create)
H.check("UI-001c-label-player1", counters.texts[1] == "player1", "text=" .. tostring(counters.texts[1]))
H.check("UI-001d-no-recreate", counters.destroy == 0 and counters.modify == 0,
  "destroy=" .. counters.destroy .. " modify=" .. counters.modify)
H.check("UI-001e-log-once", #logs == 1, "logs=" .. #logs .. " first=" .. tostring(logs[1]))
H.check("UI-001f-status-box-only", UI.status().boxes == 1, "boxes=" .. tostring(UI.status().boxes))

-- UI-002: ghost joins -> second label "player2" added; repeated ticks do not recreate it.
ghosts = { { playerId = 2, x = 100, y = 100, hp = 50, maxHp = 50 } }
UI.tick(1200)
UI.tick(1500)
H.check("UI-002a-two-spawns", counters.spawn == 2, "spawn=" .. counters.spawn)
H.check("UI-002b-label-player2", counters.texts[2] == "player2", "text=" .. tostring(counters.texts[2]))
H.check("UI-002c-two-boxes", UI.status().boxes == 2, "boxes=" .. tostring(UI.status().boxes))
H.check("UI-002d-no-flicker", counters.destroy == 0, "destroy=" .. counters.destroy)

-- UI-003: ghost leaves -> its label is destroyed, self label stays.
ghosts = {}
UI.tick(1800)
H.check("UI-003a-one-destroy", counters.destroy == 1, "destroy=" .. counters.destroy)
H.check("UI-003b-one-box-left", UI.status().boxes == 1, "boxes=" .. tostring(UI.status().boxes))

-- UI-004: client side shows player2 (selfId=2) and remote host as player1.
resetGameMocks()
_G.CurrentRun.CurrentRoom = { Name = "R1" }
logs = {}
local players2 = {
  [1] = { playerId = 1, name = "yexing", connected = true, self = false, host = true },
  [2] = { playerId = 2, name = "friend", connected = true, self = true, host = false },
}
ghosts = { { playerId = 1, x = 120, y = 240, hp = 50, room = "R1" } }
net = makeNet("connected", 2, players2)
sync = { getGhosts = function() return ghosts end }
UI.install(net, sync, { log = function(t) logs[#logs + 1] = t end, refreshMs = 250 })
UI.tick(0)
UI.tick(300)
local seen = {}
for i = 1, #counters.texts do seen[counters.texts[i]] = true end
H.check("UI-004a-client-labels", seen["player1"] == true and seen["player2"] == true, H.repr(counters.texts))
H.check("UI-004b-client-two-boxes", UI.status().boxes == 2, "boxes=" .. tostring(UI.status().boxes))
H.check("UI-004c-ghost-world-space", counters.spawnArgs[2].LocationX == 120 and counters.spawnArgs[2].LocationY == 240
  and counters.spawnArgs[2].Group == "Combat_UI_World" and counters.spawnArgs[2].DestinationId == nil,
  H.repr(counters.spawnArgs[2]))
H.check("UI-004d-self-attached", counters.spawnArgs[1].DestinationId == 42 and counters.spawnArgs[1].Attach == true,
  H.repr(counters.spawnArgs[1]))
ghosts = { { playerId = 1, x = 180, y = 260, hp = 50, room = "R1" } }
UI.tick(600)
H.check("UI-004e-ghost-moves-via-teleport", counters.teleport >= 1 and counters.lastTeleport.Id ~= nil
  and counters.lastTeleport.OffsetX == 180 and counters.lastTeleport.OffsetY == 260,
  "tp=" .. counters.teleport .. " " .. H.repr(counters.lastTeleport))
H.check("UI-004f-move-does-not-respawn", counters.spawn == 2, "spawn=" .. counters.spawn)
-- Different room -> ghost marker hidden, self label kept.
ghosts = { { playerId = 1, x = 180, y = 260, hp = 50, room = "B_Boss01" } }
UI.tick(900)
H.check("UI-004g-other-room-hidden", UI.status().boxes == 1 and UI.status().ghosts == 0,
  "boxes=" .. tostring(UI.status().boxes) .. " ghosts=" .. tostring(UI.status().ghosts))
-- Back in same room -> marker recreated.
ghosts = { { playerId = 1, x = 180, y = 260, hp = 50, room = "R1" } }
UI.tick(1200)
H.check("UI-004h-same-room-back", UI.status().boxes == 2 and UI.status().ghosts == 1,
  "boxes=" .. tostring(UI.status().boxes) .. " ghosts=" .. tostring(UI.status().ghosts))

-- UI-005: uninstall destroys every label box.
UI.uninstall()
H.check("UI-005a-uninstall-cleans", counters.destroy >= 2 and UI.status().boxes == 0,
  "destroy=" .. counters.destroy .. " boxes=" .. tostring(UI.status().boxes))

-- UI-006: missing game API -> log-only mode, no error.
resetGameMocks()
_G.CreateTextBox = nil
logs = {}
UI.install(makeNet("hosting", 1, players1), { getGhosts = function() return {} end },
  { log = function(t) logs[#logs + 1] = t end })
local okTick = pcall(UI.tick, 0)
H.check("UI-006a-degraded-log-only", okTick and UI.status().degraded == true and UI.status().boxes == 0,
  "ok=" .. tostring(okTick) .. " degraded=" .. tostring(UI.status().degraded))
UI.uninstall()

-- UI-007: off/idle state clears any label.
resetGameMocks()
UI.install(makeNet("hosting", 1, players1), { getGhosts = function() return {} end }, {})
UI.tick(0)
local before = UI.status().boxes
net = makeNet("closed", nil, {})
UI.install(net, { getGhosts = function() return {} end }, {})
UI.tick(0)
H.check("UI-007-closed-no-labels", before == 1 and UI.status().boxes == 0,
  "before=" .. before .. " after=" .. tostring(UI.status().boxes))
UI.uninstall()

H.finish()
