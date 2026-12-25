-- tests/mock_hades.lua - deterministic Hades game-API mock for Sync.lua (L2).
--
-- Contract (lead, 2026-12-21):
--   * global table MockHades is a ready-to-use instance. It also exposes
--       MockHades.new(opts) -> independent instance (host and client worlds in one VM)
--       MockHades.reset()    -> restore pristine state/counters/callbacks in place
--       MockHades.install()  -> bind CurrentRun / ActiveEnemies / GetLocation /
--                               Teleport / GetAngle / SetAngle / Damage / Kill /
--                               CreateRoom / StartRoom as globals (saved for uninstall)
--       MockHades.uninstall() -> restore whatever globals existed before install()
--       MockHades.hitEnemy(ObjectId, amount) -> local native attack: goes through Damage
--       MockHades.bossSpawn(...)             -> spawn an IsBoss=true multi-phase enemy
--   * instance surface (dot-call; a leading 'self' is tolerated):
--       CurrentRun = { Hero={ObjectId,Health,MaxHealth,IsDead,Kind,X,Y}, CurrentRoom={Name} }
--       ActiveEnemies() -> array copy (ObjectId asc) of live enemies. Enemies carry
--                         ObjectId,Health,MaxHealth,IsBoss,Phase,Kind,X,Y,Name,IsDead.
--       GetLocation(id|{Id=,ObjectId=}) -> {X=,Y=,x=,y=}
--       Teleport(id,x,y) or Teleport({Id=,X=,Y=}) or Teleport({Id=,DestinationId=,OffsetX=,OffsetY=})
--       GetAngle(id), SetAngle(id, a)   (also table forms {Id=,Angle=})
--       Damage({ObjectId=,Amount=})     (aliases Id/TargetId; positional (id, amount))
--       Kill({ObjectId=})               -> records the call only; never harms the unit
--       CreateRoom(spec) / StartRoom(runOrRoom, room) -> record calls; StartRoom moves
--                                      CurrentRun.CurrentRoom and fires roomStart callbacks
--       spawnEnemy(spec), spawnWave(specs), clearWave(), on(name, fn), close/cleanup none
--     Callbacks: onDeath(fn), onPhase(fn), onRoomStart(fn), onWaveSpawn(fn), onWaveClear(fn)
--     Counters:  counts.{damage,kill,hit,teleport,setAngle,createRoom,startRoom,spawn,waveSpawn,waveClear}
--                calls.damage / calls.kill / calls.hit / calls.teleport / ... (logs)
--                kills (number), damageCalls / killCalls / teleportCalls ... aliases
--
-- Boss phase model (Hades 1 native): while alive, a boss in Phase p has a "gate"
-- floor(MaxHealth * BOSS_THRESHOLDS[p]). A hit that would take Health <= gate locks
-- Health at the gate, advances Phase by one, and fires onPhase. At the final gate
-- (0.0) the hit can kill. This matches Sync's clamp: remote intent damage is truncated
-- to leave gate+1 HP so a remote hit never advances a phase; only a host-local hit
-- (or a direct MockHades.hitEnemy native attack) crosses the gate.
--
-- This file is test infrastructure only; it never touches game files.

local BOSS_THRESHOLDS = { 0.66, 0.33, 0.0 }
local DEFAULT_ROOM = "A_Combat01"
local DEFAULT_HERO_ID = 1
local DEFAULT_HERO_HP = 100

local function isFiniteNumber(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function shallowCopy(t)
  local out = {}
  if type(t) == "table" then for k, v in pairs(t) do out[k] = v end end
  return out
end

local function clearArray(t)
  for i = #t, 1, -1 do t[i] = nil end
  return t
end

local function createInstance(opts)
  opts = type(opts) == "table" and opts or {}
  local inst = {}

  -- ------------------------------------------------------------ recorded calls
  local calls = {
    damage = {}, kill = {}, hit = {}, teleport = {}, setAngle = {},
    getAngle = {}, getLocation = {}, createRoom = {}, startRoom = {},
    spawn = {}, waveSpawn = {}, waveClear = {}, killCallsCompat = {},
  }
  local counts = {
    damage = 0, kill = 0, hit = 0, teleport = 0, setAngle = 0,
    createRoom = 0, startRoom = 0, spawn = 0, waveSpawn = 0, waveClear = 0,
  }
  local deathCallbacks, phaseCallbacks, roomStartCallbacks = {}, {}, {}
  local waveSpawnCallbacks, waveClearCallbacks = {}, {}
  local callbackErrors = {}
  local deathLog, phaseLog, roomLog = {}, {}, {}

  local units = {}       -- ObjectId -> unit (hero + enemies, live + dead)
  local active = {}      -- ObjectId -> live enemy
  local activeProxy = {} -- callable dict exposed as global ActiveEnemies
  local explicitDead = {} -- ObjectId -> true when Kill() was called (diagnostics only)

  local state = {
    heroId = DEFAULT_HERO_ID,
    nextId = 10,
    wave = 0,
    roomSeq = 0,
    lastRoom = nil,
    nextEnemyId = nil,
  }

  local function fire(list, ...)
    for i = 1, #list do
      local ok, err = pcall(list[i], ...)
      if not ok then callbackErrors[#callbackErrors + 1] = tostring(err) end
    end
  end

  local function unitKind(u)
    if not u then return nil end
    if u == inst.CurrentRun.Hero then return "hero" end
    if u.IsBoss then return "boss" end
    return u.Kind or "enemy"
  end

  local function getUnit(arg)
    local id = arg
    if type(arg) == "table" then
      id = arg.ObjectId or arg.Id or arg.ID or arg.Id1 or arg[1] or arg.TargetId
    end
    if id == nil then return nil, nil end
    if id == inst.CurrentRun.Hero.ObjectId then return inst.CurrentRun.Hero, id end
    return units[id], id
  end

  local function positionOf(u, id)
    if u and isFiniteNumber(u.X) and isFiniteNumber(u.Y) then
      return u.X, u.Y
    end
    local p = u and u._mockPos
    if p then return p.x, p.y end
    return 0, 0
  end

  local function setPosition(u, id, x, y)
    if not u then return end
    x = isFiniteNumber(x) and x or 0
    y = isFiniteNumber(y) and y or 0
    u.X, u.Y = x, y
    u._mockPos = { x = x, y = y }
  end

  local function removeActive(u)
    if not u then return end
    local id = u.ObjectId
    active[id] = nil
    activeProxy[id] = nil
  end

  local function killUnit(u, source, extra)
    if not u then return end
    local wasAlive = not u.IsDead
    u.Health = 0
    u.IsDead = true
    if u ~= inst.CurrentRun.Hero then removeActive(u) end
    if wasAlive then
      local rec = {
        ObjectId = u.ObjectId, kind = unitKind(u), phase = u.Phase,
        source = source or "unknown", at = state.time or 0,
      }
      if type(extra) == "table" then for k, v in pairs(extra) do rec[k] = v end end
      deathLog[#deathLog + 1] = rec
      fire(deathCallbacks, u, rec)
    end
  end

  -- ------------------------------------------------------------ world surface
  local CurrentRun = {
    Hero = {
      ObjectId = DEFAULT_HERO_ID, Health = DEFAULT_HERO_HP, MaxHealth = DEFAULT_HERO_HP,
      IsDead = false, Kind = "hero", X = 0, Y = 0, _mockPos = { x = 0, y = 0 },
    },
    CurrentRoom = { Name = DEFAULT_ROOM },
    Run = true,
  }
  inst.CurrentRun = CurrentRun
  inst.Hero = CurrentRun.Hero
  inst.BOSS_THRESHOLDS = BOSS_THRESHOLDS

  local function activeList()
    local list = {}
    for _, u in pairs(active) do
      if not u.IsDead then list[#list + 1] = u end
    end
    table.sort(list, function(a, b)
      local ai, bi = tonumber(a.ObjectId) or 0, tonumber(b.ObjectId) or 0
      if ai == bi then return tostring(a.ObjectId) < tostring(b.ObjectId) end
      return ai < bi
    end)
    return list
  end

  local function ActiveEnemies(a)
    -- tolerate colon call inst:ActiveEnemies()
    if a == inst then return activeList() end
    -- leak-proof copy of the array of live enemy records; elements are the live
    -- enemy tables so callers observe HP/Phase changes on subsequent ticks.
    return activeList()
  end
  inst.ActiveEnemies = ActiveEnemies

  local function GetLocation(a, b)
    if a == inst then a = b end
    local u = getUnit(a)
    local x, y = positionOf(u, a)
    calls.getLocation[#calls.getLocation + 1] = { id = type(a) == "table" and (a.Id or a.ObjectId) or a }
    return { X = x, Y = y, x = x, y = y }
  end
  inst.GetLocation = GetLocation

  local function Teleport(a, b, c, d)
    local orig = { a, b, c, d }
    local args
    if type(a) == "table" and a ~= inst then
      args = a
    elseif a == inst and type(b) == "table" then
      args = b
    elseif a == inst then
      args = { Id = b, X = c, Y = d } -- colon call: inst:Teleport(id, x, y)
    else
      args = { Id = a, X = b, Y = c }
    end
    local id = args.Id or args.ObjectId or args.unitId
    local u, resolvedId = getUnit(id)
    if not u and args.ObjectId then u, resolvedId = getUnit(args.ObjectId) end
    if not u then
      calls.teleport[#calls.teleport + 1] = { id = id, x = nil, y = nil, missing = true }
      counts.teleport = counts.teleport + 1
      return false, "NO_UNIT"
    end
    local x, y
    if isFiniteNumber(args.X) or isFiniteNumber(args.Y) then
      x, y = args.X, args.Y
    elseif args.DestinationId ~= nil then
      local destId = args.DestinationId
      local dest = nil
      if destId == id or destId == resolvedId then dest = u
      else dest = getUnit(destId) end
      if dest then
        local dx, dy = positionOf(dest, destId)
        x = dx + (tonumber(args.OffsetX) or 0)
        y = dy + (tonumber(args.OffsetY) or 0)
      else
        -- Destination unavailable in the mock: fall back to relative offset from current pos.
        local cx, cy = positionOf(u, resolvedId)
        x = cx + (tonumber(args.OffsetX) or 0)
        y = cy + (tonumber(args.OffsetY) or 0)
      end
    else
      local cx, cy = positionOf(u, resolvedId)
      x, y = cx, cy
    end
    setPosition(u, resolvedId, x, y)
    calls.teleport[#calls.teleport + 1] = { id = resolvedId, x = x, y = y, args = args }
    counts.teleport = counts.teleport + 1
    return true
  end
  inst.Teleport = Teleport

  local function GetAngle(a, b)
    if a == inst then a = b end
    local u, id = getUnit(a)
    local ang = 0
    if u and isFiniteNumber(u._mockAngle) then ang = u._mockAngle
    elseif u and isFiniteNumber(u.Angle) then ang = u.Angle end
    calls.getAngle[#calls.getAngle + 1] = { id = id, angle = ang }
    return ang
  end
  inst.GetAngle = GetAngle

  local function SetAngle(a, b, c)
    local id, ang
    if type(a) == "table" and a ~= inst then
      id = a.Id or a.ObjectId
      ang = a.Angle or a.angle
    elseif a == inst then
      id, ang = b, c
    else
      id, ang = a, b
    end
    local u, resolvedId = getUnit(id)
    if type(id) == "table" then resolvedId = id.Id or id.ObjectId end
    if u then
      u._mockAngle = tonumber(ang) or 0
      u.Angle = u._mockAngle
    end
    calls.setAngle[#calls.setAngle + 1] = { id = resolvedId, angle = tonumber(ang) or 0 }
    counts.setAngle = counts.setAngle + 1
    return u ~= nil
  end
  inst.SetAngle = SetAngle

  local function onDeath(fn) if type(fn) == "function" then deathCallbacks[#deathCallbacks + 1] = fn end return #deathCallbacks end
  local function onPhase(fn) if type(fn) == "function" then phaseCallbacks[#phaseCallbacks + 1] = fn end return #phaseCallbacks end
  local function onRoomStart(fn) if type(fn) == "function" then roomStartCallbacks[#roomStartCallbacks + 1] = fn end return #roomStartCallbacks end
  local function onWaveSpawn(fn) if type(fn) == "function" then waveSpawnCallbacks[#waveSpawnCallbacks + 1] = fn end return #waveSpawnCallbacks end
  local function onWaveClear(fn) if type(fn) == "function" then waveClearCallbacks[#waveClearCallbacks + 1] = fn end return #waveClearCallbacks end
  inst.onDeath, inst.onPhase, inst.onRoomStart, inst.onWaveSpawn, inst.onWaveClear = onDeath, onPhase, onRoomStart, onWaveSpawn, onWaveClear

  local function on(name, fn)
    if name == "death" then return onDeath(fn)
    elseif name == "phase" then return onPhase(fn)
    elseif name == "room_start" or name == "roomStart" then return onRoomStart(fn)
    elseif name == "wave_spawn" or name == "waveSpawn" then return onWaveSpawn(fn)
    elseif name == "wave_clear" or name == "waveClear" then return onWaveClear(fn) end
    return 0
  end
  inst.on = on

  -- ------------------------------------------------------------ enemy spawning
  local function normalizeEnemySpec(spec)
    local out = {}
    if type(spec) == "table" then
      for k, v in pairs(spec) do out[k] = v end
    end
    if out.ObjectId == nil then
      if type(spec) == "number" then out.ObjectId = spec end
    end
    if out.ObjectId == nil then
      local maxId = 0
      for id in pairs(units) do if type(id) == "number" and id > maxId then maxId = id end end
      out.ObjectId = maxId + 1
    end
    out.MaxHealth = tonumber(out.MaxHealth) or tonumber(out.maxHp) or 100
    if out.MaxHealth <= 0 then out.MaxHealth = 100 end
    out.Health = tonumber(out.Health or out.HP or out.hp) or out.MaxHealth
    out.IsBoss = out.IsBoss == true
    out.Phase = tonumber(out.Phase) or 1
    out.Kind = out.Kind or (out.IsBoss and "boss" or "enemy")
    out.Name = out.Name or out.Kind
    out.X = tonumber(out.X) or tonumber(out.x) or 0
    out.Y = tonumber(out.Y) or tonumber(out.y) or 0
    out._mockPos = { x = out.X, y = out.Y }
    out.IsDead = false
    return out
  end

  local function spawnEnemy(spec)
    local u = normalizeEnemySpec(type(spec) == "table" and spec or (type(spec) == "number" and { ObjectId = spec } or {}))
    if units[u.ObjectId] then
      -- Re-spawning an existing ObjectId replaces it (old one is gone from active list).
      removeActive(units[u.ObjectId])
    end
    units[u.ObjectId] = u
    active[u.ObjectId] = u
    activeProxy[u.ObjectId] = u
    calls.spawn[#calls.spawn + 1] = shallowCopy(u)
    counts.spawn = counts.spawn + 1
    return u
  end
  inst.spawnEnemy = spawnEnemy

  -- bossSpawn(spec) | bossSpawn(objectId, spec) | bossSpawn(objectId, maxHealth)
  local function bossSpawn(a, b, c)
    if a == inst then a, b, c = b, c, nil end
    local spec
    if type(a) == "table" then
      spec = shallowCopy(a)
    else
      spec = {}
      if type(b) == "table" then
        spec = shallowCopy(b)
        if spec.ObjectId == nil then spec.ObjectId = a end
      else
        spec.ObjectId = a
        spec.MaxHealth = b
        spec.Health = c
      end
    end
    spec.IsBoss = true
    if spec.Phase == nil or tonumber(spec.Phase) == nil then spec.Phase = 1 end
    spec.Kind = spec.Kind or "boss"
    -- HUD/name default; Phase field requirement is what Sync inspects.
    if spec.MaxHealth == nil then spec.MaxHealth = 1000 end
    if spec.Health == nil then spec.Health = spec.MaxHealth end
    return spawnEnemy(spec)
  end
  inst.bossSpawn = bossSpawn

  -- ------------------------------------------------------------ damage / kill
  local function recordDamageCall(rec)
    calls.damage[#calls.damage + 1] = rec
    counts.damage = counts.damage + 1
  end

  local function applyDamage(id, amount, optsDamage)
    optsDamage = type(optsDamage) == "table" and optsDamage or {}
    local u, resolvedId = getUnit(id)
    if not u then u, resolvedId = getUnit(optsDamage.ObjectId or optsDamage.Id or optsDamage.TargetId) end
    local amt = tonumber(amount)
    local rec = {
      objectId = resolvedId or (type(id) == "table" and (id.ObjectId or id.Id)) or nil,
      amount = amt, amountRaw = amount,
      source = optsDamage.source or "damage",
      hitEnemy = optsDamage.hitEnemy == true,
      missing = u == nil,
    }
    if not u then
      rec.outcome = "NO_TARGET"
      recordDamageCall(rec)
      return 0, "NO_TARGET", nil
    end
    rec.kindBefore = unitKind(u)
    rec.healthBefore = u.Health
    rec.phaseBefore = u.Phase
    rec.targetKind = (u == inst.CurrentRun.Hero) and "hero" or (u.IsBoss and "boss" or "enemy")
    if not isFiniteNumber(amt) or amt <= 0 then
      rec.outcome = "NO_OP"
      rec.healthAfter, rec.phaseAfter = u.Health, u.Phase
      recordDamageCall(rec)
      return 0, "NO_OP", u
    end
    if u.IsDead then
      rec.outcome = "ALREADY_DEAD"
      rec.healthAfter, rec.phaseAfter = u.Health, u.Phase
      recordDamageCall(rec)
      return 0, "ALREADY_DEAD", u
    end

    -- Optional per-call lock diagnostics only: Sync itself performs the authoritative
    -- boss clamp before calling Damage. Native mock behaviour (below) independently
    -- models phase gates so a host-local hit that crosses a gate advances Phase.
    local newHp = u.Health - amt
    local outcome = "HIT"
    if u.IsBoss and u ~= inst.CurrentRun.Hero then
      local phaseIdx = math.floor(tonumber(u.Phase) or 1)
      local frac = BOSS_THRESHOLDS[phaseIdx]
      if frac ~= nil then
        local gate = math.floor(u.MaxHealth * frac + 1e-9)
        if gate > 0 and newHp <= gate then
          local oldPhase = u.Phase
          u.Health = gate
          u.Phase = oldPhase + 1
          outcome = "PHASE_GATE"
          local prec = {
            ObjectId = u.ObjectId, oldPhase = oldPhase, newPhase = u.Phase,
            gate = gate, maxHp = u.MaxHealth, requestedAmount = amt,
            applied = amt, healthBefore = rec.healthBefore, healthAfter = u.Health,
          }
          phaseLog[#phaseLog + 1] = prec
          rec.healthAfter, rec.phaseAfter = u.Health, u.Phase
          rec.outcome = outcome
          recordDamageCall(rec)
          fire(phaseCallbacks, u, prec)
          return amt, outcome, u
        end
      end
    end
    if newHp <= 0 then
      u.Health = 0
      rec.healthAfter, rec.phaseAfter = 0, u.Phase
      rec.outcome = "KILLED"
      recordDamageCall(rec)
      killUnit(u, optsDamage.source or "damage", { damage = amt, healthBefore = rec.healthBefore })
      return amt, "KILLED", u
    end
    u.Health = newHp
    rec.healthAfter, rec.phaseAfter = u.Health, u.Phase
    rec.outcome = outcome
    recordDamageCall(rec)
    return amt, outcome, u
  end

  local function Damage(a, b, c)
    if a == inst then a, b, c = b, c, nil end
    local id, amount, extra
    if type(a) == "table" then
      id = a.ObjectId or a.Id or a.TargetId or a.Id1
      amount = a.Amount or a.amount or a.damage or a.Damage
      extra = a
    else
      id, amount = a, b
      extra = c
    end
    local optsDamage = {}
    if type(extra) == "table" then
      for k, v in pairs(extra) do optsDamage[k] = v end
      optsDamage.source = optsDamage.source or "damage"
    end
    return applyDamage(id, amount, optsDamage)
  end
  inst.Damage = Damage

  local function Kill(a, b, c)
    if a == inst then a, b, c = b, c, nil end
    local id, extra = nil, nil
    if type(a) == "table" then
      id = a.ObjectId or a.Id or a.TargetId
      extra = a
    else
      id, extra = a, b
    end
    local rec = { objectId = id, args = extra }
    local u = getUnit(id)
    rec.exists = u ~= nil
    rec.unitKind = u and unitKind(u) or nil
    calls.kill[#calls.kill + 1] = rec
    counts.kill = counts.kill + 1
    inst.kills = counts.kill
    explicitDead[id or false] = true
    -- Contract: Kill() only records the call. It must not alter Health/IsDead/active.
    return true
  end
  inst.Kill = Kill

  local function hitEnemy(a, b, c)
    if a == inst then a, b, c = b, c, nil end
    local id, amount = a, b
    if type(a) == "table" then id, amount = a.ObjectId or a.Id, a.Amount or a.amount end
    calls.hit[#calls.hit + 1] = { objectId = id, amount = amount }
    counts.hit = counts.hit + 1
    -- Local native attack: goes straight through Damage (no Sync clamp).
    return applyDamage(id, amount, { source = "hitEnemy", hitEnemy = true })
  end
  inst.hitEnemy = hitEnemy

  local function IsAlive(a, b)
    if a == inst then a = b end
    local id = type(a) == "table" and (a.ObjectId or a.Id) or a
    local u = getUnit(id)
    if not u then return false end
    return not u.IsDead and (tonumber(u.Health) or 0) > 0
  end
  inst.IsAlive = IsAlive

  -- ------------------------------------------------------------ rooms
  local function normalizeRoom(spec)
    local room = { Name = "Unknown" }
    if type(spec) == "string" then room.Name = spec
    elseif type(spec) == "table" then
      for k, v in pairs(spec) do room[k] = v end
      if room.Name == nil then
        room.Name = tostring(spec.name or spec[1] or "Unknown")
      end
    elseif spec ~= nil then
      room.Name = tostring(spec)
    end
    return room
  end

  local function CreateRoom(a, b)
    if a == inst then a, b = b, nil end
    local room = normalizeRoom(a)
    room.Name = tostring(room.Name)
    calls.createRoom[#calls.createRoom + 1] = { name = room.Name, room = room, args = a }
    counts.createRoom = counts.createRoom + 1
    state.roomSeq = state.roomSeq + 1
    room.RoomSeq = room.RoomSeq or state.roomSeq
    return room
  end
  inst.CreateRoom = CreateRoom

  local function resolveStartRoomArgs(a, b, c)
    -- Accept: StartRoom(run, room[, door]) | StartRoom(room) | StartRoom(roomName)
    if type(a) == "table" and a ~= inst and a ~= CurrentRun and a.Hero == nil and (a.Name ~= nil or a.name ~= nil or a[1] ~= nil) then
      if b == nil or type(b) ~= "table" then return a end
      if b.Name ~= nil or b.name ~= nil then return b end
      return a
    end
    if a == inst then return b end
    if b ~= nil then return b end
    return a
  end

  local function StartRoom(a, b, c)
    if a == inst then a, b, c = b, c, nil end
    local spec = resolveStartRoomArgs(a, b, c)
    local prev = CurrentRun.CurrentRoom
    local room = nil
    if type(spec) == "table" and spec ~= CurrentRun and spec.Hero == nil then
      room = spec
      if room.Name == nil then room.Name = tostring(spec.name or spec[1] or "Unknown") end
      room.Name = tostring(room.Name)
    else
      room = normalizeRoom(spec)
    end
    CurrentRun.CurrentRoom = room
    state.lastRoom = room
    state.roomSeq = state.roomSeq + 1
    calls.startRoom[#calls.startRoom + 1] = { name = room.Name, room = room, args = a, prevName = prev and prev.Name }
    counts.startRoom = counts.startRoom + 1
    roomLog[#roomLog + 1] = { name = room.Name, prev = prev and prev.Name }
    fire(roomStartCallbacks, room, prev)
    return room
  end
  inst.StartRoom = StartRoom

  -- ------------------------------------------------------------ waves
  local function spawnWave(specs)
    if specs == inst then specs = nil end
    state.wave = state.wave + 1
    local list = {}
    local count = 0
    if type(specs) == "number" then count = specs
    elseif type(specs) == "table" then
      if #specs > 0 then
        for i = 1, #specs do list[#list + 1] = spawnEnemy(specs[i]) end
      elseif specs.count then
        count = tonumber(specs.count) or 0
        for i = 1, count do
          local s = shallowCopy(specs); s.count = nil
          if s.ObjectId == nil and s.BaseObjectId then s.ObjectId = s.BaseObjectId + i - 1 end
          list[#list + 1] = spawnEnemy(s)
        end
      end
    end
    if count > 0 and #list == 0 then
      for i = 10 * state.wave, 10 * state.wave + count - 1 do list[#list + 1] = spawnEnemy({ ObjectId = i + 1 }) end
    end
    calls.waveSpawn[#calls.waveSpawn + 1] = { wave = state.wave, enemies = list }
    counts.waveSpawn = counts.waveSpawn + 1
    fire(waveSpawnCallbacks, list, state.wave)
    return list
  end
  inst.spawnWave = spawnWave

  local function clearWave(a)
    if a == inst then a = nil end
    local list = activeList()
    for i = 1, #list do
      local u = list[i]
      u.Health = 0
      u.IsDead = true
      removeActive(u)
    end
    calls.waveClear[#calls.waveClear + 1] = { cleared = #list, previous = list }
    counts.waveClear = counts.waveClear + 1
    fire(waveClearCallbacks, list)
    return #list
  end
  inst.clearWave = clearWave
  inst.clearEnemies = clearWave

  -- ------------------------------------------------------------ lifecycle
  local savedGlobals = nil
  local installed = false

  local function reset()
    -- Clear in place so references held by Sync / global bindings remain valid.
    clearArray(calls.damage); clearArray(calls.kill); clearArray(calls.hit)
    clearArray(calls.teleport); clearArray(calls.setAngle); clearArray(calls.getAngle)
    clearArray(calls.getLocation); clearArray(calls.createRoom); clearArray(calls.startRoom)
    clearArray(calls.spawn); clearArray(calls.waveSpawn); clearArray(calls.waveClear)
    for k in pairs(counts) do counts[k] = 0 end
    inst.kills = 0
    clearArray(deathCallbacks); clearArray(phaseCallbacks); clearArray(roomStartCallbacks)
    clearArray(waveSpawnCallbacks); clearArray(waveClearCallbacks); clearArray(callbackErrors)
    clearArray(deathLog); clearArray(phaseLog); clearArray(roomLog)
    for k in pairs(units) do units[k] = nil end
    for k in pairs(active) do active[k] = nil end
    for k in pairs(activeProxy) do activeProxy[k] = nil end
    for k in pairs(explicitDead) do explicitDead[k] = nil end
    state.heroId = DEFAULT_HERO_ID
    state.nextId = 10
    state.wave = 0
    state.roomSeq = 0
    state.lastRoom = nil
    state.nextEnemyId = nil
    state.time = 0

    local hero = CurrentRun.Hero
    hero.ObjectId = DEFAULT_HERO_ID
    hero.Health = DEFAULT_HERO_HP
    hero.MaxHealth = DEFAULT_HERO_HP
    hero.IsDead = false
    hero.Kind = "hero"
    hero.X, hero.Y = 0, 0
    hero._mockPos = { x = 0, y = 0 }
    hero._mockAngle = nil
    hero.Angle = nil
    hero.Name = "Hero"
    CurrentRun.CurrentRoom = { Name = DEFAULT_ROOM }
    CurrentRun.Run = true
    units[DEFAULT_HERO_ID] = hero

    -- optional constructor overrides are applied on top after reset
    if type(opts.roomName) == "string" then CurrentRun.CurrentRoom.Name = opts.roomName end
    if type(opts.hero) == "table" then
      for k, v in pairs(opts.hero) do
        if k == "X" or k == "Y" then hero[k] = tonumber(v) or hero[k]
        elseif k ~= "ObjectId" then hero[k] = v end
      end
      hero._mockPos = { x = tonumber(hero.X) or 0, y = tonumber(hero.Y) or 0 }
    end
    if type(opts.enemies) == "table" then
      for i = 1, #opts.enemies do
        local s = opts.enemies[i]
        if type(s) == "table" and (s.IsBoss == true or s.boss == true) then
          s.IsBoss = true
          spawnEnemy(s)
        else
          spawnEnemy(s)
        end
      end
    end
    if opts.boss ~= nil then bossSpawn(opts.boss) end
    return inst
  end
  inst.reset = reset
  function inst.new(o) return createInstance(o) end
  inst.new = function(o) return createInstance(o) end

  local GLOBAL_KEYS = {
    "CurrentRun", "ActiveEnemies", "GetLocation", "Teleport", "GetAngle", "SetAngle",
    "CreateRoom", "StartRoom", "Damage", "Kill", "IsAlive", "MockHades",
  }
  local function install()
    if installed then return inst end
    savedGlobals = {}
    for _, k in ipairs(GLOBAL_KEYS) do
      savedGlobals[k] = { present = rawget(_G, k) ~= nil, value = rawget(_G, k) }
    end
    _G.CurrentRun = CurrentRun
    _G.ActiveEnemies = activeProxy
    _G.GetLocation = GetLocation
    _G.Teleport = Teleport
    _G.GetAngle = GetAngle
    _G.SetAngle = SetAngle
    _G.CreateRoom = CreateRoom
    _G.StartRoom = StartRoom
    _G.Damage = Damage
    _G.Kill = Kill
    _G.IsAlive = IsAlive
    _G.MockHades = inst
    installed = true
    inst._installed = true
    return inst
  end
  local function uninstall()
    if not installed then return inst end
    for _, k in ipairs(GLOBAL_KEYS) do
      local saved = savedGlobals and savedGlobals[k]
      if saved and saved.present then rawset(_G, k, saved.value)
      else rawset(_G, k, nil) end
    end
    savedGlobals = nil
    installed = false
    inst._installed = false
    return inst
  end
  inst.install, inst.uninstall = install, uninstall

  -- ------------------------------------------------------------ exposure
  inst.calls = calls
  inst.counts = counts
  inst.kills = 0
  -- common aliases
  inst.damageCalls = calls.damage
  inst.killCalls = calls.kill
  inst.hitCalls = calls.hit
  inst.teleportCalls = calls.teleport
  inst.setAngleCalls = calls.setAngle
  inst.createRoomCalls = calls.createRoom
  inst.startRoomCalls = calls.startRoom
  inst.deathLog = deathLog
  inst.phaseLog = phaseLog
  inst.roomLog = roomLog
  inst.callbackErrors = callbackErrors
  inst.deathCallbacks = deathCallbacks
  inst.phaseCallbacks = phaseCallbacks
  inst.roomStartCallbacks = roomStartCallbacks
  inst.waveSpawnCallbacks = waveSpawnCallbacks
  inst.waveClearCallbacks = waveClearCallbacks
  inst._units = units
  inst._active = active
  inst._activeProxy = activeProxy
  inst._state = state

  -- ActiveEnemies global proxy: pairs() walks enemy records; calling it returns the
  -- sorted array copy, so both real-Hades dict iteration and MockHades ActiveEnemies()
  -- calls work against the installed globals.
  setmetatable(activeProxy, {
    __call = function(_, a)
      if a == inst then return activeList() end
      return activeList()
    end,
    __index = function(_, k) return active[k] end,
    __len = function() return #activeList() end,
    __pairs = function() return pairs(active) end,
  })

  reset()
  return inst
end

local MockHades = createInstance({})
local function factory(opts)
  return createInstance(opts or {})
end
-- MockHades.new(opts) -> independent instance; MockHades.reset/install/uninstall are
-- already bound to the default instance by createInstance.
MockHades.new = factory
rawset(_G, "MockHades", MockHades)
return MockHades
