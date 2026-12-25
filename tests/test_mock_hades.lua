-- tests/test_mock_hades.lua - self-test of tests/mock_hades.lua against the lead
-- contract (2026-12-21): global MockHades + new() instances, ActiveEnemies() array
-- copy, GetLocation/Teleport/GetAngle/SetAngle, Damage/Kill/hitEnemy, boss gates,
-- rooms, waves, install/uninstall, reset isolation. Runs pure Lua (no sockets).

local H = dofile("tests/harness.lua")
local MockHades = dofile("tests/mock_hades.lua")
local new = MockHades.new

H.section("MockHades surface (MOCK-001..002)")

H.check("MOCK-001a-exports", type(MockHades) == "table"
  and type(MockHades.new) == "function" and type(MockHades.reset) == "function"
  and type(MockHades.install) == "function" and type(MockHades.uninstall) == "function"
  and type(MockHades.hitEnemy) == "function" and type(MockHades.bossSpawn) == "function"
  and type(MockHades.CurrentRun) == "table" and type(MockHades.ActiveEnemies) == "function",
  "types ok")

local hero = MockHades.CurrentRun.Hero
H.check("MOCK-001b-default-state",
  hero and hero.ObjectId == 1 and hero.Health == 100 and hero.MaxHealth == 100 and hero.IsDead == false
  and type(MockHades.CurrentRun.CurrentRoom) == "table" and MockHades.CurrentRun.CurrentRoom.Name == "A_Combat01",
  "hero=" .. tostring(hero and hero.ObjectId) .. " hp=" .. tostring(hero and hero.Health)
    .. " room=" .. tostring(MockHades.CurrentRun.CurrentRoom and MockHades.CurrentRun.CurrentRoom.Name))
H.check("MOCK-001c-boss-thresholds",
  type(MockHades.BOSS_THRESHOLDS) == "table" and MockHades.BOSS_THRESHOLDS[1] == 0.66
  and MockHades.BOSS_THRESHOLDS[2] == 0.33 and MockHades.BOSS_THRESHOLDS[3] == 0.0,
  "thresholds=0.66,0.33,0.0")
H.check("MOCK-001d-callbacks",
  type(MockHades.onDeath) == "function" and type(MockHades.onPhase) == "function"
  and type(MockHades.onRoomStart) == "function" and type(MockHades.onWaveSpawn) == "function"
  and type(MockHades.onWaveClear) == "function" and type(MockHades.on) == "function",
  "death/phase/roomStart/waveSpawn/waveClear")

local w = new()
w.spawnEnemy({ ObjectId = 30, MaxHealth = 50 })
local e2 = w.spawnEnemy({ ObjectId = 10, MaxHealth = 50 })
local e3 = w.spawnEnemy({ ObjectId = 20, MaxHealth = 80, IsBoss = true, Kind = "boss" })
local list = w.ActiveEnemies()
local okList = #list == 3 and list[1].ObjectId == 10 and list[2].ObjectId == 20 and list[3].ObjectId == 30
local fields = { "ObjectId", "Health", "MaxHealth", "IsBoss", "Phase", "Kind", "X", "Y" }
local okFields = true
for _, f in ipairs(fields) do
  for _, e in ipairs(list) do if e[f] == nil then okFields = false end end
end
list[1] = nil
local again = w.ActiveEnemies()
H.check("MOCK-002-active-enemies-copy",
  okList and okFields and #again == 3 and type(list) == "table" and e2.ObjectId == 10,
  "sorted=10,20,30 fields_ok=" .. tostring(okFields) .. " list_mutation_isolated=" .. tostring(#again == 3))

H.section("MockHades location & angle (MOCK-003..004)")
w.Teleport(1, 25.5, -8)
local loc = w.GetLocation(1)
H.check("MOCK-003a-teleport-positional",
  loc.X == 25.5 and loc.Y == -8 and loc.x == 25.5 and loc.y == -8 and w.CurrentRun.Hero.X == 25.5,
  "loc=" .. w.GetLocation(1).X .. "," .. w.GetLocation(1).Y)
w.Teleport({ Id = 1, DestinationId = 1, OffsetX = 3, OffsetY = 4 })
local loc2 = w.GetLocation({ Id = 1 })
H.check("MOCK-003b-teleport-table-relative", loc2.X == 28.5 and loc2.Y == -4,
  "loc=" .. tostring(loc2.X) .. "," .. tostring(loc2.Y))
w.Teleport({ ObjectId = 10, X = 100, Y = 200 })
local loc3 = w.GetLocation(10)
H.check("MOCK-003c-teleport-enemy-absolute", loc3.X == 100 and loc3.Y == 200,
  "enemy loc=" .. tostring(loc3.X) .. "," .. tostring(loc3.Y))
local missing = w.GetLocation(999999)
H.check("MOCK-003d-unknown-location-safe", missing.X == 0 and missing.Y == 0, "unknown -> 0,0")
H.check("MOCK-004-angles",
  w.GetAngle(1) == 0 and w.SetAngle(1, 1.25) and w.GetAngle(1) == 1.25 and w.GetAngle({ Id = 1 }) == 1.25,
  "angle=" .. tostring(w.GetAngle(1)))

H.section("MockHades damage / kill / hitEnemy (MOCK-005..007)")
local w2 = new()
local a = w2.spawnEnemy({ ObjectId = 11, MaxHealth = 100, Health = 100 })
local b = w2.spawnEnemy({ ObjectId = 12, MaxHealth = 100, Health = 100 })
local deaths = {}
w2.onDeath(function(u, rec) deaths[#deaths + 1] = { id = u.ObjectId, source = rec.source } end)
local applied, outcome = w2.Damage({ ObjectId = 11, Amount = 30 })
H.check("MOCK-005a-damage-deducts",
  applied == 30 and outcome == "HIT" and a.Health == 70 and w2.counts.damage == 1
  and #w2.damageCalls == 1 and w2.damageCalls[1].objectId == 11 and w2.damageCalls[1].amount == 30,
  "hp=" .. a.Health .. " calls=" .. w2.counts.damage)
w2.Damage({ ObjectId = 11, Amount = 999 })
H.check("MOCK-005b-damage-kills",
  a.Health == 0 and a.IsDead == true and #deaths == 1 and deaths[1].id == 11
  and #w2.ActiveEnemies() == 1 and w2.ActiveEnemies()[1].ObjectId == 12
  and #w2.deathLog == 1 and w2.deathLog[1].source == "damage",
  "deaths=" .. #deaths .. " active=" .. #w2.ActiveEnemies())
local hpBefore = b.Health
w2.Kill({ ObjectId = 12 })
w2.Kill({ ObjectId = 12 })
H.check("MOCK-006a-kill-records-only",
  b.Health == hpBefore and not b.IsDead and #w2.ActiveEnemies() == 1 and w2.counts.kill == 2 and w2.kills == 2
  and #w2.killCalls == 2 and w2.killCalls[1].objectId == 12,
  "hp=" .. b.Health .. " kills=" .. w2.counts.kill)
H.check("MOCK-006b-kill-never-active-removal", w2.IsAlive(12) == true, "alive=" .. tostring(w2.IsAlive(12)))
local applied3, outcome3 = w2.hitEnemy(12, 40)
H.check("MOCK-007-hitEnemy-goes-through-damage",
  applied3 == 40 and outcome3 == "HIT" and b.Health == 60 and w2.counts.hit == 1
  and w2.counts.damage == 3 and w2.calls.hit[1].objectId == 12 and w2.calls.hit[1].amount == 40
  and w2.calls.damage[3].source == "hitEnemy" and w2.calls.damage[3].hitEnemy == true,
  "hp=" .. b.Health .. " hit_calls=" .. w2.counts.hit .. " dmg_calls=" .. w2.counts.damage)
w2.Damage({ ObjectId = 424242, Amount = 5 })
w2.Damage({ ObjectId = 12, Amount = "oops" })
H.check("MOCK-007b-invalid-damage-safe",
  w2.counts.damage == 5 and b.Health == 60 and w2.damageCalls[4].outcome == "NO_TARGET"
  and w2.damageCalls[5].outcome == "NO_OP",
  "dmg_calls=" .. w2.counts.damage .. " hp=" .. b.Health)

H.section("MockHades boss gates (MOCK-008..009)")
local bw = new()
local phases, bdeaths = {}, {}
bw.onPhase(function(u, rec) phases[#phases + 1] = rec.newPhase .. "@" .. rec.gate .. "@" .. rec.healthAfter end)
bw.onDeath(function(u, rec) bdeaths[#bdeaths + 1] = { id = u.ObjectId, source = rec.source } end)
local boss = bw.bossSpawn({ ObjectId = 50, MaxHealth = 1000, Health = 1000, Name = "Megaera" })
H.check("MOCK-008a-boss-spawn",
  boss.IsBoss == true and boss.Phase == 1 and boss.MaxHealth == 1000 and boss.Health == 1000
  and boss.Kind == "boss" and #bw.ActiveEnemies() == 1,
  "boss=" .. tostring(boss.ObjectId) .. " phase=" .. tostring(boss.Phase))
bw.hitEnemy(50, 100) -- 1000 -> 900, no gate
H.check("MOCK-008b-no-gate-crossing", boss.Health == 900 and boss.Phase == 1 and #phases == 0,
  "hp=" .. boss.Health .. " phase=" .. boss.Phase)
bw.hitEnemy(50, 240) -- 900 -> 660 <= gate(660): Phase 2, Health=660
H.check("MOCK-008c-first-gate",
  boss.Health == 660 and boss.Phase == 2 and #phases == 1 and phases[1] == "2@660@660",
  "hp=" .. boss.Health .. " phase=" .. boss.Phase .. " rec=" .. tostring(phases[1]))
bw.hitEnemy(50, 10) -- 660 -> 650
bw.hitEnemy(50, 321) -- 650 -> 329 <= gate(330): Phase 3, Health=330
H.check("MOCK-008d-second-gate",
  boss.Health == 330 and boss.Phase == 3 and #phases == 2 and phases[2] == "3@330@330",
  "hp=" .. boss.Health .. " phase=" .. boss.Phase .. " rec=" .. tostring(phases[2]))
bw.hitEnemy(50, 10) -- 330 -> 320
bw.hitEnemy(50, 320) -- 320 -> 0: killed (final gate 0)
H.check("MOCK-008e-final-gate-kills",
  boss.Health == 0 and boss.IsDead == true and boss.Phase == 3 and #bdeaths == 1
  and bdeaths[1].id == 50 and bdeaths[1].source == "hitEnemy" and #bw.ActiveEnemies() == 0,
  "hp=" .. tostring(boss.Health) .. " phase=" .. tostring(boss.Phase) .. " deaths=" .. #bdeaths)
H.check("MOCK-008f-call-counts",
  bw.counts.hit == 6 and bw.counts.damage == 6 and bw.counts.kill == 0,
  "hit=" .. bw.counts.hit .. " damage=" .. bw.counts.damage .. " kill=" .. bw.counts.kill)

-- MOCK-009: Sync-style remote clamp leaves gate+1 so a boss never advances from a
-- remote hit; a subsequent host-local hitEnemy crossing the gate advances it once.
local cw = new()
local cb = cw.bossSpawn({ ObjectId = 60, MaxHealth = 1000, Health = 1000 })
local gate = math.floor(cb.MaxHealth * 0.66 + 1e-9)
local hp = cb.Health
local want = 400
if hp - want <= gate then want = math.max(0, hp - (gate + 1)) end -- Sync clamp formula
cw.Damage({ ObjectId = 60, Amount = want })
local phaseAfterRemote = cb.Phase
local hpAfterRemote = cb.Health
cw.hitEnemy(60, 5) -- host local finishing strike near the gate
H.check("MOCK-009-remote-clamp-then-host-crosses",
  hpAfterRemote == gate + 1 and phaseAfterRemote == 1 and cb.Phase == 2 and cb.Health == gate
  and hpAfterRemote == 661 and gate == 660,
  "after_remote=hp" .. tostring(hpAfterRemote) .. "/p" .. tostring(phaseAfterRemote)
    .. " after_host=hp" .. tostring(cb.Health) .. "/p" .. tostring(cb.Phase))

H.section("MockHades rooms & waves (MOCK-010..011)")
local rw = new()
local roomsStarted, wavesSpawned, wavesCleared = {}, {}, {}
rw.onRoomStart(function(room, prev) roomsStarted[#roomsStarted + 1] = tostring(prev and prev.Name) .. "->" .. room.Name end)
rw.on("wave_spawn", function(lst) wavesSpawned[#wavesSpawned + 1] = #lst end)
rw.onWaveClear(function(lst) wavesCleared[#wavesCleared + 1] = #lst end)
local made = rw.CreateRoom({ Name = "B_Combat02" })
H.check("MOCK-011a-createroom",
  type(made) == "table" and made.Name == "B_Combat02" and rw.counts.createRoom == 1
  and rw.calls.createRoom[1].name == "B_Combat02",
  "created=" .. tostring(made.Name))
rw.StartRoom(rw.CurrentRun, made)
H.check("MOCK-011b-startroom",
  rw.CurrentRun.CurrentRoom.Name == "B_Combat02" and rw.counts.startRoom == 1
  and rw.counts.createRoom == 1 and roomsStarted[1] == "A_Combat01->B_Combat02",
  "room=" .. rw.CurrentRun.CurrentRoom.Name .. " cb=" .. tostring(roomsStarted[1]))
rw.StartRoom("C_Shop01")
H.check("MOCK-011c-startroom-string", rw.CurrentRun.CurrentRoom.Name == "C_Shop01" and rw.counts.startRoom == 2,
  "room=" .. rw.CurrentRun.CurrentRoom.Name)
local spawned = rw.spawnWave({ { ObjectId = 71, MaxHealth = 30 }, { ObjectId = 72, MaxHealth = 40 } })
H.check("MOCK-010a-spawnwave",
  #spawned == 2 and #rw.ActiveEnemies() == 2 and rw.counts.waveSpawn == 1
  and wavesSpawned[1] == 2 and rw.calls.waveSpawn[1].wave == 1,
  "spawned=" .. #spawned .. " active=" .. #rw.ActiveEnemies())
local cleared = rw.clearWave()
H.check("MOCK-010b-clearwave",
  cleared == 2 and #rw.ActiveEnemies() == 0 and rw.counts.waveClear == 1
  and wavesCleared[1] == 2 and spawned[1].IsDead == true,
  "cleared=" .. cleared .. " active=" .. #rw.ActiveEnemies())

H.section("MockHades isolation / globals / reset (MOCK-012..015)")
local wA, wB = new(), new()
wA.spawnEnemy({ ObjectId = 5 }); wB.spawnEnemy({ ObjectId = 6 })
wA.Damage({ ObjectId = 5, Amount = 10 })
H.check("MOCK-012a-instance-isolation",
  #wA.ActiveEnemies() == 1 and wA.ActiveEnemies()[1].ObjectId == 5
  and #wB.ActiveEnemies() == 1 and wB.ActiveEnemies()[1].ObjectId == 6
  and wA.counts.damage == 1 and wB.counts.damage == 0
  and wA.CurrentRun.CurrentRoom.Name == "A_Combat01",
  "A=" .. #wA.ActiveEnemies() .. " B=" .. #wB.ActiveEnemies())

-- install()/uninstall() on a fresh instance; previous globals must be restored.
local priorActive = function() return "prior" end
local priorCurrentRun = { marker = true }
rawset(_G, "ActiveEnemies", priorActive)
rawset(_G, "CurrentRun", priorCurrentRun)
local gw = new()
gw.spawnEnemy({ ObjectId = 80, Health = 90, MaxHealth = 90 })
gw.install()
local gOk = _G.CurrentRun == gw.CurrentRun and type(_G.ActiveEnemies) == "table"
  and type(_G.GetLocation) == "function" and type(_G.Teleport) == "function"
  and type(_G.Damage) == "function" and type(_G.Kill) == "function"
  and type(_G.CreateRoom) == "function" and type(_G.StartRoom) == "function"
local gList = _G.ActiveEnemies()
local gCount = 0
for _ in pairs(_G.ActiveEnemies) do gCount = gCount + 1 end
local gLoc = _G.GetLocation(1)
gw.uninstall()
H.check("MOCK-012b-install-uninstall",
  gOk and #gList == 1 and gList[1].ObjectId == 80 and gCount == 1
  and type(gLoc) == "table" and _G.ActiveEnemies == priorActive and _G.CurrentRun == priorCurrentRun
  and _G.GetLocation == nil and _G.Damage == nil and _G.Kill == nil,
  "installed=" .. tostring(gOk) .. " count=" .. tostring(gCount) .. " restored=" .. tostring(_G.ActiveEnemies == priorActive))
rawset(_G, "ActiveEnemies", nil)
rawset(_G, "CurrentRun", nil)

-- reset() must restore pristine world, counters, logs, callbacks, room name.
local rw2 = new()
local fired = 0
rw2.onDeath(function() fired = fired + 1 end)
rw2.spawnEnemy({ ObjectId = 110, MaxHealth = 10 })
rw2.hitEnemy(110, 50) -- fires the death callback (normal enemy, lethal)
rw2.Teleport(1, 50, 60)
rw2.SetAngle(1, 2)
rw2.Kill({ ObjectId = 1 })
rw2.CreateRoom("X_Room"); rw2.StartRoom("X_Room")
rw2.reset()
H.check("MOCK-013a-reset-restores",
  #rw2.ActiveEnemies() == 0 and rw2.counts.damage == 0 and rw2.counts.kill == 0 and rw2.kills == 0
  and #rw2.damageCalls == 0 and #rw2.deathLog == 0 and #rw2.phaseLog == 0
  and rw2.CurrentRun.CurrentRoom.Name == "A_Combat01"
  and rw2.CurrentRun.Hero.Health == 100 and rw2.CurrentRun.Hero.IsDead == false
  and rw2.GetLocation(1).X == 0 and rw2.GetAngle(1) == 0,
  "active=" .. #rw2.ActiveEnemies() .. " dmg=" .. rw2.counts.damage .. " room=" .. rw2.CurrentRun.CurrentRoom.Name)
local firedBefore = fired
rw2.spawnEnemy({ ObjectId = 111, MaxHealth = 10 })
rw2.hitEnemy(111, 50) -- after reset: old death callbacks must NOT fire
H.check("MOCK-013b-reset-clears-callbacks", firedBefore == 1 and fired == 1 and rw2.counts.hit == 1,
  "before_reset=" .. firedBefore .. " after_second_kill=" .. fired .. " (callback list was cleared)")

local ow = new({ roomName = "D_Boss01", hero = { Health = 55 }, enemies = { { ObjectId = 21, MaxHealth = 20 } } })
H.check("MOCK-014-new-options",
  ow.CurrentRun.CurrentRoom.Name == "D_Boss01" and ow.CurrentRun.Hero.Health == 55
  and #ow.ActiveEnemies() == 1 and ow.ActiveEnemies()[1].ObjectId == 21,
  "room=" .. ow.CurrentRun.CurrentRoom.Name .. " hp=" .. tostring(ow.CurrentRun.Hero.Health))
local b1 = ow.bossSpawn(31, 400)
local b2 = ow.bossSpawn(32, 500, 250)
local b3 = ow.bossSpawn({ ObjectId = 33 })
H.check("MOCK-015-bossSpawn-overloads",
  b1.IsBoss and b1.MaxHealth == 400 and b1.Health == 400 and b1.Phase == 1
  and b2.MaxHealth == 500 and b2.Health == 250 and b3.ObjectId == 33 and b3.MaxHealth == 1000,
  "b1=" .. b1.MaxHealth .. "/" .. b1.Health .. " b2=" .. b2.MaxHealth .. "/" .. b2.Health .. " b3=" .. b3.MaxHealth)

H.check("MOCK-016-currentrun-hero-identity",
  MockHades.CurrentRun.Hero == MockHades.Hero or type(MockHades.Hero) == "table",
  "hero alias present")

-- Ensure default MockHades global still works after instance tests.
MockHades.reset()
MockHades.spawnEnemy({ ObjectId = 3 })
H.check("MOCK-017-global-default-intact",
  _G.MockHades ~= nil and #MockHades.ActiveEnemies() == 1 and MockHades.counts.damage == 0,
  "global active=" .. #MockHades.ActiveEnemies())

H.finish()