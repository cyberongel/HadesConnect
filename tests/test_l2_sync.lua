-- tests/test_l2_sync.lua - L2 tests for mod/HadesConnect/scripts/Sync.lua.
--
-- Driver: real Net.lua + deterministic fake_transport.lua (drop/latency/reorder/
-- duplicate knobs) with two independent MockHades worlds (tests/mock_hades.lua).
-- Covers lead's L2 cases 1..7:
--   1 handshake -> host spawn broadcast -> client netId mapping
--   2 client local hit -> "hit" intent -> host authority damage -> client confirms
--     without double damage
--   3 simultaneous same-frame hits + weak-net duplicates/reorder -> once each,
--     event dedupe, HP totals match
--   4 boss gate: client damage is clamped at gate+1, host phase stays; only a
--     host-local finishing hit advances the phase
--   5 client kill -> authority finish through Damage, never hades.Kill()
--   6 6 s blackhole outage -> local single-player continues, intents pending,
--     reconnect resends without double application
--   7 malformed events (missing enemy, string amount, unknown kind, bad netId,
--     wrong run) are logged/rejected without crashing or changing HP
--
-- When Net.lua or Sync.lua is not present yet, emits SKIP L2-000 and exits 0
-- (verify_all.sh turns that into INCOMPLETE, never PASS).

local H = dofile("tests/harness.lua")
local Fake = dofile("tests/fake_transport.lua")
local MockHades = dofile("tests/mock_hades.lua")
local hreq = H.installModRequire()
package.path = H.scriptsDir() .. "/?.lua;" .. package.path

local Net, netErr = H.loadModule("Net.lua")
if not Net then
  H.skip("L2-000", "mod/HadesConnect/scripts/Net.lua not loadable: " .. tostring(netErr))
  H.finish()
end
local Sync, syncErr = H.loadModule("Sync.lua")
if not Sync then
  H.skip("L2-000", "mod/HadesConnect/scripts/Sync.lua not loadable: " .. tostring(syncErr))
  H.finish()
end
-- Sync.lua may exist before the game-sync layer lands (e.g. only interpolation
-- helpers are present). The lead contract requires Sync.new(net, opts); without it
-- there is nothing to exercise, so SKIP (never FAIL, never fake PASS).
if type(Sync) ~= "table" or type(Sync.new) ~= "function" then
  H.skip("L2-000", "Sync.lua does not export Sync.new(net, opts) yet (current exports: interpolation helpers only); L2 Sync layer not ready")
  H.finish()
end

-- ---------------------------------------------------------------- interface
H.check("L2-001a-sync-exports",
  type(Sync) == "table" and type(Sync.new) == "function"
  and type(Sync.BOSS_THRESHOLDS) == "table",
  "Sync.new=" .. type(Sync.new) .. " version=" .. tostring(Sync.version)
    .. " thresholds=" .. H.repr(Sync.BOSS_THRESHOLDS or nil))
H.check("L2-001b-thresholds-values",
  Sync.BOSS_THRESHOLDS and Sync.BOSS_THRESHOLDS[1] == 0.66
  and Sync.BOSS_THRESHOLDS[2] == 0.33 and Sync.BOSS_THRESHOLDS[3] == 0.0,
  "thresholds=" .. H.repr(Sync.BOSS_THRESHOLDS or nil))

local function checkStatus(st, wantRole)
  if type(st) ~= "table" then return false, "status() not a table: " .. type(st) end
  local missing = {}
  for _, k in ipairs({ "role", "run", "room", "netIds", "enemies", "ghosts", "pendingIntents" }) do
    if st[k] == nil then missing[#missing + 1] = k end
  end
  for _, k in ipairs({ "netIds", "enemies", "ghosts", "pendingIntents" }) do
    if type(st[k]) ~= "number" then missing[#missing + 1] = k .. ":number" end
  end
  if type(st.stats) ~= "table" then missing[#missing + 1] = "stats"
  else
    for _, k in ipairs({ "hits", "damageBroadcast", "clamped", "dedup" }) do
      if type(st.stats[k]) ~= "number" then missing[#missing + 1] = "stats." .. k end
    end
  end
  if wantRole and tostring(st.role) ~= wantRole then missing[#missing + 1] = "role~=" .. wantRole .. "(" .. tostring(st.role) .. ")" end
  if st.run ~= "r1" then missing[#missing + 1] = "run~=r1(" .. tostring(st.run) .. ")" end
  if #missing > 0 then return false, "bad status fields: " .. table.concat(missing, ",") end
  return true
end

local function enemyOf(inst, id)
  local u = inst._units and inst._units[id]
  if u then return u end
  for _, e in ipairs(inst.ActiveEnemies()) do if e.ObjectId == id then return e end end
  return nil
end

-- ------------------------------------------------------------ scenario setup
local world = Fake.World.new()
local htr, ctr = world:newEndpoint("127.0.0.1"), world:newEndpoint("127.0.0.1")
local hostHades, clientHades = MockHades.new(), MockHades.new()
-- Enemies exist in both worlds (the host is authoritative for netIds; the client
-- builds its mapping from the host's spawn broadcast). Same ObjectIds/positions.
hostHades.spawnEnemy({ ObjectId = 101, MaxHealth = 100, Health = 100, X = 10, Y = 20 })
clientHades.spawnEnemy({ ObjectId = 101, MaxHealth = 100, Health = 100, X = 10, Y = 20 })
hostHades.spawnEnemy({ ObjectId = 102, MaxHealth = 100, Health = 100, X = 30, Y = 40 })
clientHades.spawnEnemy({ ObjectId = 102, MaxHealth = 100, Health = 100, X = 30, Y = 40 })

local logs = { h = {}, c = {} }
local applied = { h = {}, c = {} }
local function cfg() return { run = "r1", role = "off", tickMs = 50 } end

local okHN, hostNet = pcall(Net.new, htr, { name = "Host", protoVersion = 1 })
local okCN, clientNet = pcall(Net.new, ctr, { name = "Client", protoVersion = 1 })
if not okHN or not okCN or not hostNet or not clientNet then
  H.fail("L2-001c-net-construction", "host=" .. tostring(okHN) .. "/" .. tostring(hostNet) .. " client=" .. tostring(okCN) .. "/" .. tostring(clientNet))
  H.finish()
end
local okSH, syncH = pcall(Sync.new, hostNet, {
  hades = hostHades, cfg = cfg(), sendRateHz = 20,
  log = function(m) logs.h[#logs.h + 1] = tostring(m) end,
})
local okSC, syncC = pcall(Sync.new, clientNet, {
  hades = clientHades, cfg = cfg(), sendRateHz = 20,
  log = function(m) logs.c[#logs.c + 1] = tostring(m) end,
})
if not okSH or not okSC or type(syncH) ~= "table" or type(syncC) ~= "table" then
  H.fail("L2-001d-sync-construction", "host=" .. tostring(okSH) .. "/" .. tostring(syncH) .. " client=" .. tostring(okSC) .. "/" .. tostring(syncC))
  H.finish()
end
H.check("L2-001f-tick-alias", type(syncH.tick) == "function" and type(syncH.update) == "function", "update/tick present")

pcall(function()
  syncH:on("applied", function(kind, payload, from) applied.h[#applied.h + 1] = { kind = kind, payload = payload, from = from } end)
  syncC:on("applied", function(kind, payload, from) applied.c[#applied.c + 1] = { kind = kind, payload = payload, from = from } end)
  syncH:on("log", function(m) logs.h[#logs.h + 1] = tostring(m) end)
  syncC:on("log", function(m) logs.c[#logs.c + 1] = tostring(m) end)
end)

local nets = { hostNet, clientNet }
local syncs = { syncH, syncC }

local function stepOnce(d)
  d = d or 10
  world:advance(d)
  local errs = {}
  for i = 1, #nets do
    local ok, err = pcall(nets[i].update, nets[i], world.time)
    if not ok then errs[#errs + 1] = "net" .. i .. ".update: " .. tostring(err) end
  end
  for i = 1, #syncs do
    local ok, err = pcall(syncs[i].update, syncs[i], world.time)
    if not ok then errs[#errs + 1] = "sync" .. i .. ".update: " .. tostring(err) end
  end
  return errs
end

local allErrors = {}
local function pump(ms, step)
  step = step or 10
  local left = ms or 0
  while left > 0 do
    local d = math.min(step, left)
    local errs = stepOnce(d)
    for _, e in ipairs(errs) do allErrors[#allErrors + 1] = e end
    left = left - d
  end
end

local function waitUntil(cond, maxMs, step)
  step = step or 10
  local waited = 0
  while waited < maxMs do
    local errs = stepOnce(step)
    for _, e in ipairs(errs) do allErrors[#allErrors + 1] = e end
    waited = waited + step
    local ok, res = pcall(cond)
    if ok and res then return true, waited end
  end
  local ok, res = pcall(cond)
  return ok and res and true or false, waited
end

-- ---------------------------------------------------------------- handshake
local function connectNets(maxMs)
  local okHost, rHost = pcall(hostNet.host, hostNet, 27777)
  local okJoin, rJoin = pcall(clientNet.join, clientNet, "127.0.0.1", 27777)
  if not okHost or not okJoin then
    return false, "host/join raised: " .. tostring(rHost) .. " / " .. tostring(rJoin)
  end
  if rHost == false or rJoin == false then
    return false, "host/join returned false: " .. tostring(rHost) .. " / " .. tostring(rJoin)
  end
  local ok, waited = waitUntil(function()
    return hostNet:isConnected() and clientNet:isConnected()
  end, maxMs or 4000, 10)
  return ok, "waited=" .. tostring(waited)
end

local connOk, connWhy = connectNets(4000)
H.check("L2-002a-handshake", connOk, tostring(connWhy))
if not connOk then
  H.finish()
end

-- NET-001d/e: after net:host/join handshake the Net is no longer idle, so Sync
-- learns its role and status() must report host/client. (Before connectNets
-- Sync legitimately reports the cfg role "off".)
local okHs, whyHs = checkStatus(syncH:status(), "host")
H.check("L2-001d-status-host", okHs, tostring(whyHs))
local okCs, whyCs = checkStatus(syncC:status(), "client")
H.check("L2-001e-status-client", okCs, tostring(whyCs))

-- Case 1: host spawn broadcast -> client netId mapping.
local spawnWaitedOk = waitUntil(function()
  local hs, cs = syncH:status(), syncC:status()
  return hs.netIds >= 2 and cs.netIds >= 2
end, 3000, 10)
local stH, stC = syncH:status(), syncC:status()
H.check("L2-002b-spawn-broadcast-mapping",
  spawnWaitedOk and stH.netIds >= 2 and stC.netIds >= 2 and stH.enemies >= 2 and stC.enemies >= 2
  and enemyOf(hostHades, 101).Health == 100 and enemyOf(clientHades, 101).Health == 100,
  "host(netIds=" .. tostring(stH.netIds) .. ",enemies=" .. tostring(stH.enemies) .. ")"
    .. " client(netIds=" .. tostring(stC.netIds) .. ",enemies=" .. tostring(stC.enemies) .. ")")

-- ---------------------------------------------------------------- case 2
-- Client local hit -> "hit" intent -> host authority damage -> client confirms
-- without applying the same damage twice.
local hd0, cd0 = hostHades.counts.damage, clientHades.counts.damage
clientHades.hitEnemy(101, 10)
local c2ok, c2waited = waitUntil(function()
  return enemyOf(hostHades, 101).Health == 90 and enemyOf(clientHades, 101).Health == 90
end, 2000, 10)
pump(300, 10)
local hp101h, hp101c = enemyOf(hostHades, 101).Health, enemyOf(clientHades, 101).Health
H.check("L2-003-client-intent-authority-damage",
  c2ok and hp101h == 90 and hp101c == 90
  and hostHades.counts.damage == hd0 + 1 and clientHades.counts.damage == cd0 + 1
  and hostHades.counts.kill == 0 and clientHades.counts.kill == 0,
  "hp host=" .. tostring(hp101h) .. " client=" .. tostring(hp101c)
    .. " damage_calls host=" .. (hostHades.counts.damage - hd0) .. " client=" .. (clientHades.counts.damage - cd0)
    .. " waited=" .. tostring(c2waited))

-- ---------------------------------------------------------------- case 3
-- Host local hit broadcast -> client applies authority damage (by host).
local hd1, cd1 = hostHades.counts.damage, clientHades.counts.damage
hostHades.hitEnemy(101, 10)
local c3ok, c3waited = waitUntil(function()
  return enemyOf(hostHades, 101).Health == 80 and enemyOf(clientHades, 101).Health == 80
end, 2000, 10)
pump(200, 10)
H.check("L2-004-host-hit-authority-applied",
  c3ok and enemyOf(hostHades, 101).Health == 80 and enemyOf(clientHades, 101).Health == 80
  and hostHades.counts.damage == hd1 + 1 and clientHades.counts.damage == cd1 + 1,
  "hp host=" .. tostring(enemyOf(hostHades, 101).Health) .. " client=" .. tostring(enemyOf(clientHades, 101).Health)
    .. " damage_calls host=" .. (hostHades.counts.damage - hd1) .. " client=" .. (clientHades.counts.damage - cd1))

-- ---------------------------------------------------------------- case 4
-- Same-frame hits from both sides on enemy 102, with duplicate + reordered delivery.
local hd2, cd2 = hostHades.counts.damage, clientHades.counts.damage
local kill2 = { h = hostHades.counts.kill, c = clientHades.counts.kill }
world.dupNext = 40
world.latency = 5
world.holdNext = 4
clientHades.hitEnemy(102, 20)
hostHades.hitEnemy(102, 30)
pump(40, 10) -- let some datagrams enter flight; the next 4 get held
world:releaseHeldReversed()
world.holdNext = 0
world.dupNext = 0
world.latency = 0
local c4ok, c4waited = waitUntil(function()
  return enemyOf(hostHades, 102).Health == 50 and enemyOf(clientHades, 102).Health == 50
end, 3000, 10)
pump(500, 10)
local e102h, e102c = enemyOf(hostHades, 102), enemyOf(clientHades, 102)
local dH = hostHades.counts.damage - hd2
local dC = clientHades.counts.damage - cd2
H.check("L2-005-simultaneous-dup-reorder",
  c4ok and e102h.Health == 50 and e102c.Health == 50 and not e102h.IsDead and not e102c.IsDead
  and dH == 2 and dC == 2
  and hostHades.counts.kill == kill2.h and clientHades.counts.kill == kill2.c,
  "hp host=" .. tostring(e102h.Health) .. " client=" .. tostring(e102c.Health)
    .. " damage_calls delta host=" .. tostring(dH) .. " client=" .. tostring(dC)
    .. " waited=" .. tostring(c4waited))
H.info("L2-005-stats", "host_dedup=" .. tostring(syncH:status().stats.dedup) .. " client_dedup=" .. tostring(syncC:status().stats.dedup))

-- ---------------------------------------------------------------- case 5 (boss)
-- Add a boss in both worlds after the handshake; Sync should broadcast the new spawn.
local bossH = hostHades.bossSpawn({ ObjectId = 200, MaxHealth = 1000, Health = 1000, X = 50, Y = 60, Name = "Megaera" })
local bossC = clientHades.bossSpawn({ ObjectId = 200, MaxHealth = 1000, Health = 1000, X = 50, Y = 60, Name = "Megaera" })
local bossMapOk = waitUntil(function()
  return syncH:status().netIds >= 3 and syncC:status().netIds >= 3
end, 2500, 10)
H.check("L2-006a-boss-spawn-mapped", bossMapOk and syncC:status().netIds >= 3,
  "host_netIds=" .. tostring(syncH:status().netIds) .. " client_netIds=" .. tostring(syncC:status().netIds))

local hd3 = hostHades.counts.damage
-- Client local hit drives its local mock through the native gate; Sync sends intent.
clientHades.hitEnemy(200, 500)
local previewHp, previewPhase = bossC.Health, bossC.Phase
local bossClampOk, bossWaited = waitUntil(function()
  return bossH.Health == 661
end, 2500, 10)
pump(500, 10)
H.check("L2-006b-client-damage-clamped-at-gate-plus-one",
  bossClampOk and bossH.Health == 661 and bossH.Phase == 1
  and hostHades.counts.damage == hd3 + 1,
  "host boss hp=" .. tostring(bossH.Health) .. " phase=" .. tostring(bossH.Phase)
    .. " damage_calls_delta=" .. (hostHades.counts.damage - hd3)
    .. " waited=" .. tostring(bossWaited) .. " client_preview=hp" .. tostring(previewHp) .. "/p" .. tostring(previewPhase))
H.check("L2-006c-client-authority-aligned-no-phase",
  bossC.Health == 661 and bossC.Phase == 1,
  "client boss hp=" .. tostring(bossC.Health) .. " phase=" .. tostring(bossC.Phase))

-- Host-local finishing hit crosses the gate: phase advances only now.
hostHades.hitEnemy(200, 5)
local bossPhaseOk, phaseWaited = waitUntil(function()
  return bossH.Phase == 2 and bossH.Health == 660
    and bossC.Phase == 2 and bossC.Health == 660
end, 2500, 10)
pump(400, 10)
H.check("L2-006d-host-local-hit-advances-phase",
  bossPhaseOk and bossH.Health == 660 and bossH.Phase == 2
  and bossC.Health == 660 and bossC.Phase == 2
  and hostHades.counts.kill == 0 and clientHades.counts.kill == 0,
  "host hp=" .. tostring(bossH.Health) .. "/p" .. tostring(bossH.Phase)
    .. " client hp=" .. tostring(bossC.Health) .. "/p" .. tostring(bossC.Phase)
    .. " waited=" .. tostring(phaseWaited))

-- ---------------------------------------------------------------- case 6 (kill via Damage only)
local kH = hostHades.spawnEnemy({ ObjectId = 103, MaxHealth = 30, Health = 30, X = 70, Y = 80 })
local kC = clientHades.spawnEnemy({ ObjectId = 103, MaxHealth = 30, Health = 30, X = 70, Y = 80 })
local killMapOk = waitUntil(function()
  return syncH:status().netIds >= 4 and syncC:status().netIds >= 4
end, 2500, 10)
H.check("L2-007a-kill-target-mapped", killMapOk,
  "host_netIds=" .. tostring(syncH:status().netIds) .. " client_netIds=" .. tostring(syncC:status().netIds))
local killsBefore = { hostHades.counts.kill, clientHades.counts.kill }
clientHades.hitEnemy(103, 100) -- client-side lethal (local preview); intent must be authoritative
local killOk, killWaited = waitUntil(function()
  return enemyOf(hostHades, 103).IsDead == true and enemyOf(clientHades, 103).IsDead == true
end, 3000, 10)
pump(500, 10)
H.check("L2-007b-client-kill-authoritative-no-Kill-call",
  killOk and enemyOf(hostHades, 103).Health == 0 and enemyOf(clientHades, 103).Health == 0
  and hostHades.counts.kill == killsBefore[1] and clientHades.counts.kill == killsBefore[2]
  and #hostHades.ActiveEnemies() == 3, -- boss 200, enemy 101 and enemy 102 remain; 103 gone
  "host(dead=" .. tostring(enemyOf(hostHades, 103).IsDead) .. ",hp=" .. tostring(enemyOf(hostHades, 103).Health) .. ")"
    .. " client(dead=" .. tostring(enemyOf(clientHades, 103).IsDead) .. ",hp=" .. tostring(enemyOf(clientHades, 103).Health) .. ")"
    .. " kill_calls host=" .. hostHades.counts.kill .. " client=" .. clientHades.counts.kill
    .. " active=" .. #hostHades.ActiveEnemies() .. " waited=" .. tostring(killWaited))

-- ---------------------------------------------------------------- case 7 (malformed)
local hpBeforeMalH, hpBeforeMalC = enemyOf(hostHades, 101).Health, enemyOf(clientHades, 101).Health
-- Raw client submissions exercise host-side intent validation (misspelled/forged shapes).
local malformed = {
  { "hit", { run = "r1", room = "A_Combat01", enemy = 999999, amount = 5 } },     -- nonexistent netId
  { "hit", { run = "r1", room = "A_Combat01", enemy = 1001, amount = "oops" } },   -- string amount
  { "mystery_kind_xyz", { foo = "bar" } },                                          -- unknown kind
  { "damage", { run = "r1", room = "A_Combat01", enemy = 1001, amount = 7 } },     -- forged authoritative kind
  { "hit", { run = "wrong-run", room = "A_Combat01", enemy = 1001, amount = 5 } }, -- wrong run
  { "hit", { run = "r1", room = "A_Combat01", amount = 5 } },                      -- missing enemy
  { "hit", "not-a-table" },                                                         -- payload not a table
  { "kill_req", { run = "r1", room = "A_Combat01", enemy = 999999 } },              -- bad kill_req
}
local malSendErrors = 0
for _, m in ipairs(malformed) do
  local ok, err = pcall(clientNet.sendEvent, clientNet, m[1], m[2])
  if not ok then malSendErrors = malSendErrors + 1 end
end
local errsBeforeMal = #allErrors
pump(1200, 10)
local malErrs = #allErrors - errsBeforeMal
H.check("L2-008a-malformed-events-safe",
  malErrs == 0
  and enemyOf(hostHades, 101).Health == hpBeforeMalH
  and enemyOf(clientHades, 101).Health == hpBeforeMalC
  and hostNet:isConnected() and clientNet:isConnected()
  and hostHades.counts.kill == killsBefore[1],
  "mal_send_errors=" .. malSendErrors .. " update_errors=" .. malErrs
    .. " hp host=" .. tostring(enemyOf(hostHades, 101).Health) .. " client=" .. tostring(enemyOf(clientHades, 101).Health)
    .. " connected=" .. tostring(hostNet:isConnected()) .. "/" .. tostring(clientNet:isConnected()))
-- Valid traffic must still work after malformed input.
local hpPre = enemyOf(hostHades, 101).Health
hostHades.hitEnemy(101, 5)
local postMalOk = waitUntil(function()
  return enemyOf(hostHades, 101).Health == hpPre - 5 and enemyOf(clientHades, 101).Health == hpPre - 5
end, 2000, 10)
pump(300, 10)
H.check("L2-008b-valid-traffic-after-malformed",
  postMalOk and enemyOf(hostHades, 101).Health == hpPre - 5 and enemyOf(clientHades, 101).Health == hpPre - 5,
  "hp host=" .. tostring(enemyOf(hostHades, 101).Health) .. " client=" .. tostring(enemyOf(clientHades, 101).Health))

-- ---------------------------------------------------------------- case 8 (outage + reconnect)
local wH = hostHades.spawnEnemy({ ObjectId = 104, MaxHealth = 100, Health = 100, X = 90, Y = 100 })
local wC = clientHades.spawnEnemy({ ObjectId = 104, MaxHealth = 100, Health = 100, X = 90, Y = 100 })
local wMapOk = waitUntil(function()
  return syncH:status().netIds >= 5 and syncC:status().netIds >= 5
end, 2500, 10)
H.check("L2-009a-outage-target-mapped", wMapOk,
  "host_netIds=" .. tostring(syncH:status().netIds) .. " client_netIds=" .. tostring(syncC:status().netIds))

local errsBeforeOutage = #allErrors
world.blackhole = true
pump(6000, 50) -- 6 s outage (Net timeout is 5 s): no traffic, client degrades to local play
local closedDuring = not clientNet:isConnected()
-- Fault-inject sendEvent failure while the link is down so the Sync-side pending
-- intent queue is exercised deterministically (the real Net may still return a cid
-- for a queued datagram even though nothing can leave the blackhole).
local origSendEvent = clientNet.sendEvent
clientNet.sendEvent = function() return nil, "L2_INJECTED_NOT_CONNECTED" end
clientHades.Teleport(1, 5, 6)
clientHades.SetAngle(1, 0.5)
clientHades.hitEnemy(104, 10) -- intent #1: sendEvent fails -> Sync pending queue
pump(300, 50)
local pending1 = syncC:status().pendingIntents
clientHades.hitEnemy(104, 5)  -- intent #2 while disconnected
pump(300, 50)
local pending2 = syncC:status().pendingIntents
clientNet.sendEvent = origSendEvent
local outageErrs = #allErrors - errsBeforeOutage
local localHpAfter = enemyOf(clientHades, 104).Health
H.check("L2-010a-outage-local-play-pending",
  outageErrs == 0 and localHpAfter == 85 and pending1 >= 1 and pending2 >= pending1
  and pending2 <= 64 and enemyOf(clientHades, 101).Health == hpPre - 5
  and clientHades.GetLocation(1).X == 5 and clientHades.GetAngle(1) == 0.5,
  "errors=" .. outageErrs .. " local104_hp=" .. tostring(localHpAfter)
    .. " pending=" .. tostring(pending1) .. "->" .. tostring(pending2)
    .. " link_down=" .. tostring(closedDuring) .. " pending_cap=64")

world.blackhole = false
local recOk = waitUntil(function() return clientNet:isConnected() and hostNet:isConnected() end, 3000, 50)
if not recOk then
  pcall(clientNet.join, clientNet, "127.0.0.1", 27777)
  recOk = waitUntil(function() return clientNet:isConnected() and hostNet:isConnected() end, 5000, 50)
end
local convOk, convWaited = waitUntil(function()
  return enemyOf(hostHades, 104).Health == 85 and enemyOf(clientHades, 104).Health == 85
    and syncC:status().pendingIntents == 0
end, 6000, 50)
-- wait to catch any duplicate resends
pump(1000, 50)
H.check("L2-010b-reconnect-resends-without-duplicate",
  recOk and convOk
  and enemyOf(hostHades, 104).Health == 85 and enemyOf(clientHades, 104).Health == 85
  and syncC:status().pendingIntents == 0
  and #allErrors == errsBeforeOutage,
  "reconnected=" .. tostring(recOk) .. " converged=" .. tostring(convOk)
    .. " waited=" .. tostring(convWaited)
    .. " hp host=" .. tostring(enemyOf(hostHades, 104).Health) .. " client=" .. tostring(enemyOf(clientHades, 104).Health)
    .. " pending=" .. tostring(syncC:status().pendingIntents)
    .. " errors=" .. (#allErrors - errsBeforeOutage))

-- ---------------------------------------------------------------- cleanup / global error gate
local closeErrs = {}
for _, s in ipairs(syncs) do
  local ok, err = pcall(function() if type(s.close) == "function" then s.close(s) end end)
  if not ok then closeErrs[#closeErrs + 1] = tostring(err) end
end
pcall(function() hostNet:close() end)
pcall(function() clientNet:close() end)
H.check("L2-011-sync-close-no-error", #closeErrs == 0, "errors=" .. table.concat(closeErrs, ";"))
H.check("L2-012-no-uncaught-update-errors", #allErrors == 0,
  "total_errors=" .. #allErrors .. (allErrors[1] and (" first=" .. allErrors[1]) or ""))
H.info("L2-logs-tail", "host=" .. tostring(logs.h[#logs.h] or "") .. " | client=" .. tostring(logs.c[#logs.c] or ""))
H.finish()