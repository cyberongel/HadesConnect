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

function Sync:_callDamage(objId, amount, attackerId, remote)
  local args = {
    ObjectId = objId, Id = objId, TargetId = objId,
    Amount = amount, AttackerId = attackerId, Remote = remote and true or false,
  }
  local ok, a, b, c = self:_hcall("Damage", "damage", args)
  if not ok then
    ok, a, b, c = self:_hcall("Damage", "damage", objId, amount, attackerId)
  end
  return ok, a, b, c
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
  self._logSink = opts.log

  self.listeners = { applied = {}, log = {} }
  self.logs = {}
  self.stats = { hits = 0, damageBroadcast = 0, clamped = 0, dedup = 0 }

  self.netByObj = {}
  self.objByNet = {}
  self.metaByNet = {}
  self.authHp = {}
  self.prevEnemies = {}
  self.pendingSpawns = {}
  self.pending = {}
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
  self._logThrottle = {}
  self._intentPausedRoom = nil
  self.doors = {}
  self.rewards = {}
  self.roster = nil
  self.selfId = nil
  self.syncFullPending = false
  self.closed = false

  self:_registerCallbacks()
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
  if type(hostConfig) == "table" then
    local hz = tonumber(hostConfig.sendRateHz)
    local explicit = self.opts.sendRateHz or (self.cfg and self.cfg.sendRateHz)
    if hz and hz > 0 and not explicit and not self:_isHost() then
      self.sendRateHz = hz
      self.sendInterval = 1000 / hz
    end
  end
  self:log("connected id=" .. tostring(selfId) .. " rejoin=" .. tostring(rejoin))
  if not self:_isHost() then self:_flushPending() end
end

function Sync:_onClosed(reason)
  self.hist = {}
  self.ghostPids = {}
  self.hostRoom = nil
  self._intentPausedRoom = nil
  self:log("closed: " .. tostring(reason))
end

function Sync:_onPeerJoined(pid, name, isRejoin)
  self:log("peer_joined " .. tostring(pid) .. " name=" .. tostring(name) .. " rejoin=" .. tostring(isRejoin))
  if self:_isHost() then
    self.syncFullPending = true
    self:_sendSyncFull()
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
  local lst = self.hist[pid]
  if not lst then lst = {}; self.hist[pid] = lst end
  lst[#lst + 1] = copy
  while #lst > 3 do table.remove(lst, 1) end
  self.ghostPids[pid] = true
end

function Sync:_onEvent(eventId, kind, payload, from, cid)
  if type(kind) ~= "string" or #kind == 0 then return end
  if payload == nil then payload = {} end
  if type(payload) ~= "table" then
    self:log("event dropped: payload not table kind=" .. tostring(kind))
    return
  end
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
  if self.seenEvents[eventId] then
    self.stats.dedup = self.stats.dedup + 1
    self:log("duplicate event ignored id=" .. tostring(eventId) .. " kind=" .. kind)
    return
  end
  self.seenEvents[eventId] = true
  self.seenOrder[#self.seenOrder + 1] = eventId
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
-- host: client intents (eventId == 0)
-- ---------------------------------------------------------------------------
function Sync:_handleIntent(kind, payload, from, cid)
  local selfId = self:_peerId()
  if from == selfId then return end
  if kind ~= "hit" and kind ~= "kill_req" then
    self:log("intent ignored kind=" .. kind .. " from=" .. tostring(from))
    return
  end
  local run = self:_getRun()
  local room = self:_roomName(run)
  if payload.run ~= self.run then
    self:log("intent " .. kind .. " rejected: bad run " .. tostring(payload.run))
    return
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
  local requested
  if kind == "hit" then
    requested = payload.amount
    local maxHp = tonumber(enemy.MaxHealth) or 9999
    local upper = math.min(maxHp, 9999)
    if not isFiniteNumber(requested) or requested <= 0 or requested > upper then
      self:log("intent hit rejected: bad amount " .. tostring(payload.amount))
      return
    end
  else
    requested = tonumber(enemy.Health) or 0
    if requested <= 0 then
      self:log("intent kill_req rejected: enemy hp<=0")
      return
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
  local enemiesTbl = self:_getEnemies()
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
      isBoss = self:_isBossEnemy(e) and true or false, phase = tonumber(e.Phase),
    }
  end
  self.hostRoom = room
  local summary = {
    run = self.run, room = room,
    depth = (run and tonumber(run.RunDepthCache)) or 0,
    enemies = enemies, roomSeq = self.roomSeq, spawnIndex = self.spawnIndex,
  }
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
-- client: apply authoritative events
-- ---------------------------------------------------------------------------
function Sync:_applyAuthoritative(kind, payload, from, eventId)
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
  local enemies = self:_getEnemies()
  local enemy = objId ~= nil and enemies[objId] or nil
  if type(enemy) ~= "table" or enemy.IsDead or (tonumber(enemy.Health) or 0) <= 0 then
    self.stats.dedup = self.stats.dedup + 1
    self:log("damage ignored: enemy dead/missing netId=" .. tostring(netId))
    return
  end
  local localHp = tonumber(enemy.Health) or 0
  local hpAfter = tonumber(payload.hpAfter)
  local amount = tonumber(payload.amount)
  local target
  if isFiniteNumber(hpAfter) then target = hpAfter
  elseif isFiniteNumber(amount) and amount > 0 then target = localHp - amount
  else target = localHp end
  if target < 0 then target = 0 end
  local by = payload.by
  local isBoss = self:_isBossEnemy(enemy)

  if by ~= selfId then
    -- Another player's hit: apply the authoritative amount via native Damage.
    -- If we are already at/below hpAfter, this event is already reflected locally.
    if not (isFiniteNumber(hpAfter) and localHp <= hpAfter + EPS) then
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

function Sync:_applyKillEvent(payload, from)
  local netId = payload.enemy
  local objId = isFiniteNumber(netId) and self.objByNet[netId] or nil
  local enemy = objId ~= nil and self:_getEnemies()[objId] or nil
  if type(enemy) ~= "table" or enemy.IsDead or (tonumber(enemy.Health) or 0) <= 0 then
    self.stats.dedup = self.stats.dedup + 1
    self:log("kill ignored: already dead/missing netId=" .. tostring(netId))
    return
  end
  self:_finishEnemyNative(objId)
  self:emit("applied", "kill", payload, from)
end

function Sync:_mapUnits(units)
  local all = {}
  for _, u in ipairs(self.pendingSpawns) do all[#all + 1] = u end
  for _, u in ipairs(units or {}) do
    if type(u) == "table" and isFiniteNumber(u.n) then all[#all + 1] = u end
  end
  self.pendingSpawns = {}
  local enemies = self:_getEnemies()
  local cand = {}
  for objId, e in pairs(enemies) do
    if type(e) == "table" and not e.IsDead and (tonumber(e.Health) or 0) > 0 and self.netByObj[objId] == nil then
      local x, y = tonumber(e.X)
      if x == nil then x = tonumber(e.x) end
      local yy = tonumber(e.Y)
      if yy == nil then yy = tonumber(e.y) end
      cand[#cand + 1] = { objId = objId, x = x, y = yy, e = e }
    end
  end
  table.sort(cand, function(a, b) return sortKeys(a.objId, b.objId) end)
  table.sort(all, function(a, b) return sortKeys(a.n, b.n) end)
  for _, u in ipairs(all) do
    if self.objByNet[u.n] == nil then
      local bestIdx, bestD
      if isFiniteNumber(u.x) and isFiniteNumber(u.y) then
        for i = 1, #cand do
          local c = cand[i]
          if isFiniteNumber(c.x) and isFiniteNumber(c.y) then
            local dx, dy = c.x - u.x, c.y - u.y
            local d = dx * dx + dy * dy
            if bestD == nil or d < bestD - 1e-9 then bestD = d; bestIdx = i end
          end
        end
      end
      if bestIdx == nil and #cand > 0 then bestIdx = 1 end
      if bestIdx ~= nil then
        local c = table.remove(cand, bestIdx)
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
  self.hostRoom = to
  self.netByObj = {}
  self.objByNet = {}
  self.metaByNet = {}
  self.authHp = {}
  self.prevEnemies = {}
  self.pendingSpawns = {}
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
  if type(payload.room) == "string" and #payload.room > 0 then self.hostRoom = payload.room end
  if type(payload.roomSeq) == "number" and payload.roomSeq > self.roomSeq then
    self.roomSeq = payload.roomSeq
  end
  if type(payload.enemies) == "table" then
    local units = {}
    for _, e in ipairs(payload.enemies) do
      if type(e) == "table" and isFiniteNumber(e.n) then
        units[#units + 1] = { n = e.n, kind = e.kind, x = e.x, y = e.y }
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
          if lhp > ahp + EPS then
            self:_applyDamageToEnemy(objId, lhp - ahp, nil, false, localEnemy)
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
  local hp = tonumber(hero.Health) or 0
  local maxHp = tonumber(hero.MaxHealth) or hp
  local dead = hero.IsDead == true
  local x, y
  if objId ~= nil then x, y = self:_getLocation(objId) end
  if x == nil then x = tonumber(hero.X) or tonumber(hero.x) or 0 end
  if y == nil then y = tonumber(hero.Y) or tonumber(hero.y) or 0 end
  local facing
  if objId ~= nil then facing = self:_getAngle(objId) end
  if facing == nil then facing = tonumber(hero._mockAngle) or tonumber(hero.Angle) or 0 end
  local animState = dead and 6 or 0
  if isFiniteNumber(tonumber(hero.AnimState)) then animState = tonumber(hero.AnimState)
  elseif isFiniteNumber(tonumber(hero.Kind)) then animState = tonumber(hero.Kind) end
  if dead then animState = 6 end
  local room = self:_roomName(run)
  return {
    playerId = self:_peerId(),
    x = x, y = y, facing = facing, hp = hp, maxHp = maxHp,
    animState = animState, room = room,
    alive = (not dead) and hp > 0, inRun = true,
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
        objId = objId, hp = hp, maxHp = maxHp,
        isBoss = self:_isBossEnemy(e), phase = tonumber(e.Phase),
        dead = (e.IsDead == true) or hp <= 0,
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
    x = tonumber(e.X) or tonumber(e.x), y = tonumber(e.Y) or tonumber(e.y),
  }
end

function Sync:_applyDamageToEnemy(objId, amount, attackerId, remote, enemyHint)
  local enemies = self:_getEnemies()
  local enemy = enemyHint or enemies[objId]
  local hpBefore = 0
  if type(enemy) == "table" then hpBefore = tonumber(enemy.Health) or 0 end
  local ok, applied, outcome, unit = self:_callDamage(objId, amount, attackerId, remote)
  if not ok then
    self:log("Damage call failed: " .. tostring(applied))
    return hpBefore
  end
  local enemiesAfter = self:_getEnemies()
  local present = enemiesAfter[objId] ~= nil
  local e2 = type(unit) == "table" and unit or enemiesAfter[objId]
  local hpAfter
  if type(e2) == "table" and isFiniteNumber(tonumber(e2.Health)) then
    hpAfter = tonumber(e2.Health)
  elseif outcome == "killed" or outcome == "KILLED" or outcome == "dead_or_missing" then
    hpAfter = 0
  elseif isFiniteNumber(tonumber(applied)) then
    hpAfter = hpBefore - tonumber(applied)
  else
    hpAfter = hpBefore
  end
  if hpAfter < 0 then hpAfter = 0 end
  if present and type(e2) == "table" then
    local s = self:_enemySnapshot(e2)
    s.hp = hpAfter
    if hpAfter <= 0 then s.dead = true end
    self.prevEnemies[objId] = s
  else
    self.prevEnemies[objId] = {
      hp = hpAfter,
      maxHp = (enemy and tonumber(enemy.MaxHealth)) or hpBefore,
      isBoss = enemy and self:_isBossEnemy(enemy) or false,
      phase = enemy and tonumber(enemy.Phase) or nil,
      dead = (hpAfter <= 0) or not present,
    }
  end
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
      units[#units + 1] = { n = netId, kind = kind, x = info.x, y = info.y }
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
    if cur[objId] == nil and not prev.dead then
      local netId = self.netByObj[objId]
      if netId ~= nil then
        if (prev.hp or 0) > 0 then
          self.authHp[netId] = 0
          local dmg = { run = self.run, room = curRoom, enemy = netId, amount = prev.hp, by = hostPid, hpAfter = 0 }
          if prev.phase ~= nil then dmg.phase = prev.phase end
          self:_hostBroadcast("damage", dmg)
        end
        self:_hostBroadcast("kill", { run = self.run, room = curRoom, enemy = netId, by = hostPid })
      end
    end
  end

  -- 4) rebuild prev frame
  local newPrev = {}
  for objId, info in pairs(cur) do
    newPrev[objId] = { hp = info.hp, maxHp = info.maxHp, isBoss = info.isBoss, phase = info.phase, dead = info.dead }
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
  local sameRoom = (self.hostRoom == nil) or (self.hostRoom == curRoom)
  if not sameRoom then
    if self._intentPausedRoom ~= curRoom then
      self._intentPausedRoom = curRoom
      self:log("intents paused: host=" .. tostring(self.hostRoom) .. " local=" .. tostring(curRoom))
    end
    local newPrev = {}
    for objId, info in pairs(cur) do
      newPrev[objId] = { hp = info.hp, maxHp = info.maxHp, isBoss = info.isBoss, phase = info.phase, dead = info.dead }
    end
    self.prevEnemies = newPrev
    return
  end
  if self._intentPausedRoom ~= nil then
    self._intentPausedRoom = nil
    self:log("intents resumed: host=" .. tostring(self.hostRoom) .. " local=" .. tostring(curRoom))
  end
  for objId, info in pairs(cur) do
    local netId = self.netByObj[objId]
    local prev = self.prevEnemies[objId]
    if netId ~= nil and prev ~= nil and not prev.dead then
      local prevHp = prev.hp or 0
      if info.dead or info.hp <= 0 then
        if prevHp > 0 then
          self:_sendIntent("kill_req", { run = self.run, room = curRoom, enemy = netId })
          self.stats.hits = self.stats.hits + 1
        end
      elseif info.hp < prevHp - EPS then
        local amount = prevHp - info.hp
        self:_sendIntent("hit", { run = self.run, room = curRoom, enemy = netId, amount = amount, weapon = "local" })
        self.stats.hits = self.stats.hits + 1
      end
    end
  end
  for objId, prev in pairs(self.prevEnemies) do
    if cur[objId] == nil and not prev.dead then
      local netId = self.netByObj[objId]
      if netId ~= nil and (prev.hp or 0) > 0 then
        self:_sendIntent("kill_req", { run = self.run, room = curRoom, enemy = netId })
        self.stats.hits = self.stats.hits + 1
      end
    end
  end
  local newPrev = {}
  for objId, info in pairs(cur) do
    newPrev[objId] = { hp = info.hp, maxHp = info.maxHp, isBoss = info.isBoss, phase = info.phase, dead = info.dead }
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
  if host and self.syncFullPending then self:_sendSyncFull() end
  if not host then self:_flushPending() end

  local run = self:_getRun()
  if type(run) ~= "table" then return end -- not in a run yet: network is pumped by Main/Net only

  -- During a map load the Lua run data exists but the engine hero object is
  -- not spawned yet; skip sampling until the engine can resolve the hero.
  local heroTbl = run.Hero
  if type(heroTbl) == "table" and heroTbl.ObjectId ~= nil
      and type(self:_hfield("GetLocation", "getLocation")) == "function" then
    local hx = self:_getLocation(heroTbl.ObjectId)
    if hx == nil then return end
  end

  local curRoom = self:_roomName(run)

  if host then
    self.hostRoom = curRoom
    if self.lastHostRoom == nil then
      self.lastHostRoom = curRoom
    elseif curRoom ~= self.lastHostRoom then
      local fromRoom = self.lastHostRoom
      self.lastHostRoom = curRoom
      self.roomSeq = self.roomSeq + 1
      self.spawnIndex = 0
      self.netByObj = {}
      self.objByNet = {}
      self.metaByNet = {}
      self.authHp = {}
      self.prevEnemies = {}
      self.pendingSpawns = {}
      self:_hostBroadcast("room_change", {
        run = self.run, from = fromRoom, to = curRoom,
        depth = tonumber(run.RunDepthCache) or 0, enteredBy = self:_peerId() or 1,
      })
    end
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
    res.stale = (now - (lastEntry.recvMs or 0)) > self.staleMs
    return res
  end
  local net = self.net
  if type(net) == "table" and type(net.getRemoteState) == "function" then
    local ok, r = pcall(net.getRemoteState, net, pid)
    if ok and type(r) == "table" then
      local out = shallowCopy(r)
      if type(out.recvMs) == "number" then
        out.stale = (now - out.recvMs) > self.staleMs
      end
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
    hostRoom = self.hostRoom,
    sameRoom = (self.hostRoom == nil) or (self.hostRoom == room),
    netIds = #ids,
    enemies = #enemyList,
    ghosts = #ghostList,
    pendingIntents = #self.pending,
    stats = {
      hits = self.stats.hits, damageBroadcast = self.stats.damageBroadcast,
      clamped = self.stats.clamped, dedup = self.stats.dedup,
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
  }
end

function Sync:close()
  if self.closed then return end
  self.closed = true
  pcall(self.log, self, "closed")
  self.listeners = { applied = {}, log = {} }
  self.pending = {}
  self.pendingSpawns = {}
  self.hist = {}
  self.ghostPids = {}
  self.prevEnemies = {}
  self.hostRoom = nil
end

return Sync
