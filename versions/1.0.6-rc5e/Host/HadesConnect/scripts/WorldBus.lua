-- WorldBus.lua - host-authoritative bounded world state bus (HadesConnect 1.0.6, task 5).
-- Reuses Net's reliable EVENT channel (kind "wb"). Host owns the store and the
-- only writers; clients request full snapshots and apply host mutations.
-- Pure Lua 5.2; no dynamic code execution, no metatables, no cycles.

local function loadSibling(name)
  if type(ModRequire) == "function" then
    local ok, mod = pcall(function() return ModRequire(name) end)
    if ok and mod then return mod end
  end
  local src = debug.getinfo(1, "S").source or ""
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  local dir = src:gsub("\\", "/"):match("^(.*)/[^/]*$") or "."
  local chunk, err = loadfile(dir .. "/" .. name)
  if not chunk then error("WorldBus: cannot load " .. name .. ": " .. tostring(err)) end
  return chunk()
end

local Codec = loadSibling("Codec.lua")

local M = {}

local TOPICS = { loot = true, shop = true, rooms = true, encounter = true, world = true }
local INSTALLED = setmetatable({}, { __mode = "k" })

local MAX_KEY = 192
local MAX_VALUE_JSON = 13000
local MAX_ENTRIES = 64
local MAX_STORE_BYTES = 131072
local MAX_DEPTH = 16
local MAX_STRING = 512
local MAX_ARRAY_LEN = 1024
local MAX_OBJECT_KEYS = 1024
local MAX_TOTAL_NODES = 8192
local MAX_PENDING = 64
local MAX_SNAPSHOT_PARTS = 64
local SNAP_CHUNK_JSON = 12000
local RETRY_MS = 1200
local COLLECT_TIMEOUT_MS = 1800
local REQ_THROTTLE_MS = 100
local MAX_RETIRED = 8
local MAX_OBJECT_KEY_LEN = 160
local BURST_PER_UPDATE = 2

-- O92: host-authoritative snapshot stream for ordinary combat enemies.
local ENEMY_FRAME_KEY = "enemyFrame"
local ENEMY_FRAME_VERSION = 1
local ENEMY_PUBLISH_MS = 100
local ENEMY_SWEEP_MS = 1000
local ENEMY_MAX_PER_FRAME = 32
local ENEMY_MAX_ACCEPT = 64
local ENEMY_POS_EPS = 0.2
local ENEMY_ANGLE_EPS = 2
local ENEMY_HP_EPS = 0.01
local ENEMY_POS_FIX = 1.5
local ENEMY_POS_COOLDOWN_MS = 200
local ENEMY_ANGLE_FIX = 12
local ENEMY_HP_RAISE_GRACE_MS = 600
local ENEMY_COORD_MAX = 1000000
local ENEMY_STAT_MAX = 1000000000

local function isFiniteNumber(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function validTopic(t)
  return type(t) == "string" and TOPICS[t] == true
end

local function validKey(k)
  if type(k) ~= "string" then return false end
  local n = #k
  if n < 1 or n > MAX_KEY then return false end
  return k:match("^[%w_%-%.:]+$") ~= nil
end

-- Sanitize an arbitrary Lua value into a fresh plain table/string/number/bool.
-- Returns copy, err. Rejects metatables, cycles, functions, holes, bad keys.
local function sanitize(v, depth, seen, budget)
  if budget.nodes >= MAX_TOTAL_NODES then return nil, "TOO_COMPLEX" end
  budget.nodes = budget.nodes + 1
  local tv = type(v)
  if tv == "string" then
    if #v > MAX_STRING then return nil, "STRING_TOO_LONG" end
    return v
  elseif tv == "number" then
    if not isFiniteNumber(v) then return nil, "BAD_NUMBER" end
    return v
  elseif tv == "boolean" then
    return v
  elseif tv ~= "table" then
    return nil, "BAD_TYPE"
  end
  if getmetatable(v) ~= nil then return nil, "METATABLE" end
  if seen[v] then return nil, "CYCLE" end
  if depth > MAX_DEPTH then return nil, "TOO_DEEP" end
  seen[v] = true
  local numCount, strCount = 0, 0
  for k in next, v do
    local tk = type(k)
    if tk == "number" then numCount = numCount + 1
    elseif tk == "string" then strCount = strCount + 1
    else seen[v] = nil; return nil, "BAD_KEY_TYPE" end
  end
  local out = {}
  if numCount > 0 and strCount > 0 then
    seen[v] = nil
    return nil, "MIXED_KEYS"
  end
  if numCount > 0 then
    if numCount > MAX_ARRAY_LEN then seen[v] = nil; return nil, "ARRAY_TOO_LONG" end
    for k in next, v do
      if type(k) ~= "number" or k ~= math.floor(k) or k < 1 or k > numCount then
        seen[v] = nil; return nil, "BAD_ARRAY"
      end
    end
    for i = 1, numCount do
      if v[i] == nil then seen[v] = nil; return nil, "BAD_ARRAY" end
    end
    for i = 1, numCount do
      local c, err = sanitize(v[i], depth + 1, seen, budget)
      if c == nil then seen[v] = nil; return nil, err end
      out[i] = c
    end
  else
    if strCount > MAX_OBJECT_KEYS then seen[v] = nil; return nil, "OBJECT_TOO_MANY_KEYS" end
    for k, val in next, v do
      if type(k) ~= "string" or #k > MAX_OBJECT_KEY_LEN or not k:match("^[%w_]+$") then
        seen[v] = nil; return nil, "BAD_OBJECT_KEY"
      end
      local c, err = sanitize(val, depth + 1, seen, budget)
      if c == nil then seen[v] = nil; return nil, err end
      out[k] = c
    end
  end
  seen[v] = nil
  return out
end

-- Bounded canonical JSON for values stored in the bus. The shared Codec is
-- deliberately shallow (depth 8, alnum keys <= 32) for protocol envelopes;
-- WorldEncounter legitimately carries data up to depth 12 / 900 tables. The
-- wire message still stores this canonical text in the string field "j", so
-- the outer Net/Codec envelope stays shallow while the value keeps its full
-- sanitized depth. Decoder is a strict bounded recursive-descent parser with
-- no dynamic code execution.
local JSON_ESCAPE = {
  [34] = '\\"', [92] = '\\\\', [8] = '\\b', [9] = '\\t',
  [10] = '\\n', [12] = '\\f', [13] = '\\r',
}

local function jsonAppendString(parts, s)
  parts[#parts + 1] = '"'
  local start = 1
  for i = 1, #s do
    local b = string.byte(s, i)
    if b < 32 or b == 34 or b == 92 then
      if i > start then parts[#parts + 1] = s:sub(start, i - 1) end
      local esc = JSON_ESCAPE[b]
      if esc then
        parts[#parts + 1] = esc
      else
        parts[#parts + 1] = string.format("\\u%04x", b)
      end
      start = i + 1
    end
  end
  if start <= #s then parts[#parts + 1] = s:sub(start) end
  parts[#parts + 1] = '"'
end

local jsonEncodeValue

jsonEncodeValue = function(parts, v, depth)
  local tv = type(v)
  if tv == "string" then
    if #v > MAX_STRING then return nil, "STRING_TOO_LONG" end
    jsonAppendString(parts, v)
    return true
  elseif tv == "number" then
    if not isFiniteNumber(v) then return nil, "BAD_NUMBER" end
    if v == 0 then parts[#parts + 1] = "0"
    else parts[#parts + 1] = string.format("%.17g", v) end
    return true
  elseif tv == "boolean" then
    parts[#parts + 1] = v and "true" or "false"
    return true
  elseif tv ~= "table" then
    return nil, "BAD_TYPE"
  end
  if v == Codec.null or getmetatable(v) ~= nil then return nil, "BAD_VALUE" end
  if depth > MAX_DEPTH then return nil, "TOO_DEEP" end
  local isArray = true
  local count = 0
  local maxIdx = 0
  for k in pairs(v) do
    if type(k) ~= "number" then
      isArray = false
      break
    end
    count = count + 1
    if k > maxIdx then maxIdx = k end
  end
  if isArray and count > 0 then
    if maxIdx ~= count then return nil, "BAD_ARRAY" end
    if count > MAX_ARRAY_LEN then return nil, "ARRAY_TOO_LONG" end
    parts[#parts + 1] = "["
    for i = 1, count do
      if i > 1 then parts[#parts + 1] = "," end
      local ok = jsonEncodeValue(parts, v[i], depth + 1)
      if not ok then return nil, "BAD_VALUE" end
    end
    parts[#parts + 1] = "]"
    return true
  end
  local keys = {}
  for k in pairs(v) do
    if type(k) ~= "string" or #k == 0 or #k > MAX_OBJECT_KEY_LEN
      or not k:match("^[%w_]+$") then
      return nil, "BAD_OBJECT_KEY"
    end
    keys[#keys + 1] = k
  end
  if #keys > MAX_OBJECT_KEYS then return nil, "OBJECT_TOO_MANY_KEYS" end
  table.sort(keys)
  parts[#parts + 1] = "{"
  for i = 1, #keys do
    if i > 1 then parts[#parts + 1] = "," end
    local k = keys[i]
    jsonAppendString(parts, k)
    parts[#parts + 1] = ":"
    local ok = jsonEncodeValue(parts, v[k], depth + 1)
    if not ok then return nil, "BAD_VALUE" end
  end
  parts[#parts + 1] = "}"
  return true
end

local function jsonEncode(value)
  local parts = {}
  local ok, err = jsonEncodeValue(parts, value, 0)
  if not ok then return nil, err end
  local out = table.concat(parts)
  if #out > MAX_VALUE_JSON then return nil, "VALUE_TOO_LARGE" end
  return out
end

local function jsonSkipWs(s, pos)
  while pos <= #s do
    local b = string.byte(s, pos)
    if b == 32 or b == 9 or b == 10 or b == 13 then pos = pos + 1
    else break end
  end
  return pos
end

local function jsonParseString(s, pos)
  if string.byte(s, pos) ~= 34 then return nil, pos, "BAD_JSON" end
  local out = {}
  local i = pos + 1
  local start = i
  local n = #s
  while i <= n do
    local b = string.byte(s, i)
    if b == 34 then
      if i > start then out[#out + 1] = s:sub(start, i - 1) end
      return table.concat(out), i + 1
    elseif b == 92 then
      if i > start then out[#out + 1] = s:sub(start, i - 1) end
      local nb = string.byte(s, i + 1)
      if nb == 34 or nb == 47 or nb == 92 then
        out[#out + 1] = string.char(nb); i = i + 2
      elseif nb == 98 then out[#out + 1] = "\b"; i = i + 2
      elseif nb == 102 then out[#out + 1] = "\f"; i = i + 2
      elseif nb == 110 then out[#out + 1] = "\n"; i = i + 2
      elseif nb == 114 then out[#out + 1] = "\r"; i = i + 2
      elseif nb == 116 then out[#out + 1] = "\t"; i = i + 2
      elseif nb == 117 then
        local hx = s:sub(i + 2, i + 5)
        if #hx ~= 4 or not hx:match("^%x%x%x%x$") then return nil, pos, "BAD_JSON" end
        local cp = tonumber(hx, 16)
        if cp == nil or cp > 127 then return nil, pos, "BAD_JSON" end
        out[#out + 1] = string.char(cp); i = i + 6
      else
        return nil, pos, "BAD_JSON"
      end
      start = i
    elseif b < 32 then
      return nil, pos, "BAD_JSON"
    else
      i = i + 1
    end
  end
  return nil, pos, "BAD_JSON"
end

local function jsonParseNumber(s, pos)
  local start = pos
  local i = pos
  local n = #s
  if string.byte(s, i) == 45 then i = i + 1 end
  if i > n then return nil, pos, "BAD_JSON" end
  local b = string.byte(s, i)
  if b == 48 then
    i = i + 1
  elseif b and b >= 49 and b <= 57 then
    i = i + 1
    while i <= n do
      local c = string.byte(s, i)
      if c >= 48 and c <= 57 then i = i + 1 else break end
    end
  else
    return nil, pos, "BAD_JSON"
  end
  if i <= n and string.byte(s, i) == 46 then
    i = i + 1
    local c = string.byte(s, i)
    if not c or c < 48 or c > 57 then return nil, pos, "BAD_JSON" end
    while i <= n do
      c = string.byte(s, i)
      if c >= 48 and c <= 57 then i = i + 1 else break end
    end
  end
  if i <= n then
    b = string.byte(s, i)
    if b == 101 or b == 69 then
      i = i + 1
      b = string.byte(s, i)
      if b == 43 or b == 45 then i = i + 1; b = string.byte(s, i) end
      if not b or b < 48 or b > 57 then return nil, pos, "BAD_JSON" end
      while i <= n do
        b = string.byte(s, i)
        if b >= 48 and b <= 57 then i = i + 1 else break end
      end
    end
  end
  local num = tonumber(s:sub(start, i - 1))
  if not isFiniteNumber(num) then return nil, pos, "BAD_JSON" end
  return num, i
end

local jsonParseValue

jsonParseValue = function(s, pos, depth, nodes)
  if depth > MAX_DEPTH + 1 then return nil, pos, "TOO_DEEP" end
  nodes.n = nodes.n + 1
  if nodes.n > MAX_TOTAL_NODES * 2 then return nil, pos, "TOO_COMPLEX" end
  pos = jsonSkipWs(s, pos)
  if pos > #s then return nil, pos, "BAD_JSON" end
  local b = string.byte(s, pos)
  if b == 34 then
    local str, npos, err = jsonParseString(s, pos)
    if err then return nil, pos, err end
    if #str > MAX_STRING then return nil, pos, "STRING_TOO_LONG" end
    return str, npos
  elseif b == 123 then
    local obj = {}
    pos = jsonSkipWs(s, pos + 1)
    if string.byte(s, pos) == 125 then return obj, pos + 1 end
    while true do
      pos = jsonSkipWs(s, pos)
      if string.byte(s, pos) ~= 34 then return nil, pos, "BAD_JSON" end
      local key, npos, err = jsonParseString(s, pos)
      if err then return nil, pos, err end
      if #key == 0 or #key > MAX_OBJECT_KEY_LEN then return nil, pos, "BAD_OBJECT_KEY" end
      pos = jsonSkipWs(s, npos)
      if string.byte(s, pos) ~= 58 then return nil, pos, "BAD_JSON" end
      local val, npos2, verr = jsonParseValue(s, pos + 1, depth + 1, nodes)
      if verr then return nil, npos2, verr end
      obj[key] = val
      pos = jsonSkipWs(s, npos2)
      local sep = string.byte(s, pos)
      if sep == 44 then pos = pos + 1
      elseif sep == 125 then return obj, pos + 1
      else return nil, pos, "BAD_JSON" end
    end
  elseif b == 91 then
    local arr = {}
    pos = jsonSkipWs(s, pos + 1)
    if string.byte(s, pos) == 93 then return arr, pos + 1 end
    local idx = 0
    while true do
      idx = idx + 1
      if idx > MAX_ARRAY_LEN then return nil, pos, "ARRAY_TOO_LONG" end
      local val, npos, err = jsonParseValue(s, pos, depth + 1, nodes)
      if err then return nil, npos, err end
      arr[idx] = val
      pos = jsonSkipWs(s, npos)
      local sep = string.byte(s, pos)
      if sep == 44 then pos = pos + 1
      elseif sep == 93 then return arr, pos + 1
      else return nil, pos, "BAD_JSON" end
    end
  elseif b == 116 and s:sub(pos, pos + 3) == "true" then
    return true, pos + 4
  elseif b == 102 and s:sub(pos, pos + 4) == "false" then
    return false, pos + 5
  elseif b == 45 or (b and b >= 48 and b <= 57) then
    local num, npos, err = jsonParseNumber(s, pos)
    if err then return nil, pos, err end
    return num, npos
  end
  return nil, pos, "BAD_JSON"
end

local function jsonDecode(text)
  if type(text) ~= "string" or #text > MAX_VALUE_JSON then return nil, "BAD_JSON" end
  local nodes = { n = 0 }
  local value, pos, err = jsonParseValue(text, 1, 0, nodes)
  if err then return nil, err end
  pos = jsonSkipWs(text, pos)
  if pos <= #text then return nil, "BAD_JSON" end
  if type(value) ~= "table" then return nil, "BAD_VALUE" end
  return value
end

local function sanitizeValue(v)
  if type(v) ~= "table" or v == Codec.null then return nil, "BAD_VALUE" end
  local copy, err = sanitize(v, 0, {}, { nodes = 0 })
  if copy == nil then return nil, err end
  local json, jerr = jsonEncode(copy)
  if json == nil then return nil, jerr or "BAD_VALUE" end
  return copy, json
end

local WorldBus = {}
WorldBus.__index = WorldBus

local function clearStore(self)
  self.store = {}
  self.entryCount = 0
  self.storeBytes = 0
end

local function computeOldest(self, skipTopic, skipKey)
  local bestT, bestK, bestOrder = nil, nil, nil
  for t, bucket in pairs(self.store) do
    for k, e in pairs(bucket) do
      if not (t == skipTopic and k == skipKey) then
        if bestOrder == nil or e.order < bestOrder then
          bestOrder = e.order; bestT = t; bestK = k
        end
      end
    end
  end
  return bestT, bestK, bestOrder
end

local function storeRemove(self, t, k)
  local bucket = self.store[t]
  if not bucket then return false end
  local e = bucket[k]
  if not e then return false end
  bucket[k] = nil
  if next(bucket) == nil then self.store[t] = nil end
  self.entryCount = self.entryCount - 1
  self.storeBytes = self.storeBytes - (#(e.json or ""))
  if self.storeBytes < 0 then self.storeBytes = 0 end
  return true
end

local function storePut(self, t, k, v, json)
  local bucket = self.store[t]
  if not bucket then bucket = {}; self.store[t] = bucket end
  local ex = bucket[k]
  if ex then
    self.storeBytes = self.storeBytes - #(ex.json or "")
    self.entryCount = self.entryCount - 1
  end
  self.orderSeq = self.orderSeq + 1
  bucket[k] = { v = v, json = json, order = self.orderSeq }
  self.entryCount = self.entryCount + 1
  self.storeBytes = self.storeBytes + #json
end

local function addRetired(self, sid, gen)
  if not sid or sid == 0 then return end
  local key = tostring(sid) .. ":" .. tostring(gen)
  if self.retired[key] then return end
  self.retired[key] = true
  self.retiredOrder[#self.retiredOrder + 1] = key
  while #self.retiredOrder > MAX_RETIRED do
    local old = table.remove(self.retiredOrder, 1)
    self.retired[old] = nil
  end
end

function WorldBus:_initState()
  self.closed = false
  self.wasHost = false
  self.sid = 0
  self.gen = 0
  self.rev = 0
  self.orderSeq = 0
  self.retired = {}
  self.retiredOrder = {}
  clearStore(self)
  -- host
  self.pending = {}
  self.reqAt = {}
  -- client
  self.syncing = true
  self.collect = nil
  self.pendingMsgs = {}
  self.pendingCount = 0
  self.lastReqAt = nil
  self.needReq = false
  self.enemyHost = nil
  self.enemyView = nil
  self.enemyLogAt = {}
  self.enemyDiag = {
    hostPublish = 0, hostFail = 0, clientFrames = 0, teleports = 0,
    angles = 0, hpDown = 0, hpUp = 0, bars = 0, logs = 0,
  }
end

function WorldBus:_ensureHostSession()
  local sid = self.net:sessionId()
  if type(sid) ~= "number" or sid == 0 then return end
  if sid == self.sid then return end
  local prevSid, prevGen = self.sid, self.gen
  -- retiring previous session is only used by client; harmless here
  if prevSid ~= 0 then addRetired(self, prevSid, prevGen) end
  self.sid = sid
  self.gen = (prevSid ~= 0 and self.gen or 0) + 1
  self.rev = 0
  self.pending = {}
  self.reqAt = {}
  self.orderSeq = 0
  clearStore(self)
  self.syncing = false
  self.collect = nil
  self.pendingMsgs = {}
  self.pendingCount = 0
end

function WorldBus:_syncRole()
  if self.closed then return end
  if self.net:isHost() then
    self:_ensureHostSession()
    if self.sid ~= 0 then
      if not self.wasHost then
        self.enemyHost = nil
        self.enemyView = nil
      end
      self.wasHost = true
      self.syncing = false
      self.collect = nil
      self.pendingMsgs = {}
      self.pendingCount = 0
      self.needReq = false
    end
  elseif self.wasHost then
    -- host role ended (close/replaced): drop authority state and resync as client
    self.wasHost = false
    self.enemyHost = nil
    self.enemyView = nil
    clearStore(self)
    self.sid = 0
    self.gen = 0
    self.rev = 0
    self.orderSeq = 0
    self.pending = {}
    self.reqAt = {}
    self.syncing = true
    self.collect = nil
    self.pendingMsgs = {}
    self.pendingCount = 0
    self.lastReqAt = nil
    self.needReq = true
  end
end

-- ---------------------------------------------------------------------------
-- host: publish / get / invalidate
-- ---------------------------------------------------------------------------

function WorldBus:_broadcast(msg)
  local id, err = self.net:sendEvent("wb", msg)
  if not id then return nil, err end
  return id
end

function WorldBus:_hostDel(t, k)
  self.rev = self.rev + 1
  local msg = { op = "del", sid = self.sid, gen = self.gen, rev = self.rev, t = t, k = k }
  self:_broadcast(msg)
end

function WorldBus:_hostSet(t, k, json)
  self.rev = self.rev + 1
  -- Carry the canonical JSON text, never the raw nested table: the outer
  -- Codec limit is 8 table levels and the protocol envelope already uses some.
  local msg = { op = "set", sid = self.sid, gen = self.gen, rev = self.rev, t = t, k = k, j = json }
  self:_broadcast(msg)
end

function WorldBus:publish(topic, key, value)
  if self.closed then return false, "CLOSED" end
  if not self.net:isHost() then return false, "NOT_HOST" end
  self:_syncRole()
  if not self.net:isHost() or not self.net:isConnected() or not self:_runAllowed() then return false, "INACTIVE" end
  if not validTopic(topic) then return false, "BAD_TOPIC" end
  if not validKey(key) then return false, "BAD_KEY" end
  local copy, json = sanitizeValue(value)
  if copy == nil then return false, json end
  local bucket = self.store[topic]
  local existing = bucket and bucket[key]
  if existing and existing.json == json then return true end
  -- Preflight the actual reliable-event envelope (JSON text is escaped once,
  -- so quote-heavy payloads can grow). Keep room for Net's small envelope.
  local preMsg = { op = "set", sid = self.sid, gen = self.gen, rev = self.rev + 1,
    t = topic, k = key, j = json }
  local okPre, preJson = pcall(Codec.encode, preMsg)
  if not okPre or type(preJson) ~= "string" or #preJson > 15800 then
    return false, "VALUE_TOO_LARGE"
  end

  storePut(self, topic, key, copy, json)

  local evicted = {}
  while self.entryCount > MAX_ENTRIES or self.storeBytes > MAX_STORE_BYTES do
    local et, ek = computeOldest(self, topic, key)
    if not et then break end
    storeRemove(self, et, ek)
    evicted[#evicted + 1] = { t = et, k = ek }
  end
  for i = 1, #evicted do
    self:_hostDel(evicted[i].t, evicted[i].k)
  end
  self:_hostSet(topic, key, json)
  return true
end

function WorldBus:invalidate(topic, key)
  if self.closed then return false, "CLOSED" end
  if not self.net:isHost() then return false, "NOT_HOST" end
  self:_syncRole()
  if not self.net:isHost() or not self.net:isConnected() or not self:_runAllowed() then return false, "INACTIVE" end
  if not validTopic(topic) then return false, "BAD_TOPIC" end
  if not validKey(key) then return false, "BAD_KEY" end
  if storeRemove(self, topic, key) then
    self:_hostDel(topic, key)
  end
  return true
end

function WorldBus:get(topic, key)
  if not validTopic(topic) or not validKey(key) then return nil end
  local bucket = self.store[topic]
  local e = bucket and bucket[key]
  if not e then return nil end
  local copy = jsonDecode(e.json)
  if type(copy) ~= "table" then return nil end
  return copy
end

-- ---------------------------------------------------------------------------
-- host: snapshot building and paced delivery
-- ---------------------------------------------------------------------------

function WorldBus:_buildSnapshot(pid)
  local entries = {}
  for t, bucket in pairs(self.store) do
    for k, e in pairs(bucket) do
      entries[#entries + 1] = { t = t, k = k, v = e.v, json = e.json }
    end
  end
  table.sort(entries, function(a, b)
    if a.t ~= b.t then return a.t < b.t end
    return a.k < b.k
  end)
  -- One stored entry per snapshot part, fields t/k/j at the message top level.
  -- This avoids adding an extra entries-array/entry wrapper to Codec's depth
  -- budget while keeping each part well under MAX_EVENT_JSON.
  if #entries > MAX_SNAPSHOT_PARTS then return nil, "SNAPSHOT_TOO_LARGE" end
  local msgs = {}
  local parts = #entries
  if parts == 0 then
    msgs[1] = {
      op = "snap", sid = self.sid, gen = self.gen, rev = self.rev,
      part = 1, parts = 1, to = pid,
    }
    return msgs
  end
  for i = 1, parts do
    local e = entries[i]
    msgs[i] = {
      op = "snap", sid = self.sid, gen = self.gen, rev = self.rev,
      part = i, parts = parts, to = pid, t = e.t, k = e.k, j = e.json,
    }
  end
  return msgs
end

function WorldBus:_onHostRequest(from, msg)
  if self.closed then return end
  if type(from) ~= "number" then return end
  if type(msg) ~= "table" or msg.op ~= "req" then return end
  self:_syncRole()
  if not self.net:isHost() then return end
  local now = self.now or 0
  local last = self.reqAt[from]
  if last and (now - last) < REQ_THROTTLE_MS then return end
  self.reqAt[from] = now
  -- A paced snapshot already in flight is authoritative and must not be
  -- discarded by the client's periodic resync requests; otherwise a 64-part
  -- snapshot at low update rates restarts forever. A request arriving after
  -- completion (or after peer_left clears pending) starts a fresh snapshot.
  if self.pending[from] ~= nil then return end
  local msgs, err = self:_buildSnapshot(from)
  if not msgs then
    -- cannot be produced within protocol bounds: keep old snapshot absent
    return
  end
  self.pending[from] = { msgs = msgs, next = 1, builtAt = now }
end

function WorldBus:_pumpSnapshots()
  for pid, p in pairs(self.pending) do
    local sent = 0
    local drop = false
    while p.next <= #p.msgs and sent < BURST_PER_UPDATE do
      local id, err = self.net:sendEventTo(pid, "wb", p.msgs[p.next])
      if id then
        p.next = p.next + 1
        sent = sent + 1
      elseif err == "QUEUE_FULL" then
        break
      else
        drop = true
        break
      end
    end
    if drop then
      self.pending[pid] = nil
    elseif p.next > #p.msgs then
      self.pending[pid] = nil
    end
  end
end

-- ---------------------------------------------------------------------------
-- client: mutations, snapshots, resync requests
-- ---------------------------------------------------------------------------

function WorldBus:_requestSync(now, force)
  if self.closed then return end
  if self.net:isHost() then return end
  if not self.net:isConnected() then return end
  if now == nil then now = self.now or 0 end
  if not force and self.lastReqAt and (now - self.lastReqAt) < RETRY_MS then return end
  self.syncing = true
  self.lastReqAt = now
  local payload = { op = "req", sid = self.sid or 0, gen = self.gen or 0 }
  local cid, err = self.net:sendEvent("wb", payload)
  if not cid then
    if err == "QUEUE_FULL" then
      self.lastReqAt = now - RETRY_MS + 200
    else
      self.lastReqAt = nil
    end
  end
end

local function parseMutation(msg)
  local op = msg.op
  local rev = msg.rev
  if not isFiniteNumber(rev) or rev ~= math.floor(rev) or rev < 1 then return nil end
  if not validTopic(msg.t) or not validKey(msg.k) then return nil end
  if op == "del" then
    return { op = "del", rev = rev, t = msg.t, k = msg.k, sid = msg.sid, gen = msg.gen }
  elseif op == "set" then
    local copy, json = nil, nil
    if type(msg.j) == "string" then
      if #msg.j > MAX_VALUE_JSON then return nil end
      local decoded = jsonDecode(msg.j)
      if type(decoded) ~= "table" then return nil end
      local copyOrErr, canonical = sanitizeValue(decoded)
      if copyOrErr == nil then return nil end
      copy = copyOrErr
      json = canonical
    elseif msg.v ~= nil then
      -- compatibility with direct-table wire values
      local copyOrErr, canonical = sanitizeValue(msg.v)
      if copyOrErr == nil then return nil end
      copy = copyOrErr
      json = canonical
    else
      return nil
    end
    return { op = "set", rev = rev, t = msg.t, k = msg.k, v = copy, json = json, sid = msg.sid, gen = msg.gen }
  end
  return nil
end

function WorldBus:_applyNormalized(m)
  if m.op == "set" then
    storePut(self, m.t, m.k, m.v, m.json)
    -- local mirror stays bounded even if host violated limits
    while self.entryCount > MAX_ENTRIES or self.storeBytes > MAX_STORE_BYTES do
      local et, ek = computeOldest(self, m.t, m.k)
      if not et then break end
      storeRemove(self, et, ek)
    end
  elseif m.op == "del" then
    storeRemove(self, m.t, m.k)
  else
    return false
  end
  return true
end

function WorldBus:_onClientMutation(msg)
  if self.closed then return end
  local sid, gen = msg.sid, msg.gen
  if not isFiniteNumber(sid) or not isFiniteNumber(gen) then return end
  local key = tostring(sid) .. ":" .. tostring(gen)
  if self.retired[key] then return end

  if self.syncing then
    if self.collect and (sid ~= self.collect.sid or gen ~= self.collect.gen) then
      -- event from a different session while collecting: restart sync
      self.collect = nil
      self.pendingMsgs = {}
      self.pendingCount = 0
      self.lastReqAt = nil
      self:_requestSync(self.now, true)
      return
    end
    local m = parseMutation(msg)
    if not m then
      self.collect = nil
      self.pendingMsgs = {}
      self.pendingCount = 0
      self.lastReqAt = nil
      self:_requestSync(self.now, true)
      return
    end
    if self.pendingCount >= MAX_PENDING then
      self.pendingMsgs = {}
      self.pendingCount = 0
      self.collect = nil
      self.lastReqAt = nil
      self:_requestSync(self.now, true)
      return
    end
    self.pendingCount = self.pendingCount + 1
    self.pendingMsgs[self.pendingCount] = m
    return
  end

  if sid ~= self.sid or gen ~= self.gen then
    if sid == self.sid and gen < self.gen then return end
    self.syncing = true
    self.collect = nil
    self.pendingMsgs = {}
    self.pendingCount = 0
    self.lastReqAt = nil
    self:_requestSync(self.now, true)
    return
  end
  if not isFiniteNumber(msg.rev) or msg.rev ~= math.floor(msg.rev) then return end
  if msg.rev <= self.rev then return end
  if msg.rev ~= self.rev + 1 then
    self.syncing = true
    self.collect = nil
    self.pendingMsgs = {}
    self.pendingCount = 0
    self.lastReqAt = nil
    self:_requestSync(self.now, true)
    return
  end
  local m = parseMutation(msg)
  if not m then
    self.syncing = true
    self.collect = nil
    self.lastReqAt = nil
    self:_requestSync(self.now, true)
    return
  end
  if self:_applyNormalized(m) then
    self.rev = msg.rev
  end
end

function WorldBus:_restartSync()
  self.syncing = true
  self.collect = nil
  self.pendingMsgs = {}
  self.pendingCount = 0
  self.lastReqAt = nil
  self:_requestSync(self.now, true)
end

function WorldBus:_installSnapshot(col)
  local oldSid, oldGen = self.sid, self.gen
  local newStore = {}
  local count, bytes, orderSeq = 0, 0, 0
  for i = 1, col.parts do
    local entries = col.got[i]
    for j = 1, #entries do
      local e = entries[j]
      local bucket = newStore[e.t]
      if not bucket then bucket = {}; newStore[e.t] = bucket end
      orderSeq = orderSeq + 1
      bucket[e.k] = { v = e.v, json = e.json, order = orderSeq }
      count = count + 1
      bytes = bytes + #e.json
    end
  end
  if count > MAX_ENTRIES or bytes > MAX_STORE_BYTES then
    self:_restartSync()
    return
  end
  if oldSid ~= 0 and (oldSid ~= col.sid or oldGen ~= col.gen) then
    addRetired(self, oldSid, oldGen)
  end
  self.store = newStore
  self.entryCount = count
  self.storeBytes = bytes
  self.orderSeq = orderSeq
  self.sid = col.sid
  self.gen = col.gen
  self.rev = col.rev
  self.syncing = false
  self.collect = nil
  self.needReq = false

  -- apply mutations that arrived after the snapshot revision
  local pending = self.pendingMsgs
  self.pendingMsgs = {}
  self.pendingCount = 0
  table.sort(pending, function(a, b)
    if a.rev ~= b.rev then return a.rev < b.rev end
    return (a.seq or 0) < (b.seq or 0)
  end)
  local need = false
  for i = 1, #pending do
    local m = pending[i]
    local key = tostring(m.sid) .. ":" .. tostring(m.gen)
    if m.sid == self.sid and m.gen == self.gen then
      if m.rev > self.rev then
        if m.rev == self.rev + 1 and self:_applyNormalized(m) then
          self.rev = m.rev
        else
          need = true
          break
        end
      end
    elseif not self.retired[key] then
      need = true
      break
    end
  end
  if need then self:_restartSync() end
end

function WorldBus:_onSnapshot(msg)
  if self.closed then return end
  local sid, gen, rev = msg.sid, msg.gen, msg.rev
  local part, parts = msg.part, msg.parts
  if not isFiniteNumber(sid) or not isFiniteNumber(gen) then return end
  if not isFiniteNumber(rev) or rev ~= math.floor(rev) or rev < 0 then return end
  if not isFiniteNumber(part) or not isFiniteNumber(parts) then return end
  if part ~= math.floor(part) or parts ~= math.floor(parts) then return end
  if part < 1 or parts < 1 or parts > MAX_SNAPSHOT_PARTS or part > parts then return end
  local selfPid = self.net:peerId()
  if msg.to ~= nil and msg.to ~= selfPid then return end
  local key = tostring(sid) .. ":" .. tostring(gen)
  if self.retired[key] then return end
  if not self.syncing and sid == self.sid and gen == self.gen and rev <= self.rev and part == 1 then
    -- stale duplicate snapshot; ignore
    return
  end
  if self.syncing and sid == self.sid and gen == self.gen and rev < self.rev and part == 1 then
    -- only an older snapshot is stale; rev == self.rev must be accepted so a
    -- reconnect with no new host writes can replace the local view atomically
    return
  end
  if part == 1 then
    self.collect = {
      sid = sid, gen = gen, rev = rev, parts = parts,
      got = {}, gotCount = 0, entryCount = 0, bytes = 0,
      startedAt = self.now or 0, lastAt = self.now or 0,
    }
  end
  local col = self.collect
  if not col then
    -- missing part 1: ask again (throttled by _restartSync)
    if self.lastReqAt == nil then self:_requestSync(self.now, true) end
    return
  end
  if col.sid ~= sid or col.gen ~= gen or col.rev ~= rev or col.parts ~= parts then return end
  if col.got[part] then return end

  local entries = {}
  if msg.t ~= nil or msg.k ~= nil or msg.j ~= nil then
    if not validTopic(msg.t) or not validKey(msg.k) or type(msg.j) ~= "string"
      or #msg.j > MAX_VALUE_JSON then
      self:_restartSync(); return
    end
    local decoded = jsonDecode(msg.j)
    if type(decoded) ~= "table" then self:_restartSync(); return end
    local copy, json = sanitizeValue(decoded)
    if copy == nil then self:_restartSync(); return end
    entries[1] = { t = msg.t, k = msg.k, v = copy, json = json }
  elseif msg.e ~= nil then
    self:_restartSync(); return
  end
  if col.entryCount + #entries > MAX_ENTRIES then self:_restartSync(); return end
  local addBytes = 0
  for i = 1, #entries do addBytes = addBytes + #entries[i].json end
  if col.bytes + addBytes > MAX_STORE_BYTES then self:_restartSync(); return end
  col.bytes = col.bytes + addBytes
  col.entryCount = col.entryCount + #entries
  col.got[part] = entries
  col.gotCount = col.gotCount + 1
  -- Progress-aware collection deadline: slow but healthy paced delivery must
  -- not be thrown away; only a stalled collector is abandoned.
  col.lastAt = self.now or 0
  if col.gotCount == col.parts then
    self:_installSnapshot(col)
  end
end

-- ---------------------------------------------------------------------------
-- net event hooks
-- ---------------------------------------------------------------------------

function WorldBus:_onEvent(id, kind, payload, from, cid)
  if self.closed then return end
  if kind ~= "wb" then return end
  if self.net:isHost() then
    if id == 0 and type(payload) == "table" and payload.op == "req" then
      self:_onHostRequest(from, payload)
    end
    return
  end
  if type(id) ~= "number" or id <= 0 then return end
  if from ~= 1 then return end
  if type(payload) ~= "table" then return end
  if payload.op == "snap" then
    self:_onSnapshot(payload)
  elseif payload.op == "set" or payload.op == "del" then
    self:_onClientMutation(payload)
  end
end

function WorldBus:_onConnected(pid, roster, hostConfig, rejoin)
  if self.closed then return end
  if self.net:isHost() then return end
  -- new authoritative client stream: drop the stale mirror so consumers such
  -- as WorldRooms cannot confirm an old session/instance before the fresh
  -- snapshot arrives, then force a full snapshot handshake.
  self.sid = 0
  self.gen = 0
  self.rev = 0
  self.orderSeq = 0
  clearStore(self)
  self.syncing = true
  self.collect = nil
  self.pendingMsgs = {}
  self.pendingCount = 0
  self.lastReqAt = nil
  self.needReq = true
end

function WorldBus:_onPeerLeft(pid)
  if self.closed then return end
  if pid ~= nil then
    self.pending[pid] = nil
    self.reqAt[pid] = nil
  end
end


-- ---------------------------------------------------------------------------
-- O92: ordinary-enemy host snapshot on "world"/"enemyFrame"
-- Host is authoritative for netId (assigned by Sync spawn mapping), x/y, facing
-- and hp of ordinary combat mobs only. Clients map netId -> existing
-- ActiveEnemies via Sync's mapping, correct position/facing with vanilla
-- Teleport/SetAngle, calibrate Health without Damage/hit echoes, and let Sync's
-- authoritative damage/kill events own death. No entity is created/deleted.
-- ---------------------------------------------------------------------------

local function roundEnemy(v, mul)
  if v >= 0 then return math.floor(v * mul + 0.5) / mul end
  return -math.floor(-v * mul + 0.5) / mul
end

local function enemyAngleDelta(a, b)
  local d = math.abs(a - b) % 360
  if d > 180 then d = 360 - d end
  return d
end

function WorldBus:_enemySync()
  local rt = self.rt
  if type(rt) == "table" and type(rt.sync) == "table" then return rt.sync end
  return nil
end

function WorldBus:_enemySources(sync)
  local out = {}
  local rt = self.rt
  if type(rt) == "table" then
    if type(rt.game) == "table" then out[#out + 1] = rt.game end
    if type(rt.opts) == "table" and type(rt.opts.hades) == "table" then
      out[#out + 1] = rt.opts.hades
    end
  end
  if type(sync) == "table" and type(sync.opts) == "table"
      and type(sync.opts.hades) == "table" then
    out[#out + 1] = sync.opts.hades
  end
  if type(_G) == "table" then out[#out + 1] = _G end
  return out
end

function WorldBus:_enemyGameValue(name, sync)
  local lower = name:sub(1, 1):lower() .. name:sub(2)
  for _, src in ipairs(self:_enemySources(sync)) do
    local ok, v = pcall(function() return src[name] end)
    if ok and v ~= nil then return v end
    ok, v = pcall(function() return src[lower] end)
    if ok and v ~= nil then return v end
  end
  return nil
end

function WorldBus:_enemyGameFn(name, sync)
  for _, src in ipairs(self:_enemySources(sync)) do
    local ok, v = pcall(function() return src[name] end)
    if ok and type(v) == "function" then return v end
  end
  return nil
end

function WorldBus:_enemyCall(name, sync, arg)
  for _, src in ipairs(self:_enemySources(sync)) do
    local ok, fn = pcall(function() return src[name] end)
    if ok and type(fn) == "function" then
      local okCall, res = pcall(fn, arg)
      if okCall then return true, res end
    end
  end
  return false
end

function WorldBus:_enemyEnemies(sync)
  if type(sync) == "table" and type(sync._getEnemies) == "function" then
    local ok, map = pcall(sync._getEnemies, sync)
    if ok and type(map) == "table" then return map end
  end
  local map = {}
  local ae = self:_enemyGameValue("ActiveEnemies", sync)
  if type(ae) == "function" then
    local ok, res = pcall(ae)
    if (not ok or type(res) ~= "table") and type(sync) == "table"
        and type(sync.opts) == "table" and sync.opts.hades ~= nil then
      ok, res = pcall(ae, sync.opts.hades)
    end
    if ok and type(res) == "table" then ae = res else return map end
  end
  if type(ae) == "table" then
    for k, e in pairs(ae) do
      if type(e) == "table" then
        local id = e.ObjectId
        if id == nil then id = e.Id end
        if id == nil then id = k end
        map[id] = e
      end
    end
  end
  return map
end

function WorldBus:_enemyRun(sync)
  if type(sync) == "table" and type(sync._getRun) == "function" then
    local ok, run = pcall(sync._getRun, sync)
    if ok and type(run) == "table" then return run end
  end
  local run = self:_enemyGameValue("CurrentRun", sync)
  if type(run) == "table" then return run end
  return nil
end

function WorldBus:_enemyRoom(sync, run)
  if type(sync) == "table" and type(sync._roomName) == "function" then
    local ok, name = pcall(sync._roomName, sync, run)
    if ok and type(name) == "string" and name ~= "" then return name end
  end
  local ok, name = self:_enemyCall("GetMapName", sync, {})
  if ok and type(name) == "string" and name ~= "" then return name end
  if type(run) == "table" and type(run.CurrentRoom) == "table" then
    local n = run.CurrentRoom.Name
    if n ~= nil then return tostring(n) end
  end
  return ""
end

function WorldBus:_enemyLocation(sync, objId)
  if type(sync) == "table" and type(sync._getLocation) == "function" then
    local ok, x, y = pcall(sync._getLocation, sync, objId)
    if ok and isFiniteNumber(tonumber(x)) and isFiniteNumber(tonumber(y)) then
      return tonumber(x), tonumber(y)
    end
  end
  local ok, loc = self:_enemyCall("GetLocation", sync, { Id = objId, ObjectId = objId })
  if ok and type(loc) == "table" then
    local x = tonumber(loc.X or loc.x)
    local y = tonumber(loc.Y or loc.y)
    if isFiniteNumber(x) and isFiniteNumber(y) then return x, y end
  end
  return nil, nil
end

function WorldBus:_enemyAngle(sync, objId)
  if type(sync) == "table" and type(sync._getAngle) == "function" then
    local ok, a = pcall(sync._getAngle, sync, objId)
    if ok and isFiniteNumber(tonumber(a)) then return tonumber(a) end
  end
  local ok, a = pcall(self._enemyCall, self, "GetAngle", sync, { Id = objId, ObjectId = objId })
  if ok and isFiniteNumber(tonumber(a)) then return tonumber(a) end
  return nil
end

function WorldBus:_enemyPaused(sync)
  local opts = type(sync) == "table" and sync.opts or nil
  if type(opts) == "table" then
    if opts.paused == true then return true end
    if type(opts.paused) == "function" then
      local ok, p = pcall(opts.paused)
      return ok and p == true
    end
  end
  return false
end

function WorldBus:_enemyDeathAreaRoom(room, sync)
  if type(room) ~= "string" or room == "" then return false end
  local area = self:_enemyGameValue("CurrentDeathAreaRoom", sync)
  if type(area) ~= "table" then return false end
  local loop = self:_enemyGameValue("DeathLoopData", sync)
  if type(loop) == "table" then
    local ok, entry = pcall(function() return loop[room] end)
    if ok and type(entry) == "table" then return area == entry end
  end
  local ok, name = pcall(function() return area.Name end)
  if ok and type(name) == "string" then return name == room end
  local okr, rname = pcall(function() return area.RoomName end)
  return okr and type(rname) == "string" and rname == room
end

function WorldBus:_enemyRoomAllowed(room, sync)
  if type(room) ~= "string" or room == "" then return false end
  if room == "RoomPreRun" then return false end
  if self:_enemyDeathAreaRoom(room, sync) then return false end
  return true
end

function WorldBus:_enemyIsBoss(sync, e)
  if e.IsBoss == true or e.IsBoss == 1 or e.UseBossHealthBar == true
      or e.Kind == "boss" or e.Kind == "Boss" then
    return true
  end
  if type(sync) == "table" and type(sync._isBossEnemy) == "function" then
    local ok, b = pcall(sync._isBossEnemy, sync, e)
    if ok and b then return true end
  end
  return false
end

function WorldBus:_enemyIsTraining(sync, objId, e)
  if e.HCTrainingProxy == true then return true end
  if type(sync) == "table" and type(sync.trainingBindings) == "table"
      and sync.trainingBindings[objId] ~= nil then
    return true
  end
  if type(sync) == "table" and type(sync._isTrainingProxy) == "function" then
    local ok, b = pcall(sync._isTrainingProxy, sync, objId, e)
    if ok and b then return true end
  end
  return false
end

function WorldBus:_enemyName(e)
  local name = e.Name
  if type(name) ~= "string" or name == "" then name = e.GenusName end
  if type(name) ~= "string" or name == "" then name = e.Kind end
  if type(name) ~= "string" then name = "" end
  return name
end

function WorldBus:_enemyOrdinary(sync, run, objId, e)
  if type(e) ~= "table" then return false end
  if e.IsDead == true then return false end
  local hp = tonumber(e.Health)
  if not isFiniteNumber(hp) or hp <= 0 then return false end
  if self:_enemyIsBoss(sync, e) then return false end
  if self:_enemyIsTraining(sync, objId, e) then return false end
  if e.IsNeutral == true or e.DamageType == "Neutral" then return false end
  if e.IsBossDamage == true then return false end
  if e.IsHero == true or e.IsPlayer == true then return false end
  local name = self:_enemyName(e)
  if name == "" then return false end
  if name:match("^Hero") or name:match("^Player") then return false end
  if name:match("^NPC_") or name == "NPCs" then return false end
  if name:match("^Training") then return false end
  if name:match("^Hades") then return false end
  if e.RequiredKill == false then return false end
  local groups = e.Groups
  if type(groups) == "table" then
    for _, g in pairs(groups) do
      if g == "NPCs" or g == "Neutral" or g == "Hades" then return false end
    end
  end
  if type(run) == "table" and type(run.Hero) == "table" and run.Hero.ObjectId == objId then
    return false
  end
  return true
end

function WorldBus:_enemyNetId(sync, objId)
  if type(sync) ~= "table" or type(sync.netByObj) ~= "table"
      or type(sync.objByNet) ~= "table" then
    return nil
  end
  local n = sync.netByObj[objId]
  if not isFiniteNumber(n) or n ~= math.floor(n) or n <= 0 then return nil end
  if sync.objByNet[n] ~= objId then return nil end
  return n
end

function WorldBus:_enemyRefreshPrev(sync, objId, e)
  if type(sync) ~= "table" or type(e) ~= "table" then return end
  if type(sync._refreshPrevEnemy) == "function" then
    pcall(sync._refreshPrevEnemy, sync, objId, e)
    return
  end
  if type(sync.prevEnemies) ~= "table" then sync.prevEnemies = {} end
  local hp = tonumber(e.Health) or 0
  local dead = e.IsDead == true or hp <= 0
  sync.prevEnemies[objId] = {
    hp = hp,
    maxHp = tonumber(e.MaxHealth) or hp,
    isBoss = self:_enemyIsBoss(sync, e),
    phase = tonumber(e.Phase),
    dead = dead,
    hctProxy = e.HCTrainingProxy == true,
    x = tonumber(e.X) or tonumber(e.x),
    y = tonumber(e.Y) or tonumber(e.y),
  }
end

function WorldBus:_enemyLog(msg)
  local rt = self.rt
  if type(rt) ~= "table" or type(rt.log) ~= "function" then return end
  local d = self.enemyDiag
  if type(d) ~= "table" then return end
  d.logs = (d.logs or 0) + 1
  if d.logs > 24 then return end
  local now = self.now or 0
  if type(self.enemyLogAt) ~= "table" then self.enemyLogAt = {} end
  local key = tostring(msg):sub(1, 48)
  local last = self.enemyLogAt[key]
  if last ~= nil and (now - last) < 5000 then return end
  self.enemyLogAt[key] = now
  pcall(rt.log, "[WorldBus] " .. tostring(msg))
end

-- Publish target player IDs in the same sequenced frame as position and HP.
function WorldBus:_selectPlayer(sync, objId, n, x, y)
  local mine = self.net:peerId()
  local run = self:_enemyRun(sync)
  local hero = run and run.Hero
  local peer = sync:remoteState(nil, self.now)
  if not hero or not peer or peer.stale or peer.alive == false or (peer.hp or 0) <= 0
      or peer.room ~= sync.roomInstRoom or not isFiniteNumber(peer.x) or not isFiniteNumber(peer.y) then
    self.enemyHost.picks[n] = nil
    return mine
  end
  local hx, hy = sync:_getLocation(hero.ObjectId)
  if not hx or not hy then return mine end
  local prev = self.enemyHost.picks[n]
  local target = prev and prev.pid
  if hero.IsDead or hero.Invisible or (hero.Health or 0) <= 0 then
    target = peer.playerId
  elseif not prev or self.now - prev.at >= 1500 or (target ~= mine and target ~= peer.playerId) then
    local a = (hx-x)^2 + (hy-y)^2
    local b = (peer.x-x)^2 + (peer.y-y)^2
    if b < a * 0.85^2 then target = peer.playerId
    elseif a < b * 0.85^2 then target = mine
    elseif target ~= mine and target ~= peer.playerId then target = b < a and peer.playerId or mine end
  else
    return target
  end
  if not prev or prev.pid ~= target then self.enemyHost.picks[n] = {pid=target, at=self.now} end
  return target
end

function WorldBus:_installTargetHook()
  if self.targetHook then return end
  local sync = self:_enemySync()
  for _,G in ipairs(self:_enemySources(sync)) do
    local original = G.GetTargetId
    if type(original) == "function" then
      local function choose(e, data)
        local id = original(e, data)
        local s = self:_enemySync()
        local run = s and self:_enemyRun(s)
        local hero = run and run.Hero
        local d = data or e
        if self.closed or self.rt.combat or not hero or not e or not d or id ~= hero.ObjectId or not self:active()
            or d.TargetId or d.TargetSelf or d.TargetComboPartner or d.CreateOwnTarget or d.TargetFriends
            or d.TargetSpawnPoints or d.TargetName or d.AnchorTargetIdOnPlayer or d.CreateOwnTargetFromOriginalTarget
            or (run.CurrentRoom and run.CurrentRoom.TauntTargetId)
            or (G.IsCharmed and G.IsCharmed({Id=e.ObjectId})) then return id end
        local n = s.netByObj[e.ObjectId]
        if not n or s.objByNet[n] ~= e.ObjectId then return id end
        local state = self.net:isHost() and self.enemyHost or self.enemyView
        local pick = state and state.picks and state.picks[n]
        local inst = s:roomInstance()
        if not pick or not inst or state.inst ~= inst.token or inst.confirmed == false
            or pick.pid == self.net:peerId() then return id end
        local peer = s:remoteState(pick.pid, self.now)
        local gv = self.rt and self.rt.ghostView
        if not peer or peer.stale or peer.room ~= inst.room or peer.alive == false
            or (peer.hp or 0) <= 0 or not gv or not gv.modelId then return id end
        return gv:modelId(pick.pid) or id
      end
      self.targetHook = {G=G, original=rawget(G,"GetTargetId"), wrapper=choose}
      G.GetTargetId = choose
      return
    end
  end
end

function WorldBus:_enemyBuildEntry(sync, objId, e, netId)
  local x, y = self:_enemyLocation(sync, objId)
  if not isFiniteNumber(x) or not isFiniteNumber(y) then
    x = tonumber(e.X) or tonumber(e.x)
    y = tonumber(e.Y) or tonumber(e.y)
  end
  local hp = tonumber(e.Health)
  local maxHp = tonumber(e.MaxHealth)
  if not isFiniteNumber(x) or not isFiniteNumber(y) then return nil end
  if not isFiniteNumber(hp) or hp <= 0 then return nil end
  if math.abs(x) > ENEMY_COORD_MAX or math.abs(y) > ENEMY_COORD_MAX then return nil end
  if not isFiniteNumber(maxHp) or maxHp <= 0 then maxHp = hp end
  local a = self:_enemyAngle(sync, objId)
  if not isFiniteNumber(a) then a = tonumber(e.Angle) or tonumber(e.FacingAngle) or tonumber(e.Heading) end
  if not isFiniteNumber(a) then a = nil end
  hp = math.min(hp, ENEMY_STAT_MAX)
  maxHp = math.min(maxHp, ENEMY_STAT_MAX)
  local entry = {
    n = netId,
    x = roundEnemy(x, 100),
    y = roundEnemy(y, 100),
    h = roundEnemy(hp, 100),
    m = roundEnemy(maxHp, 100),
    t = self:_selectPlayer(sync, objId, netId, x, y),
  }
  if a ~= nil then
    a = ((a + 180) % 360) - 180
    entry.a = roundEnemy(a, 100)
  end
  return entry
end

local function enemyEntryChanged(prev, cur)
  if prev == nil then return true end
  if math.abs(cur.x - prev.x) > ENEMY_POS_EPS then return true end
  if math.abs(cur.y - prev.y) > ENEMY_POS_EPS then return true end
  if math.abs(cur.h - prev.h) > ENEMY_HP_EPS then return true end
  if cur.t ~= prev.t or math.abs(cur.m - prev.m) > ENEMY_HP_EPS then return true end
  if (cur.a == nil) ~= (prev.a == nil) then return true end
  if cur.a ~= nil and enemyAngleDelta(cur.a, prev.a) > ENEMY_ANGLE_EPS then return true end
  return false
end

function WorldBus:_enemyHostTick(now)
  local sync = self:_enemySync()
  if sync == nil then return end
  if not self.net:isHost() or not self.net:isConnected() then return end
  if not self:_runAllowed() or self:_enemyPaused(sync) then return end
  local run = self:_enemyRun(sync)
  local room = self:_enemyRoom(sync, run)
  local instRoom = sync.roomInstRoom or sync.hostRoom
  local token = sync.roomInstToken
  if type(token) ~= "string" or token == "" then return end
  if type(instRoom) ~= "string" or instRoom == "" then return end
  if room ~= "" and room ~= instRoom then return end
  room = instRoom
  local h = self.enemyHost
  if type(h) ~= "table" then
    h = { sent = {}, seq = 0, inst = nil, room = nil, sweepAt = 0, sweep = false }
    self.enemyHost = h
  end
  if not self:_enemyRoomAllowed(room, sync) then
    h.sent = {}
    h.inst = nil
    h.room = nil
    h.sweepAt = 0
    h.sweep = false
    h.lastPublishAt = nil
    return
  end
  if h.inst ~= token or h.room ~= room then
    h.inst = token
    h.picks = {}
    h.room = room
    h.sent = {}
    h.sweepAt = 0
    h.sweep = false
    h.lastPublishAt = nil
    self:_enemyLog("enemyFrame host stream inst=" .. token .. " room=" .. room)
  end
  local t = isFiniteNumber(now) and now or self.now or 0
  if h.lastPublishAt ~= nil and (t - h.lastPublishAt) < ENEMY_PUBLISH_MS then return end
  local enemies = self:_enemyEnemies(sync)
  local cur = {}
  local seen = {}
  for objId, e in pairs(enemies) do
    local netId = self:_enemyNetId(sync, objId)
    if netId ~= nil and self:_enemyOrdinary(sync, run, objId, e) then
      local entry = self:_enemyBuildEntry(sync, objId, e, netId)
      if entry ~= nil then
        cur[#cur + 1] = entry
        seen[netId] = true
      end
    end
  end
  for netId in pairs(h.sent) do
    if not seen[netId] then h.sent[netId] = nil end
  end
  if (t - (h.sweepAt or 0)) >= ENEMY_SWEEP_MS then
    h.sweep = true
    h.sweepAt = t
  end
  local candidates = {}
  for i = 1, #cur do
    local entry = cur[i]
    local prev = h.sent[entry.n]
    local changed = enemyEntryChanged(prev, entry)
    local sweepDue = h.sweep and (prev == nil or (prev.sentAt or 0) < (h.sweepAt or 0))
    if changed or sweepDue then
      candidates[#candidates + 1] = {
        entry = entry,
        prior = prev and prev.sentAt or -1,
        n = entry.n,
      }
    end
  end
  if #candidates == 0 then
    if h.sweep then
      local pending = false
      for i = 1, #cur do
        local prev = h.sent[cur[i].n]
        if prev == nil or (prev.sentAt or 0) < (h.sweepAt or 0) then pending = true break end
      end
      if not pending then h.sweep = false end
    end
    return
  end
  table.sort(candidates, function(a, b)
    if a.prior ~= b.prior then return a.prior < b.prior end
    return a.n < b.n
  end)
  local mobs = {}
  local limit = math.min(#candidates, ENEMY_MAX_PER_FRAME)
  for i = 1, limit do mobs[i] = candidates[i].entry end
  local payload = {
    v = ENEMY_FRAME_VERSION,
    seq = h.seq + 1,
    inst = token,
    room = room,
    sid = self.sid,
    gen = self.gen,
    mobs = mobs,
  }
  local ok, res, err = pcall(self.publish, self, "world", ENEMY_FRAME_KEY, payload)
  if not ok then
    self.enemyDiag.hostFail = (self.enemyDiag.hostFail or 0) + 1
    self:_enemyLog("enemyFrame publish error: " .. tostring(res))
    h.lastPublishAt = t
    return
  end
  if res ~= true then
    self.enemyDiag.hostFail = (self.enemyDiag.hostFail or 0) + 1
    self:_enemyLog("enemyFrame publish failed: " .. tostring(err or res))
    h.lastPublishAt = t
    return
  end
  h.seq = h.seq + 1
  h.lastPublishAt = t
  for i = 1, limit do
    local e = mobs[i]
    h.sent[e.n] = { x = e.x, y = e.y, a = e.a, h = e.h, m = e.m, t = e.t, sentAt = t }
  end
  self.enemyDiag.hostPublish = (self.enemyDiag.hostPublish or 0) + 1
  if h.sweep then
    local pending = false
    for i = 1, #cur do
      local prev = h.sent[cur[i].n]
      if prev == nil or (prev.sentAt or 0) < (h.sweepAt or 0) then pending = true break end
    end
    if not pending then h.sweep = false end
  end
end

function WorldBus:_enemyPendingCredit(sync, netId)
  local pending = type(sync) == "table" and sync.pending or nil
  if type(pending) ~= "table" then return 0 end
  local total = 0
  for i = 1, #pending do
    local it = pending[i]
    if type(it) == "table" then
      local p = it.payload
      local kind = it.kind or (type(p) == "table" and p.kind) or nil
      if type(p) == "table" and p.enemy == netId and kind == "hit" then
        local amt = tonumber(p.amount)
        if isFiniteNumber(amt) and amt > 0 then total = total + amt end
      end
    end
  end
  if total > ENEMY_STAT_MAX then total = ENEMY_STAT_MAX end
  return total
end

function WorldBus:_enemyClientApplyEntry(sync, v, enemies, ent, now)
  if type(ent) ~= "table" then return end
  local netId = tonumber(ent.n)
  if not isFiniteNumber(netId) or netId ~= math.floor(netId) or netId <= 0 then return end
  if type(sync.objByNet) ~= "table" or type(sync.netByObj) ~= "table" then return end
  if ent.t == 1 or ent.t == self.net:peerId() then v.picks[netId] = {pid=ent.t, at=now} end
  local objId = sync.objByNet[netId]
  if objId == nil or sync.netByObj[objId] ~= netId then return end
  local enemy = enemies[objId]
  if type(enemy) ~= "table" or enemy.IsDead == true then return end
  local localHp = tonumber(enemy.Health)
  if not isFiniteNumber(localHp) or localHp <= 0 then return end

  local x, y = tonumber(ent.x), tonumber(ent.y)
  if isFiniteNumber(x) and isFiniteNumber(y)
      and math.abs(x) <= ENEMY_COORD_MAX and math.abs(y) <= ENEMY_COORD_MAX then
    local lastFix = v.fixAt[objId]
    if lastFix == nil or (now - lastFix) >= ENEMY_POS_COOLDOWN_MS then
      local cx, cy = self:_enemyLocation(sync, objId)
      if not isFiniteNumber(cx) or not isFiniteNumber(cy) then
        cx = tonumber(enemy.X) or tonumber(enemy.x)
        cy = tonumber(enemy.Y) or tonumber(enemy.y)
      end
      local need = true
      if isFiniteNumber(cx) and isFiniteNumber(cy) then
        local dx, dy = x - cx, y - cy
        need = (dx * dx + dy * dy) > (ENEMY_POS_FIX * ENEMY_POS_FIX)
      end
      if need then
        local okCall, called = pcall(self._enemyCall, self, "Teleport", sync,
          { Id = objId, OffsetX = x, OffsetY = y })
        if okCall and called then
          v.fixAt[objId] = now
          self.enemyDiag.teleports = (self.enemyDiag.teleports or 0) + 1
        end
      end
    end
  end

  local a = tonumber(ent.a)
  if isFiniteNumber(a) then
    local ca = self:_enemyAngle(sync, objId)
    if not isFiniteNumber(ca) then
      ca = tonumber(enemy.Angle) or tonumber(enemy.FacingAngle) or tonumber(enemy.Heading)
    end
    local need = true
    if isFiniteNumber(ca) then need = enemyAngleDelta(ca, a) > ENEMY_ANGLE_FIX end
    if need then
      local okCall, called = pcall(self._enemyCall, self, "SetAngle", sync,
        { Id = objId, Angle = a, Duration = 0.0 })
      if okCall and called then
        self.enemyDiag.angles = (self.enemyDiag.angles or 0) + 1
      end
    end
  end

  local h = tonumber(ent.h)
  if isFiniteNumber(h) and h > 0 and h <= ENEMY_STAT_MAX then
    local maxHp = tonumber(ent.m)
    if isFiniteNumber(maxHp) and maxHp > 0 and maxHp <= ENEMY_STAT_MAX then
      h = math.min(h, maxHp)
      enemy.MaxHealth = maxHp
    end
    local credit = self:_enemyPendingCredit(sync, netId)
    if localHp > h + ENEMY_HP_EPS then
      -- Host is lower: calibrate without Damage (no hit echo, no death here).
      enemy.Health = h
      self:_enemyRefreshPrev(sync, objId, enemy)
      v.low[netId] = nil
      self.enemyDiag.hpDown = (self.enemyDiag.hpDown or 0) + 1
    elseif localHp < h - ENEMY_HP_EPS then
      if credit > 0 then
        -- Do not swallow a local hit still waiting for the host.
        v.low[netId] = nil
      else
        local w = v.low[netId]
        if type(w) ~= "table" or w.hp ~= h then
          v.low[netId] = { at = now, hp = h }
        elseif (now - w.at) >= ENEMY_HP_RAISE_GRACE_MS then
          enemy.Health = h
          self:_enemyRefreshPrev(sync, objId, enemy)
          v.low[netId] = nil
          self.enemyDiag.hpUp = (self.enemyDiag.hpUp or 0) + 1
        end
      end
    else
      v.low[netId] = nil
    end
  end
end

function WorldBus:_enemyClientCleanupBars(sync, enemies, v)
  local threadFn = self:_enemyGameFn("thread", sync)
  local removeFn = self:_enemyGameFn("RemoveEnemyHealthBar", sync)
  if threadFn ~= nil and removeFn ~= nil then
    for objId, e in pairs(enemies) do
      if type(e) == "table" then
        local empty = e.IsDead == true or (tonumber(e.Health) or 1) <= 0
        if empty and e.HasHealthBar == true and e.RemovingHealthBar ~= true
            and not v.bars[objId] and self:_enemyNetId(sync, objId) ~= nil then
          v.bars[objId] = true
          local ok, err = pcall(threadFn, removeFn, e)
          if ok then
            self.enemyDiag.bars = (self.enemyDiag.bars or 0) + 1
          else
            v.bars[objId] = nil
            self:_enemyLog("RemoveEnemyHealthBar thread error: " .. tostring(err))
          end
        end
      end
    end
  end
  for objId in pairs(v.bars) do
    local e = enemies[objId]
    if type(e) ~= "table" or e.HasHealthBar ~= true then v.bars[objId] = nil end
  end
  for netId in pairs(v.low) do
    local objId = type(sync.objByNet) == "table" and sync.objByNet[netId] or nil
    if objId == nil or enemies[objId] == nil then v.low[netId] = nil end
  end
  for objId in pairs(v.fixAt) do
    if enemies[objId] == nil then v.fixAt[objId] = nil end
  end
end

function WorldBus:_enemyClientTick(now)
  local sync = self:_enemySync()
  if sync == nil or type(sync.roomInstance) ~= "function" then return end
  if self:_enemyPaused(sync) then return end
  local okI, inst = pcall(sync.roomInstance, sync)
  if not okI or type(inst) ~= "table" or inst.role ~= "client" or inst.confirmed ~= true then
    return
  end
  local token, room = inst.token, inst.room
  if type(token) ~= "string" or token == "" or type(room) ~= "string" or room == "" then return end
  local frame = self:get("world", ENEMY_FRAME_KEY)
  if type(frame) ~= "table" or frame.v ~= ENEMY_FRAME_VERSION then return end
  if frame.inst ~= token or frame.room ~= room then return end
  if frame.sid ~= nil and self.sid ~= 0 and frame.sid ~= self.sid then return end
  if frame.gen ~= nil and self.gen ~= 0 and frame.gen ~= self.gen then return end
  local seq = tonumber(frame.seq)
  if not isFiniteNumber(seq) or seq <= 0 or seq ~= math.floor(seq) then return end
  local mobs = frame.mobs
  if type(mobs) ~= "table" or #mobs > ENEMY_MAX_ACCEPT then return end
  local v = self.enemyView
  if type(v) ~= "table" then
    v = { key = nil, lastSeq = 0, low = {}, fixAt = {}, bars = {} }
    self.enemyView = v
  end
  local key = token .. "|" .. room .. "|" .. tostring(frame.sid or self.sid or 0)
    .. "|" .. tostring(frame.gen or self.gen or 0)
  if v.key ~= key then
    v.key = key
    v.inst, v.picks = token, {}
    v.lastSeq = 0
    v.low = {}
    v.fixAt = {}
    v.bars = {}
  end
  if seq <= v.lastSeq then return end
  v.lastSeq = seq
  self.enemyDiag.clientFrames = (self.enemyDiag.clientFrames or 0) + 1
  local enemies = self:_enemyEnemies(sync)
  local t = isFiniteNumber(now) and now or self.now or 0
  for i = 1, #mobs do
    self:_enemyClientApplyEntry(sync, v, enemies, mobs[i], t)
  end
  self:_enemyClientCleanupBars(sync, enemies, v)
end

-- ---------------------------------------------------------------------------
-- public API
-- ---------------------------------------------------------------------------

function WorldBus:_runAllowed()
  local rt = self.rt
  if type(rt) ~= "table" then return true end
  if rt.phase ~= nil and rt.phase ~= "ready" then return false end
  if rt.inMap ~= nil and rt.inMap ~= true then return false end
  return true
end

function WorldBus:update(now)
  if self.closed then return end
  if isFiniteNumber(now) then self.now = now end
  self:_syncRole()
  if not self:_runAllowed() then return end
  local combat=self.rt and self.rt.combat
  if not combat then self:_installTargetHook() end
  if self.net:isHost() then
    if self.net:isConnected() then
      self:_pumpSnapshots()
      if not combat then self:_enemyHostTick(self.now) end
    end
    return
  end
  if not self.net:isConnected() then return end
  if not combat then self:_enemyClientTick(self.now) end
  if self.sid == 0 and not self.syncing then
    self.syncing = true
    self.needReq = true
  end
  if self.needReq then
    self.needReq = false
    self:_requestSync(self.now, true)
    return
  end
  if self.syncing or self.sid == 0 then
    if self.collect then
      local lastProgress = self.collect.lastAt or self.collect.startedAt or 0
      if (self.now - lastProgress) >= COLLECT_TIMEOUT_MS then
        self.collect = nil
        self.lastReqAt = nil
      end
    end
    if not self.lastReqAt or (self.now - self.lastReqAt) >= RETRY_MS then
      self:_requestSync(self.now, false)
    end
  end
end

function WorldBus:isHost()
  return (not self.closed) and self.net:isHost()
end

function WorldBus:active()
  return (not self.closed) and self:_runAllowed() and self.net:isConnected()
end

function WorldBus:close()
  if self.closed then return end
  local h = self.targetHook
  if h and h.G.GetTargetId == h.wrapper then h.G.GetTargetId = h.original end
  self.targetHook = nil
  self.closed = true
  clearStore(self)
  self.enemyHost = nil
  self.enemyView = nil
  self.pending = {}
  self.reqAt = {}
  self.collect = nil
  self.pendingMsgs = {}
  self.pendingCount = 0
  self.syncing = false
  self.sid = 0
  self.gen = 0
  self.rev = 0
end

function M.install(rt)
  if type(rt) ~= "table" then return nil, "BAD_RT" end
  local existing = INSTALLED[rt]
  if existing ~= nil and not existing.closed then return existing end
  local assigned = rt.worldBus
  if type(assigned) == "table" and getmetatable(assigned) == WorldBus and not assigned.closed then
    INSTALLED[rt] = assigned
    return assigned
  end
  local net = rt.net
  if type(net) ~= "table" or type(net.on) ~= "function"
    or type(net.isHost) ~= "function" or type(net.sendEvent) ~= "function" then
    return nil, "NO_NET"
  end
  local self = setmetatable({ rt = rt, net = net, now = 0 }, WorldBus)
  self:_initState()
  net:on("event", function(id, kind, payload, from, cid)
    self:_onEvent(id, kind, payload, from, cid)
  end)
  net:on("connected", function(pid, roster, hostConfig, rejoin)
    self:_onConnected(pid, roster, hostConfig, rejoin)
  end)
  net:on("peer_left", function(pid)
    self:_onPeerLeft(pid)
  end)
  INSTALLED[rt] = self
  return self
end

M._TOPICS = TOPICS
M._MAX_KEY = MAX_KEY
M._MAX_VALUE_JSON = MAX_VALUE_JSON
M._MAX_ENTRIES = MAX_ENTRIES
M._MAX_STORE_BYTES = MAX_STORE_BYTES
M._MAX_TOTAL_NODES = MAX_TOTAL_NODES
M._MAX_DEPTH = MAX_DEPTH
M._MAX_ARRAY_LEN = MAX_ARRAY_LEN
M._MAX_OBJECT_KEYS = MAX_OBJECT_KEYS
M._jsonEncode = jsonEncode
M._jsonDecode = jsonDecode

return M
