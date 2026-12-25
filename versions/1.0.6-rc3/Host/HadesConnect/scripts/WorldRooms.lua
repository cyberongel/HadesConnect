-- WorldRooms.lua - HadesConnect 1.0.6 doors, starting room and encounters.
-- Pure Lua 5.2. install(rt) -> instance with :update(now), :close(), :status().
--
-- Host authority (real interventions, never just data messages):
--   * ChooseStartingRoom / StartNewRun -> publish host's real starting room
--     under rt.worldBus topic "rooms", key "start". A visitor asks for the
--     same room through its real CreateRoom(RoomData[name]) before the run
--     starts. Missing local room data degrades to the local choice and marks
--     desynchronized; it never force-switches an existing room.
--   * DoUnlockRoomExits -> after the original chooses every door's target
--     room and reward, publish a bounded door plan keyed by stable geometry
--     (GetLocation coords / X,Y, ObjectId fallback), topic "rooms", key "doors".
--     A visitor waits (bounded, 0.1s ticks up to 5s) before its own original
--     DoUnlockRoomExits, applies host target names via door.ForceRoomName and
--     host reward fields via wrapped ChooseRoomReward / CreateDoorRewardPreview,
--     so CreateDoorRewardPreview and ReadyToUse see the host values.
--   * ChooseEncounter / LoadSpawnPackages -> host publishes the actual
--     generated encounter waves/enemy kinds (plain bounded data, no scripts)
--     keyed "encounter:<room>". A visitor returns the host encounter from
--     ChooseEncounter before local generation, or applies it in place to the
--     current Encounter before LoadSpawnPackages; missing/oversize data keeps
--     the local result and marks desynchronized.
--
-- Personal progress is never sent or overwritten: only room construction
-- arguments/reward fields and encounter battle data are touched; no custom
-- fields are added to CurrentRun, RoomHistory or save data. Runtime Encounter
-- fields (Completed/InProgress/StartTime/ClearTime/ProcessedOnRoomClear...)
-- stay local (WorldEncounter excludes them). Offline / inactive bus is a
-- normal local game and never marks desync. Bounded waits use G.wait in small
-- ticks; on timeout or bad payload the local original runs, desync is flagged
-- and the local room is never force-switched.

local WorldRooms = {
  version = "1.0.6",
  TOPIC = "rooms",
  MAX_EVENT_BYTES = 12000,
  MAX_DOORS = 16,
  WAIT_STEP = 0.1,
  MAX_WAIT_ITERS = 50,
  MAX_ROOM_NAME = 96,
  DOOR_WAIT_TICKS = 50,
  THREAD_WAIT_TICKS = 50,
  MAX_HOST_RETAINED_KEYS = 24,
  MAX_REWARD_OVERRIDE_FIELDS = 8,
  MAX_REWARD_OVERRIDE_STRING = 160,
  MAX_REWARD_OVERRIDE_NAMES = 32,
  MAX_REWARD_OVERRIDE_NAME = 128,
  MAX_REWARD_OVERRIDE_RESOURCES = 8,
  MAX_REWARD_OVERRIDE_AMOUNT = 1000000000,
  -- Training ground (RoomPreRun) dummy visibility. Host announces the real
  -- local TrainingMelee dummy on the existing "world" topic under one key;
  -- clients only confirm/activate their own legal pre-placed dummy.
  TRAINING_TOPIC = "world",
  TRAINING_KEY = "trainingDummy",
  TRAINING_ROOM = "RoomPreRun",
  TRAINING_TYPE = "TrainingMelee",
  TRAINING_RESPAWN_GUARD_MS = 5850,
  TRAINING_LOG_INTERVAL_MS = 4000,
  TRAINING_CHECK_INTERVAL_MS = 1000,
  TRAINING_MAX_ACTIVATE_CALLS = 3,
  TRAINING_MAX_COORD = 1000000,
  TRAINING_MAX_STAT = 1000000000,
}

local unpack = table.unpack or unpack
local function pack(...) return { n = select("#", ...), ... } end

local function finite(n)
  return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function trim(s, max)
  s = tostring(s or "")
  if max and #s > max then return s:sub(1, max) end
  return s
end

local function safeToken(s, max)
  s = trim(s, max or 64)
  s = s:gsub("[^%w_%-%.:]", "_")
  if s == "" then s = "unknown" end
  return s
end

local function roomNameOf(room)
  if type(room) ~= "table" then return "" end
  local n = room.Name or room.RoomName or room.GenusName
  if type(n) == "string" then return n end
  if n ~= nil then return tostring(n) end
  return ""
end

local function currentRoom(G)
  local run = type(G) == "table" and rawget(G, "CurrentRun") or nil
  if type(run) ~= "table" then return nil end
  return run.CurrentRoom
end

-- Engine functions/data may be visible only through G's metatable __index,
-- never as raw globals (rawget returns nil). Never let an __index error escape.
local function lookupGlobal(G, key)
  if type(G) ~= "table" then return nil end
  local ok, val = pcall(function() return G[key] end)
  if ok then return val end
  return nil
end

-- Original game / Sync contract: GetMapName({}).
local function actualMapName(G)
  local getMapName = lookupGlobal(G, "GetMapName")
  if type(getMapName) ~= "function" then return "" end
  local ok, name = pcall(getMapName, {})
  if ok and type(name) == "string" and name ~= "" then return name end
  return ""
end

-- Provable training ground only: the actual map is RoomPreRun AND the live
-- DeathArea evidence is RoomPreRun. When DeathLoopData is exposed, require
-- exact identity with DeathLoopData.RoomPreRun; when the engine view exposes
-- only the CurrentDeathAreaRoom record, require that record itself to name
-- RoomPreRun. Any missing or foreign value is not proof (callers then keep
-- the conservative old path).
local function provenTrainingMap(G, mapName)
  if mapName ~= WorldRooms.TRAINING_ROOM then return false end
  local area = lookupGlobal(G, "CurrentDeathAreaRoom")
  if type(area) ~= "table" then return false end
  local deathLoop = lookupGlobal(G, "DeathLoopData")
  if deathLoop ~= nil then
    if type(deathLoop) ~= "table" then return false end
    local okPre, pre = pcall(function() return deathLoop.RoomPreRun end)
    if not okPre or type(pre) ~= "table" then return false end
    return area == pre
  end
  local okName, name = pcall(function() return area.Name end)
  return okName and name == WorldRooms.TRAINING_ROOM
end

local function round10(n)
  if not finite(n) then return nil end
  local v = n * 10
  if v >= 0 then return math.floor(v + 0.5) end
  return math.floor(v - 0.5)
end

local OVERRIDE_STRING_FIELDS = {
  RewardPreviewIcon = true,
  RewardPreviewFx = true,
  RewardBoostedAnimation = true,
}
local OVERRIDE_RESOURCE_FIELDS = {
  Gems = true,
  LockKeys = true,
  MetaPoints = true,
}

-- Whitelist only fields actually consumed by the original game from
-- room.RewardOverrides (Interactables.lua AddResources loop, RoomPresentation
-- preview icon/fx, RoomEvents boosted animation, RunManager MakeHardEncounter
-- and ValidRewardNames filtering). Event/script data never crosses the bus.
local function sanitizeRewardOverrides(src)
  if type(src) ~= "table" then return nil, "not-table" end
  local out = {}
  local fields = 0
  for key, value in pairs(src) do
    fields = fields + 1
    if fields > WorldRooms.MAX_REWARD_OVERRIDE_FIELDS then
      return nil, "too-many-fields"
    end
    if type(key) ~= "string" then return nil, "bad-field-name" end
    if key == "MakeHardEncounter" then
      if type(value) ~= "boolean" then return nil, "bad-MakeHardEncounter" end
      out[key] = value
    elseif OVERRIDE_STRING_FIELDS[key] then
      if type(value) ~= "string" or value == ""
        or #value > WorldRooms.MAX_REWARD_OVERRIDE_STRING then
        return nil, "bad-" .. key
      end
      out[key] = value
    elseif key == "AddResources" then
      if type(value) ~= "table" then return nil, "bad-AddResources" end
      local res = {}
      local count = 0
      for rk, rv in pairs(value) do
        count = count + 1
        if count > WorldRooms.MAX_REWARD_OVERRIDE_RESOURCES then
          return nil, "too-many-resources"
        end
        if type(rk) ~= "string" or not OVERRIDE_RESOURCE_FIELDS[rk] then
          return nil, "bad-resource-field"
        end
        if type(rv) ~= "number" or not finite(rv) or rv < 0
          or rv ~= math.floor(rv) or rv > WorldRooms.MAX_REWARD_OVERRIDE_AMOUNT then
          return nil, "bad-resource-value"
        end
        res[rk] = rv
      end
      out[key] = res
    elseif key == "ValidRewardNames" then
      if type(value) ~= "table" then return nil, "bad-ValidRewardNames" end
      local list = {}
      local count = 0
      for lk, lv in pairs(value) do
        if type(lk) ~= "number" or lk < 1 or lk ~= math.floor(lk) then
          return nil, "bad-ValidRewardNames-key"
        end
        if type(lv) ~= "string" or lv == ""
          or #lv > WorldRooms.MAX_REWARD_OVERRIDE_NAME then
          return nil, "bad-ValidRewardNames-item"
        end
        count = count + 1
        if count > WorldRooms.MAX_REWARD_OVERRIDE_NAMES then
          return nil, "too-many-ValidRewardNames"
        end
        list[lk] = lv
      end
      for i = 1, count do
        if list[i] == nil then return nil, "holey-ValidRewardNames" end
      end
      out[key] = list
    else
      return nil, "unknown-field"
    end
  end
  return out
end

local function copyRewardOverrides(src)
  local out = {}
  for key, value in pairs(src) do
    if type(value) == "table" then
      local inner = {}
      for k, v in pairs(value) do inner[k] = v end
      out[key] = inner
    else
      out[key] = value
    end
  end
  return out
end

-- Same sibling contract as Features.lua / WorldLoot.lua (ModRequire first).
local function loadSibling(name)
  if type(ModRequire) == "function" then
    local ok, mod = pcall(function() return ModRequire(name) end)
    if ok then return mod end
    error("WorldRooms: ModRequire(" .. name .. ") failed: " .. tostring(mod), 0)
  end
  local src = ""
  local dbg = rawget(_G, "debug")
  if type(dbg) == "table" and type(dbg.getinfo) == "function" then
    for lvl = 2, 6 do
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
  if not chunk then error("WorldRooms: load " .. name .. " failed: " .. tostring(err), 0) end
  return chunk()
end

local okEnc, WorldEncounter = pcall(loadSibling, "WorldEncounter.lua")
if not okEnc or type(WorldEncounter) ~= "table" then
  WorldEncounter = nil
end
local encLoadError = (not okEnc) and tostring(WorldEncounter) or "missing/invalid"

local Instance = {}
Instance.__index = Instance

function Instance:_log(msg, onceKey)
  if onceKey then
    self.logged = self.logged or {}
    if self.logged[onceKey] then return end
    if (self.logCount or 0) >= 128 then return end
    self.logged[onceKey] = true
    self.logCount = (self.logCount or 0) + 1
  end
  local text = "[WorldRooms] " .. tostring(msg)
  local rt = self.rt
  if type(rt) == "table" and type(rt.log) == "function" then
    pcall(rt.log, text)
    return
  end
  local hc = rawget(_G, "HC")
  if type(hc) == "table" and type(hc.Log) == "function" then
    pcall(hc.Log, text)
  end
end

function Instance:_bus()
  local rt = self.rt
  if type(rt) == "table" and type(rt.worldBus) == "table" then return rt.worldBus end
  return self.bus
end

function Instance:syncEnabled()
  if self.closed then return false end
  local bus = self:_bus()
  if type(bus) ~= "table" then return false end
  local okA, active = pcall(function() return bus:active() end)
  if not okA or active ~= true then return false end
  if type(bus.publish) ~= "function" or type(bus.get) ~= "function" then return false end
  return true
end

function Instance:isHost()
  local bus = self:_bus()
  if type(bus) ~= "table" or type(bus.isHost) ~= "function" then return false end
  local ok, v = pcall(function() return bus:isHost() end)
  return ok and v == true
end

function Instance:_publish(topic, key, value)
  local bus = self:_bus()
  if type(bus) ~= "table" or type(bus.publish) ~= "function" then return false, "no-bus" end
  local ok, r1, r2 = pcall(function() return bus:publish(topic, key, value) end)
  if not ok then return false, tostring(r1) end
  if r1 == false then return false, tostring(r2 or "publish-rejected") end
  return true
end

function Instance:_get(topic, key)
  local bus = self:_bus()
  if type(bus) ~= "table" or type(bus.get) ~= "function" then return nil end
  local ok, value = pcall(function() return bus:get(topic, key) end)
  if not ok or type(value) ~= "table" then return nil end
  return value
end

function Instance:_invalidate(topic, key)
  local bus = self:_bus()
  if type(bus) ~= "table" or type(bus.invalidate) ~= "function" then return false end
  local ok = pcall(function() return bus:invalidate(topic, key) end)
  return ok == true
end

-- Bound this module's share of the shared 64-entry bus store. A visitor may
-- still be on a recent room, so keep the newest window instead of deleting a
-- travel/encounter the moment the host leaves. Older keys are explicitly
-- invalidated from the bus and forgotten from replay maps.
function Instance:_rememberHostKey(kind, roomName)
  if type(roomName) ~= "string" or roomName == "" then return end
  local orderField = kind == "encounter" and "hostEncounterOrder" or "hostTravelOrder"
  local order = self[orderField]
  if type(order) ~= "table" then
    order = {}
    self[orderField] = order
  end
  for i = #order, 1, -1 do
    if order[i] == roomName then table.remove(order, i) end
  end
  order[#order + 1] = roomName
  local cap = WorldRooms.MAX_HOST_RETAINED_KEYS or 24
  while #order > cap do
    local old = table.remove(order, 1)
    if kind == "encounter" then
      if self.lastHostEncounters[old] ~= nil or self.pendingEncounters[old] ~= nil then
        self.lastHostEncounters[old] = nil
        self.pendingEncounters[old] = nil
        self:_invalidate(WorldRooms.TOPIC, self:_encounterKey(old))
      end
    else
      if self.hostTravels[old] ~= nil or self.publishedTravel[old] ~= nil then
        self.hostTravels[old] = nil
        self.publishedTravel[old] = nil
        self:_invalidate(WorldRooms.TOPIC, self:_travelKey(old))
      end
    end
  end
end

function Instance:_busGeneration()
  local bus = self:_bus()
  if type(bus) ~= "table" then return nil, nil end
  local sid, gen = rawget(bus, "sid"), rawget(bus, "gen")
  if finite(sid) and finite(gen) and sid > 0 and gen > 0 then return sid, gen end
  return nil, nil
end

function Instance:_stampGeneration(payload)
  local sid, gen = self:_busGeneration()
  if sid ~= nil then
    payload.sid = sid
    payload.gen = gen
  end
  return payload
end

function Instance:_validBusGeneration(payload)
  if type(payload) ~= "table" then return nil, "not-table" end
  if payload.sid == nil and payload.gen == nil then return true end
  if not finite(payload.sid) or payload.sid < 1 or not finite(payload.gen) or payload.gen < 1
    or payload.sid ~= math.floor(payload.sid) or payload.gen ~= math.floor(payload.gen) then
    return nil, "bad-generation"
  end
  local sid, gen = self:_busGeneration()
  if sid ~= nil and (payload.sid ~= sid or payload.gen ~= gen) then
    return nil, "stale-generation"
  end
  return true
end

function Instance:_validPayloadRun(payload)
  if type(payload) ~= "table" or payload.run == nil then return true end
  if not finite(payload.run) or payload.run < 1 or payload.run ~= math.floor(payload.run) then
    return nil, "bad-run"
  end
  if self.clientRunGen == payload.run then return true end
  local sp = self:_get(WorldRooms.TOPIC, "start")
  local clean = self:_validStartPayload(sp)
  if clean ~= nil and clean.run == payload.run then
    self.clientRunGen = clean.run
    return true
  end
  return nil, "stale-run"
end

function Instance:_isLocalKnownRoom(name)
  if type(name) ~= "string" or name == "" then return false end
  local env = self.G
  local rd = rawget(env, "RoomData")
  if type(rd) == "table" then
    if rd[name] ~= nil then return true end
    if next(rd) ~= nil then return false end
  end
  local rs = rawget(env, "RoomSetData")
  if type(rs) == "table" then
    local any = false
    for _, set in pairs(rs) do
      if type(set) == "table" then
        any = true
        if set[name] ~= nil then return true end
      end
    end
    if any then return false end
  end
  -- Minimal harness with no local room tables: cannot disprove legality.
  return true
end

function Instance:_recordSynced(kind, key)
  self.stats.synced = self.stats.synced + 1
  self.stats.syncedByKind[kind] = (self.stats.syncedByKind[kind] or 0) + 1
  self.lastSynced = { kind = kind, key = key }
end

function Instance:_recordPublished(kind, key)
  self.stats.published = self.stats.published + 1
  self.stats.publishedByKind[kind] = (self.stats.publishedByKind[kind] or 0) + 1
  self.lastPublished = { kind = kind, key = key }
end

function Instance:_markDesync(reason, detail, key)
  reason = tostring(reason or "desync")
  self.desync = true
  self.desyncCount = (self.desyncCount or 0) + 1
  self.lastDesyncReason = reason
  self.lastDesyncDetail = detail ~= nil and tostring(detail) or nil
  self.stats.unsynced = self.stats.unsynced + 1
  self.stats.unsyncedByReason[reason] = (self.stats.unsyncedByReason[reason] or 0) + 1
  self.lastUnsynced = { reason = reason, detail = self.lastDesyncDetail, key = key }
  self:_log("desync " .. reason .. (detail and (" (" .. tostring(detail) .. ")") or "") ..
    (key and (" key=" .. tostring(key)) or ""), "desync:" .. reason .. ":" .. tostring(key or ""))
end

-- A recovered travel no longer has a stale current-error pointer. Audit
-- counters and the sticky desync flag stay intact; only a travel-* last error
-- is cleared after a new host-selected travel has actually been followed.
function Instance:_clearRecoveredTravelDesync()
  local reason = self.lastDesyncReason
  if type(reason) == "string" and string.sub(reason, 1, 7) == "travel-" then
    self.lastDesyncReason = nil
    self.lastDesyncDetail = nil
    if type(self.lastUnsynced) == "table"
      and type(self.lastUnsynced.reason) == "string"
      and string.sub(self.lastUnsynced.reason, 1, 7) == "travel-" then
      self.lastUnsynced = nil
    end
  end
end

-- ---------------------------------------------------------------------------
-- Bus wait helper (bounded). G.wait may yield in the game; pcall is yieldable
-- on Lua 5.2. When no wait exists (pure host tests / non-coroutine), each
-- tick simply runs pending checks; iteration count stays bounded.
-- ---------------------------------------------------------------------------
function Instance:_waitTick()
  if self.closed then return end
  local G = self.G
  local waitFn = type(G) == "table" and rawget(G, "wait") or nil
  if type(waitFn) == "function" then
    pcall(waitFn, WorldRooms.WAIT_STEP)
  else
    local ok, err = pcall(function() self:_flushPendingHost() end)
    if not ok then self:_log("wait tick flush error: " .. tostring(err)) end
    ok, err = pcall(function() self:_checkPendingStart() end)
    if not ok then self:_log("wait tick start error: " .. tostring(err)) end
  end
end

function Instance:_waitGet(topic, key, accept, iters)
  iters = iters or self.waitIters or WorldRooms.MAX_WAIT_ITERS
  local lastWhy = nil
  for i = 0, iters do
    if self.closed then return nil, lastWhy or "closed" end
    local value = self:_get(topic, key)
    if value ~= nil then
      local res, why = accept(value)
      if res ~= nil then return res end
      if why ~= nil then lastWhy = why end
    end
    if i == iters then break end
    self:_waitTick()
  end
  return nil, lastWhy
end

function Instance:_waitAvail()
  return 1
end

-- ---------------------------------------------------------------------------
-- Room instance identity (cooperates with Sync; absent inst = legacy sender)
-- ---------------------------------------------------------------------------
local function parseWireInstance(tok)
  if type(tok) ~= "string" or #tok > 40 then return nil end
  local sid, seq = tok:match("^(%d+):(%d+)$")
  sid, seq = tonumber(sid), tonumber(seq)
  if not sid or not seq or sid < 0 or seq < 1 then return nil end
  return math.floor(sid), math.floor(seq)
end

function Instance:_syncModule()
  local rt = self.rt
  if type(rt) == "table" and type(rt.sync) == "table"
      and type(rt.sync.roomInstance) == "function" then
    return rt.sync
  end
  return nil
end

function Instance:_hostInstanceInfo()
  local sync = self:_syncModule()
  if sync == nil then return nil end
  local ok, info = pcall(sync.roomInstance, sync)
  if not ok or type(info) ~= "table" or info.role ~= "host" then return nil end
  local sid, seq = parseWireInstance(info.token)
  if sid == nil or type(info.room) ~= "string" or info.room == "" then return nil end
  return { sid = sid, seq = seq, token = info.token, room = info.room }
end

function Instance:_currentInstanceInfo()
  if self:isHost() then return self:_hostInstanceInfo() end
  return self.currentInstance
end

function Instance:_stampInstance(payload, roomName)
  if type(payload) ~= "table" then return payload end
  if self:isHost() then
    local inst = self:_hostInstanceInfo()
    if inst ~= nil and (roomName == nil or inst.room == roomName) then
      payload.inst = inst.token
    end
  end
  return payload
end

function Instance:_validInstanceField(payload, roomName)
  if type(payload) ~= "table" then return true end
  local tok = payload.inst
  if tok == nil then return true end
  local sid, seq = parseWireInstance(tok)
  if sid == nil then return nil, "bad-instance" end
  local cur = self:_currentInstanceInfo()
  if cur ~= nil and cur.room == roomName then
    local csid, cseq = parseWireInstance(cur.token)
    if csid ~= nil and csid == sid then
      if seq < cseq then return nil, "stale-instance" end
      if seq == cseq and cur.token ~= tok then return nil, "stale-instance" end
    end
  end
  return true
end

function Instance:_validInstanceRecord(p)
  if type(p) ~= "table" then return nil, "not-table" end
  if p.v ~= 1 or p.kind ~= "instance" then return nil, "bad-envelope" end
  if type(p.room) ~= "string" or p.room == "" or #p.room > self.maxRoomName then
    return nil, "bad-room"
  end
  local sid, seq = parseWireInstance(p.token)
  if sid == nil then return nil, "bad-token" end
  if p.sid ~= nil and (not finite(p.sid) or p.sid ~= sid) then return nil, "bad-sid" end
  if p.seq ~= nil and (not finite(p.seq) or p.seq ~= seq) then return nil, "bad-seq" end
  if p.travelSeq ~= nil and (not finite(p.travelSeq) or p.travelSeq < 1
      or p.travelSeq ~= math.floor(p.travelSeq)) then
    return nil, "bad-travel-seq"
  end
  local gok, gerr = self:_validBusGeneration(p)
  if not gok then return nil, gerr end
  local rok, rerr = self:_validPayloadRun(p)
  if not rok then return nil, rerr end
  return {
    sid = sid, seq = seq, token = p.token, room = p.room,
    run = p.run, travelSeq = p.travelSeq,
  }
end

function Instance:_publishInstanceNow()
  if not (self:syncEnabled() and self:isHost()) then return false end
  local info = self:_hostInstanceInfo()
  if info == nil then
    self.instancePublishDirty = true
    return false
  end
  local payload = {
    v = 1, kind = "instance", room = info.room,
    sid = info.sid, seq = info.seq, token = info.token,
  }
  if self.runEpoch ~= nil then payload.run = self.runEpoch end
  local lt = self.lastTravel
  if type(lt) == "table" and lt.target == info.room and finite(lt.seq) then
    payload.travelSeq = lt.seq
  end
  self:_stampGeneration(payload)
  local ok, err = self:_publish(WorldRooms.TOPIC, "instance", payload)
  if ok then
    self.hostInstPublishedToken = info.token
    self.hostInstPublishedRoom = info.room
    self.instancePublishDirty = false
    self:_recordPublished("instance", "rooms/instance")
    return true
  end
  self._pendingInstancePayload = payload
  self:_markDesync("instance-publish-failed", tostring(err), "rooms/instance")
  return false
end

function Instance:_hostRefreshInstancePublish(force)
  if not (self:syncEnabled() and self:isHost()) then return false end
  local info = self:_hostInstanceInfo()
  if info == nil then
    self.instancePublishDirty = true
    return false
  end
  if not force and not self.instancePublishDirty
      and self.hostInstPublishedToken == info.token
      and self.hostInstPublishedRoom == info.room then
    return false
  end
  return self:_publishInstanceNow()
end

function Instance:_clearLocalInstanceConfirmation(reason)
  if self:isHost() then return false end
  local had = self.currentInstance ~= nil or self.arrivalPending == true
    or self.lastArrivalConfirm ~= nil
  self.currentInstance = nil
  self.arrivalPending = false
  self.arrivalWaitTicks = 0
  self._arrivalWarned = nil
  self.lastArrivalConfirm = nil
  self.lastArrivalWait = { reason = tostring(reason) }
  if had then
    self:_log("local instance confirmation cleared: " .. tostring(reason))
  end
  return had
end

function Instance:_localArrivalReady()
  local rt = self.rt
  if type(rt) == "table" and rt.inMap == false then return false, "loading" end
  local G = self.G
  local run = rawget(G, "CurrentRun")
  local hero = type(run) == "table" and run.Hero or nil
  if type(hero) == "table" and hero.ObjectId ~= nil then
    local gl = lookupGlobal(G, "GetLocation")
    if type(gl) == "function" then
      local ok, loc = pcall(gl, { Id = hero.ObjectId })
      if ok and loc == nil then return false, "hero-not-ready" end
    end
  end
  return true
end

-- Client-only: read the host's latest instance record from WorldBus, require
-- the local room name/hero readiness (and the matching followed travel when
-- arriving by a door), then confirm. Never calls CreateRoom/StartRoom/LoadMap.
function Instance:_checkArrivalConfirm()
  if not (self:syncEnabled() and not self:isHost()) then return false end
  local G = self.G
  local localRoom = roomNameOf(currentRoom(G))
  -- Only the provable training ground overrides the room name used for
  -- arrival; every other room keeps the original CurrentRoom behavior.
  local trainingProven = provenTrainingMap(G, actualMapName(G))
  if trainingProven then
    localRoom = WorldRooms.TRAINING_ROOM
  end
  if localRoom == "" then
    self.lastArrivalWait = { reason = "no-local-room" }
    return false
  end
  local ready, why = self:_localArrivalReady()
  if not ready then
    self.arrivalWaitTicks = (self.arrivalWaitTicks or 0) + 1
    self.lastArrivalWait = { reason = why, room = localRoom }
    return false
  end
  local raw = self:_get(WorldRooms.TOPIC, "instance")
  if raw == nil then
    self.lastArrivalWait = { reason = "instance-pending", room = localRoom }
    return false
  end
  local rec, err = self:_validInstanceRecord(raw)
  if rec == nil then
    self.lastArrivalWait = { reason = "invalid-record", detail = tostring(err), room = localRoom }
    if self._lastInstanceRecordError ~= tostring(err) then
      self._lastInstanceRecordError = tostring(err)
      self:_markDesync("instance-record-invalid", tostring(err), "rooms/instance")
      self:_log("instance record rejected: " .. tostring(err))
    end
    return false
  end
  self._lastInstanceRecordError = nil
  if rec.room ~= localRoom then
    self.lastArrivalWait = { reason = "room-mismatch", record = rec.room, localName = localRoom }
    return false
  end
  local cur = self.currentInstance
  if cur ~= nil and type(cur.token) == "string" then
    local csid, cseq = parseWireInstance(cur.token)
    if csid ~= nil and csid == rec.sid then
      if rec.seq < cseq then
        self.lastArrivalWait = { reason = "old-instance", record = rec.token, current = cur.token }
        return false
      end
      if rec.seq == cseq and cur.token == rec.token then
        if self.arrivalPending and self.lastFollowedTravel ~= nil
            and self.lastFollowedTravel.target == localRoom
            and rec.travelSeq ~= self.lastFollowedTravel.seq then
          self.arrivalWaitTicks = (self.arrivalWaitTicks or 0) + 1
          self.lastArrivalWait = { reason = "travel-seq-mismatch", record = rec.travelSeq,
            followed = self.lastFollowedTravel.seq, room = localRoom }
          if self.arrivalWaitTicks >= (WorldRooms.MAX_WAIT_ITERS or 50)
              and self._arrivalWarned ~= "travel-seq-mismatch" then
            self._arrivalWarned = "travel-seq-mismatch"
            self:_markDesync("arrival-unconfirmed",
              "room=" .. localRoom .. " record=" .. tostring(rec.token)
              .. " travelSeq=" .. tostring(rec.travelSeq) .. " followed="
              .. tostring(self.lastFollowedTravel.seq), "rooms/instance")
          end
          return false
        end
        self.arrivalPending = false
        -- Sync may have invalidated its local confirmation when it first
        -- observed the local room change after this module already confirmed
        -- the same instance from the bus record. Re-assert the same token.
        local sync = self:_syncModule()
        if sync ~= nil and type(sync.confirmRoomInstance) == "function" then
          local already = type(sync.confirmedInst) == "table"
            and sync.confirmedInst.token == rec.token
          if not already then
            local okC, acceptedC, reasonC = pcall(sync.confirmRoomInstance, sync, {
              sid = rec.sid, seq = rec.seq, token = rec.token, room = rec.room,
            }, "worldrooms-arrival")
            if not okC or acceptedC == false then
              self.lastArrivalWait = { reason = "sync-" .. tostring(reasonC or acceptedC), room = localRoom, token = rec.token }
              return false
            end
          end
        end
        return true
      end
    end
  end
  if cur ~= nil and type(cur.token) == "string" and cur.token ~= rec.token then
    local cross = self.lastFollowedTravel
    local followed = self.arrivalPending == true and cross ~= nil and cross.target == localRoom
    -- The training ground is a death-loop staging room the host re-enters
    -- without a normal combat door handshake. When both the old and new
    -- records are the proved training room, follow a newer host instance;
    -- every other room keeps the original awaiting-door policy.
    local trainingRotation = false
    if trainingProven and cur.room == localRoom and rec.room == localRoom then
      local csid, cseq = parseWireInstance(cur.token)
      trainingRotation = csid ~= rec.sid or (cseq ~= nil and rec.seq >= cseq)
    end
    if not (followed or trainingRotation) then
      self.arrivalWaitTicks = (self.arrivalWaitTicks or 0) + 1
      self.lastArrivalWait = { reason = "awaiting-client-arrival",
        record = rec.token, current = cur.token, room = localRoom }
      if self._arrivalWarned ~= "awaiting-client-arrival" then
        self._arrivalWarned = "awaiting-client-arrival"
        self:_log("arrival confirm deferred: awaiting local door crossing room="
          .. tostring(localRoom) .. " current=" .. tostring(cur.token)
          .. " record=" .. tostring(rec.token))
      end
      return false
    end
  end
  local lf = self.lastFollowedTravel
  if self.arrivalPending and lf ~= nil and lf.target == localRoom then
    if rec.travelSeq == nil or rec.travelSeq ~= lf.seq then
      self.arrivalWaitTicks = (self.arrivalWaitTicks or 0) + 1
      self.lastArrivalWait = { reason = "travel-seq-mismatch", record = rec.travelSeq,
        followed = lf.seq, room = localRoom }
      if self.arrivalWaitTicks >= WorldRooms.MAX_WAIT_ITERS
          and self._arrivalWarned ~= "travel-seq-mismatch" then
        self._arrivalWarned = "travel-seq-mismatch"
        self:_markDesync("arrival-unconfirmed",
          "room=" .. localRoom .. " record=" .. tostring(rec.token)
          .. " travelSeq=" .. tostring(rec.travelSeq) .. " followed=" .. tostring(lf.seq),
          "rooms/instance")
      end
      return false
    end
  end
  local info = { sid = rec.sid, seq = rec.seq, token = rec.token, room = rec.room }
  local sync = self:_syncModule()
  if sync ~= nil and type(sync.confirmRoomInstance) == "function" then
    local ok, accepted, sreason = pcall(sync.confirmRoomInstance, sync, info, "worldrooms-arrival")
    if not ok then
      self:_log("sync arrival confirm error: " .. tostring(accepted))
      return false
    end
    if accepted == false then
      self.lastArrivalWait = { reason = "sync-" .. tostring(sreason), room = localRoom, token = rec.token }
      if self._arrivalWarned ~= "sync-" .. tostring(sreason) then
        self._arrivalWarned = "sync-" .. tostring(sreason)
        self:_log("arrival confirm pending: " .. tostring(sreason) .. " room=" .. localRoom)
      end
      return false
    end
  end
  self.currentInstance = info
  self.arrivalPending = false
  self.arrivalWaitTicks = 0
  self._arrivalWarned = nil
  self.lastArrivalWait = nil
  self.lastArrivalConfirm = {
    room = rec.room, token = rec.token, sid = rec.sid, seq = rec.seq,
    travelSeq = rec.travelSeq,
  }
  self:_recordSynced("arrival", "rooms/instance")
  self:_log("arrival confirmed room=" .. localRoom .. " inst=" .. rec.token
    .. " travelSeq=" .. tostring(rec.travelSeq))
  return true
end

-- ---------------------------------------------------------------------------
-- Starting room
-- ---------------------------------------------------------------------------
function Instance:_validStartPayload(p)
  if type(p) ~= "table" then return nil, "not-table" end
  if p.v ~= 1 or p.kind ~= "start" then return nil, "bad-envelope" end
  if type(p.room) ~= "string" or p.room == "" or #p.room > self.maxRoomName then
    return nil, "bad-room"
  end
  if p.roomSet ~= nil and (type(p.roomSet) ~= "string" or #p.roomSet > 96) then
    return nil, "bad-room-set"
  end
  if p.rev ~= nil and (not finite(p.rev) or p.rev < 1) then return nil, "bad-rev" end
  if p.run ~= nil and (not finite(p.run) or p.run < 1 or p.run ~= math.floor(p.run)) then
    return nil, "bad-run"
  end
  local gok, gerr = self:_validBusGeneration(p)
  if not gok then return nil, gerr end
  local iok, ierr = self:_validInstanceField(p, p.room)
  if not iok then return nil, ierr end
  return p
end

function Instance:_publishStartPayload(payload)
  local ok, err = self:_publish(WorldRooms.TOPIC, "start", payload)
  if ok then
    self.startDirty = false
    self:_recordPublished("start", "rooms/start")
    return true
  end
  self.startDirty = true
  if self:syncEnabled() then
    self:_markDesync("start-publish-failed", err, "start")
  end
  return false
end

function Instance:_hostRecordStart(room, roomSetName, source)
  local name = roomNameOf(room)
  if name == "" then return false end
  if source == "StartNewRun" and self.hostStart ~= nil and self.hostStart.room == name then
    -- ChooseStartingRoom already published this start during the same call.
    return true
  end
  -- New authoritative run/entry generation: drop and invalidate any travel
  -- records from the previous run before publishing this start.
  for rn in pairs(self.hostTravels or {}) do
    self:_invalidate(WorldRooms.TOPIC, self:_travelKey(rn))
  end
  -- Keep the just-created starting room's encounter (orig ChooseStartingRoom
  -- may already have generated and captured it); clear every other room.
  local keepEncounterOrder = {}
  for rn in pairs(self.lastHostEncounters or {}) do
    if rn ~= name then
      self:_invalidate(WorldRooms.TOPIC, self:_encounterKey(rn))
      self.lastHostEncounters[rn] = nil
    end
  end
  for rn in pairs(self.pendingEncounters or {}) do
    if rn ~= name then
      self:_invalidate(WorldRooms.TOPIC, self:_encounterKey(rn))
      self.pendingEncounters[rn] = nil
    end
  end
  if self.lastHostEncounters[name] ~= nil or self.pendingEncounters[name] ~= nil then
    keepEncounterOrder[1] = name
  end
  self.hostTravels = {}
  self.publishedTravel = {}
  self.hostTravelOrder = {}
  self.hostEncounterOrder = keepEncounterOrder
  self.runEpoch = (self.runEpoch or 0) + 1
  self.startRev = (self.startRev or 0) + 1
  local sync = self:_syncModule()
  if sync ~= nil and type(sync.ensureHostInstance) == "function" and self:isHost() then
    pcall(sync.ensureHostInstance, sync, name, "start")
  end
  local payload = { v = 1, kind = "start", rev = self.startRev, run = self.runEpoch, room = name }
  self:_stampInstance(payload, name)
  self:_stampGeneration(payload)
  if type(roomSetName) == "string" and roomSetName ~= "" and #roomSetName <= 96 then
    payload.roomSet = roomSetName
  end
  self.hostStart = payload
  if self:syncEnabled() and self:isHost() then
    return self:_publishStartPayload(payload)
  end
  self.startDirty = true
  return true
end

function Instance:_clientResolveStartRoom(payload, roomSetName)
  local env = self.G
  local roomData = rawget(env, "RoomData")
  local rd = nil
  if type(roomData) == "table" then rd = roomData[payload.room] end
  if rd == nil and type(rawget(env, "RoomSetData")) == "table" then
    local set = env.RoomSetData[roomSetName]
    if type(set) == "table" then rd = set[payload.room] end
  end
  return rd
end

function Instance:_onClientSyncedStart(p)
  self.clientRunGen = p.run
  self.pendingTravel = nil
  self.autoFollowDoor = nil
  self.autoFollowSeq = nil
  self.autoTravelPending = false
  self.followedTravelSeq = {}
  self.consumedTravelSeq = {}
  self:_log("start synced room=" .. tostring(p.room) .. " run=" .. tostring(p.run))
end

function Instance:_waitStartPayload()
  local function accept(p)
    local v, err = self:_validStartPayload(p)
    if not v then return nil, err end
    return v
  end
  return self:_waitGet(WorldRooms.TOPIC, "start", accept, self.waitIters)
end

function Instance:_checkPendingStart()
  local pending = self.pendingStart
  if pending == nil then return end
  if not (self:syncEnabled() and not self:isHost()) then return end
  local p = self:_get(WorldRooms.TOPIC, "start")
  if p == nil then return end
  local valid = self:_validStartPayload(p)
  if not valid then return end
  pending.hostSeen = p.room
  pending.checked = true
  if p.room ~= pending.localRoom then
    self:_markDesync("start-mismatch",
      "host=" .. tostring(p.room) .. " local=" .. tostring(pending.localRoom), "start")
  end
  self.pendingStart = nil
end

-- ---------------------------------------------------------------------------
-- Doors: stable key, host capture and client pre-unlock plan
-- ---------------------------------------------------------------------------
function Instance:_doorLocation(door)
  if type(door) ~= "table" then return nil, nil end
  if finite(door.X) and finite(door.Y) then return door.X, door.Y end
  if type(door.Location) == "table" and finite(door.Location.X) and finite(door.Location.Y) then
    return door.Location.X, door.Location.Y
  end
  if type(door.Position) == "table" and finite(door.Position.X) and finite(door.Position.Y) then
    return door.Position.X, door.Position.Y
  end
  local env = self.G
  local getLoc = type(env) == "table" and rawget(env, "GetLocation") or nil
  if type(getLoc) == "function" and door.ObjectId ~= nil then
    local ok, loc = pcall(getLoc, { Id = door.ObjectId })
    if ok and type(loc) == "table" and finite(loc.X) and finite(loc.Y) then
      return loc.X, loc.Y
    end
  end
  return nil, nil
end

function Instance:_doorKey(door)
  local x, y = self:_doorLocation(door)
  if x ~= nil and y ~= nil then
    return "g:" .. tostring(round10(x)) .. ":" .. tostring(round10(y))
  end
  if type(door) == "table" and door.ObjectId ~= nil then
    return "id:" .. trim(door.ObjectId, 64)
  end
  return nil
end

local function isDefaultExitDoor(door)
  if type(door) ~= "table" then return false end
  -- Only physical default exit doors carry IsDefaultDoor == true. Real
  -- SecretDoor/ShrinePointDoor obstacles leave it nil even after
  -- AssignRoomToExitDoor binds Room and DoUnlockRoomExits sets ReadyToUse.
  return door.IsDefaultDoor == true
end

function Instance:_collectDoorItems(env)
  local offered = type(env) == "table" and rawget(env, "OfferedExitDoors") or nil
  if type(offered) ~= "table" then return {} end
  local items = {}
  for mapKey, door in pairs(offered) do
    -- Only default exit doors belong to the normal exit-door plan.
    if isDefaultExitDoor(door) then
      local key = self:_doorKey(door)
      if key == nil then key = "k:" .. trim(mapKey, 64) end
      items[#items + 1] = {
        door = door, key = key,
        sortKey = key .. "|" .. trim(door.ObjectId, 64),
      }
    end
  end
  table.sort(items, function(a, b)
    if a.sortKey == b.sortKey then return false end
    return a.sortKey < b.sortKey
  end)
  local seen = {}
  for _, item in ipairs(items) do
    local c = (seen[item.key] or 0) + 1
    seen[item.key] = c
    if c > 1 then item.key = item.key .. "#" .. tostring(c) end
  end
  return items
end

function Instance:_buildDoorPayload(run, room)
  local env = self.G
  local cur = type(room) == "table" and room or currentRoom(env)
  local curName = roomNameOf(cur)
  if curName == "" then
    cur = currentRoom(env)
    curName = roomNameOf(cur)
  end
  local items = self:_collectDoorItems(env)
  local doors = {}
  for _, item in ipairs(items) do
    local target = item.door.Room
    if type(target) == "table" then
      local rn = roomNameOf(target)
      if rn ~= "" and #rn <= self.maxRoomName then
        local e = { key = item.key, room = rn }
        if type(target.ChosenRewardType) == "string" and #target.ChosenRewardType <= 96 then
          e.reward = target.ChosenRewardType
        end
        if type(target.ForceLootName) == "string" and #target.ForceLootName <= 160 then
          e.forceLoot = target.ForceLootName
        end
        if type(target.RewardStoreName) == "string" and #target.RewardStoreName <= 96 then
          e.store = target.RewardStoreName
        end
        e.useOptional = target.UseOptionalOverrides == true
        local overrides = {}
        local hasOverrides = false
        if target.RewardOverrides ~= nil then
          local clean, oerr = sanitizeRewardOverrides(target.RewardOverrides)
          if clean ~= nil then
            overrides = clean
            hasOverrides = true
          else
            self:_markDesync("reward-overrides-invalid",
              "room=" .. rn .. " " .. tostring(oerr), "doors")
          end
        end
        e.hasOverrides = hasOverrides
        e.overrides = overrides
        doors[#doors + 1] = e
      end
    end
  end
  if #doors == 0 then return nil, "no-doors" end
  if #doors > WorldRooms.MAX_DOORS then return nil, "too-many-doors" end
  self.doorRev = (self.doorRev or 0) + 1
  local payload = {
    v = 1, kind = "doors", rev = self.doorRev,
    room = curName ~= "" and curName or "unknown",
    doors = doors,
  }
  if self.runEpoch ~= nil then payload.run = self.runEpoch end
  self:_stampInstance(payload, payload.room)
  self:_stampGeneration(payload)
  if type(WorldEncounter) == "table" and type(WorldEncounter.estimateJson) == "function" then
    local bytes = WorldEncounter.estimateJson(payload)
    if bytes > self.maxEventBytes then
      return nil, "too-large", bytes
    end
  end
  return payload
end

function Instance:_publishDoorPayload(payload)
  local ok, err = self:_publish(WorldRooms.TOPIC, "doors", payload)
  if ok then
    self.doorDirty = false
    self:_recordPublished("doors", "rooms/doors")
    return true
  end
  self.doorDirty = true
  if self:syncEnabled() then
    self:_markDesync("doors-publish-failed", err, "doors")
  end
  return false
end

function Instance:_publishDoorsNow(run, room)
  local payload, why, bytes = self:_buildDoorPayload(run, room)
  if payload == nil then
    if why ~= "no-doors" then
      local reason = (why == "too-large" or why == "too-many-doors") and "doors-oversize" or "doors-invalid"
      self:_markDesync(reason, tostring(why) .. (bytes and (" bytes=" .. tostring(bytes)) or ""), "doors")
    end
    return false
  end
  self.hostDoorPlan = payload
  if self:syncEnabled() and self:isHost() then
    return self:_publishDoorPayload(payload)
  end
  self.doorDirty = true
  return true
end

function Instance:_validDoorPayload(payload, expectedRoom)
  if type(payload) ~= "table" then return nil, "not-table" end
  if payload.v ~= 1 or payload.kind ~= "doors" then return nil, "bad-envelope" end
  if type(payload.room) ~= "string" or payload.room == "" or #payload.room > self.maxRoomName then
    return nil, "bad-room"
  end
  if expectedRoom ~= nil and payload.room ~= expectedRoom then
    return nil, "room-mismatch"
  end
  if not finite(payload.rev) or payload.rev < 1 or payload.rev ~= math.floor(payload.rev) then
    return nil, "bad-rev"
  end
  local gok, gerr = self:_validBusGeneration(payload)
  if not gok then return nil, gerr end
  local rok, rerr = self:_validPayloadRun(payload)
  if not rok then return nil, rerr end
  local iok, ierr = self:_validInstanceField(payload, payload.room)
  if not iok then return nil, ierr end
  if type(payload.doors) ~= "table" then return nil, "bad-doors" end
  local n = #payload.doors
  if n < 1 or n > WorldRooms.MAX_DOORS then return nil, "bad-door-count" end
  local out = {}
  for i = 1, n do
    local e = payload.doors[i]
    if type(e) ~= "table" then return nil, "bad-door-entry" end
    if type(e.key) ~= "string" or e.key == "" or #e.key > 180 then return nil, "bad-key" end
    if type(e.room) ~= "string" or e.room == "" or #e.room > self.maxRoomName then
      return nil, "bad-target-room"
    end
    local c = { key = e.key, room = e.room, useOptional = e.useOptional == true }
    if e.reward ~= nil then
      if type(e.reward) ~= "string" or #e.reward > 96 then return nil, "bad-reward" end
      c.reward = e.reward
    end
    if e.forceLoot ~= nil then
      if type(e.forceLoot) ~= "string" or #e.forceLoot > 160 then return nil, "bad-loot" end
      c.forceLoot = e.forceLoot
    end
    if e.store ~= nil then
      if type(e.store) ~= "string" or #e.store > 96 then return nil, "bad-store" end
      c.store = e.store
    end
    local has = e.hasOverrides
    local ov = e.overrides
    local cleanOv = nil
    local ovErr = nil
    if has == nil then
      ovErr = "missing"
    elseif type(has) ~= "boolean" then
      ovErr = "invalid:flag-type"
    elseif ov == nil then
      ovErr = "missing"
    elseif type(ov) ~= "table" then
      ovErr = "invalid:overrides-type"
    else
      local clean, oerr = sanitizeRewardOverrides(ov)
      if clean == nil then
        ovErr = "invalid:" .. tostring(oerr)
      elseif has then
        cleanOv = clean
      elseif next(ov) ~= nil then
        ovErr = "invalid:flag-mismatch"
      end
    end
    c.hasOverrides = has == true
    if cleanOv ~= nil then c.overrides = cleanOv end
    if ovErr ~= nil then c.overridesError = ovErr end
    out[i] = c
  end
  local clean = { v = 1, kind = "doors", rev = payload.rev, room = payload.room, doors = out }
  if payload.inst ~= nil then clean.inst = payload.inst end
  return clean
end

function Instance:_waitDoorPlan(roomName)
  local function accept(p)
    local clean, err = self:_validDoorPayload(p, roomName)
    if not clean then
      if err == "stale-instance" or err == "bad-instance" then
        self:_markDesync("doors-stale-instance", "room=" .. tostring(roomName)
          .. " inst=" .. tostring(type(p) == "table" and p.inst or nil), "rooms/doors")
      end
      return nil, err
    end
    if clean.rev <= (self.consumedDoorRev or 0) then return nil, "stale-rev" end
    return clean
  end
  return self:_waitGet(WorldRooms.TOPIC, "doors", accept, self.waitIters)
end

function Instance:_prepareClientDoorPlan(payload, roomName)
  local env = self.G
  local items = self:_collectDoorItems(env)
  if #items == 0 then return nil, "no-local-doors" end
  local byKey = {}
  for _, e in ipairs(payload.doors) do byKey[e.key] = e end
  local used = {}
  local plan = { entriesByDoor = {}, rev = payload.rev, room = roomName }
  local matched = 0
  local roomData = rawget(env, "RoomData")
  local roomDataTable = type(roomData) == "table"
  for _, item in ipairs(items) do
    local e = byKey[item.key]
    if e ~= nil and not used[e] then
      used[e] = true
    else
      e = nil
    end
    if e ~= nil then
      local dataOk = true
      if roomDataTable and roomData[e.room] == nil then dataOk = false end
      if dataOk then
        item.door.ForceRoomName = e.room
        local existing = item.door.Room
        if type(existing) == "table" and roomNameOf(existing) ~= e.room then
          -- Stale local target: clear so the original creates the host target
          -- via ForceRoomName on this unlock pass.
          item.door.Room = nil
        end
        plan.entriesByDoor[item.door] = e
        matched = matched + 1
      else
        self:_markDesync("door-room-data-missing", "room=" .. tostring(e.room), "doors")
      end
    end
  end
  if matched == 0 then return nil, "no-matching-local-door" end
  if matched < #items then
    self:_markDesync("doors-local-extra", tostring(#items - matched) .. " unmatched local door(s)", "doors")
  end
  if matched < #payload.doors then
    self:_markDesync("doors-host-extra", tostring(#payload.doors - matched) .. " unmatched host door(s)", "doors")
  end
  return plan
end

function Instance:_applyEntryToRoom(room, entry)
  if type(room) ~= "table" or type(entry) ~= "table" then return end
  room.UseOptionalOverrides = entry.useOptional == true
  room.ChosenRewardType = entry.reward
  room.ForceLootName = entry.forceLoot
  if entry.store ~= nil then room.RewardStoreName = entry.store end
  if entry.overridesError ~= nil then
    room.RewardOverrides = nil
    if not entry.overridesErrorLogged then
      entry.overridesErrorLogged = true
      local reason = entry.overridesError == "missing" and "reward-overrides-missing"
        or "reward-overrides-invalid"
      self:_markDesync(reason,
        "room=" .. roomNameOf(room) .. " " .. tostring(entry.overridesError) .. " (applied nil)", "doors")
    end
  elseif entry.hasOverrides == true and type(entry.overrides) == "table" then
    room.RewardOverrides = copyRewardOverrides(entry.overrides)
  else
    room.RewardOverrides = nil
  end
end

-- ---------------------------------------------------------------------------
-- Encounters
-- ---------------------------------------------------------------------------
function Instance:_encounterKey(roomName)
  return "encounter:" .. safeToken(roomName, 48)
end

function Instance:_validEncounterPayload(payload, roomName)
  if type(payload) ~= "table" then return nil, "not-table" end
  if WorldEncounter == nil then return nil, "no-encoder" end
  local iok, ierr = self:_validInstanceField(payload, roomName)
  if not iok then return nil, ierr end
  local clean, verr = WorldEncounter.validatePayload(payload, roomName, { maxBytes = self.maxEventBytes })
  if clean == nil then return nil, verr end
  if payload.inst ~= nil then clean.inst = payload.inst end
  return clean
end

function Instance:_publishEncounterNow(roomName, payload)
  local key = self:_encounterKey(roomName)
  local clean, verr = self:_validEncounterPayload(payload, roomName)
  if clean == nil then
    self.pendingEncounters[roomName] = nil
    if WorldEncounter == nil then
      self:_markDesync("encounter-encoder-missing", encLoadError, key)
    else
      self:_markDesync("encounter-payload-invalid", tostring(verr), key)
    end
    return false
  end
  local canonical = {
    v = 1, kind = "encounter", room = roomName, seq = clean.seq, data = clean.data,
  }
  if clean.core then canonical.core = true end
  if clean.inst ~= nil then canonical.inst = clean.inst end
  local ok, err = self:_publish(WorldRooms.TOPIC, key, canonical)
  if ok then
    self.pendingEncounters[roomName] = nil
    self:_recordPublished("encounter", key)
    return true
  end
  self.pendingEncounters[roomName] = canonical
  if self:syncEnabled() then
    self:_markDesync("encounter-publish-failed", err, key)
  end
  return false
end

function Instance:_hostPublishEncounter(roomName, encounter)
  if type(roomName) ~= "string" or roomName == "" or type(encounter) ~= "table" then
    return false
  end
  if WorldEncounter == nil then
    self:_markDesync("encounter-encoder-missing", encLoadError, self:_encounterKey(roomName))
    return false
  end
  local cap, err, bytes = WorldEncounter.capture(encounter, { maxBytes = WorldEncounter.MAX_BYTES })
  if cap == nil then
    local reason = "encounter-invalid"
    if err == "too-large" then reason = "encounter-oversize" end
    self:_markDesync(reason, tostring(err) .. (bytes and (" bytes=" .. tostring(bytes)) or ""),
      self:_encounterKey(roomName))
    return false
  end
  local seq = (self.encounterSeq or 0) + 1
  self.encounterSeq = seq
  local payload = {
    v = 1, kind = "encounter", room = roomName, seq = seq, data = cap.data,
  }
  if cap.core then payload.core = true end
  self:_stampInstance(payload, roomName)
  local bytesTotal = WorldEncounter.estimateJson(payload)
  if bytesTotal > self.maxEventBytes then
    self:_markDesync("encounter-oversize", "payload bytes=" .. tostring(bytesTotal),
      self:_encounterKey(roomName))
    return false
  end
  local checked, verr = self:_validEncounterPayload(payload, roomName)
  if checked == nil then
    local reason = "encounter-invalid"
    if WorldEncounter == nil then reason = "encounter-encoder-missing" end
    self:_markDesync(reason, tostring(verr), self:_encounterKey(roomName))
    return false
  end
  local canonical = {
    v = 1, kind = "encounter", room = roomName, seq = checked.seq, data = checked.data,
  }
  if checked.core then canonical.core = true end
  if checked.inst ~= nil then canonical.inst = checked.inst end
  self.lastHostEncounters[roomName] = canonical
  self:_rememberHostKey("encounter", roomName)
  if self:syncEnabled() and self:isHost() then
    return self:_publishEncounterNow(roomName, canonical)
  end
  self.pendingEncounters[roomName] = canonical
  return true
end

function Instance:_waitEncounter(roomName)
  local function accept(p)
    local clean, err = self:_validEncounterPayload(p, roomName)
    if not clean then return nil, err end
    if clean.seq <= (self.consumedEncSeq[roomName] or 0) then return nil, "stale-seq" end
    return clean
  end
  return self:_waitGet(WorldRooms.TOPIC, self:_encounterKey(roomName), accept, self.waitIters)
end

function Instance:_clientApplyEncounterData(encounter, roomName, clean)
  local key = self:_encounterKey(roomName)
  local ok, result = WorldEncounter.apply(encounter, clean.data)
  if not ok then
    self:_markDesync("encounter-incompatible", tostring(result), key)
    return false
  end
  self.consumedEncSeq[roomName] = clean.seq
  self.lastAppliedEncounters[roomName] = {
    seq = clean.seq, table = encounter, summary = result,
  }
  self.currentAppliedTable = encounter
  self.currentAppliedRoom = roomName
  self.lastAppliedSummary = result
  self:_recordSynced("encounter", key)
  return true
end

-- ---------------------------------------------------------------------------
-- Travel: host's actual door choice, visitors follow through the real
-- AttemptUseDoor/LeaveRoom path once their room is clear and the door is ready.
-- ---------------------------------------------------------------------------
function Instance:_travelKey(roomName)
  return "travel:" .. safeToken(roomName, 48)
end

function Instance:_validTravelPayload(payload, expectedRoom)
  if type(payload) ~= "table" then return nil, "not-table" end
  if payload.v ~= 1 or payload.kind ~= "travel" then return nil, "bad-envelope" end
  if not finite(payload.seq) or payload.seq < 1 or payload.seq ~= math.floor(payload.seq) then
    return nil, "bad-seq"
  end
  if type(payload.room) ~= "string" or payload.room == "" or #payload.room > self.maxRoomName then
    return nil, "bad-room"
  end
  if expectedRoom ~= nil and payload.room ~= expectedRoom then return nil, "room-mismatch" end
  if type(payload.target) ~= "string" or payload.target == "" or #payload.target > self.maxRoomName then
    return nil, "bad-target"
  end
  if type(payload.doorKey) ~= "string" or payload.doorKey == "" or #payload.doorKey > 180 then
    return nil, "bad-door-key"
  end
  local gok, gerr = self:_validBusGeneration(payload)
  if not gok then return nil, gerr end
  local rok, rerr = self:_validPayloadRun(payload)
  if not rok then return nil, rerr end
  local iok, ierr = self:_validInstanceField(payload, payload.room)
  if not iok then return nil, ierr end
  local clean = {
    v = 1, kind = "travel", seq = payload.seq, room = payload.room,
    target = payload.target, doorKey = payload.doorKey,
  }
  if payload.inst ~= nil then clean.inst = payload.inst end
  if payload.flip ~= nil then
    if type(payload.flip) ~= "boolean" then return nil, "bad-flip" end
    clean.flip = payload.flip
  end
  return clean
end

function Instance:_publishTravelPayload(fromRoom, payload)
  local key = self:_travelKey(fromRoom)
  local ok, err = self:_publish(WorldRooms.TOPIC, key, payload)
  if ok then
    self.publishedTravel[fromRoom] = payload.seq
    self:_recordPublished("travel", key)
    return true
  end
  self.publishedTravel[fromRoom] = nil
  if self:syncEnabled() then
    self:_markDesync("travel-publish-failed", tostring(err), key)
  end
  return false
end

function Instance:_hostPublishTravel(run, door, flip, sourceRoom, targetRoom)
  local runTable = run or rawget(self.G, "CurrentRun")
  local fromName = type(sourceRoom) == "string" and sourceRoom or ""
  if fromName == "" then fromName = roomNameOf(type(runTable) == "table" and runTable.CurrentRoom or nil) end
  if fromName == "" then fromName = roomNameOf(currentRoom(self.G)) end
  local target = type(targetRoom) == "string" and targetRoom or roomNameOf(door and door.Room)
  if fromName == "" or target == "" then return false end
  if #fromName > self.maxRoomName or #target > self.maxRoomName then return false end
  local dk = self:_doorKey(door)
  if dk == nil and type(door) == "table" and door.ObjectId ~= nil then
    dk = "id:" .. trim(door.ObjectId, 64)
  end
  if dk == nil or dk == "" then return false end
  if #dk > 180 then dk = dk:sub(1, 180) end
  self.travelSeq = (self.travelSeq or 0) + 1
  local payload = {
    v = 1, kind = "travel", seq = self.travelSeq,
    room = fromName, target = target, doorKey = dk,
    run = self.runEpoch,
  }
  if type(flip) == "boolean" then payload.flip = flip end
  self:_stampInstance(payload, fromName)
  self:_stampGeneration(payload)
  self.hostTravels[fromName] = payload
  self.lastTravel = payload
  self:_rememberHostKey("travel", fromName)
  if self:syncEnabled() and self:isHost() then
    return self:_publishTravelPayload(fromName, payload)
  end
  return true
end

function Instance:_waitTravelForRoom(roomName)
  local function accept(p)
    local c, e = self:_validTravelPayload(p, roomName)
    if not c then return nil, e end
    if c.seq <= (self.followedTravelSeq[roomName] or 0) then return nil, "stale-seq" end
    return c
  end
  return self:_waitGet(WorldRooms.TOPIC, self:_travelKey(roomName), accept, self.waitIters)
end

function Instance:_findHostTravelDoor(clean)
  local items = self:_collectDoorItems(self.G)
  for _, item in ipairs(items) do
    if item.key == clean.doorKey then return item, "key" end
  end
  local match, count = nil, 0
  for _, item in ipairs(items) do
    local rn = roomNameOf(item.door.Room)
    if rn == clean.target or item.door.ForceRoomName == clean.target then
      match = item
      count = count + 1
    end
  end
  if count == 1 then return match, "target" end
  if count == 0 then return nil, "no-door-for-key-or-target" end
  return nil, "ambiguous-target"
end

function Instance:_isExitDoor(door)
  local items = self:_collectDoorItems(self.G)
  for _, item in ipairs(items) do
    if item.door == door then return true end
  end
  return false
end

function Instance:_travelForClientRoom(fromName)
  local p = self:_get(WorldRooms.TOPIC, self:_travelKey(fromName))
  if p == nil then return nil end
  return self:_validTravelPayload(p, fromName)
end

-- Runs in client LeaveRoom after the real transition has happened; records
-- the followed host travel and flags a locally chosen wrong room.
function Instance:_clientRecordLeave(run, door, fromName)
  local G = self.G
  if type(fromName) ~= "string" or fromName == "" then
    local runTable = run or rawget(G, "CurrentRun")
    fromName = roomNameOf(type(runTable) == "table" and runTable.CurrentRoom or nil)
  end
  if fromName == "" then fromName = roomNameOf(currentRoom(G)) end
  local target = roomNameOf(door and door.Room)
  if fromName == "" then return end
  local key = self:_travelKey(fromName)
  local raw = self:_get(WorldRooms.TOPIC, key)
  if raw == nil then return end
  local clean, verr = self:_validTravelPayload(raw, fromName)
  if clean == nil then
    self:_markDesync("travel-incompatible", tostring(verr), key)
    return
  end
  if target == clean.target then
    if clean.seq > (self.followedTravelSeq[fromName] or 0) then
      self.followedTravelSeq[fromName] = clean.seq
      self.consumedTravelSeq[fromName] = clean.seq
      if self.pendingTravel ~= nil and self.pendingTravel.seq == clean.seq then
        self.pendingTravel = nil
      end
      self.lastFollowedTravel = {
        room = fromName, target = target, doorKey = clean.doorKey, seq = clean.seq,
      }
      self:_clearRecoveredTravelDesync()
      self:_log("travel followed room=" .. fromName .. " target=" .. target ..
        " seq=" .. tostring(clean.seq))
      self:_recordSynced("travel", key)
      self.arrivalPending = true
      self.arrivalWaitTicks = 0
      self.lastArrivalWait = { reason = "awaiting-instance", room = target }
      self._arrivalWarned = nil
      local sync = self:_syncModule()
      if sync ~= nil and type(sync.noteClientTravelCommitted) == "function" then
        local ok, err = pcall(sync.noteClientTravelCommitted, sync, target, clean.seq)
        if not ok then self:_log("client travel note error: " .. tostring(err)) end
      end
    end
  else
    self:_markDesync("travel-wrong-door",
      "host=" .. clean.target .. " used=" .. tostring(target), key)
  end
end

-- Client mirror alignment: the host has already chosen the room flip. Never
-- edit ExitDirection/EntranceDirection (SaveCheckpoint runs before LeaveRoom
-- returns and reads room state) and never replace the global RNG. Align only
-- the target room's Flipped after vanilla computed it and before history/save
-- or LoadMap consumes it. Safe/no-op outside an authoritative client travel.
function Instance:_alignPendingClientFlip(stage)
  local pending = self._pendingClientFlip
  if type(pending) ~= "table" then return false end
  local room = pending.targetRoom
  if type(room) ~= "table" or roomNameOf(room) ~= pending.targetName then
    return false
  end
  room.Flipped = pending.flip == true
  if type(pending.aligned) ~= "table" then pending.aligned = {} end
  if pending.lastStage ~= stage then
    pending.lastStage = stage
    pending.aligned[#pending.aligned + 1] = stage
  end
  self.lastClientFlipAlign = {
    room = pending.targetName, flip = pending.flip == true,
    seq = pending.seq, from = pending.fromName, stage = stage,
  }
  return true
end

-- Called from update on the visitor: waits for the visitor's own room to be
-- cleared and its real door ReadyToUse, then invokes the real AttemptUseDoor.
-- No direct CurrentRoom assignment and no map load bypass.
function Instance:_checkAutoTravel()
  if not (self:syncEnabled() and not self:isHost()) then return end
  local G = self.G
  local room = currentRoom(G)
  local fromName = roomNameOf(room)
  if fromName == "" then return end
  local key = self:_travelKey(fromName)
  local rawPayload = self:_get(WorldRooms.TOPIC, key)
  if rawPayload == nil then return end
  local clean, why = self:_validTravelPayload(rawPayload, fromName)
  if clean == nil then
    self:_markDesync("travel-incompatible", tostring(why), key)
    return
  end
  if clean.seq <= (self.followedTravelSeq[fromName] or 0) then
    if self.pendingTravel ~= nil and self.pendingTravel.seq <= (self.followedTravelSeq[fromName] or 0) then
      self.pendingTravel = nil
    end
    return
  end
  local pending = self.pendingTravel
  if pending ~= nil and (pending.seq ~= clean.seq or pending.room ~= fromName) then
    pending = nil
    self.pendingTravel = nil
  end
  -- Never mutate the current plan while a scheduled use is in flight. The
  -- callback re-validates its door before calling AttemptUseDoor.
  if self.autoTravelPending then return end

  -- Resolve against the live OfferedExitDoors on every update. A visitor door
  -- list can appear late or be rebuilt after travel arrives; a late/rebuilt
  -- door must be picked up instead of latching a stale table or blocked flag.
  local item, reason = self:_findHostTravelDoor(clean)
  if item == nil then
    if pending == nil then
      pending = {
        seq = clean.seq, room = fromName, doorKey = clean.doorKey,
        target = clean.target, attempts = 0, ticks = 0, missingTicks = 0,
      }
    end
    pending.door = nil
    pending.missingTicks = (pending.missingTicks or 0) + 1
    pending.unboundTicks = 0
    self.pendingTravel = pending
    if pending.missingTicks >= (WorldRooms.DOOR_WAIT_TICKS or 50) then
      pending.reason = "missing"
      if not pending.missingMarked then
        pending.missingMarked = true
        self:_markDesync("travel-door-missing", tostring(reason), key)
      end
    end
    return
  end
  local target = roomNameOf(item.door.Room)
  if target == "" then
    -- Visitor's own room has not unlocked yet (physical door is known by
    -- stable key but AssignRoomToExitDoor has not run). Keep waiting; when
    -- this door (or a rebuilt replacement) binds, resolution re-runs below.
    if pending == nil or pending.door ~= item.door then
      pending = {
        seq = clean.seq, room = fromName, doorKey = clean.doorKey,
        target = clean.target, attempts = 0, ticks = 0, unboundTicks = 0,
      }
    end
    pending.door = item.door
    pending.missingTicks = 0
    pending.unboundTicks = (pending.unboundTicks or 0) + 1
    self.pendingTravel = pending
    if pending.unboundTicks >= (WorldRooms.DOOR_WAIT_TICKS or 50) then
      pending.reason = "unbound"
      if not pending.unboundMarked then
        pending.unboundMarked = true
        self:_markDesync("travel-door-unbound", "local door Room is still unassigned", key)
      end
    end
    return
  end
  if not self:_isLocalKnownRoom(clean.target) then
    self:_markDesync("travel-target-invalid", clean.target, key)
    self.pendingTravel = {
      seq = clean.seq, room = fromName, doorKey = clean.doorKey,
      target = clean.target, blocked = true, reason = "invalid",
    }
    return
  end
  if target ~= clean.target then
    self:_markDesync("travel-target-mismatch",
      "host=" .. clean.target .. " local=" .. tostring(target), key)
    self.pendingTravel = {
      seq = clean.seq, room = fromName, doorKey = clean.doorKey,
      target = clean.target, blocked = true, reason = "mismatch",
    }
    return
  end
  local localWait = pending ~= nil and (pending.reason == "missing"
    or pending.reason == "unbound" or pending.door == nil
    or roomNameOf(pending.door.Room) == "")
  if pending == nil or pending.door ~= item.door or localWait then
    -- First usable door, a rebuilt door table, or recovery from local
    -- missing/unbound wait: start a fresh bounded retry state for this door.
    pending = {
      seq = clean.seq, room = fromName, doorKey = clean.doorKey, target = clean.target,
      door = item.door, attempts = 0, ticks = 0, missingTicks = 0, unboundTicks = 0,
    }
    self.pendingTravel = pending
  end
  if pending.blocked then return end
  local door = pending.door
  if type(door) ~= "table" or door.ReadyToUse ~= true then return end
  local readyFn = rawget(G, "CheckRoomExitsReady")
  if type(readyFn) == "function" then
    local ok, ready = pcall(readyFn, room)
    if not ok or not ready then return end
  end
  local useFn = rawget(G, "AttemptUseDoor")
  if type(useFn) ~= "function" then
    -- API absence is a local recoverable state (tests/loading can reveal the
    -- globals late). Degrade once but keep the pending alive; do not latch a
    -- terminal block or invoke any alternate path.
    if not pending.attemptApiMarked then
      pending.attemptApiMarked = true
      self:_markDesync("travel-attempt-api-missing", "AttemptUseDoor missing", key)
    end
    return
  end
  local threadFn = rawget(G, "thread")
  if type(threadFn) ~= "function" then
    -- Never invoke a yield-capable flow inline from update(). The real game
    -- always provides thread(); if absent, wait for it to appear.
    pending.threadWaitTicks = (pending.threadWaitTicks or 0) + 1
    pending.ticks = 0
    if pending.threadWaitTicks >= (WorldRooms.THREAD_WAIT_TICKS or 50)
      and not pending.threadMarked then
      pending.threadMarked = true
      self:_markDesync("travel-thread-api-missing",
        "thread() unavailable; auto-follow not started inline", key)
    end
    return
  end
  pending.ticks = (pending.ticks or 0) + 1
  if pending.attempts > 0 and pending.ticks < 6 then return end
  pending.ticks = 0
  if pending.attempts >= 20 then
    self:_markDesync("travel-use-failed", "AttemptUseDoor made no progress", key)
    pending.blocked = true
    return
  end
  pending.attempts = pending.attempts + 1
  self.autoFollowDoor = door
  self.autoFollowSeq = clean.seq
  self.autoTravelPending = true
  local function clearAuto()
    if self.autoFollowDoor == door then
      self.autoFollowDoor = nil
      self.autoFollowSeq = nil
    end
    self.autoTravelPending = false
  end
  local function runAuto()
    -- Disconnect/offline while the scheduled call was pending: leave the wait
    -- without touching the door or CurrentRoom; reconnect resumes cleanly.
    if not self:syncEnabled() or self:isHost() then
      clearAuto()
      if self.pendingTravel == pending then self.pendingTravel = nil end
      self:_log("travel auto skipped offline/inactive room=" .. tostring(pending.room))
      return
    end
    if self.pendingTravel ~= pending then
      clearAuto()
      self:_log("travel auto skipped superseded room=" .. tostring(pending.room))
      return
    end
    -- Do not force a transition while loading/dead/UI-blocked; wait for a
    -- later update to re-check real room-exit readiness.
    local nowRoom = currentRoom(G)
    local readyFn2 = rawget(G, "CheckRoomExitsReady")
    local readyNow = true
    if type(readyFn2) == "function" then
      local rok, rres = pcall(readyFn2, nowRoom)
      readyNow = rok and rres == true
    end
    if roomNameOf(nowRoom) ~= pending.room or readyNow ~= true
      or type(door) ~= "table" or door.ReadyToUse ~= true then
      clearAuto()
      if self.pendingTravel == pending then self.pendingTravel = nil end
      self:_log("travel auto deferred not-ready/dead/loading room=" .. tostring(pending.room))
      return
    end
    -- A door list may be rebuilt while this callback waits for its thread;
    -- never use a detached table. Clear the plan so the next update resolves
    -- the current live door and starts a fresh bounded attempt.
    local currentItem = self:_findHostTravelDoor(clean)
    if currentItem == nil or currentItem.door ~= door
      or roomNameOf(door.Room) ~= clean.target then
      clearAuto()
      if self.pendingTravel == pending then self.pendingTravel = nil end
      self:_log("travel auto deferred door-rebuilt room=" .. tostring(pending.room))
      return
    end
    self:_log("travel auto use room=" .. tostring(pending.room) ..
      " target=" .. tostring(pending.target) .. " key=" .. tostring(key))
    -- Direct call inside the game thread: AttemptUseDoor/LeaveRoomPresentation
    -- may yield via wait(); no pcall wrapper around the yielding flow.
    useFn(door)
    clearAuto()
  end
  -- Schedule through game thread() so yielding stays inside a coroutine.
  local ok, err = pcall(threadFn, runAuto)
  if not ok then
    self.autoTravelPending = false
    self.autoFollowDoor = nil
    self.autoFollowSeq = nil
    self:_markDesync("travel-thread-error", tostring(err), key)
    pending.blocked = true
  end
end

-- ---------------------------------------------------------------------------
-- Hooks
-- ---------------------------------------------------------------------------
function Instance:_bindGlobal(name, makeWrapper, owner)
  if self.hooks[name] ~= nil then return true end
  local G = self.G
  local cur = rawget(G, name)
  if type(cur) ~= "function" then return false end
  local wrapper = makeWrapper(owner, cur)
  if type(wrapper) ~= "function" then return false end
  rawset(G, name, wrapper)
  self.hooks[name] = { orig = cur, wrapper = wrapper }
  self:_log("hook installed: " .. name)
  return true
end

function Instance:_installFlipHooks()
  self._flipHookDepth = (self._flipHookDepth or 0) + 1
  if self._flipHookDepth > 1 then return end
  for _, hookName in ipairs({ "UpdateRunHistoryCache", "RandomSetNextInitSeed",
      "SaveCheckpoint", "LoadMap" }) do
    if self.hooks[hookName] == nil then
      local stage = hookName
      self:_bindGlobal(stage, function(inst, orig)
        return function(...)
          inst:_alignPendingClientFlip(stage)
          return orig(...)
        end
      end, self)
    end
  end
end

function Instance:_uninstallFlipHooks()
  local depth = self._flipHookDepth or 0
  if depth <= 0 then return end
  depth = depth - 1
  self._flipHookDepth = depth
  if depth > 0 then return end
  local G = self.G
  for _, hookName in ipairs({ "UpdateRunHistoryCache", "RandomSetNextInitSeed",
      "SaveCheckpoint", "LoadMap" }) do
    local h = self.hooks[hookName]
    if h ~= nil then
      if rawget(G, hookName) == h.wrapper then
        rawset(G, hookName, h.orig)
      else
        self:_log("hook not restored (wrapped by another mod): " .. hookName)
      end
      self.hooks[hookName] = nil
    end
  end
end

function Instance:_ensureHooks()
  if self.closed then return end
  if self.hooks["ChooseStartingRoom"] == nil then
    self:_bindGlobal("ChooseStartingRoom", function(inst, orig)
      return function(run, roomSetName, ...)
        if not inst:syncEnabled() then return orig(run, roomSetName, ...) end
        if inst:isHost() then
          local room = orig(run, roomSetName, ...)
          local ok, err = pcall(inst._hostRecordStart, inst, room, roomSetName, "ChooseStartingRoom")
          if not ok then inst:_log("start publish error: " .. tostring(err)) end
          return room
        end
        local applied, payload = false, nil
        local p, why = inst:_waitStartPayload()
        if p ~= nil then
          local rd = inst:_clientResolveStartRoom(p, roomSetName)
          if rd ~= nil and type(inst.G.CreateRoom) == "function" then
            inst.pendingStart = nil
            inst.lastStart = { room = p.room, localRoom = p.room, rev = p.rev, run = p.run, host = true }
            inst:_onClientSyncedStart(p)
            inst:_recordSynced("start", "rooms/start")
            return inst.G.CreateRoom(rd)
          end
          inst:_markDesync("start-room-data-missing", "room=" .. tostring(p.room), "start")
        else
          inst:_markDesync("start-missing", tostring(why or "no-host-start"), "start")
        end
        local room = orig(run, roomSetName, ...)
        local localName = roomNameOf(room)
        inst.pendingStart = { localRoom = localName, roomSet = roomSetName }
        return room
      end
    end, self)
  end

  if self.hooks["StartNewRun"] == nil then
    self:_bindGlobal("StartNewRun", function(inst, orig)
      return function(prevRun, args, ...)
        local res = orig(prevRun, args, ...)
        if not inst:syncEnabled() then return res end
        if inst:isHost() then
          local room = currentRoom(inst.G)
          if type(room) ~= "table" and type(res) == "table" then
            room = res.CurrentRoom
          end
          if type(room) == "table" then
            local ok, err = pcall(inst._hostRecordStart, inst, room,
              type(args) == "table" and args.RoomName or nil, "StartNewRun")
            if not ok then inst:_log("start publish error: " .. tostring(err)) end
          end
        else
          local p = inst:_get(WorldRooms.TOPIC, "start")
          local valid = inst:_validStartPayload(p)
          if valid ~= nil then inst.clientRunGen = valid.run end
          local room = currentRoom(inst.G)
          if type(room) ~= "table" and type(res) == "table" then room = res.CurrentRoom end
          local localName = roomNameOf(room)
          if valid and localName ~= "" and localName ~= valid.room then
            inst:_markDesync("start-mismatch",
              "host=" .. tostring(valid.room) .. " local=" .. tostring(localName), "start")
          end
        end
        return res
      end
    end, self)
  end

  if self.hooks["DoUnlockRoomExits"] == nil then
    self:_bindGlobal("DoUnlockRoomExits", function(inst, orig)
      return function(run, room, ...)
        if not inst:syncEnabled() then return orig(run, room, ...) end
        if inst:isHost() then
          local res = pack(orig(run, room, ...))
          local ok, err = pcall(inst._publishDoorsNow, inst, run, room)
          if not ok then inst:_log("doors publish error: " .. tostring(err)) end
          return unpack(res, 1, res.n)
        end
        local cur = type(room) == "table" and room or currentRoom(inst.G)
        local curName = roomNameOf(cur)
        if curName == "" then curName = roomNameOf(currentRoom(inst.G)) end
        local payload, why = nil, "no-room"
        if curName ~= "" then
          payload, why = inst:_waitDoorPlan(curName)
        end
        local planApplied = false
        if payload ~= nil then
          local plan, perr = inst:_prepareClientDoorPlan(payload, curName)
          if plan ~= nil then
            inst.clientDoorPlan = plan
            planApplied = true
          else
            inst:_markDesync("doors-incompatible", tostring(perr), "doors")
          end
        else
          inst:_markDesync("doors-missing", tostring(why or "no-host-plan"), "doors")
        end
        local res = pack(orig(run, room, ...))
        inst.clientDoorPlan = nil
        if payload ~= nil then
          inst.consumedDoorRev = payload.rev
          inst.lastDoorPlan = { rev = payload.rev, room = payload.room, count = #payload.doors, applied = planApplied }
          if planApplied then inst:_recordSynced("doors", "rooms/doors") end
        end
        return unpack(res, 1, res.n)
      end
    end, self)
  end

  if self.hooks["ChooseRoomReward"] == nil then
    self:_bindGlobal("ChooseRoomReward", function(inst, orig)
      return function(run, room, rewardStoreName, previouslyChosen, args, ...)
        local plan = inst.clientDoorPlan
        if plan == nil or inst:isHost() then
          return orig(run, room, rewardStoreName, previouslyChosen, args, ...)
        end
        local door = type(args) == "table" and args.Door or nil
        local entry = door and plan.entriesByDoor[door] or nil
        if entry == nil then
          return orig(run, room, rewardStoreName, previouslyChosen, args, ...)
        end
        inst:_applyEntryToRoom(room, entry)
        if entry.store ~= nil then
          -- keep the store used for any still-local code path consistent
          if type(args) == "table" then args.RewardStoreName = entry.store end
        end
        inst.stats.doorRewards = (inst.stats.doorRewards or 0) + 1
        return entry.reward
      end
    end, self)
  end

  if self.hooks["CreateDoorRewardPreview"] == nil then
    self:_bindGlobal("CreateDoorRewardPreview", function(inst, orig)
      return function(door, ...)
        local plan = inst.clientDoorPlan
        if plan ~= nil and not inst:isHost() and type(door) == "table" then
          local entry = plan.entriesByDoor[door]
          if entry ~= nil and type(door.Room) == "table" then
            inst:_applyEntryToRoom(door.Room, entry)
          end
        end
        return orig(door, ...)
      end
    end, self)
  end

  if self.hooks["ChooseEncounter"] == nil then
    self:_bindGlobal("ChooseEncounter", function(inst, orig)
      return function(run, room, ...)
        if not inst:syncEnabled() then return orig(run, room, ...) end
        if inst:isHost() then
          local enc = orig(run, room, ...)
          local rn = roomNameOf(room)
          if rn ~= "" and type(enc) == "table" then
            local ok, err = pcall(inst._hostPublishEncounter, inst, rn, enc)
            if not ok then inst:_log("encounter publish error: " .. tostring(err)) end
          end
          return enc
        end
        local rn = roomNameOf(room)
        if rn == "" then return orig(run, room, ...) end
        local clean, why = inst:_waitEncounter(rn)
        if clean ~= nil and WorldEncounter ~= nil then
          local mat, merr = WorldEncounter.materialize(clean.data)
          if mat ~= nil then
            inst.consumedEncSeq[rn] = clean.seq
            inst.lastAppliedEncounters[rn] = {
              seq = clean.seq, table = mat, summary = clean.summary,
            }
            inst.currentAppliedTable = mat
            inst.currentAppliedRoom = rn
            inst.lastAppliedSummary = clean.summary
            inst:_recordSynced("encounter", inst:_encounterKey(rn))
            return mat
          end
          inst:_markDesync("encounter-incompatible", tostring(merr), inst:_encounterKey(rn))
        else
          inst:_markDesync("encounter-missing", tostring(why or "no-host-encounter"),
            inst:_encounterKey(rn))
        end
        return orig(run, room, ...)
      end
    end, self)
  end

  if self.hooks["LoadSpawnPackages"] == nil then
    self:_bindGlobal("LoadSpawnPackages", function(inst, orig)
      return function(encounter, ...)
        if not inst:syncEnabled() then return orig(encounter, ...) end
        local room = currentRoom(inst.G)
        local rn = roomNameOf(room)
        if inst:isHost() then
          if rn ~= "" and type(encounter) == "table" then
            local ok, err = pcall(inst._hostPublishEncounter, inst, rn, encounter)
            if not ok then inst:_log("encounter publish error: " .. tostring(err)) end
          end
          return orig(encounter, ...)
        end
        if rn == "" or type(encounter) ~= "table" then return orig(encounter, ...) end
        if inst.currentAppliedTable == encounter and inst.currentAppliedRoom == rn then
          -- ChooseEncounter already returned/applied the host encounter.
          return orig(encounter, ...)
        end
        local clean, why = inst:_waitEncounter(rn)
        if clean ~= nil and WorldEncounter ~= nil then
          inst:_clientApplyEncounterData(encounter, rn, clean)
          return orig(encounter, ...)
        end
        inst:_markDesync("encounter-missing", tostring(why or "no-host-encounter"),
          inst:_encounterKey(rn))
        return orig(encounter, ...)
      end
    end, self)
  end

  -- Host: publish the door it actually commits to in LeaveRoom. Client: the
  -- real AttemptUseDoor is restricted/redirected to the host-chosen door and
  -- auto-followed from update via that same real API.
  if self.hooks["LeaveRoom"] == nil then
    self:_bindGlobal("LeaveRoom", function(inst, orig)
      return function(run, door, ...)
        if not inst:syncEnabled() then return orig(run, door, ...) end
        if inst:isHost() then
          local function roomRef()
            local r = type(run) == "table" and run.CurrentRoom or nil
            if r == nil then r = currentRoom(inst.G) end
            return r
          end
          local beforeRef = roomRef()
          local fromName = roomNameOf(beforeRef)
          local targetName = roomNameOf(door and door.Room)
          local res = pack(orig(run, door, ...))
          local afterRef = roomRef()
          local observed = beforeRef ~= nil and afterRef ~= nil and beforeRef ~= afterRef
          local flip = nil
          local nextRoom = type(door) == "table" and door.Room or nil
          if type(nextRoom) == "table" and type(nextRoom.Flipped) == "boolean" then
            flip = nextRoom.Flipped
          end
          local ok, err = pcall(inst._hostPublishTravel, inst, run, door, flip, fromName, targetName)
          if not ok then inst:_log("travel publish error: " .. tostring(err)) end
          local sync = inst:_syncModule()
          if sync ~= nil and type(sync.noteHostTravelCommitted) == "function" then
            local nok, nerr = pcall(sync.noteHostTravelCommitted, sync, fromName,
              targetName, inst.travelSeq, observed)
            if not nok then inst:_log("host travel note error: " .. tostring(nerr)) end
          end
          return unpack(res, 1, res.n)
        end
        local beforeRoom = currentRoom(inst.G)
        local fromBefore = roomNameOf(beforeRoom)
        local previousPendingFlip = inst._pendingClientFlip
        local pendingFlip = nil
        local rawTravel = inst:_get(WorldRooms.TOPIC, inst:_travelKey(fromBefore))
        if type(rawTravel) == "table" then
          local clean = inst:_validTravelPayload(rawTravel, fromBefore)
          local nextRoom = type(door) == "table" and door.Room or nil
          if clean ~= nil and type(clean.flip) == "boolean"
              and clean.target == roomNameOf(nextRoom)
              and type(beforeRoom) == "table" and type(nextRoom) == "table" then
            -- Only remember the host's authoritative result when this real
            -- local door leads to the host's exact target. Room direction
            -- fields and RandomChance stay completely untouched; short-lived
            -- hooks align targetRoom.Flipped inside vanilla after it is
            -- determined and before checkpoint save / LoadMap. Old packets
            -- without flip keep original fields and vanilla fallback.
            inst:_installFlipHooks()
            pendingFlip = {
              targetRoom = nextRoom, targetName = roomNameOf(nextRoom),
              fromRoom = beforeRoom, fromName = fromBefore,
              flip = clean.flip == true, seq = clean.seq, aligned = {},
            }
            inst._pendingClientFlip = pendingFlip
          end
        end
        local callArgs = table.pack(...)
        local callRes = pack(pcall(function()
          return orig(run, door, table.unpack(callArgs, 1, callArgs.n))
        end))
        if pendingFlip ~= nil then
          pcall(inst._alignPendingClientFlip, inst, "leave-return")
          if inst._pendingClientFlip == pendingFlip then
            inst._pendingClientFlip = previousPendingFlip
          end
          pcall(inst._uninstallFlipHooks, inst)
        end
        if not callRes[1] then error(callRes[2], 0) end
        local res = { n = callRes.n - 1 }
        for i = 2, callRes.n do res[i - 1] = callRes[i] end
        local ok, err = pcall(inst._clientRecordLeave, inst, run, door, fromBefore)
        if not ok then inst:_log("travel record error: " .. tostring(err)) end
        return unpack(res, 1, res.n)
      end
    end, self)
  end

  if self.hooks["AttemptUseDoor"] == nil then
    self:_bindGlobal("AttemptUseDoor", function(inst, orig)
      return function(door)
        if not inst:syncEnabled() or inst:isHost() then return orig(door) end
        if type(door) ~= "table" then return orig(door) end
        if inst.autoFollowDoor == door then return orig(door) end
        if not inst:_isExitDoor(door) then return orig(door) end
        local G = inst.G
        local room = currentRoom(G)
        local fromName = roomNameOf(room)
        if fromName == "" then
          inst:_markDesync("travel-no-local-room", "attempted exit door without room", "rooms")
          return false
        end
        if door.ReadyToUse ~= true then
          -- Premature visitor door use is intercepted; never falls through to orig.
          return false
        end
        local key = inst:_travelKey(fromName)
        local rawPayload = inst:_get(WorldRooms.TOPIC, key)
        local valid, verr = nil, nil
        local noPayload = rawPayload == nil
        if not noPayload then
          local c, e = inst:_validTravelPayload(rawPayload, fromName)
          verr = e
          if c ~= nil and c.seq > (inst.followedTravelSeq[fromName] or 0) then
            valid = c
          else
            verr = c ~= nil and "stale-seq" or e
          end
        end
        if valid == nil and rawPayload ~= nil and verr ~= "stale-seq" then
          inst:_markDesync("travel-incompatible", tostring(verr), key)
          return false
        end
        if valid == nil then
          local c, why = inst:_waitTravelForRoom(fromName)
          if c == nil then
            if why ~= "stale-seq" then
              inst:_markDesync("travel-missing", tostring(why or "no-host-travel"), key)
            end
            return false
          end
          valid = c
        end
        local item, reason = inst:_findHostTravelDoor(valid)
        if item == nil then
          inst:_markDesync("travel-door-missing", tostring(reason), key)
          return false
        end
        if not inst:_isLocalKnownRoom(valid.target) then
          inst:_markDesync("travel-target-invalid", tostring(valid.target), key)
          return false
        end
        local target = roomNameOf(item.door.Room)
        if target ~= valid.target then
          inst:_markDesync("travel-target-mismatch",
            "host=" .. valid.target .. " local=" .. tostring(target), key)
          return false
        end
        if item.door.ReadyToUse ~= true then
          inst:_markDesync("travel-door-not-ready", "target=" .. valid.target, key)
          return false
        end
        return orig(item.door)
      end
    end, self)
  end
end

-- ---------------------------------------------------------------------------
-- Training ground dummy visibility (RoomPreRun)
-- ---------------------------------------------------------------------------
-- This is deliberately not a general entity sync. The host only announces
-- the real local TrainingMelee dummy already standing in its own RoomPreRun.
-- A client never receives ids or spawn instructions from the wire: it either
-- already has its own live dummy, activates its own legal pre-placed local
-- dummy through the original RoomEvents.ActivatePrePlaced LegalTypes path
-- after the original IsActivationEligible check, or exposes a read-only
-- projected target through getTrainingTarget() while it cannot activate.
local function trainingNumberInRange(n, min, max)
  return finite(n) and n >= min and n <= max
end

function Instance:_trainingLog(reason, detail, nowMs)
  nowMs = nowMs or self.lastUpdate or 0
  if not finite(nowMs) then nowMs = 0 end
  reason = tostring(reason or "unknown")
  self.trainingLogAt = self.trainingLogAt or {}
  local last = self.trainingLogAt[reason]
  local interval = WorldRooms.TRAINING_LOG_INTERVAL_MS or 4000
  if last ~= nil and nowMs >= last and nowMs - last < interval then return false end
  self.trainingLogAt[reason] = nowMs
  self.trainingLogCount = self.trainingLogCount or 0
  if self.trainingLogCount >= 48 then return false end
  self.trainingLogCount = self.trainingLogCount + 1
  self.trainingLastLogReason = reason
  self:_log("training-dummy " .. reason
    .. (detail and (" (" .. tostring(detail) .. ")") or ""))
  return true
end

function Instance:_trainingOnStop(reason, nowMs)
  if self:isHost() then
    return self:_hostTrainingClear(reason, nowMs)
  end
  self:_trainingResetLocal(reason)
  return false
end

function Instance:_trainingResetLocal(reason)
  self.trainingToken = nil
  self.trainingLocalPresent = nil
  self.trainingRemote = nil
  self.trainingHadAlive = nil
  self.trainingBlockedUntil = nil
  self.trainingAttemptedToken = nil
  self.trainingActivationCalls = 0
  self.trainingNextActivateCheckAt = nil
  self.trainingLastActivateError = nil
  self.trainingResetReason = tostring(reason or "")
end

function Instance:_trainingLocalState()
  local state = { alive = false, dying = false, info = nil, deadCount = 0 }
  local G = self.G
  if type(G) ~= "table" then return state end
  local ae = rawget(G, "ActiveEnemies")
  local enemies = nil
  if type(ae) == "table" then
    enemies = ae
  elseif type(ae) == "function" then
    local ok, res = pcall(ae)
    if not ok or type(res) ~= "table" then ok, res = pcall(ae, G) end
    if ok and type(res) == "table" then enemies = res end
  end
  if type(enemies) ~= "table" then return state end

  local gl = lookupGlobal(G, "GetLocation")
  local aliveEntries = {}
  for k, e in pairs(enemies) do
    if type(e) == "table" and e.Name == WorldRooms.TRAINING_TYPE then
      local id = e.ObjectId
      if id == nil then id = k end
      local hp = e.Health
      if not finite(hp) then hp = e.health end
      local dead = e.IsDead == true or e.IsAlive == false
        or (finite(hp) and hp <= 0)
      if dead then
        state.dying = true
        state.deadCount = state.deadCount + 1
        local rd = e.RespawnDelay
        if finite(rd) and rd > 0 and (not state.respawnDelay or rd > state.respawnDelay) then
          state.respawnDelay = rd
        end
      else
        aliveEntries[#aliveEntries + 1] = { id = id, enemy = e, hp = hp }
      end
    end
  end
  if #aliveEntries == 0 then return state end
  state.alive = true
  table.sort(aliveEntries, function(a, b) return tostring(a.id) < tostring(b.id) end)
  for _, ent in ipairs(aliveEntries) do
    if state.info == nil then
      local e = ent.enemy
      local x, y = nil, nil
      if type(gl) == "function" then
        -- Real API / Sync contract: {Id=id}. Never fall back to a raw id or
        -- to enemy X/Y fields: a missing location means no training position.
        local ok, loc = pcall(gl, { Id = ent.id })
        if ok and type(loc) == "table" then
          x = loc.X
          if x == nil then x = loc.x end
          y = loc.Y
          if y == nil then y = loc.y end
        end
      end
      local hp = ent.hp
      if not finite(hp) then hp = e.Health end
      if not finite(hp) then hp = e.health end
      local maxHp = e.MaxHealth
      if not finite(maxHp) then maxHp = e.maxHealth end
      if finite(x) and finite(y) and finite(hp) and finite(maxHp) then
        state.info = { x = x, y = y, hp = hp, maxHp = maxHp }
      end
    end
  end
  return state
end

-- Strict training-room context: both the local map name and CurrentRoom
-- must agree on RoomPreRun, the map must not be loading/paused, the hero is
-- not in death handling, and a real confirmed room instance must exist.
function Instance:_trainingRoomContext()
  local rt = self.rt
  if type(rt) == "table" and rt.inMap == false then return nil, "loading" end
  if type(rt) == "table" and type(rt.phase) == "string"
      and rt.phase ~= "ready" then
    return nil, "phase-" .. rt.phase
  end
  local sync = self:_syncModule()
  if sync ~= nil and type(sync.opts) == "table" and type(sync.opts.paused) == "function" then
    local pok, paused = pcall(sync.opts.paused)
    if pok and paused == true then return nil, "paused" end
  end
  local G = self.G
  if type(G) ~= "table" then return nil, "no-game" end
  local run = rawget(G, "CurrentRun")
  if type(run) ~= "table" then return nil, "no-run" end
  local hero = run.Hero
  local mapName = actualMapName(G)
  local proven = provenTrainingMap(G, mapName)
  if type(hero) == "table" then
    if hero.HandlingDeath == true then return nil, "hero-death" end
    if hero.IsDead == true then
      -- RoomPreRun keeps Hero.IsDead=true with live health after a death-loop
      -- transition, so the death flag alone is not a real death there. A
      -- proven training map with positive health is live; missing health or
      -- zero health keeps the conservative hero-death gate.
      local okHealth, health = pcall(function() return hero.Health end)
      local live = proven and okHealth and type(health) == "number" and health > 0
      if not live then return nil, "hero-death" end
    end
  end
  local curName = roomNameOf(run.CurrentRoom)
  local localRoom = nil
  if proven then
    -- DeathLoop moves CurrentDeathAreaRoom to DeathLoopData.RoomPreRun before
    -- the training room is built, while CurrentRun.CurrentRoom can stay nil or
    -- be the previous battle room. Use the actual map for this one room only.
    localRoom = WorldRooms.TRAINING_ROOM
  else
    -- Original conservative check for every non-provable case: never invent
    -- a room from a missing CurrentRoom or a lone map name.
    if curName == "" then return nil, "no-local-room" end
    if mapName ~= "" and mapName ~= curName then
      return nil, "room-transition"
    end
    localRoom = curName
    if localRoom ~= WorldRooms.TRAINING_ROOM then return nil, "not-training-room" end
  end
  if localRoom == "" then return nil, "no-local-room" end
  if localRoom ~= WorldRooms.TRAINING_ROOM then return nil, "not-training-room" end
  local ready, why = self:_localArrivalReady()
  if not ready then return nil, why or "not-ready" end
  if self:isHost() then
    local info = self:_hostInstanceInfo()
    if info == nil then return nil, "no-host-instance" end
    if info.room ~= localRoom then return nil, "instance-room-mismatch" end
    return localRoom, nil, info
  end
  local cur = self.currentInstance
  if type(cur) ~= "table" or type(cur.token) ~= "string"
      or cur.room ~= localRoom then
    return nil, "unconfirmed-instance"
  end
  return localRoom, nil, cur
end

function Instance:_validTrainingPayload(payload, localRoom, cur)
  if type(payload) ~= "table" then return nil, "not-table" end
  if payload.v ~= 1 or payload.kind ~= "trainingDummy" then
    return nil, "bad-envelope"
  end
  if payload.present ~= true then return nil, "not-present" end
  if type(payload.room) ~= "string" or payload.room == ""
      or #payload.room > (self.maxRoomName or WorldRooms.MAX_ROOM_NAME) then
    return nil, "bad-room"
  end
  if payload.room ~= localRoom or payload.room ~= WorldRooms.TRAINING_ROOM then
    return nil, "room-mismatch"
  end
  if not trainingNumberInRange(payload.x, -WorldRooms.TRAINING_MAX_COORD,
      WorldRooms.TRAINING_MAX_COORD)
      or not trainingNumberInRange(payload.y, -WorldRooms.TRAINING_MAX_COORD,
      WorldRooms.TRAINING_MAX_COORD) then
    return nil, "bad-position"
  end
  if not trainingNumberInRange(payload.maxHp, 1e-9, WorldRooms.TRAINING_MAX_STAT)
      or not trainingNumberInRange(payload.hp, 0, WorldRooms.TRAINING_MAX_STAT)
      or payload.hp > payload.maxHp + 1e-6 then
    return nil, "bad-health"
  end
  if payload.sid == nil or payload.gen == nil then
    return nil, "missing-generation"
  end
  local gok, gerr = self:_validBusGeneration(payload)
  if not gok then return nil, gerr end
  local rok, rerr = self:_validPayloadRun(payload)
  if not rok then return nil, rerr end
  if payload.inst == nil then return nil, "missing-instance" end
  local iok, ierr = self:_validInstanceField(payload, localRoom)
  if not iok then return nil, ierr end
  cur = cur or self:_currentInstanceInfo()
  if type(cur) ~= "table" or type(cur.token) ~= "string" or cur.room ~= localRoom then
    return nil, "no-current-instance"
  end
  if payload.inst ~= cur.token then return nil, "instance-mismatch" end
  return {
    x = payload.x, y = payload.y, hp = payload.hp, maxHp = payload.maxHp,
    room = localRoom, inst = cur.token, sid = payload.sid, gen = payload.gen,
    run = payload.run,
  }
end

function Instance:_hostTrainingClear(reason, nowMs)
  local had = self.trainingPublishedKey == true
  self.trainingPublishedKey = false
  self.trainingPublishConfirmed = false
  self.trainingPublishedSig = nil
  self.trainingNextPublishAt = nil
  if had then
    self:_invalidate(WorldRooms.TRAINING_TOPIC, WorldRooms.TRAINING_KEY)
    self:_trainingLog("host-clear:" .. tostring(reason or "absent"), nil, nowMs)
  end
  return had
end

function Instance:_hostTrainingTick(nowMs)
  if not finite(nowMs) then nowMs = self.lastUpdate or 0 end
  if not finite(nowMs) then nowMs = 0 end
  local localRoom, why, info = self:_trainingRoomContext()
  if localRoom == nil then
    self:_hostTrainingClear(why == "not-training-room" and "room" or tostring(why), nowMs)
    return
  end
  if type(info) ~= "table" or type(info.token) ~= "string" then
    self:_hostTrainingClear("no-instance", nowMs)
    return
  end
  local state = self:_trainingLocalState()
  if not state.alive or state.info == nil then
    self:_hostTrainingClear(state.dying and "dying" or "absent", nowMs)
    if state.alive and state.info == nil then
      self:_trainingLog("host-invalid-local", "alive dummy lacks finite position/health", nowMs)
    end
    return
  end
  local si = state.info
  if not trainingNumberInRange(si.x, -WorldRooms.TRAINING_MAX_COORD,
        WorldRooms.TRAINING_MAX_COORD)
      or not trainingNumberInRange(si.y, -WorldRooms.TRAINING_MAX_COORD,
        WorldRooms.TRAINING_MAX_COORD)
      or not trainingNumberInRange(si.maxHp, 1e-9, WorldRooms.TRAINING_MAX_STAT)
      or not trainingNumberInRange(si.hp, 0, WorldRooms.TRAINING_MAX_STAT)
      or si.hp > si.maxHp + 1e-6 then
    self:_hostTrainingClear("invalid-local", nowMs)
    self:_trainingLog("host-invalid-local", "values outside bounded range", nowMs)
    return
  end
  local payload = {
    v = 1, kind = "trainingDummy", room = localRoom, present = true,
    x = si.x, y = si.y, hp = si.hp, maxHp = si.maxHp, inst = info.token,
  }
  if self.runEpoch ~= nil then payload.run = self.runEpoch end
  self:_stampGeneration(payload)
  if payload.sid == nil or payload.gen == nil then
    self:_hostTrainingClear("no-generation", nowMs)
    self:_trainingLog("host-no-generation", "world bus generation unavailable", nowMs)
    return
  end
  local sig = table.concat({
    tostring(payload.x), tostring(payload.y), tostring(payload.hp),
    tostring(payload.maxHp), tostring(payload.inst), tostring(payload.sid),
    tostring(payload.gen), tostring(payload.run), payload.room,
  }, "|")
  if self.trainingPublishedKey == true and self.trainingPublishConfirmed == true
      and self.trainingPublishedSig == sig then
    return
  end
  if self.trainingPublishedKey == true
      and nowMs < (self.trainingNextPublishAt or 0) then
    return
  end
  local ok, err = self:_publish(WorldRooms.TRAINING_TOPIC, WorldRooms.TRAINING_KEY, payload)
  self.trainingPublishedKey = true
  if ok then
    self.trainingPublishConfirmed = true
    self.trainingPublishedSig = sig
    self.trainingNextPublishAt = nil
    self.lastTrainingPublish = {
      at = nowMs, room = localRoom, inst = info.token,
      x = payload.x, y = payload.y, hp = payload.hp, maxHp = payload.maxHp,
    }
    self.lastTrainingReason = "host-published"
    self:_recordPublished("trainingDummy", "world/trainingDummy")
    self:_trainingLog("host-published", "inst=" .. info.token
      .. " x=" .. tostring(payload.x) .. " y=" .. tostring(payload.y), nowMs)
  else
    self.trainingPublishConfirmed = false
    self.trainingPublishedSig = nil
    self.trainingNextPublishAt = (nowMs or 0) + 1000
    self:_trainingLog("host-publish-failed", tostring(err), nowMs)
  end
end

function Instance:_localTrainingEligibleIds()
  local G = self.G
  local getIds = type(G) == "table" and lookupGlobal(G, "GetInactiveIdsByType") or nil
  local getName = type(G) == "table" and lookupGlobal(G, "GetName") or nil
  local isEligible = type(G) == "table" and lookupGlobal(G, "IsActivationEligible") or nil
  local allData = type(G) == "table" and lookupGlobal(G, "EnemyData") or nil
  local enemyData = type(allData) == "table"
    and allData[WorldRooms.TRAINING_TYPE] or nil
  if type(getIds) ~= "function" or type(isEligible) ~= "function"
      or type(enemyData) ~= "table" then
    return nil, "missing-api"
  end
  local ok, ids = pcall(getIds, { Name = WorldRooms.TRAINING_TYPE })
  if not ok then return nil, "query-error" end
  if type(ids) ~= "table" then return nil, "no-inactive" end
  local eligible = {}
  local total = 0
  for _, id in ipairs(ids) do
    total = total + 1
    local nameOk = true
    if type(getName) == "function" then
      local nok, name = pcall(getName, { Id = id, CheckInactive = true })
      if not nok then return nil, "query-error" end
      if name ~= nil and name ~= WorldRooms.TRAINING_TYPE then nameOk = false end
    end
    if nameOk then
      local eok, elig = pcall(isEligible, id, enemyData)
      if not eok then return nil, "eligibility-error" end
      if elig == true then eligible[#eligible + 1] = id end
    end
  end
  if #eligible == 0 then
    if total == 0 then return nil, "no-inactive" end
    return nil, "not-eligible"
  end
  return eligible
end

function Instance:_tryActivateLocalTraining(nowMs, token)
  if not finite(nowMs) then nowMs = self.lastUpdate or 0 end
  if not finite(nowMs) then nowMs = 0 end
  local G = self.G
  local fn = type(G) == "table" and lookupGlobal(G, "ActivatePrePlaced") or nil
  if type(fn) ~= "function" then
    self.trainingNextActivateCheckAt = nil
    self.trainingLastReason = "activation-unavailable"
    self:_trainingLog("activation-unavailable", "original ActivatePrePlaced missing", nowMs)
    return false
  end
  local eligible, why = self:_localTrainingEligibleIds()
  if eligible == nil then
    self.trainingNextActivateCheckAt = nil
    self.trainingLastReason = tostring(why or "not-eligible")
    self:_trainingLog("activation-blocked:" .. tostring(why or "unknown"),
      "local pre-placed dummy cannot be activated", nowMs)
    return false
  end
  local calls = self.trainingActivationCalls or 0
  local maxCalls = WorldRooms.TRAINING_MAX_ACTIVATE_CALLS or 3
  if calls >= maxCalls then
    self.trainingNextActivateCheckAt = nowMs + 60000
    self:_trainingLog("activation-error-cap", "attempts=" .. tostring(calls), nowMs)
    return false
  end
  if self.trainingNextActivateCheckAt ~= nil and nowMs < self.trainingNextActivateCheckAt then
    return false
  end
  local args = {
    LegalTypes = { WorldRooms.TRAINING_TYPE },
    FractionMin = 1, FractionMax = 1, SkipPresentation = true,
  }
  self.trainingActivationCalls = calls + 1
  local ok, res = pcall(fn, nil, args)
  if not ok or res == false then
    local err = ok and "returned-false" or tostring(res)
    self.trainingLastActivateError = err
    local attempts = self.trainingActivationCalls
    local backoff = 1000 * (2 ^ (attempts - 1))
    if backoff > 5000 then backoff = 5000 end
    self.trainingNextActivateCheckAt = nowMs + backoff
    self.trainingLastReason = "activation-error"
    self:_trainingLog("activation-error", "attempt=" .. tostring(attempts) .. " " .. err, nowMs)
    if attempts >= maxCalls then
      self.trainingNextActivateCheckAt = nowMs + 60000
      self:_trainingLog("activation-error-cap", "attempts=" .. tostring(attempts), nowMs)
    end
    return false
  end
  self.trainingAttemptedToken = token
  self.trainingLastActivateError = nil
  self.trainingLastActivate = {
    at = nowMs, room = WorldRooms.TRAINING_ROOM, inst = token,
    eligible = #eligible,
  }
  self.trainingLastReason = "activated"
  self:_trainingLog("activated", "eligible=" .. tostring(#eligible) .. " inst=" .. tostring(token), nowMs)
  return true
end

function Instance:_clientTrainingTick(nowMs)
  if not finite(nowMs) then nowMs = self.lastUpdate or 0 end
  if not finite(nowMs) then nowMs = 0 end
  local localRoom, why, cur = self:_trainingRoomContext()
  if localRoom == nil then
    if why == "room-transition" or why == "hero-death" then
      self.trainingLastReason = tostring(why)
      self:_trainingLog("blocked:" .. tostring(why), nil, nowMs)
    end
    return
  end
  local token = cur.token
  if self.trainingToken ~= token then
    self.trainingToken = token
    self.trainingAttemptedToken = nil
    self.trainingActivationCalls = 0
    self.trainingNextActivateCheckAt = nil
    self.trainingHadAlive = nil
    self.trainingBlockedUntil = nil
    self.trainingRemote = nil
    self.trainingLocalPresent = nil
    self.trainingLastActivateError = nil
  end
  local state = self:_trainingLocalState()
  if state.alive then
    self.trainingHadAlive = true
    self.trainingBlockedUntil = nil
    self.trainingLocalPresent = true
  else
    self.trainingLocalPresent = false
    if state.dying then
      local guard = WorldRooms.TRAINING_RESPAWN_GUARD_MS or 5850
      local delay = state.respawnDelay
      if finite(delay) and delay > 0 then
        guard = math.max(guard, math.min(delay * 1000 + 1000, 15000))
      end
      self.trainingBlockedUntil = math.max(self.trainingBlockedUntil or 0, nowMs + guard)
      self.trainingLastReason = "death-wait"
      self:_trainingLog("death-wait", "local TrainingMelee dying/respawning", nowMs)
    elseif self.trainingHadAlive then
      if self.trainingBlockedUntil == nil or nowMs >= self.trainingBlockedUntil then
        self.trainingBlockedUntil = nowMs + (WorldRooms.TRAINING_RESPAWN_GUARD_MS or 5850)
      end
      self.trainingHadAlive = false
      self.trainingLastReason = "death-wait"
      self:_trainingLog("death-wait", "local TrainingMelee disappeared; respawn guard", nowMs)
    end
  end
  local raw = self:_get(WorldRooms.TRAINING_TOPIC, WorldRooms.TRAINING_KEY)
  local remote, rerr = self:_validTrainingPayload(raw, localRoom, cur)
  if remote == nil then
    self.trainingRemote = nil
    if raw ~= nil and rerr ~= "not-table" then
      self.trainingLastReason = "remote-rejected:" .. tostring(rerr)
      self:_trainingLog("remote-rejected:" .. tostring(rerr), nil, nowMs)
    end
    return
  end
  self.trainingRemote = remote
  if state.alive then
    self.trainingLastReason = "local-present"
    return
  end
  if self.trainingBlockedUntil ~= nil and nowMs < self.trainingBlockedUntil then
    self.trainingLastReason = "respawn-guard"
    self:_trainingLog("respawn-guard", "waiting until " .. tostring(self.trainingBlockedUntil), nowMs)
    return
  end
  if self.trainingAttemptedToken == token then return end
  if type(self.pendingTravel) == "table" or self.autoTravelPending == true then
    self.trainingLastReason = "travel-pending"
    self:_trainingLog("blocked:travel-pending", nil, nowMs)
    return
  end
  if self.trainingNextActivateCheckAt ~= nil
      and nowMs < self.trainingNextActivateCheckAt then
    return
  end
  if (self.trainingActivationCalls or 0) >= (WorldRooms.TRAINING_MAX_ACTIVATE_CALLS or 3) then
    return
  end
  self:_tryActivateLocalTraining(nowMs, token)
end

-- Read-only projection for another owner (UI/preview). It returns nil for
-- the host, ordinary rooms, loading/paused/unconfirmed rooms, local live or
-- dying/respawn-guarded dummies, and invalid/stale wire records. It never
-- calls the game API, mutates game/bus state or triggers activation.
function Instance:getTrainingTarget()
  if self.closed then return nil end
  if type(self.G) ~= "table" then return nil end
  if not self:syncEnabled() then return nil end
  if self:isHost() then return nil end
  local localRoom, _, cur = self:_trainingRoomContext()
  if localRoom == nil then return nil end
  local state = self:_trainingLocalState()
  if state.alive or state.dying then return nil end
  if self.trainingHadAlive == true and self.trainingToken == cur.token then
    return nil
  end
  if self.trainingBlockedUntil ~= nil then
    local now = finite(self.lastUpdate) and self.lastUpdate or 0
    if now < self.trainingBlockedUntil then return nil end
  end
  if type(self.pendingTravel) == "table" or self.autoTravelPending == true then
    return nil
  end
  local raw = self:_get(WorldRooms.TRAINING_TOPIC, WorldRooms.TRAINING_KEY)
  local remote = self:_validTrainingPayload(raw, localRoom, cur)
  if remote == nil then return nil end
  return { x = remote.x, y = remote.y, hp = remote.hp, maxHp = remote.maxHp }
end

-- ---------------------------------------------------------------------------
-- Lifecycle
-- ---------------------------------------------------------------------------
function Instance:_onBecameActive()
  if self:isHost() then
    -- Late activation (session started after the run/room already exists):
    -- capture current state once so a joining client has authoritative data.
    if self.hostStart == nil then
      local room = currentRoom(self.G)
      local name = roomNameOf(room)
      if name ~= "" then
        self:_hostRecordStart(room, nil, "active")
      end
    else
      self.startDirty = true
    end
    if self.hostDoorPlan ~= nil then self.doorDirty = true end
    self.publishedTravel = {}
    self.instancePublishDirty = true
    self.hostInstPublishedToken = nil
    self.hostInstPublishedRoom = nil
    for rn, payload in pairs(self.lastHostEncounters) do
      self.pendingEncounters[rn] = payload
    end
    if self.hostStart == nil then
      local room = currentRoom(self.G)
      local rn = roomNameOf(room)
      if rn ~= "" then self:_hostRecordStart(room, nil, "active") end
    end
    local room = currentRoom(self.G)
    local rn = roomNameOf(room)
    if rn ~= "" and type(room.Encounter) == "table" and self.lastHostEncounters[rn] == nil then
      local ok, err = pcall(self._hostPublishEncounter, self, rn, room.Encounter)
      if not ok then self:_log("active encounter publish error: " .. tostring(err)) end
    end
  else
    -- New active session/generation: host sequence/rev may start over.
    self.consumedDoorRev = 0
    self.consumedEncSeq = {}
    self.followedTravelSeq = {}
    self.consumedTravelSeq = {}
    self.pendingTravel = nil
    self.autoFollowDoor = nil
    self.autoFollowSeq = nil
    self.autoTravelPending = false
    self.lastAppliedEncounters = {}
    self.currentAppliedTable = nil
    self.currentAppliedRoom = nil
    self.currentInstance = nil
    self.arrivalPending = false
    self.arrivalWaitTicks = 0
    self.lastArrivalWait = nil
    self.lastArrivalConfirm = nil
    self._arrivalWarned = nil
    self._lastInstanceRecordError = nil
    self:_log("client sync active reset")
  end
end

function Instance:_flushPendingHost()
  if not (self:syncEnabled() and self:isHost()) then return end
  self:_hostRefreshInstancePublish(false)
  if self.startDirty and self.hostStart ~= nil then
    self:_publishStartPayload(self.hostStart)
  end
  if self.doorDirty and self.hostDoorPlan ~= nil then
    self:_publishDoorPayload(self.hostDoorPlan)
  end
  local names = {}
  for rn in pairs(self.pendingEncounters) do names[#names + 1] = rn end
  table.sort(names)
  for _, rn in ipairs(names) do
    local payload = self.pendingEncounters[rn]
    if payload ~= nil then
      self:_publishEncounterNow(rn, payload)
    end
  end
  local travelRooms = {}
  for rn in pairs(self.hostTravels) do travelRooms[#travelRooms + 1] = rn end
  table.sort(travelRooms)
  for _, rn in ipairs(travelRooms) do
    local payload = self.hostTravels[rn]
    if payload ~= nil and self.publishedTravel[rn] ~= payload.seq then
      self:_publishTravelPayload(rn, payload)
    end
  end
end

function WorldRooms.new(rt, opts)
  opts = opts or {}
  local self = setmetatable({
    rt = rt,
    bus = opts.bus or (type(rt) == "table" and rt.worldBus or nil),
    G = opts.game or (type(rt) == "table" and rt.game or nil) or _G,
    closed = false,
    hooks = {},
    waitIters = opts.maxWaitIters or WorldRooms.MAX_WAIT_ITERS,
    maxRoomName = WorldRooms.MAX_ROOM_NAME,
    maxEventBytes = opts.maxEventBytes or WorldRooms.MAX_EVENT_BYTES,
    stats = {
      synced = 0, unsynced = 0, published = 0,
      syncedByKind = {}, unsyncedByReason = {}, publishedByKind = {},
      doorRewards = 0,
    },
    desync = false,
    desyncCount = 0,
    logged = {},
    logCount = 0,
    pendingEncounters = {},
    lastHostEncounters = {},
    lastAppliedEncounters = {},
    consumedEncSeq = {},
    consumedDoorRev = 0,
    hostTravels = {},
    publishedTravel = {},
    hostTravelOrder = {},
    hostEncounterOrder = {},
    followedTravelSeq = {},
    consumedTravelSeq = {},
    travelSeq = 0,
    wasActive = false,
    currentInstance = nil,
    arrivalPending = false,
    arrivalWaitTicks = 0,
    lastArrivalWait = nil,
    lastArrivalConfirm = nil,
    _arrivalWarned = nil,
    _lastInstanceRecordError = nil,
    hostInstPublishedToken = nil,
    hostInstPublishedRoom = nil,
    instancePublishDirty = false,
    _pendingInstancePayload = nil,
    _pendingClientFlip = nil,
    lastClientFlipAlign = nil,
    trainingToken = nil,
    trainingPublishedKey = false,
    trainingPublishConfirmed = false,
    trainingPublishedSig = nil,
    trainingNextPublishAt = nil,
    trainingLastPublish = nil,
    trainingRemote = nil,
    trainingLocalPresent = nil,
    trainingBlockedUntil = nil,
    trainingAttemptedToken = nil,
    trainingActivationCalls = 0,
    trainingNextActivateCheckAt = nil,
    trainingLastActivate = nil,
    trainingLastActivateError = nil,
    trainingLastReason = nil,
    trainingLastLogReason = nil,
    trainingLogCount = 0,
    trainingLogAt = {},
  }, Instance)
  return self
end

function WorldRooms.install(rt, opts)
  if type(rt) ~= "table" then return nil, "BAD_RT" end
  if type(rt.worldRooms) == "table" and not rt.worldRooms.closed then return rt.worldRooms end
  local inst = WorldRooms.new(rt, opts)
  rt.worldRooms = inst
  local bus = inst:_bus()
  if type(bus) ~= "table" then
    inst:_log("worldBus unavailable at install; local pass-through until available")
  else
    inst:_log("installed host=" .. tostring(inst:isHost()) ..
      " active=" .. tostring(inst:syncEnabled()) .. " (hooks bind when game globals exist)")
  end
  if WorldEncounter == nil then
    inst:_log("WorldEncounter unavailable: " .. encLoadError)
  end
  inst:_ensureHooks()
  return inst
end

function Instance:update(now)
  if self.closed then return end
  self.lastUpdate = now
  self:_ensureHooks()
  -- Loading/paused maps: do not flush host records, confirm arrivals or auto-use
  -- doors. The existing hook state is kept; once gameplay resumes the normal
  -- active transition publishes/waits for the current instance again.
  local rt = self.rt
  if type(rt) == "table" and rt.inMap == false then
    local tok, terr = pcall(self._trainingOnStop, self, "loading", now)
    if not tok then self:_log("training stop error: " .. tostring(terr)) end
    self:_clearLocalInstanceConfirmation("loading")
    return
  end
  local syncMod = self:_syncModule()
  if syncMod ~= nil and type(syncMod.opts) == "table" and type(syncMod.opts.paused) == "function" then
    local pok, paused = pcall(syncMod.opts.paused)
    if pok and paused == true then
      local tok, terr = pcall(self._trainingOnStop, self, "paused", now)
      if not tok then self:_log("training stop error: " .. tostring(terr)) end
      self:_clearLocalInstanceConfirmation("paused")
      return
    end
  end
  local active = self:syncEnabled()
  if not active then
    local tok, terr = pcall(self._trainingOnStop, self, "inactive", now)
    if not tok then self:_log("training stop error: " .. tostring(terr)) end
    self:_clearLocalInstanceConfirmation("inactive")
    self.wasActive = false
    return
  end
  if active and not self.wasActive then
    local ok, err = pcall(self._onBecameActive, self)
    if not ok then self:_log("active transition error: " .. tostring(err)) end
  end
  self.wasActive = active
  if active and self:isHost() then
    local ok, err = pcall(self._flushPendingHost, self)
    if not ok then self:_log("flush error: " .. tostring(err)) end
    ok, err = pcall(self._hostTrainingTick, self, now)
    if not ok then self:_log("training host tick error: " .. tostring(err)) end
  end
  if active and not self:isHost() then
    local ok, err = pcall(self._checkPendingStart, self)
    if not ok then self:_log("pending start error: " .. tostring(err)) end
    ok, err = pcall(self._checkArrivalConfirm, self)
    if not ok then self:_log("arrival confirm error: " .. tostring(err)) end
    ok, err = pcall(self._checkAutoTravel, self)
    if not ok then self:_log("auto travel error: " .. tostring(err)) end
    ok, err = pcall(self._clientTrainingTick, self, now)
    if not ok then self:_log("training client tick error: " .. tostring(err)) end
  end
end

function Instance:close()
  if self.closed then return false end
  local tok, terr = pcall(self._trainingOnStop, self, "close", self.lastUpdate)
  if not tok then self:_log("training stop error: " .. tostring(terr)) end
  self:_trainingResetLocal("close")
  self.closed = true
  local G = self.G
  local names = {}
  for name in pairs(self.hooks) do names[#names + 1] = name end
  table.sort(names)
  for i = #names, 1, -1 do
    local name = names[i]
    local h = self.hooks[name]
    if h and rawget(G, name) == h.wrapper then
      rawset(G, name, h.orig)
    elseif h then
      self:_log("hook not restored (wrapped by another mod): " .. name)
    end
  end
  self.hooks = {}
  self.pendingStart = nil
  self.clientDoorPlan = nil
  self.pendingEncounters = {}
  self.lastHostEncounters = {}
  self.lastAppliedEncounters = {}
  self.pendingTravel = nil
  self.autoFollowDoor = nil
  self.autoFollowSeq = nil
  self.autoTravelPending = false
  self.hostTravels = {}
  self.publishedTravel = {}
  self.hostTravelOrder = {}
  self.hostEncounterOrder = {}
  self.currentInstance = nil
  self.arrivalPending = false
  self.arrivalWaitTicks = 0
  self.lastArrivalWait = nil
  self.lastArrivalConfirm = nil
  self._arrivalWarned = nil
  self._lastInstanceRecordError = nil
  self.hostInstPublishedToken = nil
  self.hostInstPublishedRoom = nil
  self.instancePublishDirty = false
  self._pendingInstancePayload = nil
  self._pendingClientFlip = nil
  self.lastClientFlipAlign = nil
  self._flipHookDepth = 0
  if type(self.rt) == "table" and self.rt.worldRooms == self then
    self.rt.worldRooms = nil
  end
  return true
end

function Instance:status()
  local hookNames = {}
  for name in pairs(self.hooks) do hookNames[#hookNames + 1] = name end
  table.sort(hookNames)
  local encSummary = nil
  if type(self.lastAppliedSummary) == "table" then
    local s = self.lastAppliedSummary
    encSummary = {
      name = s.name, encounterType = s.encounterType, generated = s.generated,
      waveCount = #(s.waves or {}), enemyKinds = s.enemyKinds,
    }
  end
  return {
    version = WorldRooms.version,
    closed = self.closed,
    sync = self:syncEnabled(),
    host = self:isHost(),
    hooks = hookNames,
    desync = self.desync == true,
    desyncCount = self.desyncCount or 0,
    lastDesyncReason = self.lastDesyncReason,
    lastDesyncDetail = self.lastDesyncDetail,
    lastStart = self.lastStart,
    hostStart = self.hostStart,
    lastDoorPlan = self.lastDoorPlan,
    lastTravel = self.lastTravel,
    lastFollowedTravel = self.lastFollowedTravel,
    pendingTravel = self.pendingTravel ~= nil and {
      seq = self.pendingTravel.seq, room = self.pendingTravel.room,
      target = self.pendingTravel.target, attempts = self.pendingTravel.attempts,
      blocked = self.pendingTravel.blocked, reason = self.pendingTravel.reason,
    } or nil,
    lastAppliedSummary = encSummary,
    stats = self.stats,
    lastSynced = self.lastSynced,
    lastUnsynced = self.lastUnsynced,
    lastPublished = self.lastPublished,
    lastUpdate = self.lastUpdate,
    currentInstance = self.currentInstance ~= nil and {
      sid = self.currentInstance.sid, seq = self.currentInstance.seq,
      token = self.currentInstance.token, room = self.currentInstance.room,
    } or nil,
    arrivalPending = self.arrivalPending == true,
    lastArrivalWait = self.lastArrivalWait,
    lastArrivalConfirm = self.lastArrivalConfirm ~= nil and {
      room = self.lastArrivalConfirm.room, token = self.lastArrivalConfirm.token,
      sid = self.lastArrivalConfirm.sid, seq = self.lastArrivalConfirm.seq,
      travelSeq = self.lastArrivalConfirm.travelSeq,
    } or nil,
    training = {
      token = self.trainingToken,
      localPresent = self.trainingLocalPresent == true,
      remote = self.trainingRemote ~= nil and {
        x = self.trainingRemote.x, y = self.trainingRemote.y,
        hp = self.trainingRemote.hp, maxHp = self.trainingRemote.maxHp,
        inst = self.trainingRemote.inst, sid = self.trainingRemote.sid,
        gen = self.trainingRemote.gen,
      } or nil,
      blockedUntil = self.trainingBlockedUntil,
      attempted = self.trainingAttemptedToken ~= nil,
      activationCalls = self.trainingActivationCalls or 0,
      lastActivate = self.trainingLastActivate,
      lastActivateError = self.trainingLastActivateError,
      lastReason = self.trainingLastReason,
      lastLogReason = self.trainingLastLogReason,
      published = self.trainingPublishedKey == true,
      lastPublish = self.trainingLastPublish,
    },
  }
end

return WorldRooms
