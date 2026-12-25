-- Sync.lua - HadesConnect beta 1.0 synchronization layer (pure Lua 5.2).
-- Implements docs/SYNC-CONTRACT.md:
--   * hero snapshot sampling + sendRateHz throttled net:sendState
--   * enemy frame diff: host allocates netId (roomSeq*1000+spawnIndex) + spawn,
--     host broadcasts damage/kill; client sends hit/kill_req intents
--   * host authority validation (run/room/enemy/amount/alive) + boss gate clamp
--     (leave gate+1 HP) via native hades.Damage
--   * client applies authority events (never calls Kill; kill finishes via Damage)
--   * pending intent queue across disconnects (<=64, drop oldest, resend on reconnect)
--   * ghost interpolation for UI, pcall isolation on every net callback / tick

local Sync = {}
Sync.version = "1.0"
Sync.BOSS_THRESHOLDS = { 0.66, 0.33, 0.0 }

local EPS = 1e-6
local MAX_PENDING = 64
local MAX_SEEN = 2048
local TWO_PI = 2 * math.pi

-- O88: hook registry for real local Damage calls (keyed by the table that
-- holds Damage: _G in production, opts.hades in isolated fixtures). The
-- wrapper forwards every call and preserves its error; only a bound client
-- training proxy records a separate one-shot local-hit intent.
local LOCAL_HIT_HOOKS = setmetatable({}, { __mode = "k" })
local SCALED_ENEMIES = setmetatable({}, { __mode = "k" })

local function shallowCopy(t)
  local out = {}
  if type(t) == "table" then
    for k, v in pairs(t) do out[k] = v end
  end
  return out
end

local function isFiniteNumber(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function isHiddenMap(name)
  return type(name) == "string" and (name == "DeathArea" or name:sub(1, 9) == "DeathArea")
end

local function isKnownRoom(name)
  return type(name) == "string" and name ~= "" and not isHiddenMap(name)
end

-- Room-instance token: "<host session sid>:<monotonic seq>". The seq never
-- resets when a same-name room is entered again, so old damage/kill/spawn and
-- travel packets from the previous instance can be rejected by token.
local function parseInstToken(tok)
  if type(tok) ~= "string" or #tok > 40 then return nil end
  local sid, seq = tok:match("^(%d+):(%d+)$")
  sid, seq = tonumber(sid), tonumber(seq)
  if not sid or not seq then return nil end
  if sid < 0 or seq < 1 then return nil end
  return math.floor(sid), math.floor(seq)
end

local function sortKeys(a, b)
  if type(a) == type(b) and (type(a) == "number" or type(a) == "string") then
    return a < b
  end
  return tostring(a) < tostring(b)
end

-- ---------------------------------------------------------------------------
-- pure interpolation helpers (also usable directly by UI / tests)
-- ---------------------------------------------------------------------------
function Sync.shortestAngle(a, b)
  local d = (b - a) % TWO_PI
  if d > math.pi then d = d - TWO_PI end
  if d < -math.pi then d = d + TWO_PI end
  return d
end

function Sync.interpolate(a, b, alpha)
  alpha = tonumber(alpha) or 0
  if alpha < 0 then alpha = 0 elseif alpha > 1 then alpha = 1 end
  if a == nil and b == nil then return nil end
  if a == nil then return shallowCopy(b) end
  if b == nil then return shallowCopy(a) end
  if a.room ~= b.room then return shallowCopy(b) end
  local ax, ay = tonumber(a.x) or 0, tonumber(a.y) or 0
  local bx, by = tonumber(b.x) or 0, tonumber(b.y) or 0
  local dx, dy = bx - ax, by - ay
  if dx * dx + dy * dy > 600 * 600 then return shallowCopy(b) end
  local out = shallowCopy(b)
  out.x = ax + dx * alpha
  out.y = ay + dy * alpha
  local af, bf = tonumber(a.facing) or 0, tonumber(b.facing) or 0
  out.facing = af + Sync.shortestAngle(af, bf) * alpha
  return out
end

-- ---------------------------------------------------------------------------
-- game API adapter (opts.hades table, or dynamic globals when absent)
-- ---------------------------------------------------------------------------
function Sync:_hfield(cap, lower)
  local h = self.opts.hades
  if type(h) == "table" then
    local ok, v = pcall(function() return h[cap] end)
    if ok and v ~= nil then return v end
    if lower then
      local ok2, v2 = pcall(function() return h[lower] end)
      if ok2 and v2 ~= nil then return v2 end
    end
  end
  return _G[cap]
end

function Sync:_hcall(cap, lower, ...)
  local args = table.pack(...)
  local n = args.n
  local h = self.opts.hades
  local errMsg
  if type(h) == "table" then
    local hok, fc = pcall(function() return h[cap] end)
    if hok and type(fc) == "function" then
      local r = table.pack(pcall(fc, table.unpack(args, 1, n)))
      if r[1] then return true, r[2], r[3], r[4], r[5] end
      errMsg = r[2]
      local lok, fl = pcall(function() return lower and h[lower] or nil end)
      if lok and type(fl) == "function" and fl ~= fc then
        local r2 = table.pack(pcall(fl, h, table.unpack(args, 1, n)))
        if r2[1] then return true, r2[2], r2[3], r2[4], r2[5] end
        errMsg = errMsg or r2[2]
      end
      return false, errMsg
    end
    if lower then
      local lok, fl = pcall(function() return h[lower] end)
      if lok and type(fl) == "function" then
        local r = table.pack(pcall(fl, h, table.unpack(args, 1, n)))
        if r[1] then return true, r[2], r[3], r[4], r[5] end
        local r2 = table.pack(pcall(fl, table.unpack(args, 1, n)))
        if r2[1] then return true, r2[2], r2[3], r2[4], r2[5] end
        return false, r2[2] or r[2]
      end
    end
  end
  local g = _G[cap]
  if type(g) == "function" then
    local r = table.pack(pcall(g, table.unpack(args, 1, n)))
    if r[1] then return true, r[2], r[3], r[4], r[5] end
    return false, r[2]
  end
  return false, errMsg or ("missing API " .. tostring(cap))
end

function Sync:_getRun()
  local run = self:_hfield("CurrentRun", "currentRun")
  if type(run) == "table" then return run end
  return nil
end

function Sync:_getEnemies()
  local ae = self:_hfield("ActiveEnemies", "activeEnemies")
  local map = {}
  if type(ae) == "function" then
    local ok, res = pcall(ae)
    if not ok or type(res) ~= "table" then
      local h = self.opts.hades
      if type(h) == "table" then
        ok, res = pcall(ae, h)
      else
        ok, res = false, nil
      end
    end
    if ok and type(res) == "table" then
      for _, e in pairs(res) do
        if type(e) == "table" then
          local id = e.ObjectId
          if id == nil then id = e.Id end
          if id ~= nil then map[id] = e end
        end
      end
    end
    return map
  elseif type(ae) == "table" then
    for k, e in pairs(ae) do
      if type(e) == "table" then
        local id = e.ObjectId
        if id == nil then id = k end
        map[id] = e
      end
    end
    return map
  end
  return map
end

function Sync:_roomName(run)
  run = run or self:_getRun()
  -- Real map name first (CO2): GetMapName({}) reflects the actual engine map,
  -- while run.CurrentRoom.Name can lag behind during/after room switches.
  local ok, real = self:_hcall("GetMapName", "getMapName", {})
  if ok and type(real) == "string" and real ~= "" then return real end
  if type(run) == "table" and type(run.CurrentRoom) == "table" then
    local n = run.CurrentRoom.Name
    if n ~= nil then return tostring(n) end
  end
  return ""
end

function Sync:_getLocation(id)
  local ok, loc = self:_hcall("GetLocation", "getLocation", { Id = id, ObjectId = id })
  if ok and type(loc) == "table" then
    local x = tonumber(loc.X)
    if x == nil then x = tonumber(loc.x) end
    local y = tonumber(loc.Y)
    if y == nil then y = tonumber(loc.y) end
    if x ~= nil and y ~= nil then return x, y end
  end
  return nil, nil
end

function Sync:_getAngle(id)
  local ok, ang = self:_hcall("GetAngle", "getAngle", { Id = id, ObjectId = id })
  if ok and isFiniteNumber(tonumber(ang)) then return tonumber(ang) end
  return nil
end

function Sync:_callDamage(objId, amount, attackerId, remote, victim)
  -- Combat.lua takes the actual unit and a trigger table. Only legacy
  -- hitEnemy adapters use a single argument; ActiveEnemies() alone is
  -- not an API discriminator.
  -- Choose once: a failed/void call may already have changed game state.
  local damage = self:_hfield("Damage", "damage")
  if type(damage) ~= "function" then return false, "missing Damage" end
  victim = victim or self:_getEnemies()[objId]
  if type(victim) ~= "table" then return false, "no-victim" end
  local adapter = self.opts.hades
  local legacy = type(adapter) == "table" and type(adapter.hitEnemy) == "function"
      and type(adapter.ActiveEnemies) == "function"
  if not legacy then
    if type(victim) ~= "table" or victim.Health == nil or victim.IsDead
        or (victim.ObjectId ~= nil and victim.ObjectId ~= objId) then
      return false, "invalid victim"
    end
    -- A network peer id is not an engine AttackerId. Leave invulnerability,
    -- armor and phase handling to Damage; never set PureDamage.
    -- O88: DisplayDamageText builds a ScreenAnchors key from
    -- EffectName or SourceProjectile; both nil crashes the native thread after
    -- Health was already deducted. Supply a synthetic, non-table SourceProjectile
    -- (EffectName stays nil so damage multipliers / modifier gates stay native).
    local trigger = { DamageAmount = amount, triggeredById = objId, TriggeredByTable = victim,
      SourceProjectile = "HadesConnectRemoteHit",
      Remote = remote == true, RemotePeerId = attackerId,
      _hcSyncAuthority = true }
    if adapter and adapter ~= _G and damage ~= _G.Damage then
      trigger.AttackerId = attackerId
    end
    if remote and self:_isBossEnemy(victim) then
      -- DamageEnemy honors MinHealth after applying native multipliers.
      trigger.MinHealth = math.max(1, victim.Health - amount)
    end
    return pcall(damage, victim, trigger)
  end
  local args = {
    ObjectId = objId, Id = objId, TargetId = objId,
    Amount = amount, AttackerId = attackerId, Remote = remote and true or false,
  }
  return pcall(damage, args)
end

-- ---------------------------------------------------------------------------
-- O88: real local Damage hook (independent from synced/authoritative Damage)
-- ---------------------------------------------------------------------------
function Sync:_installLocalHitHook()
  if self._localHitHook ~= nil then return true end
  local target = type(self.opts.hades) == "table" and self.opts.hades or _G
  if type(target) ~= "table" then return false end
  local key = "Damage"
  local h = LOCAL_HIT_HOOKS[target]
  if h ~= nil then
    if rawget(target, key) == h.wrapper then
      h.owners[self] = true
      self._localHitHook = h
      return true
    end
    LOCAL_HIT_HOOKS[target] = nil
    h = nil
  end
  local orig = rawget(target, key)
  if type(orig) ~= "function" then return false end
  local wrapper
  wrapper = function(...)
    local victim, trigger = ...
    local caps = nil
    if type(trigger) == "table" and trigger._hcSyncAuthority ~= true then
      for owner in pairs(h.owners) do
        if not owner.closed then
          local okb, cap = pcall(owner._beginLocalHit, owner, victim, trigger)
          if okb and type(cap) == "table" then
            if caps == nil then caps = {} end
            caps[#caps + 1] = cap
          end
        end
      end
    end
    local res = table.pack(pcall(h.orig, ...))
    if caps ~= nil then
      for i = 1, #caps do
        local cap = caps[i]
        pcall(cap.owner._finishLocalHit, cap.owner, cap, victim)
      end
    end
    if not res[1] then error(res[2], 0) end
    return table.unpack(res, 2, res.n)
  end
  h = { target = target, key = key, orig = orig, wrapper = wrapper,
        owners = setmetatable({}, { __mode = "k" }) }
  if not pcall(rawset, target, key, wrapper) then return false end
  LOCAL_HIT_HOOKS[target] = h
  h.owners[self] = true
  self._localHitHook = h
  return true
end

function Sync:_removeLocalHitHook()
  local h = self._localHitHook
  if h == nil then return end
  h.owners[self] = nil
  local any = false
  for _ in pairs(h.owners) do any = true; break end
  if not any then
    if rawget(h.target, h.key) == h.wrapper then
      pcall(rawset, h.target, h.key, h.orig)
    end
    if LOCAL_HIT_HOOKS[h.target] == h then LOCAL_HIT_HOOKS[h.target] = nil end
  end
  self._localHitHook = nil
end

-- Decide before the original Damage runs whether this is a real local hit on
-- one of our bound client training proxies. Synced/remote/authority calls and
-- another unit's attacker never qualify.
function Sync:_beginLocalHit(victim, trigger)
  if self.closed or self:_isHost() then return nil end
  if type(victim) ~= "table" or type(trigger) ~= "table" then return nil end
  if trigger._hcSyncAuthority == true or trigger.Remote == true then return nil end
  if trigger.SourceProjectile == "HadesConnectRemoteHit" then return nil end
  if victim.IsDead == true then return nil end
  local objId = tonumber(victim.ObjectId)
  if not isFiniteNumber(objId) or objId <= 0 then return nil end
  local b = self.trainingBindings and self.trainingBindings[objId] or nil
  local ordinary = victim.HCTrainingProxy ~= true
  if ordinary then
    if self.combat and self.combat:owns(self:_roomName(self:_getRun())) then return end
    local id = self.netByObj[objId]
    if not id or self.objByNet[id] ~= objId or self.retiredEnemies[id]
        or victim.DamageType ~= "Enemy" or not self.confirmedInst
        or victim.CannotDieFromDamage or not self:_isConnected() then return nil end
    b = { netId = id, inst = self.confirmedInst.token }
  elseif b == nil or b.dead or b.netId == nil then return nil end
  local hpBefore = tonumber(victim.Health) or 0
  if hpBefore <= 0 then return nil end
  local run = self:_getRun()
  if type(run) ~= "table" then return nil end
  local hero = run.Hero
  local hasAttacker = trigger.AttackerTable ~= nil or trigger.AttackerId ~= nil
  if ordinary and not hasAttacker then return nil end
  if hasAttacker then
    if type(hero) ~= "table" then return nil end
    local heroId = tonumber(hero.ObjectId)
    local at = trigger.AttackerTable
    local aid = tonumber(trigger.AttackerId)
    local byHero = (at == hero)
        or (heroId ~= nil and aid ~= nil and aid == heroId)
        or (type(at) == "table" and heroId ~= nil and tonumber(at.ObjectId) == heroId)
    if not byHero then return nil end
  end
  local room = self:_roomName(run)
  if not self:_sameRoom(room) then return nil end
  local hi, ci = self.hostInst, self.confirmedInst
  if hi == nil or ci == nil or ci.token ~= hi.token or b.inst ~= hi.token then return nil end
  local cap = { owner = self, objId = objId, netId = b.netId, inst = b.inst, room = room,
    hpBefore = hpBefore, normal = ordinary }
  if ordinary then
    cap.trigger, cap.floor = trigger, trigger.MinHealth
    cap.armor = tonumber(victim.HealthBuffer) or 0
    cap.shields = tonumber(victim.HitShields) or 0
    -- Only the host may finish this unit; never change the host's health floor.
    trigger.MinHealth = math.max(1, cap.floor or 0)
  end
  return cap
end

-- Runs after the original Damage returns OR throws. The native call already
-- deducted Health; capture that real delta once and send one hit intent even
-- when presentation failed after the deduction (the wrapper rethrows).
function Sync:_finishLocalHit(cap, victim)
  if cap.normal then cap.trigger.MinHealth = cap.floor end
  if self.closed or type(cap) ~= "table" or type(victim) ~= "table" then return end
  local hpAfter = tonumber(victim.Health)
  if not isFiniteNumber(hpAfter) then return end
  local amount = cap.hpBefore - hpAfter
  if cap.normal then
    if self.netByObj[cap.objId] ~= cap.netId or self.retiredEnemies[cap.netId] then return end
    local landed = tonumber(cap.trigger.DamageAmount) or 0
    if hpAfter == 1 and not cap.floor and landed >= cap.hpBefore and cap.armor <= 0 and cap.shields <= 0
        and cap.trigger.IsInvulnerable ~= true and not victim.Invulnerable then
      amount = cap.hpBefore
    end
    if cap.shields > (tonumber(victim.HitShields) or 0) then
      amount = math.max(1, landed)
    else
      amount = amount + math.max(0, cap.armor - (tonumber(victim.HealthBuffer) or 0))
    end
    self:_refreshPrevEnemy(cap.objId, victim)
  end
  if not isFiniteNumber(amount) or amount <= EPS then return end
  amount = math.min(amount, cap.normal and (victim.MaxHealth or cap.hpBefore) or cap.hpBefore, 9999)
  local b = self.trainingBindings and self.trainingBindings[cap.objId] or nil
  if not cap.normal and (b == nil or b.dead or b.netId ~= cap.netId or b.inst ~= cap.inst) then return end
  local run = self:_getRun()
  if type(run) ~= "table" then return end
  local room = self:_roomName(run)
  if room ~= cap.room or not self:_sameRoom(room) then return end
  local hi, ci = self.hostInst, self.confirmedInst
  if hi == nil or ci == nil or ci.token ~= cap.inst or hi.token ~= cap.inst then return end
  self._localHitSeq = (self._localHitSeq or 0) + 1
  local hitId = tostring(self._localHitNonce or "c") .. ":" .. tostring(cap.inst)
    .. ":" .. tostring(self._localHitSeq)
  self:_noteFirstHitSettle("client-local-hit", cap.objId, cap.netId, cap.hpBefore, hpAfter, amount)
  self:_sendIntent("hit", { run = self.run, room = room, enemy = cap.netId,
    amount = amount, weapon = "local", inst = cap.inst, hitId = hitId })
  self.stats.hits = self.stats.hits + 1
end

-- ---------------------------------------------------------------------------
-- net helpers
-- ---------------------------------------------------------------------------
function Sync:_isHost()
  local net = self.net
  if type(net) == "table" then
    if type(net.isHost) == "function" then
      local ok, v = pcall(net.isHost, net)
      if ok then return v == true end
    end
    if net.role ~= nil then return net.role == "host" end
  end
  return false
end

function Sync:_isConnected()
  local net = self.net
  if type(net) == "table" then
    if type(net.isConnected) == "function" then
      local ok, v = pcall(net.isConnected, net)
      if ok then return v == true end
    end
    if type(net.state) == "function" then
      local ok, st = pcall(net.state, net)
      if ok then return st == "hosting" or st == "connected" end
    end
  end
  return type(net) == "table" and type(net.sendEvent) == "function"
end

function Sync:_peerId()
  local net = self.net
  if type(net) == "table" and type(net.peerId) == "function" then
    local ok, v = pcall(net.peerId, net)
    if ok and v ~= nil then return v end
  end
  if self.selfId ~= nil then return self.selfId end
  if self:_isHost() then return 1 end
  return nil
end

function Sync:_roleName()
  local net = self.net
  if type(net) == "table" then
    if type(net.isHost) == "function" then
      local ok, v = pcall(net.isHost, net)
      if ok and v then return "host" end
    end
    if type(net.role) == "string" then return net.role end
  end
  if self.opts.role == "host" or self.opts.role == "client" then return self.opts.role end
  local cfg = self.opts.cfg
  if type(cfg) == "table" then
    if cfg.role == "host" then return "host" end
    if cfg.role == "join" then return "client" end
  end
  return "off"
end

function Sync:_now()
  if type(self.opts.now) == "function" then
    local ok, v = pcall(self.opts.now)
    if ok and isFiniteNumber(tonumber(v)) then return tonumber(v) end
  end
  return self.lastNow or 0
end

-- ---------------------------------------------------------------------------
-- listeners / logging
-- ---------------------------------------------------------------------------
function Sync:on(name, fn)
  if type(fn) ~= "function" then return false end
  local list = self.listeners[name]
  if not list then list = {}; self.listeners[name] = list end
  list[#list + 1] = fn
  return true
end

function Sync:emit(name, ...)
  local list = self.listeners[name]
  if not list then return end
  for i = 1, #list do
    local ok, err = pcall(list[i], ...)
    if not ok and name ~= "log" then
      local llist = self.listeners.log
      if llist then
        for j = 1, #llist do pcall(llist[j], "listener " .. tostring(name) .. " error: " .. tostring(err)) end
      end
    end
  end
end

function Sync:log(msg)
  msg = tostring(msg)
  self.logs[#self.logs + 1] = msg
  if #self.logs > 60 then table.remove(self.logs, 1) end
  if type(self._logSink) == "function" then pcall(self._logSink, msg) end
  self:emit("log", msg)
end

-- ---------------------------------------------------------------------------
-- constructor
-- ---------------------------------------------------------------------------
Sync.__index = Sync

function Sync.new(net, opts)
  opts = type(opts) == "table" and opts or {}
  local self = setmetatable({}, Sync)
  self.net = type(net) == "table" and net or {}
  self.opts = opts
  local cfg = type(opts.cfg) == "table" and opts.cfg or nil
  self.cfg = cfg
  self.sendRateHz = tonumber(opts.sendRateHz) or (cfg and tonumber(cfg.sendRateHz)) or 20
  if self.sendRateHz <= 0 then self.sendRateHz = 20 end
  self.sendInterval = 1000 / self.sendRateHz
  self.staleMs = tonumber(opts.staleMs) or (cfg and tonumber(cfg.staleMs)) or 500
  self.interpDelayMs = tonumber(opts.interpDelayMs) or (cfg and tonumber(cfg.interpDelayMs)) or 100
  self.run = (cfg and cfg.run) or opts.run or "r1"
  self.lastLocalRoom = nil
  self._roomEpoch = 0
  self._roomEpochAt = nil
  self._logSink = opts.log

  self.listeners = { applied = {}, log = {} }
  self.logs = {}
  self.stats = {
    hits = 0, damageBroadcast = 0, clamped = 0, dedup = 0,
    rejectedInstances = 0, rejectedOldInstance = 0, rejectedUnconfirmed = 0,
    instanceDeferred = 0, instanceConfirmed = 0,
  }

  self.netByObj = {}
  self.objByNet = {}
  self.metaByNet = {}
  self.authHp = {}
  self.prevEnemies = {}
  self.pendingSpawns = {}
  -- O81: WorldRooms temporary HCTrainingProxy mirrors bound to host targets.
  self.trainingBindings = {}
  -- O88: one-line first real hit settlement log per Sync instance.
  self.scaledEnemies = SCALED_ENEMIES
  self.mirrors = {}
  self.retiredEnemies = {}
  self._firstHitSettled = false
  self._localHitHook = nil
  self._localHitSeq = 0
  self._localHitNonce = tostring(self)
  self.pending = {}
  self._seenIntentHits = {}
  self._seenIntentOrder = {}
  self.seenEvents = {}
  self.seenOrder = {}
  self.hist = {}
  self.ghostPids = {}
  self.lastNow = nil
  self.lastSendMs = nil
  self.roomSeq = 0
  self.spawnIndex = 0
  self.lastHostRoom = nil
  self.hostRoom = nil
  -- Host-authoritative room instance state.
  self.roomInstSid = nil
  self.roomInstSeq = 0
  self.roomInstRoom = nil
  self.roomInstToken = nil
  self.roomInstAt = nil
  self.roomInstReason = nil
  -- Client-learned host instance (from room_change/sync_full/arrival confirm).
  self.hostInst = nil
  self.confirmedInst = nil
  self._instFloorSid = nil
  self._instFloorSeq = 0
  self._instStrict = false
  self._deferredInstEvents = {}
  self._pendingHostEntry = nil
  self._wasLoading = false
  self._logThrottle = {}
  self._heroLifeLog = nil
  self._intentPausedRoom = nil
  self.doors = {}
  self.rewards = {}
  self.roster = nil
  self.selfId = nil
  self.syncFullPending = false
  self.closed = false

  self:_registerCallbacks()
  if not self:_isHost() then pcall(self._installLocalHitHook, self) end
  return self
end

function Sync:_registerCallbacks()
  local net = self.net
  if type(net) ~= "table" or type(net.on) ~= "function" then return end
  local handlers = {
    state = self._onState,
    event = self._onEvent,
    peer_joined = self._onPeerJoined,
    peer_left = self._onPeerLeft,
    connected = self._onConnected,
    closed = self._onClosed,
    log = self._onNetLog,
  }
  local names = { "state", "event", "peer_joined", "peer_left", "connected", "closed", "log" }
  for i = 1, #names do
    local name = names[i]
    local handler = handlers[name]
    local ok, err = pcall(net.on, net, name, function(...)
      if self.closed then return end
      local args = table.pack(...)
      local ok2, err2 = pcall(handler, self, table.unpack(args, 1, args.n))
      if not ok2 then self:log("callback " .. name .. " error: " .. tostring(err2)) end
    end)
    if not ok then self:log("net:on(" .. name .. ") failed: " .. tostring(err)) end
  end
end

-- ---------------------------------------------------------------------------
-- net callbacks
-- ---------------------------------------------------------------------------
function Sync:_onNetLog(text)
  self:log("[net] " .. tostring(text))
end

function Sync:_onConnected(selfId, roster, hostConfig, rejoin)
  self.selfId = selfId
  self.roster = roster
  -- A fresh session must never reuse ghost history from before the link.
  self:_markRoomEpoch()
  if type(hostConfig) == "table" then
    local hz = tonumber(hostConfig.sendRateHz)
    local explicit = self.opts.sendRateHz or (self.cfg and self.cfg.sendRateHz)
    if hz and hz > 0 and not explicit and not self:_isHost() then
      self.sendRateHz = hz
      self.sendInterval = 1000 / hz
    end
  end
  self:log("connected id=" .. tostring(selfId) .. " rejoin=" .. tostring(rejoin))
  if not self:_isHost() then
    -- A reconnect never inherits the previous confirmation; a fresh
    -- room_change/sync_full or arrival confirmation is required.
    self.confirmedInst = nil
    -- Only flush pending intents that belong to the room we are actually in.
    -- A stale queue from another room must be cleared by _tick before any
    -- resend (CO2 U2).
    local cur = self:_roomName(self:_getRun())
    if self:_sameRoom(cur) and (self.lastLocalRoom == nil or self.lastLocalRoom == cur) then
      self:_flushPending()
    end
  end
end

function Sync:_onClosed(reason)
  self.hist = {}
  self.ghostPids = {}
  self.hostRoom = nil
  self._intentPausedRoom = nil
  if not self:_isHost() then
    self.confirmedInst = nil
    self.hostInst = nil
    self._deferredInstEvents = {}
  end
  self._pendingHostEntry = nil
  self:_markRoomEpoch()
  self:_clearEnemyMappings()
  self:log("closed: " .. tostring(reason))
end

function Sync:_onPeerJoined(pid, name, isRejoin)
  self:log("peer_joined " .. tostring(pid) .. " name=" .. tostring(name) .. " rejoin=" .. tostring(isRejoin))
  if self:_isHost() then
    -- Defer the full snapshot to _tick so it is sent only after the current
    -- room is evaluated and stale mappings/pending intents are cleaned up.
    self.syncFullPending = true
  end
end

function Sync:_onPeerLeft(pid, name, reason)
  -- Drop every trace of the departed peer so stale ghost markers / history do
  -- not linger on screen or feed getGhosts() after a timeout or kick.
  if pid ~= nil then
    self.hist[pid] = nil
    self.ghostPids[pid] = nil
  end
  self:log("peer_left " .. tostring(pid) .. " name=" .. tostring(name) .. " reason=" .. tostring(reason))
end

function Sync:_throttledLog(key, intervalMs, text)
  if type(key) ~= "string" then key = tostring(key) end
  local now = self.lastNow or self:_now()
  local rec = self._logThrottle[key]
  if rec ~= nil and (now - rec.at) < (tonumber(intervalMs) or 5000) then
    rec.suppressed = rec.suppressed + 1
    return false
  end
  local extra = ""
  if rec ~= nil and rec.suppressed > 0 then extra = " (+" .. tostring(rec.suppressed) .. " suppressed)" end
  self._logThrottle[key] = { at = now, suppressed = 0 }
  self:log(tostring(text) .. extra)
  return true
end

function Sync:_onState(snap, fromPlayerId)
  if type(snap) ~= "table" then return end
  local pid = snap.playerId
  if pid == nil then pid = fromPlayerId end
  if pid == nil then return end
  local selfId = self:_peerId()
  if selfId ~= nil and pid == selfId then return end
  local recvMs = tonumber(snap.recvMs) or self.lastNow or self:_now()
  local copy = shallowCopy(snap)
  copy.playerId = pid
  copy.recvMs = recvMs
  copy._epoch = self._roomEpoch
  local lst = self.hist[pid]
  if lst ~= nil and #lst > 0 and lst[#lst]._epoch ~= self._roomEpoch then
    -- Never interpolate a ghost position across a room transition: only
    -- states received after the switch may seed the new history.
    lst = nil
    self.hist[pid] = nil
  end
  if not lst then lst = {}; self.hist[pid] = lst end
  lst[#lst + 1] = copy
  while #lst > 3 do table.remove(lst, 1) end
  self.ghostPids[pid] = true
end

function Sync:_onEvent(eventId, kind, payload, from, cid)
  if type(kind) ~= "string" or #kind == 0 then return end
  -- WorldBus owns "wb"; Features owns "hero_fx" on its own listener.
  if kind == "combat_net" or kind == "wb" or kind == "hero_fx" or kind == "coop_life" or kind == "door_ready" then return end
  if payload == nil then payload = {} end
  if type(payload) ~= "table" then
    self:log("event dropped: payload not table kind=" .. tostring(kind))
    return
  end
  if self.combat and self.combat:owns(self:_roomName(self:_getRun()))
      and (kind=="hit" or kind=="damage" or kind=="kill" or kind=="spawn") then return end
  eventId = tonumber(eventId) or 0
  if eventId == 0 then
    if self:_isHost() then
      self:_handleIntent(kind, payload, from, cid)
    else
      self:log("intent ignored on client: " .. kind)
    end
    return
  end
  -- authoritative event (eventId > 0)
  if self:_isHost() then return end
  -- Dedup is scoped by the host session id carried in inst. A reconnect to
  -- the same host keeps the key (old damage replay stays blocked); a fresh
  -- host session with reused event ids gets its own namespace.
  local seenKey = eventId
  if type(payload.inst) == "string" then
    local instSid = parseInstToken(payload.inst)
    if instSid ~= nil then
      seenKey = tostring(instSid) .. ":" .. tostring(eventId)
    end
  end
  if self.seenEvents[seenKey] then
    self.stats.dedup = self.stats.dedup + 1
    self:log("duplicate event ignored id=" .. tostring(eventId) .. " kind=" .. kind)
    return
  end
  self.seenEvents[seenKey] = true
  self.seenOrder[#self.seenOrder + 1] = seenKey
  while #self.seenOrder > MAX_SEEN do
    local old = table.remove(self.seenOrder, 1)
    self.seenEvents[old] = nil
  end
  if from == nil then from = 1 end
  local ok, err = pcall(self._applyAuthoritative, self, kind, payload, from, eventId)
  if not ok then self:log("apply " .. kind .. " error: " .. tostring(err)) end
end

-- ---------------------------------------------------------------------------
-- boss gate clamp (host authority side only)
-- ---------------------------------------------------------------------------
function Sync:_isBossEnemy(e)
  if type(e) ~= "table" then return false end
  return e.IsBoss == true or e.Kind == "boss" or e.IsBoss == 1
end

function Sync:_clampBoss(enemy, amount)
  if not self:_isBossEnemy(enemy) then return amount, false end
  local maxHp = tonumber(enemy.MaxHealth) or 0
  if maxHp <= 0 then return amount, false end
  local phase = tonumber(enemy.Phase) or 1
  phase = math.floor(phase)
  if phase < 1 then phase = 1 end
  local frac
  if type(enemy.Thresholds) == "table" then frac = tonumber(enemy.Thresholds[phase]) end
  if frac == nil then frac = Sync.BOSS_THRESHOLDS[phase] end
  if frac == nil then return amount, false end
  local gate
  if frac <= 0 then gate = 0 else gate = math.floor(maxHp * frac + 1e-9) end
  local low = gate + 1
  local hp = tonumber(enemy.Health) or maxHp
  if hp - amount <= gate then
    if hp > low then return hp - low, true end
    return 0, true
  end
  return amount, false
end

-- ---------------------------------------------------------------------------
-- room instances (host authority; clients only follow + confirm arrival)
-- ---------------------------------------------------------------------------
local MAX_DEFERRED_INST_EVENTS = 32

function Sync:_netSid()
  local net = self.net
  local v = nil
  if type(net) == "table" and type(net.sessionId) == "function" then
    local ok, res = pcall(net.sessionId, net)
    if ok then v = tonumber(res) end
  end
  if v == nil and type(net) == "table" then
    v = tonumber(net.hostSessionId or net.session)
  end
  if isFiniteNumber(v) and v >= 0 then return math.floor(v) end
  return nil
end

function Sync:_hostAdvanceInstance(room, now, reason)
  local sid = self:_netSid() or 0
  self.roomInstSeq = (self.roomInstSeq or 0) + 1
  self.roomInstSid = sid
  self.roomInstRoom = room
  self.roomInstToken = tostring(sid) .. ":" .. tostring(self.roomInstSeq)
  self.roomInstAt = now or self.lastNow or self:_now()
  self.roomInstReason = reason
  local inst = { sid = sid, seq = self.roomInstSeq, token = self.roomInstToken, room = room }
  self.hostInst = inst
  self.confirmedInst = inst
  self._instFloorSid = sid
  self._instFloorSeq = self.roomInstSeq
  self._instStrict = false
  self._deferredInstEvents = {}
  if reason ~= "initial" then
    self:log("room instance " .. tostring(self.roomInstToken) .. " room=" .. tostring(room)
      .. " reason=" .. tostring(reason) .. " roomSeq=" .. tostring(self.roomSeq))
  end
  return inst
end

function Sync:ensureHostInstance(room, source)
  if not self:_isHost() then return nil end
  if type(room) ~= "string" or room == "" then return nil end
  if self.roomInstToken == nil then
    return self:_hostAdvanceInstance(room, self.lastNow or self:_now(), "initial")
  end
  return {
    sid = self.roomInstSid, seq = self.roomInstSeq,
    token = self.roomInstToken, room = self.roomInstRoom,
  }
end

function Sync:roomInstance()
  if self:_isHost() then
    if self.roomInstToken == nil then return nil end
    return {
      sid = self.roomInstSid, seq = self.roomInstSeq,
      token = self.roomInstToken, room = self.roomInstRoom, role = "host",
    }
  end
  local inst = self.confirmedInst or self.hostInst
  if inst == nil then return nil end
  return {
    sid = inst.sid, seq = inst.seq, token = inst.token, room = inst.room,
    role = "client", confirmed = self.confirmedInst ~= nil and self.confirmedInst.token == inst.token,
  }
end

function Sync:_isLoading(curRoom, run)
  run = run or self:_getRun()
  if curRoom == nil then curRoom = self:_roomName(run) end
  if type(curRoom) ~= "string" or curRoom == "" then return true end
  if type(self.opts.inMap) == "function" then
    local ok, v = pcall(self.opts.inMap)
    if ok and v == false then return true end
  end
  if type(self.opts.paused) == "function" then
    local ok, v = pcall(self.opts.paused)
    if ok and v == true then return true end
  end
  local hero = type(run) == "table" and run.Hero or nil
  if type(hero) == "table" and hero.ObjectId ~= nil
      and type(self:_hfield("GetLocation", "getLocation")) == "function" then
    if self:_getLocation(hero.ObjectId) == nil then return true end
  end
  return false
end

function Sync:_invalidateLocalConfirmation(reason)
  if self:_isHost() then return end
  if self.confirmedInst ~= nil then
    self:log("instance confirmation cleared: " .. tostring(reason))
  end
  self.confirmedInst = nil
  self.hostInst = nil
  self._deferredInstEvents = {}
end

function Sync:_instanceReject(kind, reason, tok, expTok, from)
  self.stats.rejectedInstances = (self.stats.rejectedInstances or 0) + 1
  if reason == "old-instance" or reason == "stale-announce" or reason == "instance-mismatch" then
    self.stats.rejectedOldInstance = (self.stats.rejectedOldInstance or 0) + 1
  else
    self.stats.rejectedUnconfirmed = (self.stats.rejectedUnconfirmed or 0) + 1
  end
  self:_throttledLog("badinst_evt:" .. kind .. ":" .. reason, 5000,
    "event " .. kind .. " rejected: instance=" .. tostring(tok)
    .. " expected=" .. tostring(expTok) .. " reason=" .. reason
    .. " peer=" .. tostring(from))
end

function Sync:_deferInstEvent(kind, payload, from, eventId)
  local q = self._deferredInstEvents
  if #q >= MAX_DEFERRED_INST_EVENTS then
    table.remove(q, 1)
    self:log("deferred instance event dropped: queue full kind=" .. tostring(kind))
  end
  q[#q + 1] = { kind = kind, payload = shallowCopy(payload), from = from, eventId = eventId }
  self.stats.instanceDeferred = (self.stats.instanceDeferred or 0) + 1
end

function Sync:_flushDeferredInstEvents()
  local list = self._deferredInstEvents
  if #list == 0 then return 0 end
  self._deferredInstEvents = {}
  local tok = self.confirmedInst and self.confirmedInst.token or nil
  local applied = 0
  self:log("deferred instance events flushed count=" .. tostring(#list) .. " instance=" .. tostring(tok))
  for i = 1, #list do
    local ev = list[i]
    if tok ~= nil and type(ev.payload) == "table" and ev.payload.inst == tok then
      local ok, err = pcall(self._applyAuthoritative, self, ev.kind, ev.payload, ev.from, ev.eventId)
      if ok then applied = applied + 1 else self:log("deferred apply " .. tostring(ev.kind) .. " error: " .. tostring(err)) end
    end
  end
  return applied
end

function Sync:_validateIncomingInstance(kind, payload, from)
  if type(payload) ~= "table" then return true end
  local tok = payload.inst
  if tok == nil then return true end -- legacy senders: still gated by room checks
  local sid, seq = parseInstToken(tok)
  if sid == nil then
    self:_instanceReject(kind, "malformed", tok, self.roomInstToken or (self.hostInst and self.hostInst.token), from)
    return false
  end
  -- Host-side session ids identify the broadcaster on the host, but each
  -- client link has its own net:sessionId(). Only enforce a session id when
  -- an explicit hostSid provider is configured; otherwise authority comes
  -- from host-only eventId>0 broadcasts and token floors.
  local hs = self.opts.hostSid
  if type(hs) == "function" then
    local ok, expectSid = pcall(hs)
    if ok and type(expectSid) == "number" and expectSid > 0 and sid ~= math.floor(expectSid) then
      self:_instanceReject(kind, "wrong-session", tok, self.roomInstToken or (self.hostInst and self.hostInst.token), from)
      return false
    end
  end
  if kind == "room_change" or kind == "sync_full" then
    local room = kind == "room_change" and payload.to or payload.room
    if type(room) ~= "string" or room == "" then
      self:_instanceReject(kind, "bad-room", tok, nil, from)
      return false
    end
    if self._instFloorSid ~= nil and self._instFloorSid == sid then
      if self._instStrict and seq <= self._instFloorSeq then
        self:_instanceReject(kind, "stale-announce", tok, self.hostInst and self.hostInst.token, from)
        return false
      end
      if seq < self._instFloorSeq then
        self:_instanceReject(kind, "stale-announce", tok, self.hostInst and self.hostInst.token, from)
        return false
      end
    end
    if self.hostInst and self.hostInst.sid == sid and seq < self.hostInst.seq then
      self:_instanceReject(kind, "stale-announce", tok, self.hostInst.token, from)
      return false
    end
    return true
  end
  local exp = self.hostInst
  if exp == nil then
    self:_instanceReject(kind, "unconfirmed", tok, nil, from)
    return false
  end
  if tok ~= exp.token then
    local reason = "instance-mismatch"
    if sid == exp.sid and seq < exp.seq then reason = "old-instance" end
    self:_instanceReject(kind, reason, tok, exp.token, from)
    return false
  end
  if self.confirmedInst == nil or self.confirmedInst.token ~= tok then
    return false, "awaiting-confirm", true
  end
  return true
end

function Sync:_learnHostInstance(kind, payload)
  local room = kind == "room_change" and payload.to or payload.room
  local sid, seq = parseInstToken(payload.inst)
  if sid == nil or type(room) ~= "string" or room == "" then return nil end
  local inst = { sid = sid, seq = seq, token = payload.inst, room = room }
  local changed = self.hostInst == nil or self.hostInst.token ~= inst.token
  if changed and #self._deferredInstEvents > 0 then
    self:log("deferred instance events dropped: instance changed to " .. tostring(inst.token))
    self._deferredInstEvents = {}
  end
  self.hostInst = inst
  -- Keep an older confirmation in the same room until the client really
  -- crosses a door. Only a host move to another room invalidates it here.
  if self.confirmedInst ~= nil and self.confirmedInst.token ~= inst.token
      and self.confirmedInst.room ~= inst.room then
    self.confirmedInst = nil
  end
  if self._instFloorSid ~= sid or seq > self._instFloorSeq then
    self._instFloorSid = sid
    self._instFloorSeq = seq
  end
  self._instStrict = false
  return inst
end

function Sync:_sameRoomInstancePending(inst)
  inst = inst or self.hostInst
  return inst ~= nil and self.confirmedInst ~= nil
    and self.confirmedInst.token ~= inst.token
    and self.confirmedInst.room == inst.room
end

function Sync:_confirmCurrentInst(inst, source)
  inst = inst or self.hostInst
  if inst == nil then return false, "no-instance" end
  if self.confirmedInst ~= nil and self.confirmedInst.token ~= inst.token
      and self.confirmedInst.room == inst.room then
    self:_throttledLog("arrival_same_name_pending:" .. tostring(inst.token), 5000,
      "arrival confirmation deferred: same-name instance pending local arrival "
      .. "current=" .. tostring(self.confirmedInst.token) .. " next=" .. tostring(inst.token))
    return false, "awaiting-arrival"
  end
  local room = self:_roomName(self:_getRun())
  if inst.room ~= room then return false, "room-mismatch" end
  if self:_isLoading(room) then return false, "loading" end
  if self._instFloorSid ~= nil and self._instFloorSid == inst.sid then
    if self._instStrict and inst.seq <= self._instFloorSeq then return false, "old-instance" end
    if inst.seq < self._instFloorSeq then return false, "old-instance" end
  end
  if self.hostInst ~= nil and self.hostInst.sid == inst.sid and inst.seq < self.hostInst.seq then
    return false, "old-instance"
  end
  if self.confirmedInst ~= nil and self.confirmedInst.token == inst.token then
    return true, "already"
  end
  self.hostInst = inst
  self.confirmedInst = inst
  self._instFloorSid = inst.sid
  self._instFloorSeq = inst.seq
  self._instStrict = false
  self.stats.instanceConfirmed = (self.stats.instanceConfirmed or 0) + 1
  self:log("arrival confirmed instance=" .. tostring(inst.token) .. " room=" .. tostring(inst.room)
    .. " source=" .. tostring(source))
  self:_flushDeferredInstEvents()
  return true, "confirmed"
end

function Sync:confirmRoomInstance(info, source)
  if self:_isHost() then return true, "host" end
  if type(info) ~= "table" then return false, "bad-info" end
  local tok = info.token or info.inst
  local sid, seq = parseInstToken(tok)
  if sid == nil then return false, "malformed" end
  if info.sid ~= nil and math.floor(tonumber(info.sid) or -1) ~= sid then return false, "sid-mismatch" end
  if info.seq ~= nil and math.floor(tonumber(info.seq) or -1) ~= seq then return false, "seq-mismatch" end
  if type(info.room) ~= "string" or info.room == "" then return false, "bad-room" end
  local inst = { sid = sid, seq = seq, token = tok, room = info.room }
  local ok, reason = self:_confirmCurrentInst(inst, source or "arrival")
  if not ok and reason == "old-instance" then
    self:_throttledLog("arrival_old_instance:" .. tostring(tok), 5000,
      "arrival confirmation ignored: old instance=" .. tostring(tok)
      .. " room=" .. tostring(info.room))
  end
  return ok, reason
end

-- A client just passed a door (followed host travel). The previous instance
-- is closed immediately; old in-flight damage is rejected until the host
-- announces the new instance and local arrival is confirmed.
function Sync:noteClientTravelCommitted(target, travelSeq)
  if self:_isHost() then return end
  local knownNext = nil
  if self.hostInst ~= nil and self.hostInst.token ~= nil
      and (self.confirmedInst == nil or self.hostInst.token ~= self.confirmedInst.token) then
    knownNext = self.hostInst
  end
  self.confirmedInst = nil
  self.hostInst = nil
  -- If the next host instance was already announced, the token floor already
  -- points at it; permit arrival confirmation for that exact sequence. If not,
  -- stay strict so stale announcements/events cannot slip in before the new
  -- instance is announced.
  local floorReady = knownNext ~= nil and self._instFloorSid == knownNext.sid
    and self._instFloorSeq == knownNext.seq
  self._instStrict = not floorReady
  self._deferredInstEvents = {}
  self:_markRoomEpoch(self.lastNow)
  self:_clearEnemyMappings()
  self:_clearPendingIntents()
  self:log("client travel committed target=" .. tostring(target) .. " travelSeq=" .. tostring(travelSeq)
    .. " waiting room instance")
end

-- Host LeaveRoom succeeded. For a same-name re-entry the room name alone does
-- not change, so the pending marker tells _tick to rotate once loading ends
-- (sawLoading/observedNewRoom).
function Sync:noteHostTravelCommitted(fromRoom, target, travelSeq, observedNewRoom)
  if not self:_isHost() then return end
  if type(target) ~= "string" or target == "" then return end
  local now = self.lastNow or self:_now()
  local run = self:_getRun()
  local curRef = type(run) == "table" and run.CurrentRoom or nil
  local pe = self._pendingHostEntry
  if pe == nil or pe.target ~= target or pe.from ~= fromRoom then
    pe = {
      from = fromRoom, target = target, travelSeq = travelSeq,
      at = now, observedNewRoom = observedNewRoom and true or false,
      sawLoading = false, roomRef = curRef,
    }
    self._pendingHostEntry = pe
  else
    pe.travelSeq = travelSeq or pe.travelSeq
    if observedNewRoom then pe.observedNewRoom = true end
    if pe.roomRef == nil then pe.roomRef = curRef end
    pe.at = now
  end
end

-- ---------------------------------------------------------------------------
-- host: client intents (eventId == 0)
-- ---------------------------------------------------------------------------
function Sync:_handleIntent(kind, payload, from, cid)
  local selfId = self:_peerId()
  if from == selfId then return end
  if kind ~= "hit" or type(payload.hitId) ~= "string" or #payload.hitId == 0 or #payload.hitId > 128 then
    self:log("intent ignored kind=" .. kind .. " from=" .. tostring(from))
    return
  end
  local run = self:_getRun()
  local room = self:_roomName(run)
  if payload.run ~= self.run then
    self:log("intent " .. kind .. " rejected: bad run " .. tostring(payload.run))
    return
  end
  if payload.inst ~= nil then
    local sid, seq = parseInstToken(payload.inst)
    local expected = self.roomInstToken
    if sid == nil or expected == nil or payload.inst ~= expected then
      self._badInstTotal = (self._badInstTotal or 0) + 1
      self.stats.rejectedInstances = (self.stats.rejectedInstances or 0) + 1
      self.stats.rejectedOldInstance = (self.stats.rejectedOldInstance or 0) + 1
      self:_throttledLog("badinst_intent:" .. tostring(from), 5000,
        "intent " .. kind .. " rejected: stale instance " .. tostring(payload.inst)
        .. " expected=" .. tostring(expected) .. " peer=" .. tostring(from)
        .. " total=" .. tostring(self._badInstTotal))
      return
    end
  end
  if payload.room ~= room then
    -- A late / out-of-room intent is expected while two players stand in
    -- different rooms; keep the log useful by reporting at most once per
    -- peer every 5 s with a suppressed count.
    self._badRoomTotal = (self._badRoomTotal or 0) + 1
    self:_throttledLog("badroom:" .. tostring(from), 5000,
      "intent " .. kind .. " rejected: bad room " .. tostring(payload.room) .. " ~= " .. tostring(room)
      .. " peer=" .. tostring(from) .. " total=" .. tostring(self._badRoomTotal))
    return
  end
  local netId = payload.enemy
  if not isFiniteNumber(netId) then
    self:log("intent " .. kind .. " rejected: missing enemy")
    return
  end
  local objId = self.objByNet[netId]
  local enemies = self:_getEnemies()
  local enemy = objId ~= nil and enemies[objId] or nil
  if type(enemy) ~= "table" or enemy.IsDead or (tonumber(enemy.Health) or 0) <= 0 then
    self:log("intent " .. kind .. " rejected: enemy not alive netId=" .. tostring(netId))
    return
  end
  local requested = payload.amount
  local upper = math.min(tonumber(enemy.MaxHealth) or 9999, 9999)
  if not isFiniteNumber(requested) or requested <= 0 or requested > upper then return end
  if self.roomInstToken and payload.inst ~= self.roomInstToken then return end

  -- O88: one client local hit id settles at most once on the host, even if
  -- the pending queue/transport delivers the same hit intent twice.
  if kind == "hit" and payload.hitId ~= nil then
    local hid = payload.hitId
    if type(hid) == "string" or type(hid) == "number" then
      local key = tostring(from) .. ":" .. tostring(payload.inst or "") .. ":"
        .. tostring(netId) .. ":" .. tostring(hid)
      if self._seenIntentHits[key] then
        self.stats.dedup = (self.stats.dedup or 0) + 1
        self:log("intent duplicate hit ignored netId=" .. tostring(netId)
          .. " hitId=" .. tostring(hid))
        return
      end
      self._seenIntentHits[key] = true
      self._seenIntentOrder[#self._seenIntentOrder + 1] = key
      while #self._seenIntentOrder > MAX_SEEN do
        local old = table.remove(self._seenIntentOrder, 1)
        self._seenIntentHits[old] = nil
      end
    end
  end

  local amount, didClamp = self:_clampBoss(enemy, requested)
  if didClamp then
    self.stats.clamped = self.stats.clamped + 1
  end
  if amount <= 0 then
    self:log("intent " .. kind .. " clamped to 0 by boss gate netId=" .. tostring(netId))
    return
  end
  self.stats.hits = self.stats.hits + 1

  local hpBefore = tonumber(enemy.Health) or 0
  local hpAfter = self:_applyDamageToEnemy(objId, amount, from, true, enemy)
  local actual = hpBefore - hpAfter
  if actual < 0 then actual = 0 end
  self.authHp[netId] = hpAfter

  local e2 = (self:_getEnemies())[objId] or enemy
  local phase = nil
  if type(e2) == "table" and self:_isBossEnemy(e2) then phase = tonumber(e2.Phase) end

  if actual > 0 then
    self:_noteFirstHitSettle("host-intent", objId, netId, hpBefore, hpAfter, actual)
    local dmg = { run = self.run, room = room, enemy = netId, amount = actual, by = from, hpAfter = hpAfter }
    if phase ~= nil then dmg.phase = phase end
    self:_hostBroadcast("damage", dmg)
  end
  if hpAfter <= 0 then
    self:_hostBroadcast("kill", { run = self.run, room = room, enemy = netId, by = from })
  end
  self:emit("applied", kind, payload, from)
end

-- ---------------------------------------------------------------------------
-- host broadcasts
-- ---------------------------------------------------------------------------
function Sync:_hostBroadcast(kind, payload)
  local net = self.net
  if type(net) ~= "table" or type(net.sendEvent) ~= "function" then return false end
  if type(payload) == "table" and payload.inst == nil and self:_isHost()
      and self.roomInstToken ~= nil
      and (kind == "damage" or kind == "kill" or kind == "spawn" or kind == "room_change"
        or kind == "sync_full" or kind == "door" or kind == "reward" or kind == "roster") then
    payload.inst = self.roomInstToken
  end
  local ok, id, err = pcall(net.sendEvent, net, kind, payload)
  if ok and id ~= nil then
    if kind == "damage" then self.stats.damageBroadcast = self.stats.damageBroadcast + 1 end
    return true, id
  end
  self:log("sendEvent " .. kind .. " failed: " .. tostring(err or id))
  return false, err or id
end

function Sync:_sendSyncFull()
  if not self:_isHost() then return false end
  local run = self:_getRun()
  local room = self:_roomName(run)
  local enemiesTbl = self.combat and self.combat:owns(room) and {} or self:_getEnemies()
  local ids = {}
  for netId, objId in pairs(self.objByNet) do
    local e = enemiesTbl[objId]
    if type(e) == "table" and not e.IsDead and (tonumber(e.Health) or 0) > 0 then
      ids[#ids + 1] = netId
    end
  end
  table.sort(ids, sortKeys)
  local enemies = {}
  for i = 1, #ids do
    local netId = ids[i]
    local objId = self.objByNet[netId]
    local e = enemiesTbl[objId]
    local m = self.metaByNet[netId] or {}
    local x, y = self:_getLocation(objId)
    enemies[#enemies + 1] = {
      n = netId, kind = m.kind or "enemy",
      x = x or m.x or tonumber(e.X) or 0, y = y or m.y or tonumber(e.Y) or 0,
      hp = tonumber(e.Health) or 0, maxHp = tonumber(e.MaxHealth) or 0,
      combat = e.DamageType == "Enemy", isBoss = self:_isBossEnemy(e) and true or false, phase = tonumber(e.Phase),
    }
  end
  self.hostRoom = room
  if room ~= "" then
    if self.roomInstToken == nil then
      self:_hostAdvanceInstance(room, self.lastNow or self:_now(), "initial")
      if self.lastHostRoom == nil then self.lastHostRoom = room end
    end
    self.hostRoom = room
  end
  local summary = {
    run = self.run, room = room,
    depth = (run and tonumber(run.RunDepthCache)) or 0,
    enemies = enemies, roomSeq = self.roomSeq, spawnIndex = self.spawnIndex,
  }
  if room ~= "" and self.roomInstToken ~= nil then summary.inst = self.roomInstToken end
  local ok = self:_hostBroadcast("sync_full", summary)
  if ok then self.syncFullPending = false; return true end
  return false
end

-- ---------------------------------------------------------------------------
-- client: send intents + pending queue
-- ---------------------------------------------------------------------------
function Sync:_enqueuePending(kind, payload)
  if #self.pending >= MAX_PENDING then table.remove(self.pending, 1) end
  self.pending[#self.pending + 1] = { kind = kind, payload = payload }
end

function Sync:_sendIntent(kind, payload)
  local net = self.net
  if self:_isConnected() and type(net.sendEvent) == "function" then
    local ok, id, err = pcall(net.sendEvent, net, kind, payload)
    if ok and id ~= nil then return true end
    if ok and err ~= nil and err ~= "NOT_CONNECTED" then
      self:log("intent " .. kind .. " send failed (" .. tostring(err) .. "), queued")
    end
  end
  self:_enqueuePending(kind, payload)
  return false
end

function Sync:_flushPending()
  local net = self.net
  if type(net) ~= "table" or type(net.sendEvent) ~= "function" then return 0 end
  if not self:_isConnected() then return 0 end
  local sent = 0
  while #self.pending > 0 do
    local item = self.pending[1]
    local ok, id = pcall(net.sendEvent, net, item.kind, item.payload)
    if ok and id ~= nil then
      table.remove(self.pending, 1)
      sent = sent + 1
    else
      break
    end
  end
  if sent > 0 then self:log("pending intents resent=" .. sent .. " left=" .. #self.pending) end
  return sent
end

-- ---------------------------------------------------------------------------
-- CO2 room helpers
-- ---------------------------------------------------------------------------
function Sync:_clearPendingIntents()
  self.pending = {}
  self.pendingSpawns = {}
  self._intentPausedRoom = nil
end

function Sync:_clearMirror(id,e)
  self.mirrors[id] = nil
  local active = self:_hfield("ActiveEnemies")
  if type(active) ~= "table" or active[id] ~= e then return end
  local required = self:_hfield("RequiredKillEnemies")
  if required and required[id] == e then required[id] = nil end
  active[id] = nil
  self:_clearBar(e)
  self:_hcall("Destroy",nil,{Id=id})
  if required then
    self:_hcall("notifyExistingWaiters",nil,"RequiredKillEnemyKilledOrSpawned")
    self:_hcall("notifyExistingWaiters",nil,"RequiredEnemyKilled")
  end
end

function Sync:_clearEnemyMappings()
  for id,e in pairs(self.mirrors) do self:_clearMirror(id,e) end
  self.retiredEnemies = {}
  self.netByObj = {}
  self.objByNet = {}
  self.metaByNet = {}
  self.authHp = {}
  self.prevEnemies = {}
  self.pendingSpawns = {}
  self.trainingBindings = {}
end

-- ---------------------------------------------------------------------------
-- O81: WorldRooms temporary HCTrainingProxy mirror <-> host target binding
-- ---------------------------------------------------------------------------
function Sync:_validateTrainingBindInstance(instTok, room)
  local sid, seq = parseInstToken(instTok)
  if sid == nil then return false, "bad-inst" end
  if self:_isHost() then
    if self.roomInstToken == nil or instTok ~= self.roomInstToken
        or self.roomInstRoom ~= room then
      return false, "instance-mismatch"
    end
    return true
  end
  local hi, ci = self.hostInst, self.confirmedInst
  if hi == nil or ci == nil or hi.token ~= instTok or ci.token ~= instTok
      or ci.room ~= room then
    return false, "instance-mismatch"
  end
  if self.hostRoom ~= nil and self.hostRoom ~= room then
    return false, "room-mismatch"
  end
  return true
end

function Sync:_isTrainingDummyDead(objId)
  local b = self.trainingBindings and self.trainingBindings[objId]
  return b ~= nil and b.dead == true
end

function Sync:_isTrainingProxy(objId, enemy)
  if self.trainingBindings ~= nil and self.trainingBindings[objId] ~= nil then
    return true
  end
  return type(enemy) == "table" and enemy.HCTrainingProxy == true
end

-- Only unmatched spawn units; used when bind() takes over an explicit netId.
function Sync:_removePendingSpawnsForNet(netId)
  if netId == nil or type(self.pendingSpawns) ~= "table" then return end
  for i = #self.pendingSpawns, 1, -1 do
    local u = self.pendingSpawns[i]
    if type(u) == "table" and u.n == netId then
      table.remove(self.pendingSpawns, i)
    end
  end
end

-- Only queued outgoing intents; used when the mapping is being torn down.
function Sync:_removePendingIntentsForEnemy(netId)
  if netId == nil or type(self.pending) ~= "table" then return end
  for i = #self.pending, 1, -1 do
    local it = self.pending[i]
    if type(it) == "table" and type(it.payload) == "table"
        and it.payload.enemy == netId then
      table.remove(self.pending, i)
    end
  end
end

function Sync:_unmapNetId(objId, netId)
  if netId == nil or objId == nil then return false end
  local owned = false
  if self.netByObj[objId] == netId then
    self.netByObj[objId] = nil
    owned = true
  end
  if self.objByNet[netId] == objId then
    self.objByNet[netId] = nil
    owned = true
  end
  if owned then
    self.metaByNet[netId] = nil
    self.authHp[netId] = nil
    self:_removePendingSpawnsForNet(netId)
    self:_removePendingIntentsForEnemy(netId)
  end
  return owned
end

function Sync:_unmapTrainingDummy(objId, keepBinding)
  local b = self.trainingBindings and self.trainingBindings[objId] or nil
  local cur = self.netByObj[objId]
  if cur ~= nil then self:_unmapNetId(objId, cur) end
  if b ~= nil and b.netId ~= nil and b.netId ~= cur then
    if self.netByObj[objId] == b.netId or self.objByNet[b.netId] == objId then
      self:_unmapNetId(objId, b.netId)
    end
  end
  self.prevEnemies[objId] = nil
  if not keepBinding then
    self.trainingBindings[objId] = nil
  end
end

function Sync:_markTrainingDummyDead(objId)
  local b = self.trainingBindings[objId]
  if b == nil then
    b = { objId = objId, dead = true }
    self.trainingBindings[objId] = b
  else
    b.dead = true
  end
  return b
end

-- Bind a WorldRooms-owned local HCTrainingProxy mirror to the host-authoritative
-- training dummy target. remote = { hp, maxHp, x, y, inst, netId? }.
-- Never raises local Health: stale repeated snapshots can only lower it toward
-- the host value; a pending local hit diff in prevEnemies is never cleared when
-- the same netId is re-bound. Returns true[, status] while bound/pending;
-- false, "dead" once the host kill arrived (caller unbinds/destroys the temp).
function Sync:bindTrainingDummy(objId, remote)
  if self.closed then return false, "closed" end
  if not isFiniteNumber(objId) or objId <= 0 then return false, "bad-obj" end
  local b = self.trainingBindings[objId]
  if b ~= nil and b.dead then return false, "dead" end
  if type(remote) ~= "table" then return false, "bad-remote" end
  local hp = tonumber(remote.hp)
  local maxHp = tonumber(remote.maxHp)
  local x = tonumber(remote.x)
  local y = tonumber(remote.y)
  if not (isFiniteNumber(hp) and isFiniteNumber(maxHp) and maxHp > 0
      and hp >= 0 and hp <= maxHp + EPS
      and isFiniteNumber(x) and isFiniteNumber(y)) then
    return false, "bad-remote"
  end
  if hp > maxHp then hp = maxHp end
  local netId = remote.netId
  if netId ~= nil and (not isFiniteNumber(netId) or netId <= 0) then
    return false, "bad-netid"
  end
  if not self:_isHost() and not self:_isConnected() then
    return false, "disconnected"
  end
  local run = self:_getRun()
  if type(run) ~= "table" then return false, "no-run" end
  local room = self:_roomName(run)
  if not isKnownRoom(room) then return false, "no-room" end
  local instOk, instReason = self:_validateTrainingBindInstance(remote.inst, room)
  if not instOk then return false, instReason end
  local enemies = self:_getEnemies()
  local enemy = enemies[objId]
  if type(enemy) == "table" then
    if enemy.IsDead then return false, "entity-dead" end
    if enemy.HCTrainingProxy ~= true then
      -- Never let a stray bind turn a native/original TrainingMelee into a
      -- temporary mirror (would suppress its real kill path / fake cleanup).
      self:_unmapTrainingDummy(objId, false)
      return false, "not-proxy"
    end
  end
  if netId ~= nil then
    local owner = self.objByNet[netId]
    if owner ~= nil and owner ~= objId then
      local oe = enemies[owner]
      if type(oe) ~= "table" or oe.IsDead or self:_isTrainingDummyDead(owner) then
        self:_unmapNetId(owner, netId)
      else
        return false, "netid-conflict"
      end
    end
  end
  if b == nil then
    b = { objId = objId, dead = false }
    self.trainingBindings[objId] = b
  end
  b.inst = remote.inst
  b.hp = hp
  b.maxHp = maxHp
  b.x = x
  b.y = y
  b.updatedAt = self.lastNow
  local status = "pending"
  if netId ~= nil then
    local curNet = self.netByObj[objId]
    if curNet ~= nil and curNet ~= netId then
      -- Target generation changed (respawn netId); drop the old reverse map.
      -- Same-netId re-bind deliberately keeps prevEnemies intact.
      self:_unmapNetId(objId, curNet)
      self.prevEnemies[objId] = nil
    end
    self.netByObj[objId] = netId
    self.objByNet[netId] = objId
    local kind = "TrainingMelee"
    if type(enemy) == "table" and type(enemy.Name) == "string" and enemy.Name ~= "" then
      kind = enemy.Name
    end
    local m = self.metaByNet[netId] or {}
    m.kind = kind
    m.x = x
    m.y = y
    m.hp = hp
    m.maxHp = maxHp
    m.isBoss = false
    m.trainingDummy = true
    self.metaByNet[netId] = m
    self.authHp[netId] = hp
    self:_removePendingSpawnsForNet(netId)
    b.netId = netId
    status = "bound"
  end
  enemy = enemies[objId]
  if type(enemy) == "table" then
    -- O88: authoritative clamp-down only. A higher remote hp is a stale
    -- repeated snapshot (or a pending local hit not yet seen by host): never
    -- heal. Calibrate Health directly so no native Damage/hit/echo is created.
    local localHp = tonumber(enemy.Health) or 0
    if localHp > hp + EPS then
      self:_calibrateTrainingProxyHp(objId, enemy, hp, false, "bind")
    else
      self:_refreshPrevEnemy(objId, enemy)
    end
  elseif netId ~= nil then
    status = "bound-no-entity"
  else
    status = "pending-entity"
  end
  return true, status
end

-- Drop every Sync-side trace of a WorldRooms temporary training mirror without
-- emitting kill_req/damage/kill. Call before destroying the local temp entity;
-- also safe on the host before deleting its own proxy target.
function Sync:unbindTrainingDummy(objId)
  if not isFiniteNumber(objId) then return false end
  local existed = self.trainingBindings[objId] ~= nil or self.netByObj[objId] ~= nil
  self:_unmapTrainingDummy(objId, false)
  self.prevEnemies[objId] = nil
  return existed
end

function Sync:_sameRoom(curRoom)
  if not isKnownRoom(curRoom) then return false end
  if self.hostRoom == nil then return true end
  return self.hostRoom == curRoom
end

function Sync:_markRoomEpoch(now)
  self._roomEpoch = (self._roomEpoch or 0) + 1
  local t = tonumber(now)
  if t == nil then t = self.lastNow end
  if t == nil and type(self._now) == "function" then t = self:_now() end
  self._roomEpochAt = t
end

-- ---------------------------------------------------------------------------
-- client: apply authoritative events
-- ---------------------------------------------------------------------------
function Sync:_applyAuthoritative(kind, payload, from, eventId)
  local instOk, instReason, instDefer = self:_validateIncomingInstance(kind, payload, from)
  if not instOk then
    if instDefer then
      self:_deferInstEvent(kind, payload, from, eventId)
    end
    return
  end
  if kind == "damage" or kind == "kill" or kind == "spawn" then
    local curRoom = self:_roomName(self:_getRun())
    local payloadRoom = payload.room
    if payloadRoom ~= nil and (type(payloadRoom) ~= "string" or payloadRoom ~= curRoom) then
      self:_throttledLog("badroom_evt:" .. kind, 5000,
        "event " .. kind .. " ignored: room=" .. tostring(payloadRoom)
        .. " local=" .. tostring(curRoom) .. " peer=" .. tostring(from))
      return
    end
  end
  if kind == "damage" then
    self:_applyDamageEvent(payload, from, self:_peerId())
  elseif kind == "kill" then
    self:_applyKillEvent(payload, from)
  elseif kind == "spawn" then
    if type(payload.units) == "table" then self:_mapUnits(payload.units) end
    self:emit("applied", "spawn", payload, from)
  elseif kind == "room_change" then
    self:_applyRoomChange(payload, from)
  elseif kind == "door" then
    self.doors[#self.doors + 1] = shallowCopy(payload)
    self:emit("applied", "door", payload, from)
  elseif kind == "reward" then
    self.rewards[#self.rewards + 1] = shallowCopy(payload)
    self:emit("applied", "reward", payload, from)
  elseif kind == "sync_full" then
    self:_applySyncFull(payload, from)
  elseif kind == "roster" then
    self.roster = payload.players
    self:emit("applied", "roster", payload, from)
  else
    self:log("unknown event kind ignored: " .. tostring(kind))
  end
end

function Sync:_refreshPrevEnemy(objId, enemy)
  if type(enemy) == "table" then
    self.prevEnemies[objId] = self:_enemySnapshot(enemy)
  end
end

-- O88: host-authority HP alignment for a client training mirror. This is a
-- plain Health write and a prevEnemies refresh only: never Damage, never a
-- hit/kill intent, never a health-bar rebuild. allowRaise is used solely for
-- an authoritative damage event; bind/sync_full keep the O81 no-heal clamp.
function Sync:_calibrateTrainingProxyHp(objId, enemy, hp, allowRaise, tag)
  if type(enemy) ~= "table" then return nil end
  local target = tonumber(hp)
  if not isFiniteNumber(target) then return nil end
  if target < 0 then target = 0 end
  local maxHp = tonumber(enemy.MaxHealth)
  if isFiniteNumber(maxHp) and maxHp > 0 and target > maxHp then target = maxHp end
  local cur = tonumber(enemy.Health) or 0
  local changed = false
  if allowRaise then
    if math.abs(cur - target) > EPS then enemy.Health = target; changed = true end
  elseif cur > target + EPS then
    enemy.Health = target; changed = true
  end
  local final = tonumber(enemy.Health) or cur
  local netId = self.netByObj[objId]
  if netId ~= nil then self.authHp[netId] = final end
  self:_refreshPrevEnemy(objId, enemy)
  if changed then
    self:log("training auth-calibrate " .. tostring(tag) .. " objId=" .. tostring(objId)
      .. " netId=" .. tostring(netId) .. " hp=" .. tostring(cur) .. "->" .. tostring(final))
  end
  return final, changed
end

function Sync:_alignPhaseAfter(objId, payload)
  if type(payload.phase) ~= "number" then return end
  local enemies = self:_getEnemies()
  local e = enemies[objId]
  if type(e) == "table" and self:_isBossEnemy(e) and e.Phase ~= payload.phase then
    e.Phase = payload.phase
    self:_refreshPrevEnemy(objId, e)
  end
end

function Sync:_applyDamageEvent(payload, from, selfId)
  local netId = payload.enemy
  if not isFiniteNumber(netId) then
    self.stats.dedup = self.stats.dedup + 1
    self:log("damage ignored: missing enemy id")
    return
  end
  local objId = self.objByNet[netId]
  if objId ~= nil and self:_isTrainingDummyDead(objId) then
    self.stats.dedup = self.stats.dedup + 1
    self:log("damage ignored: training dummy dead netId=" .. tostring(netId))
    return
  end
  local enemies = self:_getEnemies()
  local enemy = objId ~= nil and enemies[objId] or nil
  local isProxy = type(enemy) == "table" and self:_isTrainingProxy(objId, enemy) or false
  -- A client training mirror may hit 0 from its local preview while the host
  -- still owns a live target; an authoritative damage event must be allowed
  -- to calibrate that 0 back to the host's hpAfter. Non-proxy enemies keep
  -- the dead/zero HP guard.
  if not objId and isFiniteNumber(payload.hpAfter) then
    for _, u in ipairs(self.pendingSpawns) do
      if u.n == netId then u.hp = payload.hpAfter end
    end
  end
  if type(enemy) ~= "table" or enemy.IsDead
      or (not isProxy and (tonumber(enemy.Health) or 0) <= 0) then
    self.stats.dedup = self.stats.dedup + 1
    self:log("damage ignored: enemy dead/missing netId=" .. tostring(netId))
    return
  end
  local localHp = tonumber(enemy.Health) or 0
  local hpAfter = tonumber(payload.hpAfter)
  local amount = tonumber(payload.amount)
  local by = payload.by
  local target
  if isFiniteNumber(hpAfter) then target = hpAfter
  elseif isFiniteNumber(amount) and amount > 0 and by ~= selfId then target = localHp - amount
  else target = localHp end
  if target < 0 then target = 0 end
  local isBoss = self:_isBossEnemy(enemy)

  if isProxy then
    -- O88: host-authority calibration for a training mirror is a direct Health
    -- alignment (both directions allowed). It never calls native Damage, so it
    -- can neither trigger presentation/error nor emit a second local hit.
    self:_calibrateTrainingProxyHp(objId, enemy, target, true, "damage")
    self:_alignPhaseAfter(objId, payload)
  elseif not isBoss and enemy.DamageType == "Enemy" and isFiniteNumber(hpAfter) then
    enemy.Health = math.max(1, math.min(target, enemy.MaxHealth or target))
    self.authHp[netId] = target
    self:_refreshPrevEnemy(objId, enemy)
  elseif by ~= selfId then
    -- Another player's hit: apply the authoritative amount via native Damage.
    -- If we are already at/below hpAfter, this event is already reflected locally.
    if not (isFiniteNumber(hpAfter) and localHp <= hpAfter + EPS) then
      -- Concurrent local damage may still be awaiting its own echo.
      -- Apply this distinct hit once, not a partial hit plus a correction.
      local amt = amount
      if not isFiniteNumber(amt) or amt <= 0 then amt = localHp - target end
      if amt > 0 then
        self:_applyDamageToEnemy(objId, amt, nil, false, enemy)
      end
    end
    self:_alignPhaseAfter(objId, payload)
  else
    -- Own echoed hit: never deduct twice; only align to authoritative hpAfter.
    if localHp > target + EPS then
      self:_applyDamageToEnemy(objId, localHp - target, nil, false, enemy)
      self:_alignPhaseAfter(objId, payload)
    elseif localHp < target - EPS then
      if isBoss then
        -- local boss preview crossed a gate that a remote intent cannot pass
        enemy.Health = target
        if type(payload.phase) == "number" then enemy.Phase = payload.phase end
        self:_refreshPrevEnemy(objId, enemy)
      end
    else
      self:_alignPhaseAfter(objId, payload)
    end
  end
  local afterHp = tonumber(enemy.Health) or 0
  if afterHp < localHp - EPS then
    local tag = isProxy and "client-auth-calibrate"
      or (by == selfId and "client-self" or "client-peer")
    self:_noteFirstHitSettle(tag, objId, netId, localHp, afterHp, localHp - afterHp)
  end
  self:emit("applied", "damage", payload, from)
end

function Sync:_finishEnemyNative(objId)
  for _ = 1, 6 do
    local enemies = self:_getEnemies()
    local e = enemies[objId]
    if type(e) ~= "table" or e.IsDead or (tonumber(e.Health) or 0) <= 0 then return true end
    local hpBefore = tonumber(e.Health) or 1
    local hpAfter = self:_applyDamageToEnemy(objId, math.max(hpBefore, 1), nil, false, e)
    if hpAfter >= hpBefore - EPS then break end
  end
  local e = self:_getEnemies()[objId]
  return e == nil or e.IsDead == true or (tonumber(e.Health) or 0) <= 0
end

function Sync:_clearBar(enemy)
  if enemy and enemy.HasHealthBar and not enemy.RemovingHealthBar then
    local remove, thread = self:_hfield("RemoveEnemyHealthBar"), self:_hfield("thread")
    if thread and remove then thread(remove, enemy) end
  end
end

function Sync:_applyKillEvent(payload, from)
  local netId = payload.enemy
  local objId = isFiniteNumber(netId) and self.objByNet[netId] or nil
  local enemy = objId ~= nil and self:_getEnemies()[objId] or nil
  -- O81: an HCTrainingProxy mirror stays in ActiveEnemies at HP 0 (its
  -- CannotDieFromDamage suppresses native Kill). Handle its authoritative
  -- death before the generic "already dead" filter, emit applied kill while
  -- the netId->objId mapping is still readable by WorldRooms' listener, and
  -- never run _finishEnemyNative/Kill for it.
  if objId ~= nil and self:_isTrainingProxy(objId, enemy) then
    if self:_isTrainingDummyDead(objId) then
      self.stats.dedup = self.stats.dedup + 1
      self:log("kill ignored: training dummy already dead netId=" .. tostring(netId))
      return
    end
    self:_markTrainingDummyDead(objId)
    self:log("training proxy death netId=" .. tostring(netId)
      .. " objId=" .. tostring(objId) .. " handoff=WorldRooms")
    self:emit("applied", "kill", payload, from)
    local b = self.trainingBindings[objId]
    if b ~= nil and b.dead then
      -- Listener did not unbind synchronously: keep the dead binding so
      -- bindTrainingDummy returns false,"dead" for the next poll, but drop all
      -- network mapping/queue entries now.
      self:_unmapTrainingDummy(objId, true)
    end
    return
  end
  if not isFiniteNumber(netId) or self.retiredEnemies[netId] then return end
  self.retiredEnemies[netId] = true
  self:_removePendingSpawnsForNet(netId)
  if enemy and self.mirrors[objId] == enemy then
    self:_clearMirror(objId,enemy)
    self.netByObj[objId], self.objByNet[netId] = nil, nil
    self:emit("applied", "kill", payload, from)
    return
  end
  if type(enemy) ~= "table" or enemy.IsDead or (tonumber(enemy.Health) or 0) <= 0 then
    self:_clearBar(enemy)
    self.stats.dedup = self.stats.dedup + 1
    self:log("kill ignored: already dead/missing netId=" .. tostring(netId))
    return
  end
  if not self:_isBossEnemy(enemy) and enemy.DamageType == "Enemy" then
    enemy.HealthBuffer, enemy.HitShields = 0, 0
  end
  local dead = self:_finishEnemyNative(objId)
  if dead then self:_clearBar(enemy) end
  self:emit("applied", "kill", payload, from)
end

function Sync:_scaleCoopEnemies(room)
  local net = self.net
  if not net.confirmedCount or net:confirmedCount() < 2 or not self:_isConnected()
      or room == "RoomPreRun" or isHiddenMap(room) or self:_hfield("CurrentDeathAreaRoom") then return end
  local peer = self:remoteState(nil, self.lastNow)
  if not peer or peer.stale or peer.room ~= room then return end
  for id, e in pairs(self:_getEnemies()) do
    if e.DamageType == "Enemy" and not e.IsNeutral and not e.IsHero and not e.IsDead
        and not e.AlwaysTraitor and not e.IsFriendly and not e.IsNPC and not e.CharacterInteractions
        and not (e.Name or ""):match("^NPC_")
        and not e.ToggleTrap and not e.IsTrap and not e.HCTrainingProxy
        and not (e.Name or ""):match("^Training") and (e.RequiredKill ~= false or self:_isBossEnemy(e))
        and (e.MaxHealth or 0) > 0 and (e.Health or 0) > 0 and not self.scaledEnemies[e] then
      local base = e.MaxHealth
      local max = math.floor(base * 1.5 + 0.5)
      self.scaledEnemies[e] = true
      e.MaxHealth, e.Health = max, math.max(1, math.floor(max * math.min(1, e.Health / base) + 0.5))
      self:_refreshPrevEnemy(id, e)
      local n = self.netByObj[id]
      if n then
        self.authHp[n] = e.Health
        self.syncFullPending = true
      end
      self:_throttledLog("coop-scale", 5000, "duo hp " .. tostring(e.Name) .. " " .. base .. "->" .. max)
    end
  end
end

-- A host spawn can precede local map activation. Bind native units first, then
-- materialize only ordinary combat types from the local game's own catalogue.
function Sync:_materialize(u)
  local inst, run = self.confirmedInst, self:_getRun()
  if not inst or not self.hostInst or self.hostInst.token ~= inst.token or not self:_isConnected()
      or not run or not run.Hero or not run.CurrentRoom or run.CurrentRoom.Name ~= inst.room
      or inst.room == "RoomPreRun" or isHiddenMap(inst.room) or self:_hfield("CurrentDeathAreaRoom")
      or not u.combat or u.isBoss or type(u.kind) ~= "string" or u.kind:match("^Training")
      or not isFiniteNumber(u.hp) or not isFiniteNumber(u.maxHp) or u.hp <= 0 or u.hp > u.maxHp
      or not isFiniteNumber(u.x) or not isFiniteNumber(u.y) or math.abs(u.x) > 100000 or math.abs(u.y) > 100000 then return end
  local now = self.lastNow or self:_now()
  u.firstSeen = u.firstSeen or now
  if now - u.firstSeen < 850 or u.attempted then return end
  local data = self:_hfield("EnemyData")
  local template = data and rawget(data, u.kind)
  if type(template) ~= "table" or template.DamageType ~= "Enemy" or template.IsBoss
      or template.IsNeutral or template.IsHero or template.IsTrap or template.ToggleTrap
      or template.CannotDieFromDamage or template.Phases or template.RequiredKill ~= true
      or template.AlwaysTraitor or template.IsFriendly or template.IsNPC or u.kind:match("^NPC_")
      or template.CharacterInteractions or template.DistanceTriggers or template.SpawnUnthreadedEvents
      or template.AdditionalEnemySetupFunctionName or template.OnSpawnFireFunction or template.SelectCustomSpawnOptions
      or template.OnDeathFunctionName or template.OnSpawnFunctionName or not template.MaxHealth then return end
  local copy, spawn, setup = self:_hfield("DeepCopyTable"), self:_hfield("SpawnUnit"), self:_hfield("SetupEnemyObject")
  local x,y = self:_getLocation(run.Hero.ObjectId)
  if not (copy and spawn and setup and x and y) then return end
  u.attempted = true
  local e = copy(template)
  e.Name, e.RequiredKill = u.kind, true
  e.SpawnUnitOnDeath, e.SpawnBossOnDeath, e.OnDeathWeapon = nil, nil, nil
  e.RespawnInPlaceOnDeath, e.RespawnAtIdOnDeath, e.RespawnOnDeath = nil, nil, nil
  e.MoneyDropOnDeath, e.DropItems, e.AddDumbFireWeaponsOnSpawn = nil, nil, nil
  e.DropItemsOnDeath, e.HealDropOnDeath, e.SkipRecordDestroyedState = false, nil, true
  e.OnHitWeapons, e.SkipSetupSelectWeapon, e.SkipModifiers = nil, true, true
  local id = spawn({Name=e.Name, Group="Standing", DestinationId=run.Hero.ObjectId,
    OffsetX=u.x-x, OffsetY=u.y-y, ForceToValidLocation=true})
  if not isFiniteNumber(id) or id <= 0 then return end
  e.ObjectId = id
  local record, state = self:_hfield("SpawnRecord"), self:_hfield("GameState")
  local spawns = state and state.EnemySpawns
  local before, total = record and record[u.kind], spawns and spawns[u.kind]
  local ok,err = pcall(setup, e, run, {IgnoreAI=true,SkipSpawnVoiceLines=true})
  if record then record[u.kind]=before end
  if spawns then spawns[u.kind]=total end
  if not ok then
    for _,k in ipairs({"ActiveEnemies","RequiredKillEnemies"}) do
      local list = self:_hfield(k)
      if type(list)=="table" and list[id]==e then list[id]=nil end
    end
    self:_hcall("Destroy", nil, {Id=id})
    self:log("mirror setup failed "..tostring(err))
    return
  end
  self.mirrors[id]=e
  self:log("mirror created n="..u.n.." name="..e.Name.." id="..id)
  return { objId=id, e=e }
end

function Sync:_unitKindName(v)
  if type(v) == "string" and v ~= "" and v ~= "enemy" then return v end
  return nil
end

function Sync:_mapUnits(units)
  local all, pending = {}, {}
  for _,u in ipairs(self.pendingSpawns) do pending[u.n] = u end
  for _,u in ipairs(units or {}) do
    if type(u) == "table" and isFiniteNumber(u.n) and u.n > 0 and u.n == math.floor(u.n) then
      local prev = pending[u.n]
      if prev then u.firstSeen, u.attempted = prev.firstSeen, prev.attempted end
      pending[u.n] = u
    end
  end
  for n,u in pairs(pending) do
    if not self.retiredEnemies[n] then all[#all+1] = u end
  end
  self.pendingSpawns = {}
  local enemies = self:_getEnemies()
  local cand = {}
  for objId, e in pairs(enemies) do
    if type(e) == "table" and not e.IsDead and (tonumber(e.Health) or 0) > 0
        and self.netByObj[objId] == nil and not self:_isTrainingDummyDead(objId)
        and not self:_isTrainingProxy(objId,e) then
      -- Prefer the live engine position (GetLocation({Id=...})); only use
      -- object fields as a fallback when the API has no answer yet.
      local x, y = self:_getLocation(objId)
      if x == nil then x = tonumber(e.X) or tonumber(e.x) end
      if y == nil then y = tonumber(e.Y) or tonumber(e.y) end
      cand[#cand + 1] = {
        objId = objId, x = x, y = y, e = e,
        kind = self:_unitKindName(e.Name) or self:_unitKindName(e.kind),
      }
    end
  end
  table.sort(cand, function(a, b) return sortKeys(a.objId, b.objId) end)
  table.sort(all, function(a, b) return sortKeys(a.n, b.n) end)
  for _, u in ipairs(all) do
    if self.objByNet[u.n] == nil then
      local wantKind = self:_unitKindName(u.kind) or self:_unitKindName(u.name)
      local eligible = {}
      for i = 1, #cand do
        local c = cand[i]
        -- A concrete kind/Name must match. Wrong-kind enemies stay unmapped
        -- instead of being guessed by local object id.
        if wantKind == nil or c.kind == wantKind then
          eligible[#eligible + 1] = i
        end
      end
      local bestIdx, bestD, tied
      local ux, uy = tonumber(u.x), tonumber(u.y)
      if isFiniteNumber(ux) and isFiniteNumber(uy) then
        for _, i in ipairs(eligible) do
          local c = cand[i]
          if isFiniteNumber(c.x) and isFiniteNumber(c.y) then
            local dx, dy = c.x - ux, c.y - uy
            local d = dx * dx + dy * dy
            if bestD == nil or d < bestD - 1e-9 then
              bestD, bestIdx, tied = d, i, false
            elseif math.abs(d - bestD) <= 1e-9 then
              tied = true
            end
          end
        end
      end
      -- Defer ambiguous spawns instead of using process-local ObjectId order.
      if tied then bestIdx = nil end
      if #eligible == 1 then bestIdx = eligible[1] end
      local c = bestIdx and table.remove(cand, bestIdx)
      if not c and #eligible == 0 then c = self:_materialize(u) end
      if c then
        if u.combat and c.e.DamageType == "Enemy" and isFiniteNumber(u.maxHp)
            and isFiniteNumber(u.hp) and u.maxHp > 0 and u.hp > 0 and u.hp <= u.maxHp then
          c.e.MaxHealth, c.e.Health = u.maxHp, u.hp
          self:_refreshPrevEnemy(c.objId, c.e)
        end
        self.netByObj[c.objId] = u.n
        self.objByNet[u.n] = c.objId
        self.metaByNet[u.n] = { kind = u.kind or "enemy", x = u.x, y = u.y, name = c.e.Name }
        self.authHp[u.n] = tonumber(c.e.Health)
      else
        self.pendingSpawns[#self.pendingSpawns + 1] = u
      end
    end
  end
end

-- Passive room tracking: the host's room is recorded and shown in the HUD /
-- overlay, never forced into the client's local world. Calling CreateRoom /
-- StartRoom / Teleport from inside the update hook corrupted the client's
-- renderer (black screen) and desynced the Lua room name. The client moves
-- with its own door and we simply stop sending enemy intents until both
-- sides are in the same room again.
function Sync:_applyRoomChange(payload, from)
  local to = payload.to
  if type(to) ~= "string" or #to == 0 then
    self:log("room_change ignored: missing to")
    return
  end
  local run = self:_getRun()
  local cur = self:_roomName(run)
  local prevHost = self.hostRoom
  local learned = nil
  if payload.inst ~= nil then learned = self:_learnHostInstance("room_change", payload) end
  self.hostRoom = to
  if prevHost ~= to then self:_markRoomEpoch() end
  if learned ~= nil and to ~= cur then
    -- Host is in another room; never confirm an instance we have not reached.
    self.confirmedInst = nil
  end
  local pendingSame = learned ~= nil and to == cur and self:_sameRoomInstancePending(learned)
  if pendingSame then
    -- Same room name, new host instance: keep the old confirmed instance,
    -- its enemy mappings and pending intents until the client crosses a door.
    self:_throttledLog("room_change_pending:" .. tostring(learned.token), 5000,
      "room_change same-name new instance pending local arrival: " .. tostring(learned.token))
  else
    self:_clearEnemyMappings()
    -- Only entering a room different from the local one invalidates pending
    -- intents; a redundant/arrival notification for our own room must keep them.
    if to ~= cur then
      self:_clearPendingIntents()
    end
  end
  if to == cur then
    self:log("room_change " .. tostring(cur) .. " -> " .. to)
  else
    self:log("room_change host=" .. tostring(prevHost) .. "->" .. to
      .. " local=" .. tostring(cur) .. " (passive; no room switch)")
  end
  self:emit("applied", "room_change", payload, from)
end

function Sync:_applySyncFull(payload, from)
  self:log("sync_full run=" .. tostring(payload.run) .. " room=" .. tostring(payload.room))
  local cur = self:_roomName(self:_getRun())
  local roomField = nil
  if type(payload.room) == "string" and #payload.room > 0 then roomField = payload.room end
  local learned = nil
  if payload.inst ~= nil then learned = self:_learnHostInstance("sync_full", payload) end
  local prevHost = self.hostRoom
  if roomField ~= nil then
    self.hostRoom = roomField
    if prevHost ~= roomField then self:_markRoomEpoch() end
  end
  if type(payload.roomSeq) == "number" and payload.roomSeq > self.roomSeq then
    self.roomSeq = payload.roomSeq
  end
  local hostChanged = roomField ~= nil and prevHost ~= nil and roomField ~= prevHost
  if learned ~= nil and roomField == cur and self:_sameRoomInstancePending(learned) then
    -- A same-name re-entry snapshot belongs to the host's new instance; do
    -- not map its enemies into the client's still-old instance or confirm it.
    self:_throttledLog("sync_full_pending:" .. tostring(learned.token), 5000,
      "sync_full same-name instance ignored while awaiting local arrival: "
      .. tostring(learned.token))
    self:emit("applied", "sync_full", payload, from)
    return
  end
  if roomField ~= nil and roomField ~= cur then
    -- Snapshot from another room: never map its enemies into the local world
    -- and drop intents that belong to the previous room.
    self:_clearEnemyMappings()
    self:_clearPendingIntents()
  elseif hostChanged then
    -- Host arrived in our room with a fresh snapshot: old mappings are stale.
    self:_clearEnemyMappings()
  end
  local canMap = (roomField == nil) or (roomField == cur)
  if learned ~= nil and roomField == cur then
    self:_confirmCurrentInst(learned, "sync_full")
  end
  if canMap and type(payload.enemies) == "table" then
    local units = {}
    for _, e in ipairs(payload.enemies) do
      if type(e) == "table" and isFiniteNumber(e.n) then
        units[#units + 1] = shallowCopy(e)
      end
    end
    self:_mapUnits(units)
    for _, e in ipairs(payload.enemies) do
      if type(e) == "table" and isFiniteNumber(e.n) then
        self.authHp[e.n] = tonumber(e.hp)
        local objId = self.objByNet[e.n]
        local localEnemy = objId ~= nil and self:_getEnemies()[objId] or nil
        if type(localEnemy) == "table" and isFiniteNumber(tonumber(e.hp)) then
          local lhp = tonumber(localEnemy.Health) or 0
          local ahp = tonumber(e.hp) or 0
          if e.combat and localEnemy.DamageType == "Enemy" and isFiniteNumber(e.maxHp)
              and e.maxHp > 0 and ahp > 0 and ahp <= e.maxHp then
            localEnemy.MaxHealth, localEnemy.Health = e.maxHp, ahp
          elseif lhp > ahp + EPS then
            if self:_isTrainingProxy(objId, localEnemy) then
              -- O88: authoritative sync calibration writes Health directly,
              -- never native Damage/hit; bind/sync_full keep no-heal clamp.
              self:_calibrateTrainingProxyHp(objId, localEnemy, ahp, false, "sync_full")
            else
              self:_applyDamageToEnemy(objId, lhp - ahp, nil, false, localEnemy)
            end
          end
          if isFiniteNumber(tonumber(e.phase)) and self:_isBossEnemy(localEnemy) then
            localEnemy.Phase = tonumber(e.phase)
          end
          self:_refreshPrevEnemy(objId, localEnemy)
        end
      end
    end
  end
  self:emit("applied", "sync_full", payload, from)
end

-- ---------------------------------------------------------------------------
-- sampling
-- ---------------------------------------------------------------------------
function Sync:_sampleHero(run)
  run = run or self:_getRun()
  if type(run) ~= "table" then return nil end
  local hero = run.Hero
  if type(hero) ~= "table" then return nil end
  local objId = hero.ObjectId
  local validObjId = isFiniteNumber(objId) and objId > 0
  -- 1.0.6 / 轮2-A: hp is valid only when both values are finite, hp>=0,
  -- maxHp>0 and hp<=maxHp. Anything else is sent as unknown (0/0); a real zero
  -- stays empty unless the RoomPreRun evidence rule below proves playable.
  local rawHp = tonumber(hero.Health)
  local rawMax = tonumber(hero.MaxHealth)
  local hp, maxHp = 0, 0
  if isFiniteNumber(rawHp) and isFiniteNumber(rawMax)
    and rawHp >= 0 and rawMax > 0 and rawHp <= rawMax then
    hp, maxHp = rawHp, rawMax
  end
  local dead = hero.IsDead == true
  local rawX, rawY
  if objId ~= nil then rawX, rawY = self:_getLocation(objId) end
  if rawX == nil then rawX = tonumber(hero.X) or tonumber(hero.x) end
  if rawY == nil then rawY = tonumber(hero.Y) or tonumber(hero.y) end
  local validPos = rawX ~= nil and rawY ~= nil
    and isFiniteNumber(rawX) and isFiniteNumber(rawY)
  local x = rawX or 0
  local y = rawY or 0
  local facing
  if objId ~= nil then facing = self:_getAngle(objId) end
  if facing == nil then facing = tonumber(hero._mockAngle) or tonumber(hero.Angle) or 0 end
  local room = self:_roomName(run)
  local handlingDeath = hero.HandlingDeath == true
  local deathArea = self:_hfield("CurrentDeathAreaRoom", "currentDeathAreaRoom")
  local hasDeathArea = type(deathArea) == "table"
  -- RoomPreRun is the playable hub visited before a run; DeathLoop's
  -- OnAnyLoad leaves CurrentRun.Hero.IsDead=true even though the engine hero
  -- is playable and waiting. Only correct the network snapshot when the hero
  -- has a positive finite ObjectId, a valid position, is not inside
  -- HandleDeath, and there is explicit evidence (HandlingDeath == false, a
  -- real CurrentDeathAreaRoom table, or valid positive HP). With no evidence
  -- a zero-HP dead hero stays hidden. Never write hero fields.
  local livePreRun = dead and room == "RoomPreRun" and validObjId
    and validPos and not handlingDeath
    and (hero.HandlingDeath == false or hasDeathArea or hp > 0)
  local alive = (not dead) or livePreRun
  local animState = alive and 0 or 6
  if isFiniteNumber(tonumber(hero.AnimState)) then animState = tonumber(hero.AnimState)
  elseif isFiniteNumber(tonumber(hero.Kind)) then animState = tonumber(hero.Kind) end
  if not alive then
    animState = 6
  elseif livePreRun and animState == 6 then
    animState = 0
  end
  -- First / decision-change debug log. One fixed slot stores the last logged
  -- decision and time; HP/ID are printed for triage but are not keys, so the
  -- throttle table never grows with HP or ObjectId changes. Same decision
  -- stays quiet; a changed decision logs at most once per 5 s.
  local lifeState = tostring(room) .. "|" .. tostring(hero.IsDead)
    .. "|" .. tostring(hero.HandlingDeath) .. "|" .. tostring(alive)
  local now = self.lastNow or self:_now()
  local lifeRec = self._heroLifeLog
  local lifeChanged = lifeRec == nil or lifeRec.sig ~= lifeState
  if lifeChanged and (lifeRec == nil or (now - lifeRec.at) >= 5000) then
    if lifeRec == nil then
      lifeRec = { sig = lifeState, at = now }
      self._heroLifeLog = lifeRec
    else
      lifeRec.sig = lifeState
      lifeRec.at = now
    end
    self:log("hero_life room=" .. tostring(room)
      .. " IsDead=" .. tostring(hero.IsDead)
      .. " HandlingDeath=" .. tostring(hero.HandlingDeath)
      .. " hp=" .. tostring(hero.Health)
      .. " id=" .. tostring(objId)
      .. " alive=" .. tostring(alive))
  end
  return {
    playerId = self:_peerId(),
    x = x, y = y, facing = facing, hp = hp, maxHp = maxHp,
    animState = animState, room = room,
    alive = alive, inRun = true,
  }
end

function Sync:_sampleEnemies()
  local enemies = self:_getEnemies()
  local out = {}
  for objId, e in pairs(enemies) do
    if type(e) == "table" then
      local hp = tonumber(e.Health) or 0
      local maxHp = tonumber(e.MaxHealth) or hp
      local x, y
      if e.ObjectId ~= nil then x, y = self:_getLocation(e.ObjectId) end
      if x == nil then x = tonumber(e.X) or tonumber(e.x) or 0 end
      if y == nil then y = tonumber(e.Y) or tonumber(e.y) or 0 end
      out[objId] = {
        objId = objId, hp = hp, maxHp = maxHp, combat = e.DamageType == "Enemy",
        isBoss = self:_isBossEnemy(e), phase = tonumber(e.Phase),
        dead = (e.IsDead == true) or hp <= 0,
        hctProxy = (e.HCTrainingProxy == true),
        cannotDie = (e.CannotDieFromDamage == true),
        x = x, y = y, name = type(e.Name) == "string" and e.Name or nil,
      }
    end
  end
  return out
end

function Sync:_enemySnapshot(e)
  local hp = tonumber(e.Health) or 0
  return {
    hp = hp, maxHp = tonumber(e.MaxHealth) or hp,
    isBoss = self:_isBossEnemy(e), phase = tonumber(e.Phase),
    dead = (e.IsDead == true) or hp <= 0,
    hctProxy = (e.HCTrainingProxy == true),
    cannotDie = (e.CannotDieFromDamage == true),
    x = tonumber(e.X) or tonumber(e.x), y = tonumber(e.Y) or tonumber(e.y),
  }
end

-- O88: one concise line on the first real (non-echo, hp-reducing) settlement.
function Sync:_noteFirstHitSettle(tag, objId, netId, hpBefore, hpAfter, amount)
  if self._firstHitSettled then return end
  if not (isFiniteNumber(hpBefore) and isFiniteNumber(hpAfter)) or hpAfter >= hpBefore - EPS then return end
  self._firstHitSettled = true
  if not isFiniteNumber(amount) then amount = hpBefore - hpAfter end
  self:log("first-hit settle " .. tostring(tag) .. " netId=" .. tostring(netId)
    .. " objId=" .. tostring(objId) .. " dmg=" .. tostring(amount)
    .. " hp=" .. tostring(hpBefore) .. "->" .. tostring(hpAfter))
end

function Sync:_applyDamageToEnemy(objId, amount, attackerId, remote, enemyHint)
  local enemies = self:_getEnemies()
  local enemy = enemyHint or enemies[objId]
  local hpBefore = 0
  if type(enemy) == "table" then hpBefore = tonumber(enemy.Health) or 0 end
  local ok, applied, outcome, unit = self:_callDamage(objId, amount, attackerId, remote, enemy)
  if not ok then
    -- O88: native Damage deducts Health before DisplayDamageText runs. A
    -- presentation error must not hide that deduction or leave prevEnemies
    -- stale, otherwise the next enemy diff resends the same hit (echo loop).
    self:log("Damage call failed: " .. tostring(applied))
  end
  local enemiesAfter = self:_getEnemies()
  local present = enemiesAfter[objId] ~= nil
  local e2 = type(unit) == "table" and unit or enemiesAfter[objId]
  local hpAfter
  local tableAfter
  -- Native Combat.lua Damage returns nothing, even on lethal hits, and
  -- ActiveEnemies may drop the victim immediately. The original victim
  -- table still carries the authoritative post-hit Health/IsDead state.
  if type(e2) == "table" and isFiniteNumber(tonumber(e2.Health)) then
    hpAfter = tonumber(e2.Health)
    tableAfter = e2
  elseif type(enemy) == "table" and isFiniteNumber(tonumber(enemy.Health)) then
    hpAfter = tonumber(enemy.Health)
    tableAfter = enemy
  elseif not present and type(enemy) == "table" and
      (enemy.IsDead or (tonumber(enemy.Health) or hpBefore) <= 0) then
    hpAfter = 0
    tableAfter = enemy
  elseif outcome == "killed" or outcome == "KILLED" or outcome == "dead_or_missing" then
    hpAfter = 0
  elseif ok and isFiniteNumber(tonumber(applied)) then
    hpAfter = hpBefore - tonumber(applied)
    if hpAfter > hpBefore then hpAfter = hpBefore end
  else
    hpAfter = hpBefore
  end
  if hpAfter < 0 then hpAfter = 0 end
  if hpAfter <= 0 then
    if type(enemy) == "table" then enemy.Health = 0 end
  end
  local s
  if type(tableAfter) == "table" then
    s = self:_enemySnapshot(tableAfter)
  elseif type(e2) == "table" then
    s = self:_enemySnapshot(e2)
  elseif type(enemy) == "table" then
    s = self:_enemySnapshot(enemy)
  else
    s = { maxHp = hpBefore, isBoss = false, phase = nil, hctProxy = false, cannotDie = false }
  end
  local isDead = (hpAfter <= 0) or (type(tableAfter) == "table" and tableAfter.IsDead == true)
  s.hp = hpAfter
  s.dead = isDead
  if hpAfter > 0 and not present and not isDead then
    -- Vanished without dying (cleared / respawn swap): never report as kill.
    s.cleared = true
  end
  self.prevEnemies[objId] = s
  return hpAfter
end

-- ---------------------------------------------------------------------------
-- host enemy diff
-- ---------------------------------------------------------------------------
function Sync:_hostEnemyDiff(cur, curRoom)
  local hostPid = self:_peerId() or 1
  -- 1) new enemies -> allocate netId (roomSeq*1000 + spawnIndex), broadcast spawn
  local newIds = {}
  for objId in pairs(cur) do
    if self.netByObj[objId] == nil then newIds[#newIds + 1] = objId end
  end
  table.sort(newIds, sortKeys)
  if #newIds > 0 then
    local units = {}
    for i = 1, #newIds do
      local objId = newIds[i]
      local info = cur[objId]
      self.spawnIndex = self.spawnIndex + 1
      local netId = self.roomSeq * 1000 + self.spawnIndex
      while self.objByNet[netId] ~= nil do
        self.spawnIndex = self.spawnIndex + 1
        netId = self.roomSeq * 1000 + self.spawnIndex
      end
      self.netByObj[objId] = netId
      self.objByNet[netId] = objId
      local kind = info.name or "enemy"
      self.metaByNet[netId] = { kind = kind, x = info.x, y = info.y, hp = info.hp, maxHp = info.maxHp, isBoss = info.isBoss, phase = info.phase }
      self.authHp[netId] = info.hp
      units[#units + 1] = { n = netId, kind = kind, x = info.x, y = info.y,
        hp = info.hp, maxHp = info.maxHp, isBoss = info.isBoss, combat = info.combat }
    end
    self:_hostBroadcast("spawn", { run = self.run, room = curRoom, units = units })
  end

  -- 2) hp drops on enemies still active
  for objId, info in pairs(cur) do
    local netId = self.netByObj[objId]
    local prev = self.prevEnemies[objId]
    if netId ~= nil and prev ~= nil and not prev.dead then
      local prevHp = prev.hp or 0
      if info.hp < prevHp - EPS then
        local amount = prevHp - info.hp
        self.authHp[netId] = info.hp
        self:_noteFirstHitSettle("host-native", objId, netId, prevHp, info.hp, amount)
        local dmg = { run = self.run, room = curRoom, enemy = netId, amount = amount, by = hostPid, hpAfter = info.hp }
        if info.phase ~= nil then dmg.phase = info.phase end
        self:_hostBroadcast("damage", dmg)
        if info.dead or info.hp <= 0 then
          self:_hostBroadcast("kill", { run = self.run, room = curRoom, enemy = netId, by = hostPid })
        end
      elseif (info.dead or info.hp <= 0) and prevHp > 0 then
        self.authHp[netId] = 0
        self:_hostBroadcast("kill", { run = self.run, room = curRoom, enemy = netId, by = hostPid })
      else
        self.authHp[netId] = info.hp
      end
    end
  end

  -- 3) disappeared enemies (removed from ActiveEnemies)
  for objId, prev in pairs(self.prevEnemies) do
    if cur[objId] == nil and not prev.dead and not prev.cleared then
      local netId = self.netByObj[objId]
      if netId ~= nil then
        local meta = self.metaByNet[netId]
        -- O88: a cleared / temporary / non-killable entity vanishing from
        -- ActiveEnemies is not a death; never fabricate damage+kill for it.
        local nonKillable = prev.hctProxy == true or prev.cannotDie == true
            or (type(meta) == "table" and meta.trainingDummy == true)
            or self:_isTrainingProxy(objId, nil) or self:_isTrainingDummyDead(objId)
        if nonKillable then
          self:log("host disappear ignored: non-killable objId=" .. tostring(objId)
            .. " netId=" .. tostring(netId))
        else
          if (prev.hp or 0) > 0 then
            self.authHp[netId] = 0
            self:_noteFirstHitSettle("host-native-gone", objId, netId, prev.hp, 0, prev.hp)
            local dmg = { run = self.run, room = curRoom, enemy = netId, amount = prev.hp, by = hostPid, hpAfter = 0 }
            if prev.phase ~= nil then dmg.phase = prev.phase end
            self:_hostBroadcast("damage", dmg)
          end
          self:_hostBroadcast("kill", { run = self.run, room = curRoom, enemy = netId, by = hostPid })
        end
      end
    end
  end

  -- 4) rebuild prev frame
  local newPrev = {}
  for objId, info in pairs(cur) do
    newPrev[objId] = { hp = info.hp, maxHp = info.maxHp, isBoss = info.isBoss, phase = info.phase, dead = info.dead,
      hctProxy = info.hctProxy == true, cannotDie = info.cannotDie == true }
  end
  self.prevEnemies = newPrev
end

-- ---------------------------------------------------------------------------
-- client enemy diff -> intents
-- ---------------------------------------------------------------------------
function Sync:_clientEnemyDiff(cur, curRoom)
  -- Enemy damage is only authoritative while both players are in the same
  -- room. In a different room the local client still runs its own world; we
  -- keep refreshing prevEnemies (so no burst of stale diffs is sent when the
  -- rooms match again) but send no intents.
  local instReady = true
  local instTok = nil
  if self.hostInst ~= nil then
    instTok = self.confirmedInst and self.confirmedInst.token or nil
    instReady = instTok ~= nil and instTok == self.hostInst.token
  end
  local sameRoom = self:_sameRoom(curRoom) and instReady
  if not sameRoom then
    if self._intentPausedRoom ~= curRoom then
      self._intentPausedRoom = curRoom
      self:log("intents paused: host=" .. tostring(self.hostRoom) .. " local=" .. tostring(curRoom)
        .. (instReady and "" or " waiting_instance=" .. tostring(instTok)))
    end
    local newPrev = {}
    for objId, info in pairs(cur) do
      newPrev[objId] = { hp = info.hp, maxHp = info.maxHp, isBoss = info.isBoss, phase = info.phase, dead = info.dead,
        hctProxy = (info.hctProxy == true), cannotDie = (info.cannotDie == true) }
    end
    self.prevEnemies = newPrev
    return
  end
  if self._intentPausedRoom ~= nil then
    self._intentPausedRoom = nil
    self:log("intents resumed: host=" .. tostring(self.hostRoom) .. " local=" .. tostring(curRoom))
  end
  -- Real hits are captured by Damage. Despawn, reconciliation and map teardown
  -- must never be interpreted as a player's lethal hit.
  local newPrev = {}
  for objId, info in pairs(cur) do
    newPrev[objId] = { hp = info.hp, maxHp = info.maxHp, isBoss = info.isBoss, phase = info.phase, dead = info.dead,
      hctProxy = (info.hctProxy == true), cannotDie = (info.cannotDie == true) }
  end
  self.prevEnemies = newPrev
end

-- ---------------------------------------------------------------------------
-- tick
-- ---------------------------------------------------------------------------
function Sync:update(nowMs)
  if self.closed then return end
  local now = tonumber(nowMs)
  if now == nil or now ~= now then now = self:_now() end
  self.lastNow = now
  local ok, err = pcall(self._tick, self, now)
  if not ok then self:log("tick error: " .. tostring(err)) end
end
Sync.tick = Sync.update

function Sync:_tick(now)
  local host = self:_isHost()
  if not host then
    if self._localHitHook == nil then pcall(self._installLocalHitHook, self) end
  elseif self._localHitHook ~= nil then
    pcall(self._removeLocalHitHook, self)
  end
  local run = self:_getRun()
  if type(run) ~= "table" then return end -- not in a run yet: network is pumped by Main/Net only

  local curRoom = self:_roomName(run)

  -- While the transport is down (including the reconnect window before a
  -- full close is emitted) a client has no authoritative current instance.
  -- Clear local confirmation and stay passive until reconnect + host sync.
  if not host and not self:_isConnected() then
    if self.confirmedInst ~= nil or self.hostInst ~= nil then
      self:_invalidateLocalConfirmation("disconnected")
      self:log("instance confirmation cleared: disconnected")
    end
  end

  local loading = self:_isLoading(curRoom, run)
  if host then
    self.hostRoom = curRoom
    -- The first real room (after the empty loading/unknown name) seeds the
    -- initial instance; it must not rotate a token WorldRooms already stamped
    -- for the run start before Sync's first tick saw a non-empty room.
    if self.lastHostRoom == nil or (self.lastHostRoom == "" and curRoom ~= "") then
      self.lastHostRoom = curRoom
      if curRoom ~= "" then self:ensureHostInstance(curRoom, "initial") end
    elseif curRoom ~= "" and curRoom ~= self.lastHostRoom then
      local fromRoom = self.lastHostRoom
      self.lastHostRoom = curRoom
      self._pendingHostEntry = nil
      self:_markRoomEpoch(now)
      self.roomSeq = self.roomSeq + 1
      self.spawnIndex = 0
      self:_clearEnemyMappings()
      self:_clearPendingIntents()
      self:_hostAdvanceInstance(curRoom, now, "room")
      self:_hostBroadcast("room_change", {
        run = self.run, from = fromRoom, to = curRoom,
        depth = tonumber(run.RunDepthCache) or 0, enteredBy = self:_peerId() or 1,
      })
    else
      -- Host session changed (reconnect/rehost): a new authoritative instance
      -- even if the room name is unchanged.
      local sid = self:_netSid()
      if curRoom ~= "" and self.roomInstToken ~= nil and sid ~= nil
          and self.roomInstSid ~= sid then
        self.lastHostRoom = curRoom
        self._pendingHostEntry = nil
        self:_markRoomEpoch(now)
        self.roomSeq = self.roomSeq + 1
        self.spawnIndex = 0
        self:_clearEnemyMappings()
        self:_clearPendingIntents()
        self:_hostAdvanceInstance(curRoom, now, "session")
        self:_hostBroadcast("room_change", {
          run = self.run, from = curRoom, to = curRoom,
          depth = tonumber(run.RunDepthCache) or 0, enteredBy = self:_peerId() or 1,
        })
      elseif curRoom ~= "" and curRoom == self.lastHostRoom and self._pendingHostEntry ~= nil then
        local pe = self._pendingHostEntry
        -- Same-name no-load gap: LeaveRoom may swap CurrentRoom just after
        -- the wrapped call returns. Detect the new table on a later tick.
        local liveRef = type(run) == "table" and run.CurrentRoom or nil
        if liveRef ~= nil then
          if pe.roomRef == nil then
            pe.roomRef = liveRef
          elseif pe.roomRef ~= liveRef then
            pe.observedNewRoom = true
            pe.roomRef = liveRef
          end
        end
        if loading then pe.sawLoading = true end
        if pe.from == curRoom and pe.target == curRoom then
          -- Same-name re-entry: only rotate after the room actually loaded
          -- (or the engine returned a fresh room object).
          if not loading and (pe.sawLoading or pe.observedNewRoom) then
            self._pendingHostEntry = nil
            local fromRoom = pe.from
            self:_markRoomEpoch(now)
            self.roomSeq = self.roomSeq + 1
            self.spawnIndex = 0
            self:_clearEnemyMappings()
            self:_clearPendingIntents()
            self:_hostAdvanceInstance(curRoom, now, "reentry")
            self:_hostBroadcast("room_change", {
              run = self.run, from = fromRoom, to = curRoom,
              depth = tonumber(run.RunDepthCache) or 0, enteredBy = self:_peerId() or 1,
            })
          elseif now - (pe.at or now) > 15000 then
            self._pendingHostEntry = nil
            self:log("host travel pending expired target=" .. tostring(pe.target)
              .. " travelSeq=" .. tostring(pe.travelSeq))
          end
        elseif curRoom == "" then
          pe.sawLoading = true
        elseif now - (pe.at or now) > 15000 then
          self._pendingHostEntry = nil
          self:log("host travel pending expired target=" .. tostring(pe.target)
            .. " travelSeq=" .. tostring(pe.travelSeq))
        end
      elseif curRoom == "" and self._pendingHostEntry ~= nil then
        self._pendingHostEntry.sawLoading = true
      end
    end
  else
    local prevLocal = self.lastLocalRoom
    if prevLocal == nil then
      self.lastLocalRoom = curRoom
    elseif curRoom ~= "" and curRoom ~= prevLocal then
      -- Empty map name means "unknown" during loading/transition; never treat
      -- it as a real room switch or wipe queued intents on it.
      self.lastLocalRoom = curRoom
      self:_markRoomEpoch(now)
      self:_invalidateLocalConfirmation("local-room-change")
      self:_clearEnemyMappings()
      self:_clearPendingIntents()
      self:log("local room change: " .. tostring(prevLocal) .. " -> " .. tostring(curRoom))
    end
    if loading then
      if not self._wasLoading then
        self:_invalidateLocalConfirmation("loading")
        self:_clearEnemyMappings()
        self:_clearPendingIntents()
      end
      self._wasLoading = true
    else
      self._wasLoading = false
      if self.hostInst ~= nil and self.confirmedInst == nil
          and self.hostInst.room == curRoom and not self._instStrict then
        self:_confirmCurrentInst(self.hostInst, "tick")
      end
    end
  end

  -- Snapshot/flush happen only after the room transition cleared stale state.
  if host then
    if self.syncFullPending and not loading then self:_sendSyncFull() end
  elseif not loading and self:_sameRoom(curRoom)
      and (self.hostInst == nil
        or (self.confirmedInst ~= nil and self.confirmedInst.token == self.hostInst.token)) then
    self:_flushPending()
  end

  if loading then
    if host and self._pendingHostEntry ~= nil then self._pendingHostEntry.sawLoading = true end
    return
  end

  -- During a map load the Lua run data exists but the engine hero object is
  -- not spawned yet; skip sampling until the engine can resolve the hero.
  local heroTbl = run.Hero
  if type(heroTbl) == "table" and heroTbl.ObjectId ~= nil
      and type(self:_hfield("GetLocation", "getLocation")) == "function" then
    local hx = self:_getLocation(heroTbl.ObjectId)
    if hx == nil then return end
  end

  local heroSnap = self:_sampleHero(run)
  if heroSnap ~= nil and self:_isConnected() then
    if self.lastSendMs == nil or now - self.lastSendMs >= self.sendInterval - EPS then
      local net = self.net
      if type(net.sendState) == "function" then
        local ok, res, err = pcall(net.sendState, net, heroSnap)
        if ok and res then
          self.lastSendMs = now
        else
          self:log("sendState failed: " .. tostring(err or res))
        end
      end
    end
  end

  if self.combat and self.combat:owns(curRoom) then return end
  if host then self:_scaleCoopEnemies(curRoom) end
  local cur = self:_sampleEnemies()
  if host then
    self:_hostEnemyDiff(cur, curRoom)
  else
    self:_clientEnemyDiff(cur, curRoom)
    if #self.pendingSpawns > 0 then self:_mapUnits({}) end
  end
end

-- ---------------------------------------------------------------------------
-- ghost data / status / close
-- ---------------------------------------------------------------------------
-- 1.0.6 panel snapshot helper: only fresh, same-room entries are valid; ttl is
-- computed from the latest REAL receive timestamp (never interpolated time).
-- reason: ok | waiting | other | hidden | unknown. alive is false only when
-- the sender explicitly marked IsDead (entry.alive == false).
function Sync:panelState(pid, nowMs)
  local now = tonumber(nowMs)
  if not isFiniteNumber(now) then now = tonumber(self.lastNow) end
  if not isFiniteNumber(now) then now = tonumber(self:_now()) end
  if not isFiniteNumber(now) then now = 0 end
  local out = {
    reason = "waiting", hp = 0, maxHp = 0, alive = true,
    ttlMs = 0, room = "", recvMs = nil,
  }
  if pid == nil then return out end
  local entry, recvMs = nil, nil
  local lst = self.hist and self.hist[pid]
  if type(lst) == "table" and #lst > 0 then
    entry = lst[#lst]
    recvMs = tonumber(entry.recvMs)
    if not isFiniteNumber(recvMs) then return out end
    if entry._epoch ~= self._roomEpoch then return out end
  else
    local net = self.net
    if type(net) == "table" and type(net.getRemoteState) == "function" then
      local ok, r = pcall(net.getRemoteState, net, pid)
      if ok and type(r) == "table" then
        if r.stale == true then return out end
        recvMs = tonumber(r.recvMs)
        if not isFiniteNumber(recvMs) then return out end
        if type(self._roomEpochAt) == "number" and recvMs <= self._roomEpochAt then
          return out
        end
        entry = r
      end
    end
  end
  if type(entry) ~= "table" or not isFiniteNumber(recvMs) then return out end
  out.recvMs = recvMs
  local room = entry.room
  if type(room) ~= "string" or room == "" then return out end
  if isHiddenMap(room) then out.reason = "hidden"; return out end
  local staleMs = tonumber(self.staleMs) or 500
  if not isFiniteNumber(staleMs) or staleMs < 0 then staleMs = 500 end
  if (now - recvMs) > staleMs then return out end
  local ttl = recvMs + staleMs - now
  if ttl < 0 then ttl = 0 elseif ttl > 500 then ttl = 500 end
  ttl = math.floor(ttl + 0.5)
  if ttl <= 0 then ttl = 1 end
  out.ttlMs = ttl
  out.room = room
  if self.hostRoom ~= nil and self.hostRoom ~= "" and room ~= self.hostRoom then
    out.reason = "other"
    return out
  end
  local hp, maxHp = tonumber(entry.hp), tonumber(entry.maxHp)
  if isFiniteNumber(hp) and isFiniteNumber(maxHp)
    and hp >= 0 and maxHp > 0 and hp <= maxHp then
    out.reason = "ok"
    out.hp, out.maxHp = hp, maxHp
    -- 可信死亡须新鲜且上限有效；无效/未知不推断死亡。
    out.alive = entry.alive ~= false
  else
    out.reason = "unknown"
    out.alive = true
  end
  return out
end

function Sync:remoteState(pid, nowMs)
  local now = tonumber(nowMs) or self.lastNow or self:_now()
  local lst, chosen
  if pid ~= nil then
    lst = self.hist[pid]; chosen = pid
  else
    local pids = {}
    for id in pairs(self.hist) do pids[#pids + 1] = id end
    table.sort(pids, sortKeys)
    if #pids > 0 then chosen = pids[1]; lst = self.hist[chosen] end
  end
  if type(lst) == "table" and #lst > 0 then
    local renderT = now - self.interpDelayMs
    local lastEntry = lst[#lst]
    local res
    if #lst == 1 then
      res = shallowCopy(lst[1])
    elseif renderT <= lst[1].recvMs then
      res = shallowCopy(lst[1])
    elseif renderT >= lastEntry.recvMs then
      res = shallowCopy(lastEntry)
    else
      for i = 1, #lst - 1 do
        local a, b = lst[i], lst[i + 1]
        if renderT >= a.recvMs and renderT <= b.recvMs then
          local span = b.recvMs - a.recvMs
          local alpha = span > 0 and ((renderT - a.recvMs) / span) or 1
          res = Sync.interpolate(a, b, alpha)
          break
        end
      end
      if res == nil then res = shallowCopy(lastEntry) end
    end
    res.playerId = res.playerId or chosen
    local stale = (now - (lastEntry.recvMs or 0)) > self.staleMs
    if lastEntry._epoch ~= self._roomEpoch then stale = true end
    local room = res.room
    if type(room) ~= "string" or room == "" or isHiddenMap(room) then stale = true end
    if self.hostRoom ~= nil and room ~= self.hostRoom then stale = true end
    res.stale = stale
    res._epoch = nil
    return res
  end
  local net = self.net
  if type(net) == "table" and type(net.getRemoteState) == "function" then
    local ok, r = pcall(net.getRemoteState, net, pid)
    if ok and type(r) == "table" then
      local out = shallowCopy(r)
      local stale = out.stale == true
      if type(out.recvMs) == "number" then
        stale = stale or ((now - out.recvMs) > self.staleMs)
        if type(self._roomEpochAt) == "number" and out.recvMs <= self._roomEpochAt then
          stale = true
        end
      else
        stale = true
      end
      local room = out.room
      if type(room) ~= "string" or room == "" or isHiddenMap(room) then stale = true end
      if self.hostRoom ~= nil and room ~= self.hostRoom then stale = true end
      out.stale = stale
      return out
    end
  end
  return nil
end

function Sync:getGhosts(nowMs)
  local now = tonumber(nowMs) or self.lastNow or self:_now()
  local pids, seen = {}, {}
  local function add(pid)
    if pid ~= nil and not seen[pid] then seen[pid] = true; pids[#pids + 1] = pid end
  end
  for pid in pairs(self.hist) do add(pid) end
  local net = self.net
  if type(net) == "table" and type(net.players) == "function" then
    local ok, players = pcall(net.players, net)
    if ok and type(players) == "table" then
      for pid, pl in pairs(players) do
        if type(pl) == "table" and not pl.self and pl.playerId ~= self:_peerId() and self.ghostPids[pid] then
          add(pid)
        end
      end
    end
  end
  table.sort(pids, sortKeys)
  local out = {}
  for i = 1, #pids do
    local g = self:remoteState(pids[i], now)
    if g ~= nil then out[#out + 1] = g end
  end
  return out
end

function Sync:status()
  local host = self:_isHost()
  local run = self:_getRun()
  local room = self:_roomName(run)
  local netIdMap, enemyList = {}, {}
  local ids = {}
  for n in pairs(self.objByNet) do ids[#ids + 1] = n end
  table.sort(ids, sortKeys)
  local enemiesTbl = self:_getEnemies()
  for i = 1, #ids do
    local n = ids[i]
    local objId = self.objByNet[n]
    netIdMap[n] = objId
    local e = enemiesTbl[objId]
    local m = self.metaByNet[n] or {}
    enemyList[#enemyList + 1] = {
      netId = n, objectId = objId,
      hp = e and tonumber(e.Health) or tonumber(self.authHp[n]),
      maxHp = e and tonumber(e.MaxHealth) or m.maxHp,
      isBoss = e and self:_isBossEnemy(e) or m.isBoss or false,
      phase = e and tonumber(e.Phase) or m.phase,
      x = m.x, y = m.y, kind = m.kind,
      trainingDummy = (m.trainingDummy == true) or self:_isTrainingProxy(objId, e),
    }
  end
  local ghostList = self:getGhosts()
  local pendingQueue = {}
  for i = 1, #self.pending do
    pendingQueue[i] = { kind = self.pending[i].kind, payload = shallowCopy(self.pending[i].payload) }
  end
  return {
    role = self:_roleName(),
    run = self.run,
    room = room,
    mapName = room,
    runRoom = (type(run) == "table" and type(run.CurrentRoom) == "table" and run.CurrentRoom.Name ~= nil)
      and tostring(run.CurrentRoom.Name) or nil,
    hostRoom = self.hostRoom,
    isHidden = isHiddenMap(room),
    sameRoom = self:_sameRoom(room),
    netIds = #ids,
    enemies = #enemyList,
    ghosts = #ghostList,
    pendingIntents = #self.pending,
    stats = {
      hits = self.stats.hits, damageBroadcast = self.stats.damageBroadcast,
      clamped = self.stats.clamped, dedup = self.stats.dedup,
      rejectedInstances = self.stats.rejectedInstances or 0,
      rejectedOldInstance = self.stats.rejectedOldInstance or 0,
      rejectedUnconfirmed = self.stats.rejectedUnconfirmed or 0,
      instanceDeferred = self.stats.instanceDeferred or 0,
      instanceConfirmed = self.stats.instanceConfirmed or 0,
    },
    -- extras for UI / diagnostics
    netIdMap = netIdMap,
    enemyList = enemyList,
    ghostList = ghostList,
    pendingQueue = pendingQueue,
    connected = self:_isConnected(),
    playerId = self:_peerId(),
    sendRateHz = self.sendRateHz,
    roomSeq = self.roomSeq,
    spawnIndex = self.spawnIndex,
    roomInstance = self:roomInstance(),
    hostInst = self.hostInst and shallowCopy(self.hostInst) or nil,
    confirmedInst = self.confirmedInst and shallowCopy(self.confirmedInst) or nil,
    deferredInstanceEvents = #self._deferredInstEvents,
    pendingHostEntry = self._pendingHostEntry and shallowCopy(self._pendingHostEntry) or nil,
  }
end

function Sync:close()
  if self.closed then return end
  for id,e in pairs(self.mirrors) do self:_clearMirror(id,e) end
  self.closed = true
  pcall(self.log, self, "closed")
  pcall(self._removeLocalHitHook, self)
  self.listeners = { applied = {}, log = {} }
  self.pending = {}
  self._seenIntentHits = {}
  self._seenIntentOrder = {}
  self.pendingSpawns = {}
  self.trainingBindings = {}
  self.hist = {}
  self.ghostPids = {}
  self.prevEnemies = {}
  self.hostRoom = nil
  self.lastLocalRoom = nil
  self.lastHostRoom = nil
  self._intentPausedRoom = nil
  self.syncFullPending = false
  self.hostInst = nil
  self.confirmedInst = nil
  self._deferredInstEvents = {}
  self._pendingHostEntry = nil
  self._instStrict = false
  self._wasLoading = false
  self._roomEpoch = (self._roomEpoch or 0) + 1
  self._roomEpochAt = nil
end

return Sync
