-- Features.lua - HadesConnect 1.0.6 optional feature lifecycle (pure Lua 5.2).
-- Owns the per-runtime lifecycle of four modules plus the private O79 hero_fx
-- bridge (existing game notification callbacks + Net "hero_fx" events; no
-- globals). Focus ticks in every phase; the three world modules tick only while
-- rt.phase == "ready" and rt.inMap:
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

-- ===========================================================================
-- O79 hero_fx: local hero action capture + same-room ghost action/FX sync.
-- Uses the existing Net "event" channel with a dedicated "hero_fx" kind.
-- Wire payload fields are whitelisted scalars only: v/a/w/f/inst, plus p on
-- host-authored broadcasts. Remote input never supplies an asset/function/
-- animation name; local FX names live only in HFX_FX/HFX_FX_NAMES below.
-- Remote actions only call GhostView:playAction and CreateAnimation; they
-- never fire weapons, cast, damage, or otherwise re-enter combat logic.
-- ===========================================================================
local HFX_KIND = "hero_fx"
local HFX_VERSION = 1
local HFX_RATE_WINDOW_MS = 1000
local HFX_RATE_MAX = 30
local HFX_RATE_GAP_MS = 20
local HFX_SEEN_MAX = 512
local HFX_MAX_LOGS = 16
local HFX_MAX_ACTIVE = 64
-- Equipment is low-frequency state, not an attack: send once on a weapon
-- change, then repeat gently so a model created after the first packet and a
-- reconnect with no attack still converge on the right weapon.
local HFX_EQUIP_INTERVAL_MS = 1000
local HFX_EQUIP_FORCE_GAP_MS = 250
-- A room transition can briefly hide the peer's confirmed roster entry before
-- the new room instance settles; keep weapon cache during that entry window.
local HFX_PEER_GRACE_MS = 1000

local HFX_ACTIONS = {
  recall=true,
  attack = true, special = true, cast = true, dash = true, hit = true,
  equip = true,
}
local HFX_WEAPONS = {
  sword = true, spear = true, shield = true, bow = true, fist = true, gun = true,
}
local HFX_CAPTURE_GAP_MS = {
  recall=45,
  attack = 45, special = 180, cast = 150, dash = 180, hit = 45, equip = 0,
}
-- Locally fixed visual mapping (never read from network payloads).
local HFX_FX = {
  attack = { name = "HitSparkA", scale = 1.0 },
  special = { name = "HitSparkA", scale = 1.35 },
  cast = { name = "HitSparkA", scale = 1.15 },
  dash = { name = "PowerUpPerfectDash", scale = 1.0 },
  hit = { name = "PlayerHitSpark", scale = 1.0 },
}
local HFX_FX_NAMES = {
  HitSparkA = true, PowerUpPerfectDash = true, PlayerHitSpark = true,
}
-- Weapon-fire names that are follow-up/aftermath effects rather than a fresh
-- attack/special/dash/cast action.
local HFX_SKIP_FIRED = {
  SwordWeaponWave = true, SwordParryRecall = true,
  SpearWeaponThrowReturn = true, SpearThrowImmolation = true,
  ShieldWeaponRush = true, SpearRushWeapon = true, SpearRushBonus = true,
  RushWeapon = true, RamWeapon = true,
  GunBombWeapon = true, GunBombImmolation = true,
  FistWeaponLandAreaAttack = true, FistDetonationWeapon = true,
  FistKillBonus = true, FistWeaponSpecialVacuum = true,
  ShieldWeaponBarrier = true, ShieldWeaponAllies = true,
  ShieldWeaponBeam = true, ShieldWeaponRangedSelfDestruct = true,
}
local HFX_SPECIAL_FIRED = {
  SwordParry = true, SpearWeaponThrow = true,
  ShieldThrow = true, ChaosShieldThrow = true,
  BowSplitShot = true, FistWeaponSpecial = true, GunGrenadeToss = true,
  SpearWeaponSpin = true, SpearWeaponSpin2 = true, SpearWeaponSpin3 = true,
  SpearWeaponSpinExplosiveChargeWeapon = true,
}
local HFX_EQUIPPED = {
  { "SwordWeapon", "sword" }, { "SpearWeapon", "spear" },
  { "ShieldWeapon", "shield" }, { "BowWeapon", "bow" },
  { "FistWeapon", "fist" }, { "GunWeapon", "gun" },
}
-- Exact names returned by GetEquippedWeapon/WeaponSets.HeroMeleeWeapons.
local HFX_WEAPON_EXACT = {
  SwordWeapon = "sword", SpearWeapon = "spear", ShieldWeapon = "shield",
  BowWeapon = "bow", FistWeapon = "fist", GunWeapon = "gun",
}

local function hfxWeaponValid(w)
  return type(w) == "string" and HFX_WEAPONS[w] == true
end

local function hfxStat(h, key, n)
  if type(h) == "table" and type(h.stats) == "table" then
    h.stats[key] = (h.stats[key] or 0) + (n or 1)
  end
end

local function hfxLogOnce(h, key, msg)
  if type(h) ~= "table" then return end
  key = tostring(key or "log")
  if h.logs[key] then return end
  if (h.logCount or 0) >= HFX_MAX_LOGS then return end
  h.logs[key] = true
  h.logCount = (h.logCount or 0) + 1
  local rt = h.rt
  if type(rt) == "table" then
    rtLog(rt, "hero_fx: " .. tostring(msg))
  end
end

local function hfxValidPid(v)
  return type(v) == "number" and finite(v) and v >= 1 and v == math.floor(v)
end

local function hfxValidSeq(v)
  return type(v) == "number" and finite(v) and v >= 1 and v == math.floor(v)
end

local function hfxValidInstToken(token)
  if type(token) ~= "string" or #token == 0 or #token > 40 then return false end
  local sid, seq = token:match("^(%d+):(%d+)$")
  if sid == nil or seq == nil then return false end
  local ns, nq = tonumber(sid), tonumber(seq)
  if not finite(ns) or not finite(nq) then return false end
  if ns < 0 or nq < 1 then return false end
  return ns == math.floor(ns) and nq == math.floor(nq)
end

local function hfxLocalHero()
  local run = rawGlobal("CurrentRun")
  if type(run) ~= "table" then return nil end
  local ok, hero = pcall(function() return run.Hero end)
  if not ok or type(hero) ~= "table" then return nil end
  return hero
end

local function hfxHeroId(hero)
  if type(hero) ~= "table" then return nil end
  local ok, id = pcall(function() return hero.ObjectId end)
  if ok and validAnchor(id) then return id end
  return nil
end

local function hfxUnitIsHero(unit, hero, heroId)
  if type(unit) ~= "table" then return false end
  if hero ~= nil and unit == hero then return true end
  if not validAnchor(heroId) then return false end
  local ok, oid = pcall(function() return unit.ObjectId end)
  return ok and validAnchor(oid) and oid == heroId
end

local function hfxWeaponFromName(name)
  if type(name) ~= "string" or name == "" then return nil end
  local exact = HFX_WEAPON_EXACT[name]
  if exact ~= nil then return exact end
  if name:match("^Sword") then return "sword" end
  if name:match("^Spear") then return "spear" end
  if name:match("^ChaosShield") or name:match("^Shield") then return "shield" end
  if name:match("^ChargeBow") or name:match("^MaxChargeBow") or name:match("^Bow") then
    return "bow"
  end
  if name:match("^Fist") then return "fist" end
  if name:match("^SniperGun") or name:match("^Gun") then return "gun" end
  return nil
end

local function hfxCurrentWeapon(rt)
  local fn = gameApi(rt, "GetEquippedWeapon")
  if type(fn) == "function" then
    local ok, name = pcall(fn)
    if ok and type(name) == "string" then
      local w = hfxWeaponFromName(name)
      if w ~= nil then return w end
    end
  end
  local hero = hfxLocalHero()
  if hero == nil then return nil end
  local okW, weapons = pcall(function() return hero.Weapons end)
  if not okW or type(weapons) ~= "table" then return nil end
  for i = 1, #HFX_EQUIPPED do
    local entry = HFX_EQUIPPED[i]
    local okHas, has = pcall(function() return weapons[entry[1]] end)
    if okHas and has then return entry[2] end
  end
  return nil
end

local function hfxHeroFacing(rt, hero, heroId)
  if validAnchor(heroId) then
    local fn = gameApi(rt, "GetAngle")
    if type(fn) == "function" then
      local ok, v = pcall(fn, { Id = heroId })
      if ok then
        v = tonumber(v)
        if finite(v) then return v end
      end
    end
  end
  if type(hero) == "table" then
    local ok, v = pcall(function() return hero.Angle end)
    if ok then
      v = tonumber(v)
      if finite(v) then return v end
    end
  end
  return 0
end

local function hfxNow(rt, nowMs, h)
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
  if type(h) == "table" then
    local last = tonumber(h.lastNow)
    if finite(last) then return last end
  end
  return 0
end

local function hfxRateAllow(h, key, now)
  local rec = h.rate[key]
  if type(rec) ~= "table" or now < rec.at or now - rec.at >= HFX_RATE_WINDOW_MS then
    h.rate[key] = { at = now, n = 1, last = now }
    return true
  end
  if rec.n >= HFX_RATE_MAX then return false end
  if now - rec.last < HFX_RATE_GAP_MS then return false end
  rec.n = rec.n + 1
  rec.last = now
  return true
end

local function hfxMarkSeen(h, key)
  if h.seen[key] then return true end
  h.seen[key] = true
  local order = h.seenOrder
  local n = #order + 1
  order[n] = key
  if n > HFX_SEEN_MAX then
    local drop = order[1]
    for i = 1, n - 1 do order[i] = order[i + 1] end
    order[n] = nil
    h.seen[drop] = nil
  end
  return false
end

local function hfxResetTransient(h)
  h.seen = {}
  h.seenOrder = {}
  h.rate = {}
  h.captureLast = {}
  h.equipLastAttemptAt = nil
  h.equipLastSentWeapon = nil
  h.equipPeerKey = nil
  h.equipRecvWeapon = {}
  h.fxSentLogKey = nil
  h.fxRecvLogKey = nil
end

local function hfxReadPayload(payload, withPid)
  if type(payload) ~= "table" then return nil end
  if rawget(payload, "v") ~= HFX_VERSION then return nil end
  local action = rawget(payload, "a")
  if type(action) ~= "string" or not HFX_ACTIONS[action] then return nil end
  local weapon = rawget(payload, "w")
  if type(weapon) ~= "string" or not HFX_WEAPONS[weapon] then return nil end
  local facing = rawget(payload, "f")
  if facing == nil and action == "equip" then facing = 0 end
  if type(facing) ~= "number" or not finite(facing) then return nil end
  local inst = rawget(payload, "inst")
  if type(inst) ~= "string" then return nil end
  local out = { a = action, w = weapon, f = facing, inst = inst }
if action=="equip" and finite(payload.aspect) and payload.aspect>=1 and payload.aspect<=4 and payload.aspect==math.floor(payload.aspect) then
  out.aspect=payload.aspect
end
  if type(payload.x)=="number" and type(payload.y)=="number" and finite(payload.x) and finite(payload.y) and math.abs(payload.x)<100000 and math.abs(payload.y)<100000 then out.x,out.y=payload.x,payload.y end
  if withPid then
    local p = rawget(payload, "p")
    if not hfxValidPid(p) then return nil end
    out.p = p
  end
  return out
end

local function hfxStopRecord(rt, rec)
  if type(rec) ~= "table" or rec.stopped then return end
  rec.stopped = true
  if not HFX_FX_NAMES[rec.name] or not validAnchor(rec.anchor) then return end
  local stop = gameApi(rt, "StopAnimation")
  if type(stop) == "function" then
    pcall(stop, { Name = rec.name, DestinationId = rec.anchor })
  end
end

local function hfxRemoveActive(h, key)
  local rec = h.activeFx[key]
  if rec == nil then return nil end
  h.activeFx[key] = nil
  h.fxCount = math.max(0, (h.fxCount or 0) - 1)
  return rec
end

local function hfxStopKey(h, rt, key)
  local rec = hfxRemoveActive(h, key)
  if rec ~= nil then hfxStopRecord(rt, rec) end
end

local Visual = {}

function Visual.call(h, name, args)
if name == "CreateAnimation" or name == "SetAnimation" then
  args.CoopNetEcho = true
end
  local ok, res = pcall(gameApi(h.rt, name), args)
  if ok then return res end
  return nil
end

function Visual.drop(h, i)
  local rec = h.fly[i]
  if not rec then return end
  if rec.warning then Visual.call(h,"Destroy",{Id=rec.warning}) end
  Visual.call(h, "Destroy", { Id = rec.id })
  table.remove(h.fly, i)
end

function Visual.clear(h, pid)
  for i = #h.fly, 1, -1 do
    local rec = h.fly[i]
    if pid == nil or rec.pid == pid then
      Visual.drop(h, i)
    end
  end
end

function Visual.launch(h, pid, owner, kind, facing, x, y, now)
  if not h or not h.fly then return end
  local at = Visual.call(h, "GetLocation", { Id = owner })
  if type(at) ~= "table" or not finite(at.X) or not finite(at.Y) then return end

  if kind == "return" then
    local idx = nil
    for i = #h.fly, 1, -1 do
      local rec = h.fly[i]
      if rec.pid == pid and rec.kind == "spear" then
        idx = i
        break
      end
    end
    if not idx then return end
    local rec = h.fly[idx]
    local cx, cy
    if rec.kind == "spear" then
      if rec.start and rec.ms and finite(rec.start) and finite(rec.ms) and rec.ms > 0
        and finite(rec.x) and finite(rec.y) and finite(rec.tx) and finite(rec.ty) then
        local t = (now - rec.start) / rec.ms
        if t < 0 then t = 0 elseif t > 1 then t = 1 end
        cx = rec.x + (rec.tx - rec.x) * t
        cy = rec.y + (rec.ty - rec.y) * t
      else
        cx, cy = rec.tx, rec.ty
      end
    else
      cx, cy = rec.tx, rec.ty
    end
    rec.x, rec.y = cx, cy
    rec.start = now
    rec.ms = 200
    rec.parked=nil; rec.tx,rec.ty=at.X,at.Y
    rec.kind = "return"
    Visual.call(h, "SetAnimation", { DestinationId = rec.id, Name = "SpearThrowProjectile" })
return rec
  end

  local dx,dy; if finite(x) and finite(y) and not (x==0 and y==0) then dx,dy=x-at.X,y-at.Y end; if not dx or dx*dx+dy*dy<4 then local a=math.rad(facing); local length=kind=="spear" and 880 or 900; dx,dy=math.cos(a)*length,-math.sin(a)*length end
  local dist = math.sqrt(dx * dx + dy * dy)
  if dist <= 0 then return end
  local maxDist = kind == "spear" and 880 or (kind == "bomb" and 1200 or 1500)
  if dist > maxDist then
    local s = maxDist / dist
    dx, dy = dx * s, dy * s
  end

  local id = Visual.call(h, "SpawnObstacle", {
    Name = "BlankObstacle", Group = "Standing",
    LocationX = at.X, LocationY = at.Y, TriggerOnSpawn = false
  })
  if not validAnchor(id) then return end

  if #h.fly >= 12 then
    Visual.drop(h, 1)
  end

  local ms = kind == "spear" and 290 or (kind == "bomb" and 550 or 140)
  local rec = {
    id = id, pid = pid, owner = owner, kind = kind,
    x = at.X, y = at.Y, tx = at.X + dx, ty = at.Y + dy,
    start = now, ms = ms
  }
  if kind=="bomb" then local warning=Visual.call(h,"SpawnObstacle",{Name="BlankObstacle",Group="Standing",LocationX=rec.tx,LocationY=rec.ty,TriggerOnSpawn=false}); if validAnchor(warning) then rec.warning=warning;Visual.call(h,"SetAnimation",{Name="GunGrenadeWarningDecal",DestinationId=warning}) end end
  h.fly[#h.fly + 1] = rec

  if kind == "spear" then
    for i = #h.fly - 1, 1, -1 do
      local r = h.fly[i]
      if r.pid == pid and r.kind == "spear" then
        Visual.drop(h, i)
      end
    end
  end

  Visual.call(h, "SetAngle", { Id = id, Angle = math.deg(math.atan2(-dy, dx)) })
  local names = {
    gun = "GunWeaponProjectile",
    bomb = "GunGrenade",
bow="BowWeaponArrow",split="BowWeaponArrowSplitShot",shield="ProjectileShield",
    spear = "SpearThrowProjectile"
  }
  Visual.call(h, "SetAnimation", { DestinationId = id, Name = names[kind] })
return rec
end

function Visual.tick(h, now)
	for i = #h.fly, 1, -1 do
		local r = h.fly[i]
		local age = now - r.start
		if now < r.start or age > 6000 or (r.expire and now >= r.expire) then
			Visual.drop(h, i)
		elseif not r.expire and not r.parked then
			if r.kind == "return" then
				local loc = Visual.call(h, "GetLocation", { Id = r.owner })
				if loc and loc.X ~= nil then r.tx = loc.X end
				if loc and loc.Y ~= nil then r.ty = loc.Y end
			end
			local t = math.min(1, age / r.ms)
      local x = r.x + (r.tx - r.x) * t
            local y = r.y + (r.ty - r.y) * t
            if r.kind == "bomb" then
              y = y - 4 * 155 * t * (1 - t)
            end
      
            Visual.call(h, "Teleport", {Id = r.id, OffsetX = x, OffsetY = y})
			if t == 1 then
				if r.kind == "spear" then
					r.parked = true
					Visual.call(h, "SetAnimation", { DestinationId = r.id, Name = "SpearReturnPoint" })
				elseif r.kind == "bomb" then
					if r.warning then Visual.call(h,"Destroy",{Id=r.warning}); r.warning=nil end
                r.expire = now + 450
					Visual.call(h, "CreateAnimation", { DestinationId = r.id, Name = "ZagGrenadeExplosionBase" })
				else
					Visual.drop(h, i)
				end
			end
		end
	end
end

local function hfxStopAll(h, rt)
  if type(h) ~= "table" or type(h.activeFx) ~= "table" then return end
  Visual.clear(h)
  for key, rec in pairs(h.activeFx) do
    hfxStopRecord(rt, rec)
    h.activeFx[key] = nil
  end
  h.fxCount = 0
end

local function hfxModelAnchor(gv, pid)
  if type(gv) ~= "table" or type(gv.modelId) ~= "function" then return nil end
  local ok, mid = pcall(gv.modelId, gv, pid)
  if ok and validAnchor(mid) then return mid end
  return nil
end

local function hfxApplyWeapon(h, rt, pid, weapon)
  local gv = rt.ghostView
  if type(gv) ~= "table" or type(gv.setWeapon) ~= "function" then
    hfxLogOnce(h, "no-setweapon", "ghostView setWeapon unavailable")
    return false
  end
  local ok, res = pcall(gv.setWeapon, gv, pid, weapon)
  local anchor = hfxModelAnchor(gv, pid)
  if anchor ~= nil then
    if type(h.weaponApplied) ~= "table" then h.weaponApplied = {} end
    h.weaponApplied[pid] = { anchor = anchor, weapon = weapon, roomKey = h.roomKey }
  end
  if not ok then
    hfxLogOnce(h, "setweapon-error", "setWeapon error: " .. tostring(res))
    return false
  end
  hfxStat(h, "weaponSynced")
  return true
end

local function hfxLogEquipRecv(h, rt, pid, weapon, room)
  if type(h.equipRecvWeapon) ~= "table" then h.equipRecvWeapon = {} end
  if h.equipRecvWeapon[pid] == weapon then return end
  h.equipRecvWeapon[pid] = weapon
  rtLog(rt, "hero_fx: equip recv pid=" .. tostring(pid)
    .. " weapon=" .. tostring(weapon) .. " room=" .. tostring(room or ""))
end

local function hfxApplyRemote(h,pid,action,weapon,facing,s,x,y,aspect)
  if h.closed then return false end
  local rt = h.rt
  if type(rt) ~= "table" then return false end
  if not hfxValidPid(pid) or not HFX_ACTIONS[action] or not HFX_WEAPONS[weapon] then
    return false
  end
  if type(facing) ~= "number" or not finite(facing) then return false end
  local training = inTrainingRoom(rt)
if training and action=="equip" and rt.ghostView and rt.ghostView.setAspect then
  rt.ghostView:setAspect(pid,weapon,aspect or 1)
end
  if action == "equip" and not training then
    hfxStat(h, "equipOutsideTraining")
    return false
  end
  if type(h.remoteWeapons) ~= "table" then h.remoteWeapons = {} end
  if training and action=="equip" and h.remoteWeapons[pid]~=weapon then Visual.clear(h,pid) end
  local usedWeapon = weapon
  if action == "equip" or training then
    h.remoteWeapons[pid] = weapon
  elseif hfxWeaponValid(h.remoteWeapons[pid]) then
    usedWeapon = h.remoteWeapons[pid]
  else
    h.remoteWeapons[pid] = weapon
  end
  local room = type(s) == "table" and s.room or h.roomKey or ""
  if action=="recall" then if training and weapon=="spear" and rt.ghostView and rt.ghostView.modelId then local owner=rt.ghostView:modelId(pid); if validAnchor(owner) then Visual.launch(h,pid,owner,"return",facing,nil,nil,hfxNow(rt,nil,h)) end end return true end
  local weaponOk = hfxApplyWeapon(h, rt, pid, usedWeapon)
  if action == "equip" then
    if not weaponOk then return false end
    hfxStat(h, "equipApplied")
    hfxLogEquipRecv(h, rt, pid, usedWeapon, room)
    return true
  end
  local gv = rt.ghostView
  if type(gv) ~= "table" or type(gv.playAction) ~= "function" then
    hfxLogOnce(h, "no-play", "ghostView playAction unavailable")
    return false
  end
  local ok, anchor = pcall(gv.playAction, gv, pid, action, usedWeapon, facing)
  if not ok then
    hfxLogOnce(h, "play-error", "playAction error: " .. tostring(anchor))
    return false
  end
  if not validAnchor(anchor) then return false end
  hfxStat(h, "played")
  if h.fxRecvLogKey ~= tostring(room) then
    h.fxRecvLogKey = tostring(room)
    rtLog(rt, "hero_fx: fx recv pid=" .. tostring(pid)
      .. " action=" .. tostring(action) .. " weapon=" .. tostring(usedWeapon)
      .. " room=" .. tostring(room or ""))
  end
  if training then if usedWeapon=="gun" and action=="attack" then Visual.launch(h,pid,anchor,"gun",facing,x,y,hfxNow(rt,nil,h)); return true end if usedWeapon=="gun" and action=="special" then Visual.launch(h,pid,anchor,"bomb",facing,x,y,hfxNow(rt,nil,h)); return true end if usedWeapon=="spear" and action=="special" then Visual.launch(h,pid,anchor,"spear",facing,x,y,hfxNow(rt,nil,h)); return true end end
  local spec = HFX_FX[action]
  if spec == nil or not HFX_FX_NAMES[spec.name] then return true end
  local create = gameApi(rt, "CreateAnimation")
  if type(create) ~= "function" then
    hfxLogOnce(h, "no-create", "CreateAnimation unavailable")
    return true
  end
  local args = { Name = spec.name, DestinationId = anchor }
  if finite(spec.scale) then args.Scale = spec.scale end
  local okC, res = pcall(create, args)
  if not okC or res == false then
    hfxLogOnce(h, "create-error", "CreateAnimation failed: " .. tostring(res))
    return true
  end
  local key = tostring(anchor) .. ":" .. spec.name
  local rec = h.activeFx[key]
  if rec ~= nil then
    rec.pid = pid
    rec.anchor = anchor
    rec.name = spec.name
    rec.stopped = false
  else
    if (h.fxCount or 0) >= HFX_MAX_ACTIVE then
      local oldKey = next(h.activeFx)
      if oldKey ~= nil then hfxStopKey(h, rt, oldKey) end
    end
    h.activeFx[key] = {
      pid = pid, anchor = anchor, name = spec.name, stopped = false,
    }
    h.fxCount = (h.fxCount or 0) + 1
  end
  hfxStat(h, "fx")
  return true
end

local function hfxSession(rt)
  if rt and rt.combat and rt.combat:owns(CurrentRun and CurrentRun.CurrentRoom and CurrentRun.CurrentRoom.Name) then return nil end
  if type(rt) ~= "table" or not worldReady(rt) then return nil end
  local net = rt.net
  if type(net) ~= "table" then return nil end
  local okC, connected = pcall(net.isConnected, net)
  if not okC or connected ~= true then return nil end
  local sync = rt.sync
  if type(sync) ~= "table" then return nil end
  local st, stOk = localSyncStatus(rt)
  if not stOk or type(st) ~= "table" then return nil end
  if st.sameRoom ~= true or st.connected == false or st.isHidden == true then
    return nil
  end
  local mapName = st.mapName
  if type(mapName) == "string" and mapName:sub(1, 9) == "DeathArea" then
    return nil
  end
  local role = st.role
  if role ~= "host" and role ~= "client" then return nil end
  local okH, isHost = pcall(net.isHost, net)
  if okH and type(isHost) == "boolean" then
    if role == "host" and not isHost then return nil end
    if role == "client" and isHost then return nil end
  end
  local inst = st.roomInstance
  if type(inst) ~= "table" and type(sync.roomInstance) == "function" then
    local okI, res = pcall(sync.roomInstance, sync)
    if okI then inst = res end
  end
  if type(inst) ~= "table" or not hfxValidInstToken(inst.token) then return nil end
  if inst.room ~= nil and mapName ~= nil and inst.room ~= mapName then return nil end
  if role == "client" and inst.confirmed ~= true then return nil end
  local selfId = tonumber(st.playerId)
  if not hfxValidPid(selfId) then
    local okP, p = pcall(net.peerId, net)
    if okP then selfId = tonumber(p) end
  end
  if not hfxValidPid(selfId) then return nil end
  local okPl, players = pcall(net.players, net)
  if not okPl or type(players) ~= "table" then players = {} end
  local room = inst.room or mapName or ""
  return {
    net = net, token = inst.token, role = role, selfId = selfId,
    players = players, room = room,
    roomKey = tostring(inst.token) .. "|" .. tostring(room),
  }
end

local function hfxRosterPlayer(s, pid, requireHost)
  local pl = s.players[pid]
  if type(pl) ~= "table" then return nil end
  if pl.connected == false or pl.confirmed ~= true or pl.self == true then
    return nil
  end
  if requireHost and pl.host ~= true then return nil end
  return pl
end

-- Stable identity of the other peer we are currently allowed to sync with.
local function hfxPeerKey(s)
  if type(s) ~= "table" or type(s.players) ~= "table" then return "" end
  local peer = nil
  for pid, pl in pairs(s.players) do
    local id = tonumber(pid)
    if hfxValidPid(id) and id ~= s.selfId and type(pl) == "table"
      and pl.connected ~= false and pl.confirmed == true and pl.self ~= true then
      if peer == nil or id < peer then peer = id end
    end
  end
  if peer == nil then return "" end
  return tostring(peer)
end

local function hfxClearWeaponCache(h)
  local had = h.ownWeapon ~= nil or h.combatSnapshotKey ~= nil
  if type(h.remoteWeapons) == "table" and next(h.remoteWeapons) ~= nil then
    had = true
  end
  if type(h.weaponApplied) == "table" and next(h.weaponApplied) ~= nil then
    had = true
  end
  h.ownWeapon = nil
  h.remoteWeapons = {}
  h.weaponApplied = {}
  h.combatSnapshotKey = nil
  return had
end

local function hfxDisconnectReset(h)
  local hadId = h.cachePeerKey ~= nil or h.cacheSelfId ~= nil
  local hadCache = hfxClearWeaponCache(h)
  h.cachePeerKey = nil
  h.cacheSelfId = nil
  h.roomEnteredAt = nil
  h.wasTraining = false
  if hadId or hadCache then
    hfxResetTransient(h)
    hfxStat(h, "cacheClears")
  end
end

local function hfxTrackWeaponIdentity(h, s, now)
  if h.cacheSelfId ~= nil and h.cacheSelfId ~= s.selfId then
    hfxClearWeaponCache(h)
    hfxStat(h, "cacheClears")
    h.equipRecvWeapon = {}
    h.equipLastAttemptAt = nil
    h.equipLastSentWeapon = nil
    h.equipPeerKey = nil
  end
  h.cacheSelfId = s.selfId
  local peerKey = hfxPeerKey(s)
  local oldPeer = h.cachePeerKey
  if oldPeer ~= nil and oldPeer ~= "" then
    if peerKey == "" then
      local entered = tonumber(h.roomEnteredAt)
      local n = tonumber(now)
      local keep = finite(entered) and finite(n) and n >= entered
        and n - entered < HFX_PEER_GRACE_MS
      if keep then return end
    end
    if oldPeer ~= peerKey then
      hfxClearWeaponCache(h)
      hfxStat(h, "cacheClears")
      h.equipRecvWeapon = {}
    end
  end
  h.cachePeerKey = peerKey
end

local function hfxCombatSnapshotOnce(h, rt, s)
  if type(s) ~= "table" then return end
  if hfxWeaponValid(h.ownWeapon) then return end
  if h.combatSnapshotKey == s.roomKey then return end
  h.combatSnapshotKey = s.roomKey
  local weapon = hfxCurrentWeapon(rt)
  if hfxWeaponValid(weapon) then
    h.ownWeapon = weapon
    hfxStat(h, "combatSnapshot")
    rtLog(rt, "hero_fx: combat snapshot weapon=" .. tostring(weapon)
      .. " room=" .. tostring(s.room or ""))
  end
end

local function hfxResolveOwnWeapon(h, rt, fallback)
  local training = inTrainingRoom(rt)
  if training then
    local detected = hfxCurrentWeapon(rt)
    if hfxWeaponValid(detected) then
      h.ownWeapon = detected
      return detected
    end
  end
  if hfxWeaponValid(h.ownWeapon) then return h.ownWeapon end
  if hfxWeaponValid(fallback) then
    h.ownWeapon = fallback
    return fallback
  end
  if not training then
    local s = hfxSession(rt)
    if s ~= nil then
      hfxCombatSnapshotOnce(h, rt, s)
      if hfxWeaponValid(h.ownWeapon) then return h.ownWeapon end
    end
  end
  return nil
end

local function hfxReapplyCachedWeapons(h, rt, s)
  local gv = rt.ghostView
  if type(gv) ~= "table" or type(gv.setWeapon) ~= "function"
    or type(gv.modelId) ~= "function" then return end
  if type(h.remoteWeapons) ~= "table" then return end
  for pid, weapon in pairs(h.remoteWeapons) do
    if hfxValidPid(pid) and hfxWeaponValid(weapon)
      and hfxRosterPlayer(s, pid, false) ~= nil then
      local anchor = hfxModelAnchor(gv, pid)
      if anchor ~= nil then
        local applied = type(h.weaponApplied) == "table" and h.weaponApplied[pid] or nil
        local same = type(applied) == "table" and applied.anchor == anchor
          and applied.weapon == weapon and applied.roomKey == h.roomKey
        if not same then hfxApplyWeapon(h, rt, pid, weapon) end
      end
    end
  end
end

local function hfxNetConnected(rt)
  local net = type(rt) == "table" and rt.net or nil
  if type(net) ~= "table" or type(net.isConnected) ~= "function" then return false end
  local ok, connected = pcall(net.isConnected, net)
  return ok and connected == true
end

local function hfxCaptureLocal(h,action,weapon,facing,x,y)
  if h.closed then return false end
  local rt = h.rt
  if type(rt) ~= "table" then return false end
  if not HFX_ACTIONS[action] or not HFX_WEAPONS[weapon] then return false end
  if type(facing) ~= "number" or not finite(facing) then facing = 0 end
  local s = hfxSession(rt)
  if s == nil then return false end
  local now = hfxNow(rt, nil, h)
  local ckey = action .. ":" .. weapon
  local last = h.captureLast[ckey]
  local gap = HFX_CAPTURE_GAP_MS[action] or 45
  if finite(last) and now >= last and now - last < gap then
    hfxStat(h, "captureDedup")
    return false
  end
  h.captureLast[ckey] = now
  if not hfxRateAllow(h, "local", now) then
    hfxStat(h, "rateLimited")
    return false
  end
  local payload = {
    v = HFX_VERSION, a = action, w = weapon, f = facing, inst = s.token,
  }
if action=="equip" and inTrainingRoom(rt) then
  local f=gameApi(rt,"GetEquippedWeaponTraitIndex")
  local bases={sword="SwordWeapon",spear="SpearWeapon",shield="ShieldWeapon",gun="GunWeapon",fist="FistWeapon",bow="BowWeapon"}
  if f and bases[weapon] then
    local ok,index=pcall(f,bases[weapon])
    if ok and finite(index) and index>=1 and index<=4 and index==math.floor(index) then
      payload.aspect=index
    end
  end
end
  if inTrainingRoom(rt) and type(x)=="number" and type(y)=="number" and finite(x) and finite(y) then payload.x,payload.y=x,y end
  if s.role == "host" then payload.p = s.selfId end
  local ok, res, err = pcall(s.net.sendEvent, s.net, HFX_KIND, payload)
  if ok and finite(tonumber(res)) and tonumber(res) > 0 then
    hfxStat(h, "sent")
    if action ~= "equip" and h.fxSentLogKey ~= tostring(s.room) then
      h.fxSentLogKey = tostring(s.room)
      rtLog(rt, "hero_fx: fx sent pid=" .. tostring(s.selfId)
        .. " action=" .. tostring(action) .. " weapon=" .. tostring(weapon)
        .. " room=" .. tostring(s.room or ""))
    end
    return true
  end
  hfxStat(h, "sendErrors")
  hfxLogOnce(h, "send-error", "sendEvent failed: " .. tostring(ok and err or res))
  return false
end

local function hfxSendEquipIfDue(h, rt, s, now)
  if not inTrainingRoom(rt) then return end
  local peerKey = hfxPeerKey(s)
  if peerKey ~= h.equipPeerKey then
    h.equipPeerKey = peerKey
    h.equipLastSentWeapon = nil
    h.equipLastAttemptAt = nil
    h.equipRecvWeapon = {}
  end
  local weapon = hfxCurrentWeapon(rt)
  if hfxWeaponValid(weapon) then h.ownWeapon = weapon end
  if peerKey == "" then return end
  if not hfxWeaponValid(weapon) then return end
  local changed = h.equipLastSentWeapon ~= weapon
  local gap = HFX_EQUIP_INTERVAL_MS
  if changed then gap = HFX_EQUIP_FORCE_GAP_MS end
  local last = tonumber(h.equipLastAttemptAt)
  if finite(last) and now >= last and now - last < gap then return end
  h.equipLastAttemptAt = now
  if not hfxCaptureLocal(h, "equip", weapon, 0) then return end
  h.equipLastSentWeapon = weapon
  hfxStat(h, "equipSent")
  if changed then
    rtLog(rt, "hero_fx: equip sent pid=" .. tostring(s.selfId)
      .. " weapon=" .. tostring(weapon) .. " room=" .. tostring(s.room or ""))
  end
end

local function hfxClassifyFired(name)
  if type(name) ~= "string" or name == "" then return nil, nil end
  if HFX_SKIP_FIRED[name] then return nil, nil end
  if name == "RangedWeapon" then return "cast", nil end
  local weapon = hfxWeaponFromName(name)
  if weapon == nil then return nil, nil end
  if string.sub(name, -4) == "Dash" then return "dash", weapon end
  if HFX_SPECIAL_FIRED[name] then return "special", weapon end
  return "attack", weapon
end

local function hfxOnFired(h, args)
  if h.closed or type(args) ~= "table" then return end
  local rt = h.rt
  if type(rt) ~= "table" then return end
  local hero = hfxLocalHero()
  if hero == nil then return end
  local heroId = hfxHeroId(hero)
  if not hfxUnitIsHero(args.OwnerTable, hero, heroId) then return end
  local name = args.name
  if type(name) ~= "string" then return end
  if name=="SpearWeaponThrowReturn" and inTrainingRoom(rt) then hfxCaptureLocal(h,"recall","spear",hfxHeroFacing(rt,hero,heroId)); return end
  local action, eventWeapon = hfxClassifyFired(name)
  if action == nil then return end
  local weapon = hfxResolveOwnWeapon(h, rt, eventWeapon)
  if weapon == nil then return end
  hfxCaptureLocal(h,action,weapon,hfxHeroFacing(rt,hero,heroId),args.TargetX,args.TargetY)
end

local function hfxOnDodge(h, args)
  if h.closed then return end
  local rt = h.rt
  if type(rt) ~= "table" then return end
  local hero = hfxLocalHero()
  if hero == nil then return end
  local weapon = hfxResolveOwnWeapon(h, rt, nil)
  if weapon == nil then return end
  hfxCaptureLocal(h, "dash", weapon, hfxHeroFacing(rt, hero, hfxHeroId(hero)))
end

local function hfxOnHit(h, args)
  if h.closed or type(args) ~= "table" then return end
  local rt = h.rt
  if type(rt) ~= "table" then return end
  local hero = hfxLocalHero()
  if hero == nil then return end
  local heroId = hfxHeroId(hero)
  local victimId = tonumber(args.triggeredById)
  local hitHero = hfxUnitIsHero(args.TriggeredByTable, hero, heroId)
  if not hitHero and validAnchor(heroId) and validAnchor(victimId) and victimId == heroId then
    hitHero = true
  end
  if not hitHero then return end
  local weapon = hfxResolveOwnWeapon(h, rt, nil)
  if weapon == nil then return end
  hfxCaptureLocal(h, "hit", weapon, hfxHeroFacing(rt, hero, heroId))
end

local function hfxProcessEvent(h, eventId, kind, payload, from, cid)
  if h.closed or kind ~= HFX_KIND then return end
  local rt = h.rt
  if type(rt) ~= "table" then return end
  local s = hfxSession(rt)
  if s == nil then
    hfxStat(h, "dropNotReady")
    return
  end
  local now = hfxNow(rt, nil, h)
  if s.role == "host" then
    if eventId ~= 0 then hfxStat(h, "sourceRejected"); return end
    local w = hfxReadPayload(payload, false)
    if w == nil then hfxStat(h, "payloadRejected"); return end
    if w.inst ~= s.token then hfxStat(h, "instanceRejected"); return end
    if w.a == "equip" and not inTrainingRoom(rt) then
      hfxStat(h, "equipOutsideTraining")
      return
    end
    local fromPid = tonumber(from)
    if not hfxValidPid(fromPid) or fromPid == s.selfId then
      hfxStat(h, "sourceRejected")
      return
    end
    if hfxRosterPlayer(s, fromPid, false) == nil then
      hfxStat(h, "sourceRejected")
      return
    end
    local seq = tonumber(cid)
    if not hfxValidSeq(seq) then hfxStat(h, "sourceRejected"); return end
    if hfxMarkSeen(h, "in:" .. tostring(fromPid) .. ":" .. tostring(seq)) then
      hfxStat(h, "dedup")
      return
    end
    if not hfxRateAllow(h, "in:" .. tostring(fromPid), now) then
      hfxStat(h, "rateLimited")
      return
    end
    local canonical = {
      v = HFX_VERSION, a = w.a, w = w.w, f = w.f,
aspect=w.aspect,
      x=w.x, y=w.y,
      inst = s.token, p = fromPid,
    }
    local ok, res, err = pcall(s.net.sendEvent, s.net, HFX_KIND, canonical)
    if ok and finite(tonumber(res)) and tonumber(res) > 0 then
      hfxStat(h, "published")
    else
      hfxStat(h, "sendErrors")
      hfxLogOnce(h, "publish-error", "authoritative rebroadcast failed: "
        .. tostring(ok and err or res))
    end
if hfxApplyRemote(h,fromPid,w.a,w.w,w.f,s,w.x,w.y,w.aspect) then
      hfxStat(h, "applied")
    end
  else
    if not hfxValidSeq(tonumber(eventId)) then
      hfxStat(h, "sourceRejected")
      return
    end
    local w = hfxReadPayload(payload, true)
    if w == nil then hfxStat(h, "payloadRejected"); return end
    if w.inst ~= s.token then hfxStat(h, "instanceRejected"); return end
    if w.a == "equip" and not inTrainingRoom(rt) then
      hfxStat(h, "equipOutsideTraining")
      return
    end
    local hostPid = tonumber(from)
    if not hfxValidPid(hostPid) or hostPid == s.selfId
      or hfxRosterPlayer(s, hostPid, true) == nil then
      hfxStat(h, "sourceRejected")
      return
    end
    if not hfxValidPid(w.p) or w.p == s.selfId
      or hfxRosterPlayer(s, w.p, false) == nil then
      hfxStat(h, "sourceRejected")
      return
    end
    if hfxMarkSeen(h, "author:" .. tostring(eventId)) then
      hfxStat(h, "dedup")
      return
    end
    if not hfxRateAllow(h, "author:" .. tostring(w.p), now) then
      hfxStat(h, "rateLimited")
      return
    end
if hfxApplyRemote(h,w.p,w.a,w.w,w.f,s,w.x,w.y,w.aspect) then
      hfxStat(h, "applied")
    end
  end
end

local function hfxEnsureNet(h, rt)
  local net = rt.net
  if type(net) ~= "table" or type(net.on) ~= "function" then return false end
  if h.netListenerNet == net then return true end
  local handler = function(eventId, kind, payload, from, cid)
    if h.closed or rt.net ~= net or h.netListenerNet ~= net then return end
    local ok, err = pcall(hfxProcessEvent, h, eventId, kind, payload, from, cid)
    if not ok then
      hfxStat(h, "callbackErrors")
      hfxLogOnce(h, "event-error", "event handler error: " .. tostring(err))
    end
  end
  local ok, err = pcall(net.on, net, "event", handler)
  if ok then
    h.netListenerNet = net
    h.netHandler = handler
    return true
  end
  hfxLogOnce(h, "reg:net", "Net:on(event) failed: " .. tostring(err))
  return false
end

local function hfxEnsureCallbacks(h, rt, now)
  if h.cbWeapon and h.cbDodge and h.cbHit then return true end
  local n = tonumber(now)
  if not finite(n) then n = hfxNow(rt, nil, h) end
  if h.cbRetryAt ~= nil and n < h.cbRetryAt then return false end
  if not h.cbWeapon and type(rawGlobal("OnWeaponFired")) == "function" then
    local ok, err = pcall(rawGlobal("OnWeaponFired"), { h.cbFired })
    if ok then h.cbWeapon = true
    else hfxLogOnce(h, "reg:weapon", "OnWeaponFired registration failed: " .. tostring(err)) end
  end
  if not h.cbDodge and type(rawGlobal("OnDodge")) == "function" then
    local ok, err = pcall(rawGlobal("OnDodge"), { "_PlayerUnit", h.cbDodgeFn })
    if ok then h.cbDodge = true
    else hfxLogOnce(h, "reg:dodge", "OnDodge registration failed: " .. tostring(err)) end
  end
  if not h.cbHit and type(rawGlobal("OnHit")) == "function" then
    local ok, err = pcall(rawGlobal("OnHit"), { h.cbHitFn })
    if ok then h.cbHit = true
    else hfxLogOnce(h, "reg:hit", "OnHit registration failed: " .. tostring(err)) end
  end
  if h.cbWeapon and h.cbDodge and h.cbHit then
    h.cbRetryAt = nil
    return true
  end
  h.cbRetryAt = n + 1000
  local missing = {}
  if not h.cbWeapon then missing[#missing + 1] = "OnWeaponFired" end
  if not h.cbDodge then missing[#missing + 1] = "OnDodge" end
  if not h.cbHit then missing[#missing + 1] = "OnHit" end
  if #missing > 0 then
    hfxLogOnce(h, "missing:callbacks", "waiting for game callbacks: " .. table.concat(missing, ","))
  end
  return false
end

local function hfxCallback(h, key, fn)
  return function(...)
    if h.closed then return end
    local ok, err = pcall(fn, ...)
    if not ok then
      hfxStat(h, "callbackErrors")
      hfxLogOnce(h, "callback:" .. tostring(key), "callback error: " .. tostring(err))
    end
  end
end

local function hfxUpdate(h, rt, now)
  if h.closed or type(rt) ~= "table" then return end
  if finite(tonumber(now)) then h.lastNow = tonumber(now) end
  local n = hfxNow(rt, now, h)
  h.lastNow = n
  hfxEnsureNet(h, rt)
  hfxEnsureCallbacks(h, rt, n)
  local s = hfxSession(rt)
  if s == nil then
    if h.roomKey ~= nil or (h.fxCount or 0) > 0 then
      hfxStopAll(h, rt)
      h.roomKey = nil
      h.roomEnteredAt = nil
      hfxResetTransient(h)
      hfxStat(h, "clears")
    end
    if not hfxNetConnected(rt) then hfxDisconnectReset(h) end
    return
  end
  local roomChanged = h.roomKey ~= s.roomKey
  if roomChanged then
    hfxStopAll(h, rt)
    hfxResetTransient(h)
    h.weaponApplied = {}
    h.roomKey = s.roomKey
    h.roomEnteredAt = n
  end
  if h.fly and #h.fly>0 then Visual.tick(h,n) end
  hfxTrackWeaponIdentity(h, s, n)
  local gv = rt.ghostView
  local hasModelId = type(gv) == "table" and type(gv.modelId) == "function"
  local stale = nil
  for key, rec in pairs(h.activeFx) do
    local keep = false
    if hasModelId and not h.closed then
      local ok, mid = pcall(gv.modelId, gv, rec.pid)
      if ok and validAnchor(mid) and mid == rec.anchor then keep = true end
    end
    if not keep then
      if stale == nil then stale = {} end
      stale[#stale + 1] = key
    end
  end
  if stale ~= nil then
    for i = 1, #stale do
      hfxStopKey(h, rt, stale[i])
      hfxStat(h, "staleFx")
    end
  end
  local training = inTrainingRoom(rt)
  if training then
    h.wasTraining = true
    hfxSendEquipIfDue(h, rt, s, n)
  else
    if h.wasTraining then h.wasTraining = false end
    hfxCombatSnapshotOnce(h, rt, s)
  end
  hfxReapplyCachedWeapons(h, rt, s)
end

local function hfxClose(h, rt)
  if type(h) ~= "table" or h.closed then return end
  h.closed = true
  hfxStopAll(h, rt)
  h.roomKey = nil
  h.netListenerNet = nil
  h.netHandler = nil
  hfxDisconnectReset(h)
  hfxResetTransient(h)
  hfxStat(h, "closes")
  h.rt = nil
end

local function newHeroFx(rt)
  local h = {
    rt = rt,
    closed = false,
    stats = {},
    logs = {},
    logCount = 0,
visual=Visual,
    fly={},
    activeFx = {},
    fxCount = 0,
    seen = {},
    seenOrder = {},
    rate = {},
    captureLast = {},
    equipLastAttemptAt = nil,
    equipLastSentWeapon = nil,
    equipPeerKey = nil,
    equipRecvWeapon = {},
    ownWeapon = nil,
    remoteWeapons = {},
    weaponApplied = {},
    cachePeerKey = nil,
    cacheSelfId = nil,
    roomEnteredAt = nil,
    combatSnapshotKey = nil,
    wasTraining = false,
    fxSentLogKey = nil,
    fxRecvLogKey = nil,
    roomKey = nil,
    netListenerNet = nil,
    cbWeapon = false,
    cbDodge = false,
    cbHit = false,
    cbRetryAt = nil,
  }
  h.cbFired = hfxCallback(h, "fired", function(args) hfxOnFired(h, args) end)
  h.cbDodgeFn = hfxCallback(h, "dodge", function(args) hfxOnDodge(h, args) end)
  h.cbHitFn = hfxCallback(h, "hit", function(args) hfxOnHit(h, args) end)
  h.update = function(self, now) hfxUpdate(h, rt, now) end
  h.close = function(self) hfxClose(h, rt) end
  hfxEnsureNet(h, rt)
  hfxEnsureCallbacks(h, rt, 0)
  return h
end

-- Shared death defiance. Keep identities and the team pool on the runtime.
-- Hero.LastStands remains the owner's native list, including during saves.
local Life = {}
Life.__index = Life

local function lifeEntry(d)
  if type(d) ~= "table" then return nil end
  local f, a, t = d.HealFraction or 0, d.HealAmount or 0, d.LastStandTimer
  if not finite(f) or f < 0 or f > 1 or not finite(a) or a < 0 or a > 9999
      or (f == 0 and a == 0) or (t ~= nil and (not finite(t) or t <= 0 or t > 600)) then return nil end
  local item = { HealFraction=f, HealAmount=a, LastStandTimer=t, Icon="ExtraLifeZag" }
  if d.WeaponName == "LastStandReincarnateShield" then
    item.WeaponName, item.Icon = "LastStandReincarnateShield", "ExtraLifeSkelly"
  elseif d.WeaponName == "LastStandMetaUpgradeShield" then
    item.WeaponName = "LastStandMetaUpgradeShield"
  end
  if d.Icon == "ExtraLifeReplenish" then item.Icon = "ExtraLifeReplenish" end
  return item
end

function Life:show(active)
  local g, h = self.g, self.hero
  local ids = g.ScreenAnchors and g.ScreenAnchors.LifePipIds
  if not ids or not g.UpdateLifePips or not g.CreateScreenObstacle or not g.Destroy then return end
  local size = active and self.capacity or (h.MaxLastStands or 0)
  while #ids > size do g.Destroy({Id=table.remove(ids)}) end
  while #ids < size do
    local id = g.CreateScreenObstacle({Name="BlankObstacle", Group="Combat_UI",
      X=70+(#ids+1)*32, Y=g.ScreenHeight-95})
    if not id then break end
    ids[#ids+1] = id
  end
  self.pips = active and ids or nil
  if not active then g.UpdateLifePips(h); return end
  local view = {}
  for i=1,self.left do view[i]={Icon="ExtraLifeZag"} end
  g.UpdateLifePips({LastStands=view})
end

-- One id per occurrence, even when AddLastStand inserts the same table twice.
-- Tracking actual native entries also handles refunds and keepsake removals.
function Life:stock()
  local old, rows, used, changed = self.rows, {}, {}, false
  local cap = math.min(32, self.hero.MaxLastStands or 0)
  for i,d in ipairs(self.hero.LastStands or {}) do
    local item = lifeEntry(d)
    if item and d.Name ~= "CoopSecondChance" then
      local id
      for j,r in ipairs(old) do
        if not used[j] and r.ref == d then id,used[j]=r.id,true; break end
      end
      if not id then self.serial=self.serial+1; id=self.serial; changed=true end
      rows[#rows+1]={id=id, ref=d, item=item, index=i}
    end
  end
  changed = changed or #old ~= #rows or cap ~= self.max
  self.rows, self.max = rows, cap
  return changed
end

function Life:release(id)
  if not id then return end
  local list = self.hero.LastStands or {}
  for j,r in ipairs(self.rows) do
    if r.id == id then
      if list[r.index] == r.ref then table.remove(list,r.index) end
      table.remove(self.rows,j)
      for _,row in ipairs(self.rows) do if row.index > r.index then row.index=row.index-1 end end
      return
    end
  end
end

function Life:send(data)
  data.inst, data.run, data.room = self.token, self.key, self.room
  return self.net:sendEvent("coop_life",data)
end

function Life:upload()
  local rows = {}
  for i,r in ipairs(self.rows) do rows[i]={id=r.id,item=r.item} end
  self:send({op="stock",rows=rows,max=self.max,serial=self.serial})
end

function Life:merge(owner,rows,serial)
  if type(rows) ~= "table" or #rows>32 or not finite(serial) or serial%1~=0
      or serial < (self.seen[owner] or 0) then return false end
  local keep, add = {}, {}
  for _,r in ipairs(rows) do
    if type(r)~="table" or not hfxValidSeq(r.id) or r.id>serial or keep[r.id] then return false end
    local item = lifeEntry(r.item)
    if not item then return false end
    keep[r.id]=true
    if r.id > (self.seen[owner] or 0) then
      add[#add+1]={owner=owner, id=r.id, item=item}
    end
  end
  for i=#self.pool,1,-1 do
    local r=self.pool[i]
    if r.owner==owner and not keep[r.id] then table.remove(self.pool,i) end
  end
  for _,r in ipairs(add) do self.pool[#self.pool+1]=r end
  self.seen[owner]=serial
  return true
end

function Life:publish()
  local kept = {}
  for _,r in ipairs(self.pool) do
    if r.owner==self.peer then kept[#kept+1]=r.id end
  end
  self.rev=self.rev+1
  self.left=#self.pool
  self.capacity=math.max(self.left,2+self.max+self.otherMax)
  self:send({op="pool",rev=self.rev, left=self.left, cap=self.capacity,
    kept=kept, ack=self.seen[self.peer], answer=self.answer, ended=self.ended})
  self.dirty=true
end

function Life:take(request)
  local r=table.remove(self.pool)
  if not r then self.ended=true end
  if r and r.owner==self.pid then self:release(r.id) end
  if request then
    self.answer={seq=request,item=r and r.item or nil}
    self.lastRequest=request
  end
  self:publish()
  return r and r.item
end

function Life:receive(id,p,from)
  if type(p)~="table" or from~=self.peer or not self.token or p.inst~=self.token
      or p.room~=self.room or self.g.CurrentRun~=self.run or self.hero~=self.run.Hero
      or not self.run.CurrentRoom or self.run.CurrentRoom.Name~=self.room then return end
  local s=hfxSession(self.rt)
  if not s or s.token~=self.token or not hfxRosterPlayer(s,from,not self.host) then return end
  if not self.host and id>0 and p.op=="offer" and hfxValidInstToken(p.run) then
    if self.key and self.key~=p.run then
      if self.active or p.run~=self.token then return end
      self.rev=0
    end
    self.key=p.run
    self:stock()
    self:upload()
    return
  end
  if not self.key or p.run~=self.key then return end
  if self.host and id==0 then
    if p.op=="hello" then self:send({op="offer"}); return end
    if p.op=="stock" and finite(p.max) and p.max>=0 and p.max<=32 and p.max%1==0
        and self:merge(from,p.rows,p.serial) then
      self.otherMax=p.max
      self.active=true
      self:publish()
    elseif self.active and p.op=="use" and hfxValidSeq(p.seq) then
      if p.seq==self.lastRequest then self:publish()
      elseif p.seq>self.lastRequest and not self.incoming and not self.ended then
        self.incoming={seq=p.seq,at=self.now}
      end
    end
  elseif not self.host and id>0 and p.op=="pool" and hfxValidSeq(p.rev) and p.rev>self.rev
      and finite(p.left) and finite(p.cap) and p.cap<=66 and p.left>=0 and p.left<=p.cap
      and p.left%1==0 and p.cap%1==0 and type(p.kept)=="table" and finite(p.ack) and p.ack<=self.serial then
    self.rev,self.left,self.capacity,self.active=p.rev,p.left,p.cap,true
    local keep={}
    for _,n in ipairs(p.kept) do keep[n]=true end
    local changed=self:stock()
    for i=#self.rows,1,-1 do
      local n=self.rows[i].id
      if n<=p.ack and not keep[n] then self:release(n) end
    end
    if changed then self:upload() end
    if self.pending and type(p.answer)=="table" and p.answer.seq==self.pending.seq then
      self.pending.item=lifeEntry(p.answer.item)
    end
    if p.ended==true and p.left==0 then self.ended=true end
    self.dirty=true
  end
end

function Life:unlock()
  if self.locked then
    self.locked=nil
    if self.g.CurrentRun==self.run then self.g.SetPlayerVulnerable("HCDefiance") end
  end
end

function Life:pause()
  self.active,self.token,self.incoming=false,nil,nil
  self:unlock()
  if self.pips and self.g.CurrentRun==self.run then self:show(false) end
end

function Life:check(victim,args)
  local g,orig=self.g,self.original
  if not self.active or victim~=self.hero or g.CurrentRun~=self.run or victim.Health>0 then
    return orig(victim,args)
  end
  if self.busy then return true end
  local s=hfxSession(self.rt)
  if not s or s.token~=self.token or not hfxRosterPlayer(s,self.peer,not self.host) then
    return orig(victim,args)
  end
  if self.ended then self.finishing=true; return false end
  self.busy=true
  local item
  if self.host then
    if self:stock() then self:merge(self.pid,self.rows,self.serial) end
    item=self:take()
  else
    if self:stock() then self:upload() end
    self.seq=self.seq+1
    local q={seq=self.seq}
    self.pending=q
    if g.SetPlayerInvulnerable and g.SetPlayerVulnerable then
      g.SetPlayerInvulnerable("HCDefiance")
      self.locked=true
    end
    -- Only the original damage coroutine waits, never the network callback.
    for i=1,100 do
      if not self.active or self.token~=s.token or self.ended or q.item or not self.net:isConnected() then break end
      if i%20==1 then q.sent=self:send({op="use",seq=q.seq}) or q.sent end
      if not q.item and not self.ended then g.wait(0.03) end
    end
    self:unlock()
    item=q.item
    self.pending=nil
    if g.CurrentRun~=self.run or self.run.Hero~=victim then self.busy=false; return true end
    if not item and not self.ended then
      self.busy=false
      self:pause()
      -- The host may have already charged this request. Never charge again.
      if q.sent then return false end
      return orig(victim,args)
    end
  end
  if not item then self.busy=false; self.finishing=true; return false end
  -- Vanilla pops this one entry before presentation can yield.
  local list=victim.LastStands or {}
  victim.LastStands=list
  list[#list+1]=item
  local ok,result=pcall(orig,victim,args)
  if list[#list]==item then table.remove(list) end
  self.busy=false
  if not ok then error(result,0) end
  if self.active then self.dirty=true end
  return result
end

function Life:close()
  self:pause()
  self.closed=true
  if self.g.CheckLastStand==self.wrapper then self.g.CheckLastStand=self.original end
end

local function lifeTick(st,now)
  local rt,l=st.rt,st.life
  local g=rt.game or _G
  local run=g.CurrentRun
  local hero=run and run.Hero
  local room=run and run.CurrentRoom and run.CurrentRoom.Name
  if l and (l.run~=run or room==TV_ROOM or g.CurrentDeathAreaRoom or
      (room and room:sub(1,9)=="DeathArea")) then
    l:close()
    st.life,l=nil,nil
  end
  if not hero or not room or room==TV_ROOM or g.CurrentDeathAreaRoom or hero.IsDead or hero.HandlingDeath
      or not rt.net or not rt.net.confirmedCount or rt.net:confirmedCount()~=2
      or not g.CheckLastStand or not g.wait or not g.thread or not g.Kill then
    if l and l.token then l:pause() end
    return
  end
  local s=hfxSession(rt)
  local peer=s and tonumber(hfxPeerKey(s))
  if not s or s.room~=room or not peer or not hfxRosterPlayer(s,peer,s.role=="client") then
    if l and l.token then l:pause() end
    return
  end
  if not l then
    l=setmetatable({rt=rt,g=g,run=run,hero=hero,original=g.CheckLastStand,
      pid=s.selfId,peer=peer,host=s.role=="host",rows={},serial=0,seq=0,
      lastRequest=0,rev=0,seen={},pool={},otherMax=0},Life)
    st.life=l
    if l.host then
      l.key=s.token
      for i=1,2 do
        l.pool[i]={owner=0,item=lifeEntry({HealFraction=0.5,WeaponName="LastStandMetaUpgradeShield"})}
      end
    end
    l.wrapper=function(v,a) return l:check(v,a) end
    g.CheckLastStand=l.wrapper
  end
  if l.peer~=peer or l.pid~=s.selfId or l.host~=(s.role=="host") then l:pause(); return end
  l.now=now
  if l.net~=s.net then
    l:pause()
    l.net=s.net
    if st.lifeNet~=s.net then
      local net=s.net
      st.lifeNet=net
      net:on("event",function(id,kind,p,from)
        local current=st.life
        if kind=="coop_life" and current and not current.closed and current.net==net and rt.net==net then
          current:receive(id,p,from)
        end
      end)
    end
  end
  if l.hero~=hero then
    l:pause()
    l.hero=hero
    for i,r in ipairs(l.rows) do
      local d=(hero.LastStands or {})[r.index]
      if d and d.Name==r.ref.Name and d.Icon==r.ref.Icon then r.ref=d end
    end
  end
  if l.token~=s.token then
    l:pause()
    l.token,l.room,l.nextOffer=s.token,s.room,now
  end
  local changed=l:stock()
  if l.host then
    if changed then l:merge(l.pid,l.rows,l.serial) end
    if not l.active and now>=l.nextOffer then
      l.nextOffer=now+500
      l:send({op="offer"})
    elseif changed and l.active then l:publish() end
    local q=l.incoming
    if q and not l.ended then
      local snap=rt.sync:panelState(peer,now)
      if now-q.at>2500 then l.incoming=nil
      elseif snap.reason=="ok" and snap.room==room and snap.maxHp>0 and snap.hp==0 then
        l.incoming=nil
        l:take(q.seq)
      end
    end
  elseif changed and l.active then l:upload()
  elseif not l.active and l.key and now>=l.nextOffer then
    l.nextOffer=now+750
    l:send({op="hello"})
  end
  if l.active and (l.dirty or (g.ScreenAnchors and g.ScreenAnchors.LifePipIds~=l.pips)) then
    l.dirty=nil
    l:show(true)
  end
  if l.ended and l.active and not l.busy and not l.finishing then
    l.finishing=true
    g.thread(function()
      if not l.closed and l.active and g.CurrentRun==run and run.Hero==hero
          and not hero.IsDead and not hero.HandlingDeath then
        hero.Health=0
        g.Kill(hero,{Killed=true,AttackerId=hero.ObjectId,AttackerName=hero.Name})
      else
        l.finishing=false
      end
    end)
  end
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
  local okHfx, hfx = pcall(newHeroFx, rt)
  if okHfx and type(hfx) == "table" then
    st.heroFx = hfx
    rtLog(rt, "features: hero_fx installed")
  else
    st.errors.HeroFx = tostring(hfx)
    rtLog(rt, "features: hero_fx skipped: " .. tostring(hfx))
  end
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
  local lifeOk, lifeErr = pcall(lifeTick, st, now)
  if not lifeOk and not st.errors.CoopLife then
    st.errors.CoopLife=tostring(lifeErr)
    rtLog(rt, "features: coop_life update error: "..tostring(lifeErr))
  end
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
  if st.heroFx ~= nil then
    local ok, err = pcall(function() st.heroFx:update(now) end)
    if not ok and not st.updateErrLogged.HeroFx then
      st.updateErrLogged.HeroFx = true
      st.errors.HeroFx = tostring(err)
      rtLog(rt, "features: hero_fx update error: " .. tostring(err))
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
  if st.life then st.life:close(); st.life=nil end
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
  if st.heroFx ~= nil then
    local ok, err = pcall(function() st.heroFx:close() end)
    if not ok and not st.closeErrLogged.HeroFx then
      st.closeErrLogged.HeroFx = true
      rtLog(rt, "features: hero_fx close error: " .. tostring(err))
    end
    st.heroFx = nil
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
  local h = st.heroFx
  if type(h) == "table" then
    local stats = {}
    for k, v in pairs(h.stats or {}) do stats[k] = v end
    out.heroFx = {
      ready = not st.closed and not h.closed,
      bound = h.roomKey ~= nil,
      net = h.netListenerNet ~= nil and h.netListenerNet == rt.net,
      callbacks = h.cbWeapon == true and h.cbDodge == true and h.cbHit == true,
      activeFx = h.fxCount or 0,
      stats = stats,
    }
  end
  return out
end

return Features
