-- Features.lua - HadesConnect 1.0.6 optional feature lifecycle (pure Lua 5.2).
-- Owns the per-runtime lifecycle of four modules without adding any game
-- hooks of its own (Focus ticks in every phase; the three world modules tick
-- only while rt.phase == "ready" and rt.inMap):
--   Focus.lua      -> rt.focus (instance owned by Features)
--   WorldBus.lua   -> rt.worldBus  (published BEFORE WorldRooms/WorldLoot install)
--   WorldRooms.lua -> WorldRooms instance (uses rt.worldBus)
--   WorldLoot.lua  -> WorldLoot instance  (uses rt.worldBus)
-- Every module exposes install(rt) returning an instance with :update(now)
-- and :close(). Installs are isolated (one pcall each): a missing or broken
-- module is logged and skipped, the remaining modules still install. Update
-- order == install order; close order == reverse install order; a failing
-- module never blocks the others. Instances are called with Lua colon syntax.
-- No globals are created; state lives in rt.features (and rt.worldBus).
--
-- O56 private fallback display: WorldRooms may need a read-only proxy marker
-- for the host's TrainingMelee dummy when the local dummy is absent and cannot
-- be safely activated. Entry point on the WorldRooms instance is
-- inst:getTrainingTarget() -> {x,y,hp,maxHp} or nil. Everything below is
-- isolated in Features.lua private locals and only draws original world UI
-- anchors/text boxes; it never activates, spawns, damages, or destroys game
-- entities and never creates globals.

local Features = { version = "1.0.6" }

-- Fixed order. Keep Focus first, WorldBus second (it must be installed and
-- published on rt.worldBus before Rooms/Loot), then Rooms and Loot.
local SPECS = {
  { name = "Focus", file = "Focus.lua" },
  { name = "WorldBus", file = "WorldBus.lua", rtField = "worldBus" },
  { name = "WorldRooms", file = "WorldRooms.lua" },
  { name = "WorldLoot", file = "WorldLoot.lua" },
}

Features.order = { "Focus", "WorldBus", "WorldRooms", "WorldLoot" }

local function rtLog(rt, msg)
  if type(rt) == "table" and type(rt.log) == "function" then
    pcall(rt.log, msg)
    return
  end
  local hc = rawget(_G, "HC")
  if type(hc) == "table" and type(hc.Log) == "function" then
    pcall(hc.Log, "[HadesConnect][Features] " .. tostring(msg))
  end
end

-- Mirrors Main.loadSibling: ModRequire must be called from a Lua frame (the
-- closure below), never via pcall(ModRequire, ...) directly. A ModRequire
-- error is propagated as-is (never re-run a module outside the caller's env);
-- loadfile is only a fallback when ModRequire does not exist.
local function loadSibling(name)
  if type(ModRequire) == "function" then
    local ok, mod = pcall(function() return ModRequire(name) end)
    if ok then return mod end
    error(tostring(mod), 0)
  end
  local src = ""
  local dbg = rawget(_G, "debug")
  if type(dbg) == "table" and type(dbg.getinfo) == "function" then
    for lvl = 2, 5 do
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
  if not chunk then error("HadesConnect Features: load " .. tostring(name) .. " failed: " .. tostring(err)) end
  return chunk()
end

local function installOne(rt, spec)
  local okLoad, mod = pcall(loadSibling, spec.file)
  if not okLoad then return nil, "load failed: " .. tostring(mod) end
  if type(mod) ~= "table" then return nil, "module returned " .. type(mod) end
  if type(mod.install) ~= "function" then return nil, "install missing" end
  local okIns, inst = pcall(mod.install, rt)
  if not okIns then return nil, "install error: " .. tostring(inst) end
  if type(inst) ~= "table" then return nil, "install returned " .. type(inst) end
  if type(inst.update) ~= "function" then return nil, "instance missing :update" end
  return inst
end

-- World features (WorldBus/Rooms/Loot) may only refresh while the runtime is
-- actually in a ready map. Outside that window (loading/connecting/paused/
-- disconnected/stopped) only Focus keeps ticking; world modules neither tick,
-- send, nor touch world state. They resume automatically once ready.
local function worldReady(rt)
  return rt.phase == "ready" and rt.inMap and true or false
end
Features.worldReady = worldReady

-- ===========================================================================
-- O56 training-dummy read-only fallback display (private to Features.lua)
-- ===========================================================================
local TV_ROOM = "RoomPreRun"
local TV_TARGET_KIND = "TrainingMelee"
local TV_DEFAULT_MAX_HP = 900
local TV_GROUPS = { "Combat_UI_World", "FX_Terrain", "FX_Standing" }
local TV_READBACK_TOL = 2.0
local TV_READBACK_RETRY_MS = 350
local TV_READBACK_MAX_FIX = 2
local TV_RETRY_MS = 2000
local TV_HP_RETRY_MS = 2000
local TV_LOG_INTERVAL_MS = 5000
local TV_MAX_LOGS = 40
local TV_LABEL_FONT_SIZE = 22
local TV_LABEL_OFFSET_Y = -58
local TV_HP_FONT_SIZE = 16
local TV_HP_OFFSET_Y = -34
local TV_LABEL_TEXT = "队友木桩[仅显示]"
-- Marks fallback getters installed by this Features module, so a real/custom
-- WorldRooms getter (including one exposed through a metatable) is preserved
-- while a stale private getter from a closed target view can be replaced.
local PRIVATE_GETTERS = setmetatable({}, { __mode = "k" })

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function validAnchor(id)
  return type(id) == "number" and finite(id) and id > 0
end

local function fmtNum(v)
  local n = tonumber(v)
  if not finite(n) then return "?" end
  if n == math.floor(n) and math.abs(n) < 9007199254740992 then
    return string.format("%d", n)
  end
  local s = string.format("%.3f", n)
  s = s:gsub("0+$", ""):gsub("%.$", "")
  return s
end

local function rawGlobal(name)
  local ok, v = pcall(rawget, _G, name)
  if ok and v ~= nil then return v end
  local ok2, v2 = pcall(function() return _G[name] end)
  if ok2 then return v2 end
  return nil
end

local function gameApi(rt, name)
  local v = rawGlobal(name)
  if v ~= nil then return v end
  local g = type(rt) == "table" and type(rt.game) == "table" and rt.game or nil
  if g ~= nil then
    local ok, gv = pcall(function() return g[name] end)
    if ok then return gv end
  end
  return nil
end

local function normalizeTarget(raw)
  if type(raw) ~= "table" then return nil end
  local x = tonumber(raw.x)
  local y = tonumber(raw.y)
  local hp = tonumber(raw.hp)
  local maxHp = tonumber(raw.maxHp)
  if not (finite(x) and finite(y) and finite(hp) and finite(maxHp)) then return nil end
  if maxHp <= 0 or hp <= 0 or hp > maxHp then return nil end
  return { x = x, y = y, hp = hp, maxHp = maxHp }
end

local function targetNow(rt, tv, nowMs)
  local n = tonumber(nowMs)
  if finite(n) then return n end
  if type(rt) == "table" and type(rt.nowFn) == "function" then
    local ok, v = pcall(rt.nowFn)
    if ok then
      v = tonumber(v)
      if finite(v) then return v end
    end
  end
  if type(rt) == "table" and type(rt.sync) == "table" then
    local ok, v = pcall(function() return rt.sync.lastNow end)
    if ok then
      v = tonumber(v)
      if finite(v) then return v end
    end
  end
  if type(tv) == "table" then
    local last = tonumber(tv.lastNow)
    if finite(last) then return last end
  end
  return 0
end

local function tvLog(tv, key, msg)
  if type(tv) ~= "table" then return false end
  local now = finite(tonumber(tv.lastNow)) and tonumber(tv.lastNow) or 0
  key = tostring(key or "log")
  if tv.lastLogKey == key then
    local last = tonumber(tv.lastLogAt)
    if finite(last) and now >= last and (now - last) < TV_LOG_INTERVAL_MS then
      tv.logSuppressed = (tv.logSuppressed or 0) + 1
      return false
    end
  end
  local text = "targetView: " .. tostring(msg)
  if tv.lastLogKey == key and (tv.logSuppressed or 0) > 0 then
    text = text .. " (suppressed=" .. tostring(tv.logSuppressed) .. ")"
  end
  tv.lastLogKey = key
  tv.lastLogAt = now
  tv.logSuppressed = 0
  local logs = tv.logs
  if type(logs) == "table" then
    logs[#logs + 1] = tostring(msg)
    while #logs > TV_MAX_LOGS do table.remove(logs, 1) end
  end
  rtLog(tv.rt, text)
  return true
end

local function pickColor(kind)
  local c = rawGlobal("Color")
  if type(c) == "table" then
    if kind == "hp" then
      if c.White ~= nil then return c.White end
      if c.Yellow ~= nil then return c.Yellow end
    else
      if c.LightGold ~= nil then return c.LightGold end
      if c.Yellow ~= nil then return c.Yellow end
      if c.White ~= nil then return c.White end
    end
  end
  if kind == "hp" then return { 255, 255, 255, 255 } end
  return { 255, 220, 80, 255 }
end

local function pickBlack()
  local c = rawGlobal("Color")
  if type(c) == "table" and c.Black ~= nil then return c.Black end
  return { 0, 0, 0, 255 }
end

local function mkAnchor(x, y)
  return {
    Name = "BlankObstacle",
    Group = TV_GROUPS[1],
    LocationX = x,
    LocationY = y,
    TriggerOnSpawn = false,
  }
end

local function spawnAnchor(rt, x, y)
  local fn = gameApi(rt, "SpawnObstacle")
  if type(fn) ~= "function" then return nil, nil, "SpawnObstacle missing" end
  local lastErr = nil
  for i = 1, #TV_GROUPS do
    local args = mkAnchor(x, y)
    args.Group = TV_GROUPS[i]
    local ok, res = pcall(fn, args)
    if ok and validAnchor(res) then return res, TV_GROUPS[i], nil end
    lastErr = ok and ("invalid anchor " .. tostring(res)) or tostring(res)
  end
  return nil, nil, lastErr or "no valid anchor"
end

local function placeAnchor(rt, anchor, x, y)
  if not validAnchor(anchor) then return false, "invalid anchor" end
  local fn = gameApi(rt, "Teleport")
  if type(fn) ~= "function" then return false, "Teleport missing" end
  local ok, res = pcall(fn, { Id = anchor, OffsetX = x, OffsetY = y })
  if not ok then return false, tostring(res) end
  if res == false then return false, "Teleport refused" end
  return true
end

local function destroyAnchor(rt, anchor)
  if not validAnchor(anchor) then return false end
  local dt = gameApi(rt, "DestroyTextBox")
  if type(dt) == "function" then pcall(dt, { Id = anchor }) end
  local d = gameApi(rt, "Destroy")
  if type(d) == "function" then pcall(d, { Id = anchor }) end
  return true
end

local function removeBox(rt, box)
  if type(box) ~= "table" or box.destroyed then return false end
  if not validAnchor(box.anchor) then return false end
  box.destroyed = true
  return destroyAnchor(rt, box.anchor)
end

local function createWorldBox(rt, x, y, text, fontSize, color, offsetY)
  if not finite(x) or not finite(y) then return nil, "invalid coords" end
  if type(text) ~= "string" then return nil, "bad text" end
  local createText = gameApi(rt, "CreateTextBox")
  if type(createText) ~= "function" then return nil, "CreateTextBox missing" end
  local destroy = gameApi(rt, "Destroy")
  if type(destroy) ~= "function" then return nil, "Destroy missing" end
  local anchor, group, err = spawnAnchor(rt, x, y)
  if not validAnchor(anchor) then return nil, err or "spawn failed" end
  local black = pickBlack()
  local ok, res = pcall(createText, {
    Id = anchor,
    Text = text,
    FontSize = fontSize,
    Color = color,
    Font = "AlegreyaSansSCExtraBold",
    Justification = "CENTER",
    OffsetX = 0,
    OffsetY = offsetY,
    ShadowBlur = 0,
    ShadowOffset = { 0, 2 },
    AutoSetDataProperties = false,
    OutlineThickness = 2,
    OutlineColor = black,
    ShadowColor = black,
  })
  if not ok or res == false then
    destroyAnchor(rt, anchor)
    local why = ok and "CreateTextBox refused" or tostring(res)
    return nil, why
  end
  return { anchor = anchor, group = group, x = x, y = y, text = text, destroyed = false }, nil
end

local function setBoxText(rt, box, text)
  if type(box) ~= "table" or box.destroyed then return false end
  if box.text == text then return true end
  local fn = gameApi(rt, "ModifyTextBox")
  if type(fn) ~= "function" then return false end
  local ok, res = pcall(fn, { Id = box.anchor, Text = text })
  if not ok or res == false then return false end
  box.text = text
  return true
end

local function moveBox(rt, box, x, y, force)
  if type(box) ~= "table" or box.destroyed then return false, "box gone" end
  if not force and box.x == x and box.y == y then return true end
  local ok, err = placeAnchor(rt, box.anchor, x, y)
  if not ok then return false, err end
  box.x = x
  box.y = y
  return true
end

local function readLocation(rt, box)
  local fn = gameApi(rt, "GetLocation")
  if type(fn) ~= "function" then return nil end
  local ok, res = pcall(fn, { Id = box.anchor })
  if not ok or type(res) ~= "table" then return nil end
  local x = tonumber(res.X or res.x)
  local y = tonumber(res.Y or res.y)
  if not finite(x) or not finite(y) then return nil end
  return x, y
end

local function targetHpText(hp, maxHp)
  if not finite(hp) or not finite(maxHp) or maxHp <= 0 or hp <= 0 or hp > maxHp then return nil end
  local ratio = hp / maxHp
  if ratio < 0 then ratio = 0 elseif ratio > 1 then ratio = 1 end
  local filled = math.floor(ratio * 10 + 0.5)
  if filled < 0 then filled = 0 elseif filled > 10 then filled = 10 end
  local bar = string.rep("#", filled) .. string.rep("-", 10 - filled)
  return "HP [" .. bar .. "] " .. fmtNum(hp) .. "/" .. fmtNum(maxHp) .. " [仅显示]"
end

local function localSyncStatus(rt)
  local sync = type(rt) == "table" and rt.sync or nil
  if type(sync) ~= "table" then return nil, false end
  local fn = sync.status
  if type(fn) ~= "function" then return nil, false end
  local ok, res = pcall(fn, sync)
  if not ok or type(res) ~= "table" then return nil, false end
  return res, true
end

local function localMapName(rt)
  local fn = gameApi(rt, "GetMapName")
  if type(fn) ~= "function" then return nil, false end
  local ok, res = pcall(fn, {})
  if not ok then return nil, true end
  if type(res) == "string" and res ~= "" then return res, false end
  return nil, false
end

local function currentDeathAreaContext(rt)
  -- Same evidence rule as O70 provenTrainingMap: Vanilla DeathLoop.lua:234
  -- assigns the exact DeathLoopData.RoomPreRun table to CurrentDeathAreaRoom
  -- on the training ground. Missing, malformed, or foreign values are not
  -- proof and fall back to the conservative CurrentRoom check.
  local data = gameApi(rt, "DeathLoopData")
  if type(data) ~= "table" then return false end
  local okPre, expected = pcall(function() return data.RoomPreRun end)
  if not okPre or type(expected) ~= "table" then return false end
  local area = gameApi(rt, "CurrentDeathAreaRoom")
  return type(area) == "table" and area == expected
end

local function inTrainingRoom(rt)
  -- Engine GetMapName({}) is authoritative: RoomPreRun can be active while
  -- CurrentRun.CurrentRoom is nil or stale. A missing/erroring map name does
  -- not prove the real training ground.
  local mapName, mapErr = localMapName(rt)
  if mapErr or mapName ~= TV_ROOM then return false end
  local cr = gameApi(rt, "CurrentRun")
  if type(cr) ~= "table" then return false end
  local okRoom, room = pcall(function() return cr.CurrentRoom end)
  if not okRoom then return false end
  local runName = nil
  if type(room) == "table" then
    local okName, name = pcall(function() return room.Name end)
    if not okName then return false end
    if type(name) == "string" and name ~= "" then runName = name end
  end
  if runName == nil or runName == TV_ROOM then return true end
  -- A stale CurrentRun.CurrentRoom is tolerated only when vanilla DeathLoop
  -- proves this is the RoomPreRun death-area context (same table evidence as
  -- the O70 hero-liveness criterion).
  return currentDeathAreaContext(rt)
end

local function isClientGuest(rt)
  if type(rt) ~= "table" then return false end
  local net = rt.net
  if type(net) ~= "table" then return false end
  local isHostFn = net.isHost
  if type(isHostFn) == "function" then
    local ok, h = pcall(isHostFn, net)
    if ok and h == true then return false end
  end
  if rawget(net, "role") == "host" then return false end
  local stateFn = net.state
  if type(stateFn) ~= "function" then return false end
  local ok, state = pcall(stateFn, net)
  if not ok or state ~= "connected" then return false end
  local status, stOk = localSyncStatus(rt)
  if stOk and type(status) == "table" then
    if status.role == "host" then return false end
    if status.connected == false then return false end
  end
  return true
end

local function hostSameTrainingRoom(rt, status)
  if type(status) ~= "table" then return false end
  if status.role == "host" then return false end
  if status.connected == false then return false end
  if status.isHidden == true then return false end
  if status.sameRoom == false then return false end
  local hostRoom = status.hostRoom
  if hostRoom == nil and type(rt.sync) == "table" then
    local ok, v = pcall(function() return rt.sync.hostRoom end)
    if ok then hostRoom = v end
  end
  if hostRoom ~= nil then
    if hostRoom ~= TV_ROOM then return false end
  elseif status.sameRoom ~= true then
    return false
  end
  local hi = status.hostInst
  if hi ~= nil then
    if type(hi) ~= "table" then return false end
    if hi.room ~= nil and hi.room ~= TV_ROOM then return false end
    if hi.token ~= nil then
      local ci = status.confirmedInst
      if type(ci) ~= "table" or ci.token ~= hi.token then return false end
    end
  end
  local ci = status.confirmedInst
  if ci ~= nil then
    if type(ci) ~= "table" then return false end
    if ci.room ~= nil and ci.room ~= TV_ROOM then return false end
  end
  return true
end

local function localDummyAlive(rt)
  local list = gameApi(rt, "ActiveEnemies")
  if type(list) == "function" then
    local ok, res = pcall(list)
    list = ok and res or nil
  end
  if type(list) ~= "table" then return false end
  local found = false
  local ok = pcall(function()
    for _, v in pairs(list) do
      if type(v) == "table" then
        local name = v.Name or v.name or v.Kind or v.kind
        if name == nil and type(v.EnemyData) == "table" then name = v.EnemyData.Name end
        if name == TV_TARGET_KIND then
          local dead = v.IsDead == true or v.Dead == true or v.IsAlive == false
          local hp = tonumber(v.Health or v.hp)
          if not dead and not (finite(hp) and hp <= 0) then
            found = true
            break
          end
        end
      end
    end
  end)
  return ok and found or false
end

local function explicitActivationSignal(wr, status)
  if type(wr) == "table" then
    if type(wr.trainingSafeActivationAvailable) == "boolean" then return wr.trainingSafeActivationAvailable end
    if type(wr.trainingTargetActivationAvailable) == "boolean" then return wr.trainingTargetActivationAvailable end
    local fn = wr.canSafelyActivateTrainingTarget
    if type(fn) == "function" then
      local ok, v = pcall(fn, wr)
      if ok and type(v) == "boolean" then return v end
    end
  end
  if type(status) == "table" then
    if type(status.trainingSafeActivationAvailable) == "boolean" then return status.trainingSafeActivationAvailable end
    if type(status.trainingTargetActivationAvailable) == "boolean" then return status.trainingTargetActivationAvailable end
  end
  return nil
end

local function safeActivationPossible(rt, wr, status)
  local explicit = explicitActivationSignal(wr, status)
  if explicit ~= nil then return explicit end
  local idsFn = gameApi(rt, "GetInactiveIdsByType")
  local preFn = gameApi(rt, "ActivatePrePlaced")
  local actFn = gameApi(rt, "Activate")
  if type(idsFn) ~= "function" or type(preFn) ~= "function" or type(actFn) ~= "function" then
    return false
  end
  local ok, ids = pcall(idsFn, { Name = TV_TARGET_KIND })
  if not ok or type(ids) ~= "table" then return false end
  if next(ids) == nil then return false end
  return true
end

local function trainingDefaultMaxHp(rt)
  local ed = gameApi(rt, "EnemyData")
  if type(ed) == "table" then
    local ok, m = pcall(function()
      local t = ed.TrainingMelee
      if type(t) == "table" then return tonumber(t.MaxHealth or t.Health) end
      return nil
    end)
    if ok and finite(m) and m > 0 then return m end
  end
  return TV_DEFAULT_MAX_HP
end

local function hostDummyFromPending(rt, sync)
  if type(sync) ~= "table" then return nil end
  local list = sync.pendingSpawns
  if type(list) ~= "table" then return nil end
  local authHp = type(sync.authHp) == "table" and sync.authHp or nil
  local authMax = type(sync.authMaxHp) == "table" and sync.authMaxHp or nil
  local meta = type(sync.metaByNet) == "table" and sync.metaByNet or nil
  local defaultMax = trainingDefaultMaxHp(rt)
  local best, bestN = nil, nil
  for i = 1, #list do
    local u = list[i]
    if type(u) == "table" then
      local kind = u.kind or u.name or u.unitType
      if kind == TV_TARGET_KIND then
        local n = tonumber(u.n)
        if finite(n) and n > 0 then
          local hp = tonumber(u.hp)
          if hp == nil and authHp ~= nil then hp = tonumber(authHp[n]) end
          local maxHp = tonumber(u.maxHp)
          if maxHp == nil and authMax ~= nil then maxHp = tonumber(authMax[n]) end
          local m = meta ~= nil and meta[n] or nil
          if maxHp == nil and type(m) == "table" and m.maxHp ~= nil then maxHp = tonumber(m.maxHp) end
          if maxHp == nil and hp ~= nil and finite(hp) and hp > defaultMax then maxHp = defaultMax end
          if maxHp == nil then maxHp = defaultMax end
          local t = normalizeTarget({ x = u.x, y = u.y, hp = hp, maxHp = maxHp })
          if t ~= nil and (bestN == nil or n > bestN) then
            best = t
            bestN = n
          end
        end
      end
    end
  end
  return best
end

local function computeTrainingTarget(tv)
  local rt = tv.rt
  if type(rt) ~= "table" or tv.closed then return nil end
  if not worldReady(rt) then return nil end
  local wr = tv.roomsInst
  if type(wr) ~= "table" or wr.closed == true then return nil end
  if not isClientGuest(rt) then return nil end
  if not inTrainingRoom(rt) then return nil end
  local status, stOk = localSyncStatus(rt)
  if not stOk or type(status) ~= "table" then return nil end
  if not hostSameTrainingRoom(rt, status) then return nil end
  local target = hostDummyFromPending(rt, rt.sync)
  if target == nil then return nil end
  if localDummyAlive(rt) then return nil end
  if safeActivationPossible(rt, wr, status) then return nil end
  return target
end

local function targetViewGet(tv)
  if type(tv) ~= "table" or tv.closed then return nil end
  local ok, res = pcall(computeTrainingTarget, tv)
  if not ok then
    pcall(tvLog, tv, "getter-error", "getter failed: " .. tostring(res))
    return nil
  end
  return normalizeTarget(res)
end

local function fetchDisplayTarget(tv)
  local wr = tv.roomsInst
  if type(wr) ~= "table" then return nil, "rooms-missing" end
  local fn = rawget(wr, "getTrainingTarget")
  if type(fn) ~= "function" then fn = wr.getTrainingTarget end
  if type(fn) ~= "function" then return nil, "getter-missing" end
  local ok, res = pcall(fn, wr)
  if not ok then return nil, "getter-error: " .. tostring(res) end
  local t = normalizeTarget(res)
  if t == nil then return nil, "no-target" end
  return t
end

local function clearTargetView(tv, reason, silent)
  local entry = tv.entry
  local had = type(entry) == "table"
  if had then
    if type(entry.hp) == "table" then removeBox(tv.rt, entry.hp) end
    if type(entry.label) == "table" then removeBox(tv.rt, entry.label) end
    tv.entry = nil
  end
  tv.visible = false
  tv.retryAt = 0
  tv.hpRetryAt = 0
  tv.readbackFixes = 0
  tv.readbackDone = false
  tv.verifyAt = 0
  tv.lastX = nil
  tv.lastY = nil
  tv.createdNow = false
  tv.reason = reason or tv.reason or "cleared"
  if had and not silent then
    tvLog(tv, "clear:" .. tostring(reason), "cleared: " .. tostring(reason))
  end
  return had
end

local function failRender(tv, now, msg)
  clearTargetView(tv, "render-failed", true)
  tv.retryAt = now + TV_RETRY_MS
  tv.hpRetryAt = 0
  tvLog(tv, "render-failed", tostring(msg) .. "; cleared; retry in " .. TV_RETRY_MS .. "ms")
  return false
end

local function verifyTargetBoxes(tv, now)
  if tv.readbackDone then return end
  if now < (tv.verifyAt or 0) then return end
  tv.verifyAt = now + TV_READBACK_RETRY_MS
  local entry = tv.entry
  if type(entry) ~= "table" then return end
  local boxes = { entry.label, entry.hp }
  for i = 1, #boxes do
    local box = boxes[i]
    if type(box) == "table" and not box.destroyed then
      local rx, ry = readLocation(tv.rt, box)
      if rx ~= nil and (math.abs(rx - box.x) > TV_READBACK_TOL or math.abs(ry - box.y) > TV_READBACK_TOL) then
        local fixes = tv.readbackFixes or 0
        if fixes >= TV_READBACK_MAX_FIX then
          tv.readbackDone = true
          tvLog(tv, "readback-off", "readback correction limit reached; verification disabled")
          return
        end
        fixes = fixes + 1
        tv.readbackFixes = fixes
        local fixed, err = placeAnchor(tv.rt, box.anchor, box.x, box.y)
        if fixes >= TV_READBACK_MAX_FIX then
          tv.readbackDone = true
          tvLog(tv, "readback-off", "readback correction limit reached; verification disabled")
          return
        end
        if not fixed then
          tvLog(tv, "readback-fix-failed", "readback correction failed: " .. tostring(err))
        end
      end
    end
  end
end

local function renderTargetView(tv, nowMs)
  local rt = tv.rt
  local now = targetNow(rt, tv, nowMs)
  tv.lastNow = now
  if type(rt) ~= "table" then
    clearTargetView(tv, "bad-rt")
    return false
  end
  if not worldReady(rt) then
    clearTargetView(tv, "not-ready")
    return false
  end
  local wr = tv.roomsInst
  if type(wr) ~= "table" or wr.closed == true then
    clearTargetView(tv, "rooms-unavailable")
    return false
  end
  if not isClientGuest(rt) then
    clearTargetView(tv, "not-guest")
    return false
  end
  if not inTrainingRoom(rt) then
    clearTargetView(tv, "room")
    return false
  end
  local status, stOk = localSyncStatus(rt)
  if not stOk or type(status) ~= "table" or not hostSameTrainingRoom(rt, status) then
    clearTargetView(tv, "host-room")
    return false
  end
  if localDummyAlive(rt) then
    clearTargetView(tv, "local-dummy")
    return false
  end
  local target, why = fetchDisplayTarget(tv)
  if target == nil then
    if type(why) == "string" and why:find("getter-error", 1, true) == 1 then
      tvLog(tv, "getter-error", "getter failed: " .. why)
    end
    clearTargetView(tv, why or "no-target")
    return false
  end
  -- The private fallback getter needs the speculative activation veto. A
  -- real WorldRooms getter (metatable O49 implementation) already checks
  -- legal local activation itself; its non-nil result must be rendered.
  if tv.attached and safeActivationPossible(rt, wr, status) then
    clearTargetView(tv, "safe-activation")
    return false
  end

  local entry = tv.entry
  if type(entry) == "table" and entry.room ~= TV_ROOM then
    clearTargetView(tv, "room-change", true)
    entry = nil
  end

  if type(entry) ~= "table" then
    if now < (tv.retryAt or 0) then
      tv.visible = false
      tv.reason = "retry-cooldown"
      return false
    end
    local label, lerr = createWorldBox(rt, target.x, target.y, TV_LABEL_TEXT,
      TV_LABEL_FONT_SIZE, pickColor("label"), TV_LABEL_OFFSET_Y)
    if label == nil then
      tv.retryAt = now + TV_RETRY_MS
      tv.hpRetryAt = 0
      tv.visible = false
      tv.reason = "create-failed"
      tvLog(tv, "create-failed", "label create failed at (" .. fmtNum(target.x) .. "," .. fmtNum(target.y)
        .. "): " .. tostring(lerr) .. "; retry in " .. TV_RETRY_MS .. "ms")
      return false
    end
    entry = { room = TV_ROOM, label = label, hp = nil }
    tv.entry = entry
    tv.retryAt = 0
    tv.hpRetryAt = 0
    tv.readbackFixes = 0
    tv.readbackDone = false
    tv.verifyAt = 0
    tv.lastX = target.x
    tv.lastY = target.y
    tv.createdNow = true
  else
    tv.createdNow = false
    local moved, merr = moveBox(rt, entry.label, target.x, target.y)
    if not moved then
      return failRender(tv, now, "label move failed: " .. tostring(merr))
    end
    if tv.lastX ~= target.x or tv.lastY ~= target.y then
      tv.lastX = target.x
      tv.lastY = target.y
      tv.readbackFixes = 0
      tv.readbackDone = false
      tv.verifyAt = 0
    end
  end

  local hpText = targetHpText(target.hp, target.maxHp)
  if hpText == nil then
    if type(entry.hp) == "table" then
      removeBox(rt, entry.hp)
      entry.hp = nil
    end
    tv.hpRetryAt = now + TV_HP_RETRY_MS
  elseif type(entry.hp) ~= "table" then
    if now >= (tv.hpRetryAt or 0) then
      local hpBox, herr = createWorldBox(rt, target.x, target.y, hpText,
        TV_HP_FONT_SIZE, pickColor("hp"), TV_HP_OFFSET_Y)
      if hpBox == nil then
        tv.hpRetryAt = now + TV_HP_RETRY_MS
        tvLog(tv, "hp-create-failed", "hp create failed at (" .. fmtNum(target.x) .. "," .. fmtNum(target.y)
          .. "): " .. tostring(herr) .. "; retry in " .. TV_HP_RETRY_MS .. "ms")
      else
        entry.hp = hpBox
        tv.hpRetryAt = 0
      end
    end
  else
    local hpBox = entry.hp
    if hpBox.text ~= hpText then
      if not setBoxText(rt, hpBox, hpText) then
        removeBox(rt, hpBox)
        entry.hp = nil
        tv.hpRetryAt = now + TV_HP_RETRY_MS
        tvLog(tv, "hp-modify-failed", "hp text modify failed; box removed; retry in " .. TV_HP_RETRY_MS .. "ms")
      end
    end
    if type(entry.hp) == "table" then
      local moved, merr = moveBox(rt, entry.hp, target.x, target.y)
      if not moved then
        return failRender(tv, now, "hp move failed: " .. tostring(merr))
      end
    end
  end

  verifyTargetBoxes(tv, now)

  tv.visible = true
  tv.reason = "ok"
  if tv.createdNow then
    local hpState = type(entry.hp) == "table" and "ok" or "pending"
    tvLog(tv, "created", "marker created at (" .. fmtNum(target.x) .. "," .. fmtNum(target.y)
      .. ") hp=" .. fmtNum(target.hp) .. "/" .. fmtNum(target.maxHp)
      .. " hpbox=" .. hpState .. " display=only")
  end
  tv.createdNow = false
  return true
end

local function newTargetView(st, rt)
  return {
    rt = rt,
    st = st,
    roomsInst = nil,
    closed = false,
    attached = false,
    entry = nil,
    logs = {},
    lastNow = 0,
    retryAt = 0,
    hpRetryAt = 0,
    verifyAt = 0,
    readbackFixes = 0,
    readbackDone = false,
    lastX = nil,
    lastY = nil,
    visible = false,
    reason = "init",
    createdNow = false,
    lastLogKey = nil,
    lastLogAt = nil,
    logSuppressed = 0,
  }
end

local function attachTrainingTarget(st)
  local entry = type(st) == "table" and type(st.byName) == "table" and st.byName.WorldRooms or nil
  local wr = type(entry) == "table" and entry.inst or nil
  local tv = type(st) == "table" and st.targetView or nil
  if type(wr) ~= "table" or type(tv) ~= "table" then return false end
  tv.roomsInst = wr
  local rawFn = rawget(wr, "getTrainingTarget")
  if rawFn ~= nil and not PRIVATE_GETTERS[rawFn] then
    tv.attached = false
    tv.privateGetter = nil
    return false
  end
  if rawFn == nil then
    -- Resolve once through the instance metatable. O49 exposes
    -- Instance:getTrainingTarget via __index; never replace that real getter.
    local ok, resolved = pcall(function() return wr.getTrainingTarget end)
    if not ok then
      tv.attached = false
      tv.privateGetter = nil
      return false
    end
    if resolved ~= nil then
      tv.attached = false
      tv.privateGetter = nil
      return false
    end
  elseif tv.privateGetter == rawFn then
    tv.attached = true
    return true
  end
  local function getTarget()
    return targetViewGet(tv)
  end
  PRIVATE_GETTERS[getTarget] = true
  local ok = pcall(rawset, wr, "getTrainingTarget", getTarget)
  if not ok then
    PRIVATE_GETTERS[getTarget] = nil
    tv.attached = false
    tv.privateGetter = nil
    return false
  end
  tv.privateGetter = getTarget
  tv.attached = true
  return true
end

-- Idempotent per runtime: a second install on the same live rt returns the
-- existing state and never installs duplicates.
function Features.install(rt, opts)
  if type(rt) ~= "table" then return nil, "BAD_RT" end
  local prev = rt.features
  if type(prev) == "table" and not prev.closed then
    return prev
  end
  local st = {
    installed = true,
    closed = false,
    rt = rt,
    entries = {},
    byName = {},
    errors = {},
    updateErrLogged = {},
    closeErrLogged = {},
  }
  st.targetView = newTargetView(st, rt)
  rt.features = st
  rt.worldBus = nil
  for i = 1, #SPECS do
    local spec = SPECS[i]
    local inst, err = installOne(rt, spec)
    local entry = { name = spec.name, file = spec.file, rtField = spec.rtField, inst = inst }
    st.entries[i] = entry
    st.byName[spec.name] = entry
    if inst ~= nil then
      if spec.rtField ~= nil then rt[spec.rtField] = inst end
      rtLog(rt, "features: " .. spec.name .. " installed")
    else
      st.errors[spec.name] = err
      rtLog(rt, "features: " .. spec.name .. " skipped: " .. tostring(err))
    end
  end
  pcall(attachTrainingTarget, st)
  return st
end

-- Instances are updated in install order with Lua colon calls; each call is
-- isolated so one failing module never starves the others. Focus always runs;
-- the rest run only when worldReady(rt). Returns the number updated.
function Features.update(rt, now)
  if type(rt) ~= "table" then return 0 end
  local st = rt.features
  if type(st) ~= "table" or st.closed then return 0 end
  local ready = worldReady(rt)
  local n = 0
  for i = 1, #st.entries do
    local e = st.entries[i]
    local inst = e.inst
    if inst ~= nil and (e.name == "Focus" or ready) then
      local ok, err = pcall(function() inst:update(now) end)
      if ok then
        n = n + 1
      elseif not st.updateErrLogged[e.name] then
        st.updateErrLogged[e.name] = true
        st.errors[e.name] = tostring(err)
        rtLog(rt, "features: " .. e.name .. " update error: " .. tostring(err))
      end
    end
  end
  local tv = st.targetView
  if type(tv) == "table" and not tv.closed then
    local ok, err = pcall(renderTargetView, tv, now)
    if not ok then
      pcall(clearTargetView, tv, "update-error", true)
      tv.retryAt = targetNow(rt, tv, now) + TV_RETRY_MS
      pcall(tvLog, tv, "update-error", "target view update error: " .. tostring(err))
    end
  end
  return n
end

-- Reverse install order close; idempotent; clears rt.worldBus afterwards.
function Features.close(rt)
  if type(rt) ~= "table" then return false end
  local st = rt.features
  if type(st) ~= "table" or st.closed then return false end
  st.closed = true
  local tv = st.targetView
  if type(tv) == "table" then
    pcall(clearTargetView, tv, "closed", true)
    tv.closed = true
    tv.visible = false
    tv.reason = "closed"
    st.targetView = nil
  end
  for i = #st.entries, 1, -1 do
    local e = st.entries[i]
    local inst = e.inst
    if inst ~= nil and type(inst.close) == "function" then
      local ok, err = pcall(function() inst:close() end)
      if not ok and not st.closeErrLogged[e.name] then
        st.closeErrLogged[e.name] = true
        rtLog(rt, "features: " .. e.name .. " close error: " .. tostring(err))
      end
    end
    e.inst = nil
  end
  rt.worldBus = nil
  rt.features = nil
  return true
end

function Features.status(rt)
  local st = type(rt) == "table" and rt.features or nil
  if type(st) ~= "table" then return nil end
  local out = { installed = true, closed = st.closed == true, modules = {} }
  for i = 1, #st.entries do
    local e = st.entries[i]
    out.modules[i] = {
      name = e.name,
      ready = e.inst ~= nil and not st.closed,
      error = st.errors[e.name],
    }
  end
  return out
end

return Features
