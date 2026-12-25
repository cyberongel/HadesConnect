-- WorldLoot.lua - Offers, hammer upgrades, shops and rerolls are local.
-- Only the menu busy flag is shared with the room gate.
local WorldLoot = {
  version = "1.0.6", MAX_OPTIONS = 8, MAX_STRING = 160, MAX_NAME = 96,
  WAIT_STEP = 0.1, MAX_WAIT_TICKS = 20,
}

local unpack = table.unpack or unpack
local function pack(...) return { n = select("#", ...), ... } end
local function clearTable(t)
  for k in pairs(t) do t[k] = nil end
end
local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end
local function trim(s, max)
  s = tostring(s or "")
  if #s > max then return s:sub(1, max) end
  return s
end
local function safeName(s, max)
  return (trim(s, max or 48):gsub("[^%w_%-%.:]", "_"))
end
local function shortString(v, max)
  return type(v) == "string" and #v >= 1 and #v <= max
end
-- Item orbs purchased from a shop (vanilla RoomManager CreateLoot sets
-- loot.BoughtFromShop = args.BoughtFromShop) are not ordinary room rewards:
-- they stay entirely vanilla, never receive a reward identity, and never
-- read/publish host boon candidates even when sharing Name with a room boon.
local function isShopLoot(v)
  return type(v) == "table" and rawget(v, "BoughtFromShop") == true
end

local RARITIES = { Common = true, Rare = true, Epic = true, Heroic = true, Legendary = true }
local BOON_TYPES = { Trait = true, Consumable = true, TransformingTrait = true }
WorldLoot.RARITIES = RARITIES
WorldLoot.BOON_TYPES = BOON_TYPES

local function whitelistHas(G, tableName, name)
  local tbl = rawget(G, tableName)
  if type(tbl) ~= "table" then return false, "whitelist-unavailable:" .. tableName end
  if not shortString(name, WorldLoot.MAX_NAME) then return false, "bad-name" end
  if rawget(tbl, name) == nil then return false, "unknown-" .. tableName .. ":" .. tostring(name) end
  return true
end

local function sortedArray(t, maxN)
  if type(t) ~= "table" then return {} end
  local maxIndex = 0
  for k in pairs(t) do
    if type(k) == "number" and k == math.floor(k) and k >= 1 and k > maxIndex then
      maxIndex = k
    end
  end
  if maxIndex > 64 then maxIndex = 64 end
  local out = {}
  for i = 1, maxIndex do
    if t[i] ~= nil then out[#out + 1] = t[i] end
    if #out >= (maxN or 64) then break end
  end
  return out
end

-- Same sibling loader contract as Features.lua/Main.lua (ModRequire first).
local function loadSibling(name)
  if type(ModRequire) == "function" then
    local ok, mod = pcall(function() return ModRequire(name) end)
    if ok then return mod end
    error("WorldLoot: ModRequire(" .. name .. ") failed: " .. tostring(mod), 0)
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
  if not chunk then error("WorldLoot: load " .. name .. " failed: " .. tostring(err), 0) end
  return chunk()
end

local Instance = {}
Instance.__index = Instance

function Instance:_log(msg, keyOnce)
  if keyOnce then
    self.logged = self.logged or {}
    if self.logged[keyOnce] then return end
    if (self.logCount or 0) >= 64 then return end
    self.logged[keyOnce] = true
    self.logCount = (self.logCount or 0) + 1
  end
  local text = "[WorldLoot] " .. tostring(msg)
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
    return false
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

-- Bounded wait used only by display hooks.  G.wait may yield in the real game;
-- pcall is yieldable on Lua 5.2.  Fallback tests/non-coroutines simply poll.
function Instance:_waitTick()
  if self.closed then return end
  local G = self.G
  local waitFn = type(G) == "table" and rawget(G, "wait") or nil
  if type(waitFn) == "function" then pcall(waitFn, WorldLoot.WAIT_STEP) end
end

function Instance:_waitPayload(topic, key, wait, accept)
  local function accepted(v)
    if type(v) ~= "table" then return false end
    if accept == nil then return true end
    local ok, yes = pcall(accept, self, v)
    return ok and yes == true
  end
  local value = self:_get(topic, key)
  if accepted(value) or not wait then return value end
  local n = self.waitTicks or WorldLoot.MAX_WAIT_TICKS
  for i = 1, n do
    if self.closed or not self:syncEnabled() then break end
    self:_waitTick()
    value = self:_get(topic, key)
    if accepted(value) then return value end
  end
  return value
end

-- A new CurrentRun table starts a new run.  Keys carry no saved run id (the
-- vanilla CurrentRun has no RunName/RunToken and mod state must not be saved),
-- so per-run caches are local and stale host snapshots from the previous run
-- are rejected via a monotonic per-key revision floor.
-- Generation-time loot identities live on the runtime table so a closed and
-- re-installed WorldLoot instance (Main.stop -> start reconnect) keeps the
-- same per-loot slot for loot objects that are still alive in the room.  No
-- _G global and no save-file writes.
function Instance:_registry()
  local holder = type(self.rt) == "table" and self.rt or self
  local reg = rawget(holder, "__hcLootIdentity")
  if type(reg) ~= "table" then
    reg = {
      run = nil,
      instances = setmetatable({}, { __mode = "k" }),
      shopLoot = setmetatable({}, { __mode = "k" }),
      seq = {},
      localBoon = {},
    }
    rawset(holder, "__hcLootIdentity", reg)
  end
  return reg
end

function Instance:_observeRun(run)
  if run == self.currentRunTable then return end
  local prev = self.currentRunTable
  self.currentRunTable = run
  local reg = self:_registry()
  if reg.run ~= run then
    -- First observation (reg.run nil) establishes the baseline without
    -- dropping shop marks made by a store scope before any _context call;
    -- an actual run-table transition clears per-run caches.
    local hadRun = reg.run ~= nil
    reg.run = run
    if hadRun then
      clearTable(reg.instances)
      clearTable(reg.shopLoot)
      clearTable(reg.seq)
      clearTable(reg.localBoon)
    end
  end
  self.lootInstance = reg.instances
  self.lootSeq = reg.seq
  self.localBoon = reg.localBoon
  self.shopLoot = reg.shopLoot
  self.lastBoon = {}
  if type(prev) ~= "table" or type(run) ~= "table" then return end
  self.epoch = (self.epoch or 0) + 1
  for key, rev in pairs(self.appliedRev or {}) do
    if type(key) == "string" and type(rev) == "number" and rev > (self.retiredRev[key] or 0) then
      self.retiredRev[key] = rev
    end
  end
  self.appliedRev = {}
  if self.shop ~= nil and type(self.shop._onRunChange) == "function" then
    pcall(self.shop._onRunChange, self.shop, self.epoch)
  end
end

function Instance:_revAcceptable(key, rev)
  if not finite(rev) or rev ~= math.floor(rev) or rev < 1 or rev > 1000000000 then
    return false, "bad-rev"
  end
  if rev <= (self.retiredRev[key] or 0) then return false, "stale-run-rev" end
  if rev < (self.appliedRev[key] or 0) then return false, "rev-regressed" end
  return true
end

function Instance:_noteAppliedRev(key, rev)
  local cur = self.appliedRev[key]
  if cur == nil or rev > cur then self.appliedRev[key] = rev end
end

function Instance:_recordSynced(kind, key)
  self.stats.synced = self.stats.synced + 1
  self.stats.byKind[kind] = (self.stats.byKind[kind] or 0) + 1
  self.lastSynced = { kind = kind, key = key }
end

function Instance:_recordUnsynced(kind, detail, key)
  self.stats.unsynced = self.stats.unsynced + 1
  self.stats.unsyncedByKind[kind] = (self.stats.unsyncedByKind[kind] or 0) + 1
  self.lastUnsynced = { kind = kind, detail = detail, key = key }
  self:_log("unsynced incompatible " .. tostring(kind) .. " " .. tostring(detail or "") ..
    (key and (" key=" .. tostring(key)) or ""), "unsync:" .. tostring(kind) .. ":" .. tostring(key or detail))
end

function Instance:_context()
  local G = self.G
  local run = rawget(G, "CurrentRun")
  if type(run) ~= "table" then return nil end
  self:_observeRun(run)
  local room = run.CurrentRoom
  local roomName = "unknown"
  if type(room) == "table" then
    roomName = tostring(room.Name or room.RoomName or "unknown")
  end
  local history = run.RoomHistory
  local depth = (type(history) == "table" and #history or 0) + 1
  local runToken = tostring(run.RunName or run.RunToken or run.Name or "run")
  return {
    run = safeName(runToken, 48),
    depth = depth,
    room = safeName(roomName, 48),
    runTable = run,
    roomTable = type(room) == "table" and room or nil,
  }
end

-- Per-coroutine nested scopes.  Vanilla SpawnStoreItemInWorld creates
-- Stack/Weapon/StackRare loot without BoughtFromShop, and UnwrapRandomLoot
-- calls GiveLoot before setting reward.BoughtFromShop = true.  Wrapping those
-- two vanilla functions in a source scope marks loot generated inside them in
-- a weak-key table without touching args/flags/costs; the scope is keyed by
-- the running coroutine so a yield inside UnwrapRandomLoot (wait(0.7)) cannot
-- leak into parallel ordinary rewards.  A "menu" scope prevents menu-time
-- regeneration from minting a fresh reward identity (old loot from a new rt
-- safely stays local); scopes are cleared on error and close.
function Instance:_scopeKey()
  if type(coroutine) == "table" and type(coroutine.running) == "function" then
    local ok, co = pcall(coroutine.running)
    if ok and co ~= nil then return co end
  end
  return self._mainScopeKey or self
end

function Instance:_enterScope(kind)
  local key = self:_scopeKey()
  local sc = self.scopes[key]
  if type(sc) ~= "table" then sc = {}; self.scopes[key] = sc end
  sc[kind] = (sc[kind] or 0) + 1
  return key
end

function Instance:_leaveScope(key, kind)
  local sc = self.scopes[key]
  if type(sc) ~= "table" then return end
  local n = (sc[kind] or 0) - 1
  if n > 0 then sc[kind] = n else sc[kind] = nil end
  if next(sc) == nil then self.scopes[key] = nil end
end

function Instance:_inScope(kind)
  local sc = self.scopes[self:_scopeKey()]
  return type(sc) == "table" and (sc[kind] or 0) > 0
end

function Instance:_callInScope(kind, fn, ...)
  local key = self:_enterScope(kind)
  local res = pack(pcall(fn, ...))
  self:_leaveScope(key, kind)
  if not res[1] then error(res[2], 0) end
  return unpack(res, 2, res.n)
end

-- Read-only source recognition: explicit vanilla flag, a weak-key mark made
-- while inside a store/spawn scope, or a live scope (which marks the loot).
-- Never writes to lootData/args.
function Instance:_shopLoot(lootData)
  if type(lootData) ~= "table" then return false end
  if isShopLoot(lootData) then return true end
  local reg = self:_registry()
  self.shopLoot = reg.shopLoot
  if reg.shopLoot[lootData] == true then return true end
  if self:_inScope("shop") then
    reg.shopLoot[lootData] = true
    return true
  end
  return false
end

-- Cross-peer stable instance slot: vanilla ObjectId is local to SpawnObstacle,
-- so loot objects are numbered by generation order per room+name.  Identity is
-- assigned when SetTraitsOnLoot generates the loot (allowAllocate=true), never
-- from first menu-open order.  Lookups in display/refresh/reroll paths use the
-- recorded identity only; an unidentified loot keeps local vanilla behaviour.
function Instance:_lootKey(lootData, allowAllocate)
  if self:_shopLoot(lootData) then return nil end
  local ctx = self:_context()
  if not ctx or type(lootData) ~= "table" then return nil end
  local reg = self:_registry()
  self.lootInstance = reg.instances
  self.lootSeq = reg.seq
  -- Lua can clone the same obstacle between generation and menu creation.
  -- ObjectId is only a local lookup key, never part of the network identity.
  if reg.room ~= ctx.roomTable then
    reg.room, reg.byObject = ctx.roomTable, {}
    clearTable(reg.instances)
  end
  local key = reg.instances[lootData]
  if key ~= nil then return key end
  local name = safeName(tostring(lootData.Name or "Boon"), 48)
  local oid = tonumber(lootData.ObjectId)
  local slot = oid and oid > 0 and (name .. ":" .. oid)
  if slot and reg.byObject and reg.byObject[slot] then
    reg.instances[lootData] = reg.byObject[slot]
    return reg.instances[lootData]
  end
  if allowAllocate ~= true then return nil end
  local scope = ctx.run .. "|" .. tostring(ctx.depth) .. "|" .. ctx.room .. "|" .. name
  local id = (reg.seq[scope] or 0) + 1
  reg.seq[scope] = id
  key = "r:" .. ctx.run .. ":d:" .. tostring(ctx.depth) .. ":room:" .. ctx.room ..
    ":loot:" .. name .. ":i:" .. tostring(id)
  if slot and reg.byObject then reg.byObject[slot] = key end
  reg.instances[lootData] = key
  return key
end

-- Strict boon option whitelist.  Only fields consumed by vanilla
-- UpgradeChoice/CreateBoonLootButtons are copied from the payload; every
-- function, URL, callback or unknown field is ignored.  Known fields with a
-- wrong type/value, or a Type/ItemName absent from local game data, reject the
-- whole entry (never silently drop an option or publish a partial list).
function Instance:_cleanBoonOption(o)
  if type(o) ~= "table" then return nil, "option-not-table" end
  local typ = rawget(o, "Type")
  local name = rawget(o, "ItemName")
  if type(typ) ~= "string" or not BOON_TYPES[typ] then
    return nil, "type-not-allowed:" .. tostring(typ)
  end
  if not shortString(name, WorldLoot.MAX_NAME) then return nil, "bad-ItemName" end
  local G = self.G
  if typ == "Trait" or typ == "TransformingTrait" then
    local ok, why = whitelistHas(G, "TraitData", name)
    if not ok then return nil, why end
  else
    local ok, why = whitelistHas(G, "ConsumableData", name)
    if not ok then return nil, why end
  end
  local out = { ItemName = name, Type = typ }
  local rarity = rawget(o, "Rarity")
  if rarity ~= nil then
    if type(rarity) ~= "string" or not RARITIES[rarity] then return nil, "bad-Rarity" end
    out.Rarity = rarity
  end
  if typ == "Trait" then
    local replace = rawget(o, "TraitToReplace")
    if replace ~= nil then
      local ok, why = whitelistHas(G, "TraitData", replace)
      if not ok then return nil, "bad-TraitToReplace:" .. tostring(why) end
      out.TraitToReplace = replace
    end
    local oldRarity = rawget(o, "OldRarity")
    if oldRarity ~= nil then
      if type(oldRarity) ~= "string" or not RARITIES[oldRarity] then return nil, "bad-OldRarity" end
      out.OldRarity = oldRarity
    end
  elseif typ == "TransformingTrait" then
    local secondary = rawget(o, "SecondaryItemName")
    if not shortString(secondary, WorldLoot.MAX_NAME) then return nil, "bad-SecondaryItemName" end
    local ok, why = whitelistHas(G, "TraitData", secondary)
    if not ok then return nil, "bad-SecondaryItemName:" .. tostring(why) end
    out.SecondaryItemName = secondary
  end
  return out
end

function Instance:_copyBoonOptions(opts)
  local out = {}
  for i = 1, #opts do
    local src = opts[i]
    local o = { ItemName = src.ItemName, Type = src.Type }
    if src.Rarity ~= nil then o.Rarity = src.Rarity end
    if src.TraitToReplace ~= nil then o.TraitToReplace = src.TraitToReplace end
    if src.OldRarity ~= nil then o.OldRarity = src.OldRarity end
    if src.SecondaryItemName ~= nil then o.SecondaryItemName = src.SecondaryItemName end
    out[i] = o
  end
  return out
end

function Instance:_applyRarity(lootData, options)
  local rarity = {}
  for i = 1, #options do rarity[i] = options[i].Rarity end
  lootData.Rarity = rarity
end

function Instance:_applyBoonCache(lootData, cache)
  local opts = self:_copyBoonOptions(cache.options)
  lootData.UpgradeOptions = opts
  lootData.BlockReroll = cache.blockReroll == true
  self:_applyRarity(lootData, opts)
end

-- Vanilla clears UpgradeOptions when the menu closes.  Keep the visitor's
-- personal reroll result locally so reopening/rendering restores it instead
-- of falling back to an older or newer host snapshot.
function Instance:_restoreLocalBoon(lootData, key)
  local cache = self.localBoon and self.localBoon[key]
  if type(cache) ~= "table" or type(cache.options) ~= "table" then return false end
  if rawget(lootData, "UpgradeOptions") == nil then
    self:_applyBoonCache(lootData, cache)
  end
  return true
end

function Instance:_publishBoon(lootData, fixedKey)
  if type(lootData) ~= "table" then return false end
  if not self:syncEnabled() or not self:isHost() then return false end
  local key = fixedKey or self:_lootKey(lootData)
  if not key then
    self:_recordUnsynced("boon-no-context", "CurrentRun/CurrentRoom unavailable", "boon")
    return false
  end
  local src = lootData.UpgradeOptions
  local rawList = sortedArray(src, 64)
  if #rawList == 0 then
    self:_recordUnsynced("boon-empty", "host generated no upgrade options", key)
    return false
  end
  if #rawList > WorldLoot.MAX_OPTIONS then
    self:_recordUnsynced("boon-too-large", "options=" .. tostring(#rawList), key)
    return false
  end
  local opts = {}
  for i = 1, #rawList do
    local clean, why = self:_cleanBoonOption(rawList[i])
    if type(clean) ~= "table" then
      self:_recordUnsynced("boon-invalid-entry", "option " .. tostring(i) .. " " .. tostring(why), key)
      return false
    end
    opts[i] = clean
  end
  self.boonRev = self.boonRev or {}
  local rev = (self.boonRev[key] or 0) + 1
  local ctx = self:_context()
  local payload = {
    v = 1, kind = "boon", rev = rev, options = opts,
    blockReroll = lootData.BlockReroll == true,
    room = ctx and ctx.room or nil, depth = ctx and ctx.depth or nil,
  }
  local sync = self.rt and self.rt.sync
  local inst = sync and sync.roomInstance and sync:roomInstance()
  if sync and sync.roomInstance and (not inst or inst.room ~= payload.room) then
    if not fixedKey then
      self.pendingLoot = self.pendingLoot or {}
      self.pendingLoot[key] = {room=ctx.roomTable, loot={Name=lootData.Name,
        UpgradeOptions=opts, BlockReroll=payload.blockReroll}}
    end
    return false
  end
  if inst then payload.inst = inst.token end
  local ok, err = self:_publish("loot", key, payload)
  if not ok then
    self:_recordUnsynced("boon-publish", tostring(err), key)
    return false
  end
  self.boonRev[key] = rev
  if self.pendingLoot then self.pendingLoot[key] = nil end
  self.stats.published = self.stats.published + 1
  self.stats.publishedByKind.boon = (self.stats.publishedByKind.boon or 0) + 1
  self.lastPublished = { kind = "boon", key = key, rev = rev }
  return true
end

function Instance:_applyHostBoon(lootData, payload)
  if type(lootData) ~= "table" or type(payload) ~= "table" then return false, "bad-envelope" end
  if payload.v ~= 1 or payload.kind ~= "boon" or type(payload.options) ~= "table" then
    return false, "bad-envelope"
  end
  if not finite(payload.rev) or payload.rev ~= math.floor(payload.rev)
    or payload.rev < 1 or payload.rev > 1000000000 then
    return false, "bad-rev"
  end
  if payload.blockReroll ~= nil and type(payload.blockReroll) ~= "boolean" then
    return false, "bad-blockReroll"
  end
  local src = sortedArray(payload.options, 64)
  if #src < 1 then return false, "empty-options" end
  if #src > WorldLoot.MAX_OPTIONS then return false, "too-many-options" end
  local opts = {}
  for i = 1, #src do
    local clean, why = self:_cleanBoonOption(src[i])
    if type(clean) ~= "table" then
      return false, "option-" .. tostring(i) .. "-" .. tostring(why)
    end
    opts[i] = clean
  end
  lootData.UpgradeOptions = opts
  lootData.BlockReroll = payload.blockReroll == true
  self:_applyRarity(lootData, opts)
  return true, opts
end

-- Re-read and apply the latest host candidate.  When wait=true this is called
-- from the display hook (CreateBoonLootButtons), so late/rerolled snapshots
-- have a bounded window to arrive before the vanilla UI renders.  A newer
-- previously accepted snapshot is kept and reapplied if the bus yields an old
-- or malformed value (out-of-order delivery cannot regress options).
function Instance:_sameReward(payload)
  if type(payload) ~= "table" then return false end
  local ctx = self:_context()
  if not ctx or (payload.room and payload.room ~= ctx.room) or (payload.depth and payload.depth ~= ctx.depth) then return false end
  local sync = self.rt and self.rt.sync
  local inst = sync and sync.roomInstance and sync:roomInstance()
  if not payload.inst then return inst == nil end
  return inst and inst.confirmed and inst.room == ctx.room and payload.inst == inst.token
end

function Instance:_refreshBoon(lootData, wait)
  if self:_shopLoot(lootData) then return false end
  if self.closed or not self:syncEnabled() or self:isHost() then return false end
  local key = self:_lootKey(lootData)
  if not key then
    -- No generation-time identity means we cannot prove which peer slot this
    -- loot corresponds to.  Preserve local vanilla candidates; never mint a
    -- slot from first menu-open order.
    if wait then
      local n = self.waitTicks or WorldLoot.MAX_WAIT_TICKS
      for i = 1, n do
        if self.closed or not self:syncEnabled() then break end
        self:_waitTick()
      end
    end
    self:_recordUnsynced("boon-unidentified",
      "no generation-time identity; keeping local vanilla candidates",
      tostring(type(lootData) == "table" and (lootData.Name or "Boon") or "boon"))
    return false
  end
  -- A visitor's personal reroll owns this loot instance locally; later host
  -- snapshots (including the initial one arriving late) must not replace it.
  if self:_restoreLocalBoon(lootData, key) then return false end
  self.lastBoon = self.lastBoon or {}
  local cache = self.lastBoon[key]
  if not self:_sameReward(cache) then cache = nil end
  local payload = self:_get("loot", key)
  if not self:_sameReward(payload) then payload = nil end
  -- The opening room has one ordinary god reward. After regeneration the
  -- local ordinal can differ; only reuse a unique, instance-bound first roll.
  if not payload and wait and key:match(":room:RoomOpening:loot:") and not key:match(":i:1$") then
    local first = self:_get("loot", (key:gsub(":i:%d+$", ":i:1")))
    if type(first)=="table" and first.inst and self:_sameReward(first) then payload = first end
  end
  if cache == nil and wait and not payload then
    payload = self:_waitPayload("loot", key, true, function(inst, v)
      local revOk = inst:_revAcceptable(key, v.rev)
      return revOk == true and inst:_sameReward(v)
    end)
    if not self:_sameReward(payload) then payload = nil end
  end
  if payload == nil then
    if cache ~= nil then
      self:_applyBoonCache(lootData, cache)
      self:_noteAppliedRev(key, cache.rev)
      self:_recordSynced("boon", key)
      return true
    end
    self:_recordUnsynced("boon-missing", "no host candidate received", key)
    return false
  end
  local revOk, revWhy = false, "bad-envelope"
  if type(payload) == "table" then revOk, revWhy = self:_revAcceptable(key, payload.rev) end
  if not revOk then
    local kind = "boon-invalid-payload"
    if revWhy == "stale-run-rev" or revWhy == "rev-regressed" then kind = "boon-stale-rev" end
    self:_recordUnsynced(kind, tostring(revWhy), key)
    if cache ~= nil and (not finite(payload.rev) or cache.rev >= payload.rev) then
      self:_applyBoonCache(lootData, cache)
      self:_recordSynced("boon", key)
      return true
    end
    return false
  end
  local ok, res = self:_applyHostBoon(lootData, payload)
  if not ok then
    self:_recordUnsynced("boon-invalid-payload", tostring(res), key)
    -- A malformed payload (even with a higher claimed revision) never
    -- replaces the newest previously accepted host candidate.
    if cache ~= nil then
      self:_applyBoonCache(lootData, cache)
      self:_recordSynced("boon", key)
      return true
    end
    return false
  end
  self.lastBoon[key] = {
    room = payload.room, depth = payload.depth, inst = payload.inst,
    rev = payload.rev, options = self:_copyBoonOptions(res),
    blockReroll = payload.blockReroll == true,
  }
  self:_noteAppliedRev(key, payload.rev)
  self:_recordSynced("boon", key)
  return true
end

function Instance:_bindGlobal(name, makeWrapper, owner)
  owner = owner or self
  owner.hooks = owner.hooks or {}
  if owner.hooks[name] ~= nil then return true end
  local G = self.G
  local cur = rawget(G, name)
  if type(cur) ~= "function" then return false end
  local wrapper = makeWrapper(owner, cur)
  if type(wrapper) ~= "function" then return false end
  rawset(G, name, wrapper)
  owner.hooks[name] = { orig = cur, wrapper = wrapper }
  self:_log("hook installed: " .. name)
  return true
end

function Instance:_gateReroll(kind, target, detail)
  self.stats.rerollBlocked = (self.stats.rerollBlocked or 0) + 1
  local key = nil
  if kind == "boon-reroll-gated" and type(target) == "table" then
    key = self:_lootKey(target)
  end
  self:_recordUnsynced(kind, detail or "blocked before NumRerolls deduction; no host per-player candidate",
    key or "reroll")
end

local function logProbe(inst, event, detail)
    local G = inst.G
    local rt = inst.rt
    if type(G) ~= "table" or type(rt) ~= "table" then
        local msg = "[BoonInput] " .. tostring(event) .. ":" .. tostring(detail)
        pcall(inst._log, inst, msg)
        return
    end

    local run = G.CurrentRun
    local hero = run and run.Hero
    local room = run and run.CurrentRoom
    local screens = G.ActiveScreens
    local anchors = G.ScreenAnchors

    local freeze = type(hero) == "table" and type(hero.FreezeInputKeys) == "table" and hero.FreezeInputKeys or nil
    local combat = type(hero) == "table" and type(hero.DisableCombatControlsKeys) == "table" and hero.DisableCombatControlsKeys or nil

    local freezeKeys, freezeCount = "", 0
    if freeze then
        for k in pairs(freeze) do
            local key = tostring(k)
            if freezeCount == 0 then
                freezeKeys = key
            elseif freezeCount == 1 then
                freezeKeys = freezeKeys .. "," .. key
            end
            freezeCount = freezeCount + 1
        end
    end

    local combatKeys, combatCount = "", 0
    if combat then
        for k in pairs(combat) do
            local key = tostring(k)
            if combatCount == 0 then
                combatKeys = key
            elseif combatCount == 1 then
                combatKeys = combatKeys .. "," .. key
            end
            combatCount = combatCount + 1
        end
    end

    local msg = string.format(
        "[BoonInput] %s:%s ObjectId=%s room=%s BoonMenu=%s coopChoosing=%s Freeze=%s(%d) Combat=%s(%d)",
        tostring(event),
        tostring(detail),
        tostring(hero and hero.ObjectId),
        tostring(room and room.Name),
        tostring(screens and screens.BoonMenu),
        tostring(rt.coopChoosing),
        freezeKeys,
        freezeCount,
        combatKeys,
        combatCount
    )

    pcall(inst._log, inst, msg)
    local remoteLog = rt.remoteLog
    if remoteLog and type(remoteLog.log) == "function" then
        pcall(remoteLog.log, remoteLog, "INFO", "BoonInput", msg, true)
    end
end

local function isOnline(inst)
    local rt = inst and inst.rt
    local net = rt and rt.net
    if not net or type(net.confirmedCount) ~= "function" then
        return false
    end
    local ok, count = pcall(net.confirmedCount, net)
    return ok and tonumber(count) and tonumber(count) >= 2
end

function Instance:_ensureHooks()
    local function boonMenuIsActive(G)
        local screens = G and G.ActiveScreens
        return type(screens) == "table" and screens.BoonMenu ~= nil and screens.BoonMenu ~= false
    end

    if self.closed then return end

    self:_bindGlobal("OpenUpgradeChoiceMenu", function(inst, orig)
        return function(...)
            pcall(logProbe, inst, "OpenUpgradeChoiceMenu", "enter")
            local rt = inst.rt
            local coop = isOnline(inst)
            local old = rt.coopChoosing
            rt.coopChoosing = true
            local r = pack(pcall(orig, ...))
            rt.coopChoosing = old
            if coop then
                pcall(logProbe, inst, "OpenUpgradeChoiceMenu", "return ok=" .. tostring(r[1]))
            end
            if not r[1] then error(r[2], 0) end
            return unpack(r, 2, r.n)
        end
    end, self)

    self:_bindGlobal("CloseUpgradeChoiceScreen", function(inst, orig)
        return function(screen, button)
            local G = inst.G
            local rt = inst.rt
            local online = isOnline(inst)

            if online then
                pcall(logProbe, inst, "CloseUpgradeChoiceScreen", "enter")
            end

            local oldRun = G and G.CurrentRun or nil
            local oldHero = oldRun and oldRun.Hero or nil
            local oldRoom = oldRun and oldRun.CurrentRoom or nil
            local oldFreeze = oldHero and oldHero.FreezeInputKeys or nil
            local oldKey = oldFreeze and oldFreeze.BoonMenuOpen or nil

            local entryActive = boonMenuIsActive(G)
            local entryChoice = G and G.ScreenAnchors and G.ScreenAnchors.ChoiceScreen or nil
            local entryMatching = entryActive and entryChoice == screen
            local entryHasKey = oldKey ~= nil

            local r = pack(pcall(orig, screen, button))
            if online then
                pcall(logProbe, inst, "CloseUpgradeChoiceScreen", "return ok=" .. tostring(r[1]))
            end

            if not r[1] then
                error(r[2], 0)
            end

            if online and entryMatching and entryHasKey then
                local ok, repaired = pcall(function()
                    if screen.KeepOpen ~= false then return false, "keepopen" end
                    if boonMenuIsActive(G) then return false, "menu-still-active" end
                    if G.ScreenAnchors and G.ScreenAnchors.ChoiceScreen ~= nil then
                        return false, "choice-anchor-present"
                    end

                    if G.CurrentRun ~= oldRun then return false, "run-changed" end
                    if not oldRun or oldRun.Hero ~= oldHero then return false, "hero-changed" end
                    if not oldRoom or oldRun.CurrentRoom ~= oldRoom then return false, "room-changed" end
                    if not oldHero or oldHero.IsDead then return false, "hero-not-alive" end

                    local freeze = oldHero.FreezeInputKeys
                    if type(freeze) ~= "table" or freeze.BoonMenuOpen ~= oldKey then
                        return false, "key-changed"
                    end
                    for k in pairs(freeze) do
                        if k ~= "BoonMenuOpen" then return false, "other-freeze-key" end
                    end

                    local combat = oldHero.DisableCombatControlsKeys
                    if type(combat) == "table" and next(combat) ~= nil then
                        return false, "combat-keys-present"
                    end

                    if not isOnline(inst) then return false, "offline" end

                    local okUnfreeze, errUnfreeze = pcall(G.UnfreezePlayerUnit, "BoonMenuOpen")
                    if not okUnfreeze then return false, "unfreeze-error:" .. tostring(errUnfreeze) end

                    local okVulnerable, errVulnerable = pcall(G.SetPlayerVulnerable, "BoonMenuOpen")
                    if not okVulnerable then return false, "vulnerable-error:" .. tostring(errVulnerable) end

                    return true, "repaired"
                end)

                if ok then
                    pcall(logProbe, inst, "CloseUpgradeChoiceScreen", "repair=" .. tostring(repaired))
                else
                    pcall(logProbe, inst, "CloseUpgradeChoiceScreen", "repair-probe-error=" .. tostring(repaired))
                end
            end

            return unpack(r, 2, r.n)
        end
    end, self)
end

function Instance:update(now)
    if self.closed then return end
    self.lastUpdate = now
    self:_ensureHooks()
    if self.shop ~= nil then
        local ok, err = pcall(self.shop._ensureHooks, self.shop)
        if not ok then
            self:_log("shop ensureHooks error: " .. tostring(err))
        end
    end
end

function Instance:close()
  if self.closed then return false end
  self.closed = true
  if self.shop ~= nil and type(self.shop.close) == "function" then
    pcall(self.shop.close, self.shop)
  end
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
  self.lootInstance = {}
  self.lootSeq = {}
  self.shopLoot = {}
  self.lastBoon = {}
  self.localBoon = {}
  if type(self.scopes) == "table" then clearTable(self.scopes) end
  if type(self.rt) == "table" and self.rt.worldLoot == self then self.rt.worldLoot = nil end
  return true
end

function Instance:status()
  return {
    version = WorldLoot.version,
    closed = self.closed,
    sync = self:syncEnabled(),
    host = self:isHost(),
    hooks = self.hooks,
    stats = self.stats,
    lastSynced = self.lastSynced,
    lastUnsynced = self.lastUnsynced,
    lastPublished = self.lastPublished,
    lastUpdate = self.lastUpdate,
    shop = self.shop and type(self.shop.status) == "function" and self.shop:status() or nil,
  }
end

function WorldLoot.new(rt, opts)
  opts = opts or {}
  local self = setmetatable({
    rt = rt,
    bus = opts.bus or (type(rt) == "table" and rt.worldBus or nil),
    G = opts.game or (type(rt) == "table" and rt.game or nil) or _G,
    closed = false,
    hooks = {},
    epoch = 0,
    currentRunTable = nil,
    lootInstance = setmetatable({}, { __mode = "k" }),
    shopLoot = setmetatable({}, { __mode = "k" }),
    lootSeq = {},
    lastBoon = {},
    localBoon = {},
    scopes = setmetatable({}, { __mode = "k" }),
    _mainScopeKey = {},
    waitTicks = opts.waitTicks or WorldLoot.MAX_WAIT_TICKS,
    appliedRev = {},
    retiredRev = {},
    stats = {
      synced = 0, unsynced = 0, published = 0, rerollBlocked = 0, rerollHostLocal = 0,
      byKind = {}, unsyncedByKind = {}, publishedByKind = {},
    },
    logged = {}, logCount = 0,
  }, Instance)
  local reg = self:_registry()
  self.lootInstance = reg.instances
  self.shopLoot = reg.shopLoot
  self.lootSeq = reg.seq
  self.localBoon = reg.localBoon
  return self
end

function WorldLoot.install(rt, opts)
  if type(rt) ~= "table" then return nil, "BAD_RT" end
  if type(rt.worldLoot) == "table" and not rt.worldLoot.closed then return rt.worldLoot end
  local inst = WorldLoot.new(rt, opts)
  rt.worldLoot = inst
  local bus = inst:_bus()
  if type(bus) ~= "table" then
    inst:_log("worldBus unavailable at install; pass-through with sync disabled")
  else
    inst:_log("installed host=" .. tostring(inst:isHost()) .. " active=" .. tostring(inst:syncEnabled()) .. " (hooks bind when game globals exist)")
  end
  -- Internal Shop module. Failure is isolated: Loot still works for boons.
  local okLoad, Shop = pcall(loadSibling, "WorldShop.lua")
  if okLoad and type(Shop) == "table" and type(Shop.new) == "function" then
    local okNew, shop = pcall(Shop.new, inst)
    if okNew and type(shop) == "table" then
      inst.shop = shop
      if type(shop.install) == "function" then
        local okIns, err = pcall(shop.install, shop)
        if not okIns then inst:_log("WorldShop install failed: " .. tostring(err)) end
      end
    else
      inst:_log("WorldShop.new failed: " .. tostring(shop))
    end
  else
    inst:_log("WorldShop unavailable: " .. tostring(Shop))
  end
  inst:_ensureHooks()
  return inst
end

return WorldLoot
