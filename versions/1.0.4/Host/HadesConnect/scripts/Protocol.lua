-- Protocol.lua - HadesConnect beta 1.0 wire protocol (pure Lua 5.2).
-- 24-byte little-endian binary header, typed bodies, EVENT fragmentation.
-- No string.pack, no bitwise operators, no '//'. Implementations loaded locally
-- (ModRequire when available, otherwise sibling loadfile) so offline tests work.

local function loadSibling(name)
  if type(ModRequire) == "function" then
    local ok, mod = pcall(function() return ModRequire(name) end)
    if ok and mod then return mod end
  end
  local src = debug.getinfo(1, "S").source or ""
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  local dir = src:gsub("\\", "/"):match("^(.*)/[^/]*$") or "."
  local chunk, err = loadfile(dir .. "/" .. name)
  if not chunk then error("Protocol: cannot load " .. name .. ": " .. tostring(err)) end
  return chunk()
end

local Codec = loadSibling("Codec.lua")

local P = {}
P.MAGIC = "HC"
P.PROTO_VERSION = 1
P.HEADER_BYTES = 24
P.MAX_PACKET_BYTES = 1200
P.MAX_BODY_BYTES = 1076
P.MAX_STATE_ROOM = 24
P.MAX_EVENT_CHUNK = 1024
P.MAX_FRAGMENTS = 16
P.MAX_EVENT_JSON = 16384
P.FLAG_ACK_REQ = 1

P.T = { HELLO = 1, WELCOME = 2, JOIN_REJECT = 3, PING = 4, PONG = 5, STATE = 6, EVENT = 7, EVENT_ACK = 8, BYE = 9 }
P.TYPE_NAME = {
  [1] = "HELLO", [2] = "WELCOME", [3] = "JOIN_REJECT", [4] = "PING", [5] = "PONG",
  [6] = "STATE", [7] = "EVENT", [8] = "EVENT_ACK", [9] = "BYE",
}
local TYPE_BY_NAME = {}
for num, name in pairs(P.TYPE_NAME) do TYPE_BY_NAME[name] = num end

-- JSON-like packet types
local JSON_TYPES = { [1] = true, [2] = true, [3] = true, [9] = true }

-- ---------------------------------------------------------------------------
-- scalar packing helpers (LE, no bitwise ops)
-- ---------------------------------------------------------------------------
local floor = math.floor
local function asU32(n)
  n = tonumber(n) or 0
  n = floor(n) % 4294967296
  if n < 0 then n = n + 4294967296 end
  return n
end

local function packU16(n)
  n = floor(tonumber(n) or 0) % 65536
  if n < 0 then n = n + 65536 end
  return string.char(n % 256, floor(n / 256) % 256)
end

local function packU32(n)
  n = asU32(n)
  local b1 = n % 256; n = floor(n / 256)
  local b2 = n % 256; n = floor(n / 256)
  local b3 = n % 256; n = floor(n / 256)
  local b4 = n % 256
  return string.char(b1, b2, b3, b4)
end

local function unpackU16(s, i)
  local a, b = s:byte(i, i + 1)
  if not a or not b then return nil end
  return a + b * 256
end

local function unpackU32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  if not a or not b or not c or not d then return nil end
  return a + b * 256 + c * 65536 + d * 16777216
end

-- IEEE-754 binary32 pack/unpack without string.pack or bitwise operators.
local function packF32(v)
  v = tonumber(v) or 0
  if v ~= v then return "\0\0\192\127" end -- quiet NaN (callers validate)
  local sign = 0
  if v < 0 then sign = 1; v = -v end
  if v == 0 then
    if sign == 1 then return string.char(0, 0, 0, 128) end
    return "\0\0\0\0"
  end
  if v == math.huge then
    return string.char(0, 0, 128, sign == 1 and 255 or 127)
  end
  local m, e = math.frexp(v) -- v = m * 2^e, 0.5 <= m < 1
  local exp = e + 126
  local mant
  if exp <= 0 then
    -- subnormal
    mant = floor(v * 2^149 + 0.5)
    exp = 0
    if mant >= 8388608 then mant = 0; exp = 1 end
  else
    mant = floor((m * 2 - 1) * 8388608 + 0.5)
    if mant >= 8388608 then
      mant = mant - 8388608
      exp = exp + 1
    end
    if exp >= 255 then
      mant = 0; exp = 255
    end
  end
  local bits = sign * 2147483648 + exp * 8388608 + mant
  local b4 = floor(bits / 16777216) % 256
  local b3 = floor(bits / 65536) % 256
  local b2 = floor(bits / 256) % 256
  local b1 = bits % 256
  return string.char(b1, b2, b3, b4)
end

local function unpackF32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  if not a or not b or not c or not d then return nil end
  local bits = a + b * 256 + c * 65536 + d * 16777216
  local sign = 1
  if bits >= 2147483648 then sign = -1; bits = bits - 2147483648 end
  local exp = floor(bits / 8388608)
  local mant = bits % 8388608
  if exp == 0 then
    if mant == 0 then
      if sign < 0 then return -0.0 end
      return 0
    end
    return sign * mant * 2^-149
  elseif exp == 255 then
    if mant == 0 then return sign * math.huge end
    return 0 / 0
  end
  return sign * (1 + mant / 8388608) * 2^(exp - 127)
end

local function isFinite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function clampNum(n)
  n = tonumber(n)
  if not n or n ~= n then return 0 end
  return n
end

P.packU16, P.packU32, P.packF32 = packU16, packU32, packF32
P.unpackU16, P.unpackU32, P.unpackF32 = unpackU16, unpackU32, unpackF32

-- ---------------------------------------------------------------------------
-- header
-- ---------------------------------------------------------------------------
local function buildPacket(typ, flags, version, session, seq, ack, ackBits, body)
  body = body or ""
  if #body > P.MAX_BODY_BYTES then return nil, "TOO_LARGE" end
  if P.HEADER_BYTES + #body > P.MAX_PACKET_BYTES then return nil, "TOO_LARGE" end
  return P.MAGIC
    .. string.char(version % 256, typ, flags, 0)
    .. packU32(session) .. packU32(seq) .. packU32(ack) .. packU32(ackBits)
    .. packU16(#body) .. body
end

function P.decodeHeader(data)
  if type(data) ~= "string" then return nil, "BAD_INPUT" end
  local len = #data
  if len < P.HEADER_BYTES then return nil, "SHORT" end
  if len > P.MAX_PACKET_BYTES then return nil, "TOO_LARGE" end
  if data:sub(1, 2) ~= P.MAGIC then return nil, "BAD_MAGIC" end
  local version, typ, flags, reserved = data:byte(3, 6)
  if version ~= P.PROTO_VERSION then return nil, "BAD_VERSION" end
  if typ < 1 or typ > 9 or not P.TYPE_NAME[typ] then return nil, "BAD_TYPE" end
  if flags ~= 0 and flags ~= 1 then return nil, "BAD_FLAGS" end
  if reserved ~= 0 then return nil, "BAD_RESERVED" end
  local session = unpackU32(data, 7)
  local seq = unpackU32(data, 11)
  local ack = unpackU32(data, 15)
  local ackBits = unpackU32(data, 19)
  local bodyLen = unpackU16(data, 23)
  if bodyLen > P.MAX_BODY_BYTES then return nil, "BAD_LEN" end
  if len ~= P.HEADER_BYTES + bodyLen then return nil, "BAD_LEN" end
  return {
    version = version, type = typ, name = P.TYPE_NAME[typ], flags = flags,
    session = session, seq = seq, ack = ack, ackBits = ackBits,
    bodyLen = bodyLen, size = len,
  }
end

-- ---------------------------------------------------------------------------
-- body decoding
-- ---------------------------------------------------------------------------
local function decodeJSONObject(raw)
  if #raw == 0 then return nil, "BAD_BODY" end
  local first = raw:match("^%s*(.)")
  if first ~= "{" then return nil, "BAD_BODY" end
  local ok, v = pcall(Codec.decode, raw)
  if not ok or type(v) ~= "table" or v == Codec.null then return nil, "BAD_BODY" end
  return v
end

local function decodeStateBody(body)
  local blen = #body
  if blen < 28 then return nil, "BAD_BODY" end
  local playerId, flags, animRaw, roomLen = body:byte(1, 4)
  if flags > 3 then return nil, "BAD_BODY" end
  if roomLen > P.MAX_STATE_ROOM then return nil, "BAD_BODY" end
  if blen ~= 28 + roomLen then return nil, "BAD_BODY" end
  local x = unpackF32(body, 5)
  local y = unpackF32(body, 9)
  local facing = unpackF32(body, 13)
  local hp = unpackF32(body, 17)
  local maxHp = unpackF32(body, 21)
  local t = unpackU32(body, 25)
  if not isFinite(x) or not isFinite(y) or math.abs(x) > 1e6 or math.abs(y) > 1e6 then return nil, "BAD_BODY" end
  if not isFinite(hp) or not isFinite(maxHp) or hp < -1e5 or hp > 1e6 or maxHp < -1e5 or maxHp > 1e6 then return nil, "BAD_BODY" end
  if not isFinite(facing) then return nil, "BAD_BODY" end
  local room = body:sub(29, 28 + roomLen)
  if room:find("\0", 1, true) then return nil, "BAD_BODY" end
  local animState = animRaw
  if animRaw >= 7 and animRaw <= 254 then animState = 255 end
  local alive = (flags % 2) == 1
  local inRun = (floor(flags / 2) % 2) == 1
  return {
    playerId = playerId, flags = flags, alive = alive, inRun = inRun,
    animState = animState, room = room, x = x, y = y, facing = facing,
    hp = hp, maxHp = maxHp, t = t,
  }
end

local function decodeEventBody(body)
  local blen = #body
  if blen < 6 then return nil, "BAD_BODY" end
  local fragId = unpackU32(body, 1)
  local idx, total = body:byte(5, 6)
  if total < 1 or total > P.MAX_FRAGMENTS then return nil, "BAD_BODY" end
  if idx >= total then return nil, "BAD_BODY" end
  local chunk = body:sub(7)
  if total == 1 then
    if fragId ~= 0 or idx ~= 0 then return nil, "BAD_BODY" end
    local env, err = decodeJSONObject(chunk)
    if not env then return nil, err or "BAD_BODY" end
    return "EVENT", env
  end
  if fragId == 0 then return nil, "BAD_BODY" end
  if #chunk == 0 or #chunk > P.MAX_EVENT_CHUNK then return nil, "BAD_BODY" end
  return "EVENT_FRAG", { fragId = fragId, idx = idx, total = total, chunk = chunk }
end

function P.decodePacket(data)
  if type(data) ~= "string" then return nil, "BAD_INPUT" end
  local h, herr = P.decodeHeader(data)
  if not h then return nil, herr end
  local bodyRaw = data:sub(P.HEADER_BYTES + 1, P.HEADER_BYTES + h.bodyLen)
  local body, name, berr
  local typ = h.type
  if JSON_TYPES[typ] then
    body, berr = decodeJSONObject(bodyRaw)
    name = P.TYPE_NAME[typ]
  elseif typ == P.T.PING or typ == P.T.PONG then
    if #bodyRaw ~= 8 then return nil, "BAD_BODY" end
    local t0 = unpackF32(bodyRaw, 1)
    local t1 = unpackF32(bodyRaw, 5)
    body = { t0 = t0, t1 = t1 }
    name = P.TYPE_NAME[typ]
  elseif typ == P.T.STATE then
    body, berr = decodeStateBody(bodyRaw)
    name = "STATE"
  elseif typ == P.T.EVENT then
    name, body = decodeEventBody(bodyRaw)
    if not name then berr = body; body = nil end
  elseif typ == P.T.EVENT_ACK then
    if h.bodyLen ~= 0 then return nil, "BAD_BODY" end
    body = {}
    name = "EVENT_ACK"
  else
    return nil, "BAD_TYPE"
  end
  if not body then return nil, berr or "BAD_BODY" end
  return {
    type = typ, name = name, flags = h.flags, session = h.session, seq = h.seq,
    ack = h.ack, ackBits = h.ackBits, size = #data, body = body,
  }
end

function P.decode(data)
  local ok, pkt, err = pcall(P.decodePacket, data)
  if not ok then return nil, "BAD_PACKET" end
  return pkt, err
end

-- ---------------------------------------------------------------------------
-- body encoding
-- ---------------------------------------------------------------------------
local function pick(msg, k)
  if msg[k] ~= nil then return msg[k] end
  local b = msg.body
  if type(b) == "table" then return b[k] end
  return nil
end

local function encodeJSONBody(body)
  if type(body) ~= "table" or body == Codec.null then return nil, "BAD_BODY" end
  local ok, wire, err = pcall(Codec.encode, body)
  if not ok or type(wire) ~= "string" then return nil, "BAD_BODY" end
  if #wire == 0 or wire:sub(1, 1) ~= "{" then return nil, "BAD_BODY" end
  if #wire > P.MAX_BODY_BYTES then return nil, "TOO_LARGE" end
  return wire
end

local function encodePingBody(msg)
  local t0 = pick(msg, "t0"); local t1 = pick(msg, "t1")
  t0 = tonumber(t0) or 0
  t1 = tonumber(t1) or 0
  return packF32(t0) .. packF32(t1)
end

local function encodeStateBody(msg)
  local playerId = tonumber(pick(msg, "playerId")) or 0
  local flagsVal = tonumber(pick(msg, "flags")) or 0
  local alive = pick(msg, "alive")
  local inRun = pick(msg, "inRun")
  if alive ~= nil or inRun ~= nil then
    flagsVal = 0
    if alive then flagsVal = flagsVal + 1 end
    if inRun then flagsVal = flagsVal + 2 end
  end
  if not isFinite(flagsVal) or flagsVal < 0 or flagsVal > 3 or flagsVal ~= floor(flagsVal) then return nil, "BAD_BODY" end
  if not isFinite(playerId) or playerId < 0 or playerId > 255 or playerId ~= floor(playerId) then return nil, "BAD_BODY" end
  local animState = tonumber(pick(msg, "animState")) or 0
  if not isFinite(animState) or animState < 0 or animState > 255 or animState ~= floor(animState) then return nil, "BAD_BODY" end
  local room = pick(msg, "room")
  if room == nil then room = "" end
  if type(room) ~= "string" then room = tostring(room) end
  if #room > P.MAX_STATE_ROOM then return nil, "BAD_BODY" end
  if room:find("\0", 1, true) then return nil, "BAD_BODY" end
  local x = tonumber(pick(msg, "x")) or 0
  local y = tonumber(pick(msg, "y")) or 0
  local facing = tonumber(pick(msg, "facing")) or 0
  local hp = tonumber(pick(msg, "hp")) or 0
  local maxHp = tonumber(pick(msg, "maxHp")) or 0
  local t = tonumber(pick(msg, "t")) or 0
  if not isFinite(x) or not isFinite(y) or math.abs(x) > 1e6 or math.abs(y) > 1e6 then return nil, "BAD_BODY" end
  if not isFinite(facing) then return nil, "BAD_BODY" end
  if not isFinite(hp) or not isFinite(maxHp) or hp < -1e5 or hp > 1e6 or maxHp < -1e5 or maxHp > 1e6 then return nil, "BAD_BODY" end
  return string.char(playerId, flagsVal, animState, #room)
    .. packF32(x) .. packF32(y) .. packF32(facing) .. packF32(hp) .. packF32(maxHp)
    .. packU32(t) .. room
end

local function encodeEventChunk(env)
  if type(env) ~= "table" or env == Codec.null then return nil, "BAD_BODY" end
  local ok, wire, err = pcall(Codec.encode, env)
  if not ok or type(wire) ~= "string" then return nil, "BAD_BODY" end
  if wire:sub(1, 1) ~= "{" then return nil, "BAD_BODY" end
  if #wire > P.MAX_EVENT_JSON then return nil, "EVENT_TOO_LARGE" end
  return wire
end

local function resolveType(t)
  if type(t) == "number" then
    if t ~= floor(t) or t < 1 or t > 9 or not P.TYPE_NAME[t] then return nil end
    return t
  elseif type(t) == "string" then
    return TYPE_BY_NAME[t]
  end
  return nil
end
P.resolveType = resolveType

local function headerVersion(msg)
  local v = msg.version
  if v == nil then v = msg.headerVersion end
  if v == nil then return P.PROTO_VERSION end
  v = tonumber(v)
  if not v or v ~= floor(v) or v < 0 or v > 255 then return nil end
  return v
end

-- internal encode that returns wire | nil, err
local function encodePacket(msg, typOverride)
  if type(msg) ~= "table" then return nil, "BAD_TYPE" end
  local typ
  if typOverride ~= nil then typ = typOverride else typ = resolveType(msg.type) end
  if not typ then return nil, "BAD_TYPE" end
  local ver = headerVersion(msg)
  if not ver then return nil, "BAD_VERSION" end
  local flags = msg.flags
  if flags == nil then
    if typ == P.T.EVENT then flags = P.FLAG_ACK_REQ else flags = 0 end
  end
  flags = tonumber(flags)
  if flags ~= 0 and flags ~= 1 then return nil, "BAD_FLAGS" end
  local session = asU32(msg.session)
  local seq = asU32(msg.seq)
  local ack = asU32(msg.ack)
  local ackBits = asU32(msg.ackBits)
  local body
  if JSON_TYPES[typ] then
    local wire, err = encodeJSONBody(msg.body)
    if not wire then return nil, err end
    body = wire
  elseif typ == P.T.PING or typ == P.T.PONG then
    body = encodePingBody(msg)
  elseif typ == P.T.STATE then
    local b, err = encodeStateBody(msg)
    if not b then return nil, err end
    body = b
  elseif typ == P.T.EVENT then
    local chunk, err = encodeEventChunk(msg.body)
    if not chunk then return nil, err end
    if #chunk > P.MAX_EVENT_CHUNK then return nil, "EVENT_TOO_LARGE" end
    body = packU32(0) .. string.char(0, 1) .. chunk
  elseif typ == P.T.EVENT_ACK then
    body = ""
  else
    return nil, "BAD_TYPE"
  end
  return buildPacket(typ, flags, ver, session, seq, ack, ackBits, body)
end

function P.encode(a, b)
  local msg, typOverride
  if type(a) == "table" then
    msg = a
    if type(b) == "number" or type(b) == "string" then typOverride = resolveType(b) end
  elseif type(a) == "number" or type(a) == "string" then
    local typ = resolveType(a)
    if not typ then return nil, "BAD_TYPE" end
    if type(b) ~= "table" then return nil, "BAD_TYPE" end
    msg = b
    typOverride = typ
  else
    return nil, "BAD_TYPE"
  end
  local ok, wire, err = pcall(encodePacket, msg, typOverride)
  if not ok then return nil, "BAD_BODY" end
  if not wire then return nil, err or "BAD_BODY" end
  return wire
end

-- deterministic non-zero fragment id when the caller does not provide one
local function defaultFragId(msg, json)
  local h = (#json * 2654435761 + asU32(msg.seq) * 40503 + asU32(msg.session) * 2654435) % 4294967295
  h = floor(h) + 1
  return h
end

function P.encodeFragments(msg)
  if type(msg) ~= "table" then return nil, "BAD_TYPE" end
  local typ
  if msg.type ~= nil then typ = resolveType(msg.type) end
  if typ ~= P.T.EVENT then return nil, "BAD_TYPE" end
  local json, err = encodeEventChunk(msg.body)
  if not json then return nil, err or "BAD_BODY" end
  local len = #json
  if len > P.MAX_EVENT_JSON then return nil, "EVENT_TOO_LARGE" end
  local total = floor((len + P.MAX_EVENT_CHUNK - 1) / P.MAX_EVENT_CHUNK)
  if total < 1 then total = 1 end
  if total == 1 then
    local single, e = encodePacket(msg, P.T.EVENT)
    if not single then return nil, e end
    return { single }
  end
  if total > P.MAX_FRAGMENTS then return nil, "EVENT_TOO_LARGE" end
  local ver = headerVersion(msg)
  if not ver then return nil, "BAD_VERSION" end
  local flags = msg.flags
  if flags == nil then flags = P.FLAG_ACK_REQ end
  flags = tonumber(flags)
  if flags ~= 0 and flags ~= 1 then return nil, "BAD_FLAGS" end
  local fragId = tonumber(msg.fragId)
  if fragId == nil or fragId <= 0 then
    fragId = defaultFragId(msg, json)
  end
  fragId = asU32(floor(fragId))
  if fragId == 0 then fragId = 1 end
  local seqStart = tonumber(msg.seqStart)
  if seqStart == nil then seqStart = tonumber(msg.seq) or 0 end
  seqStart = floor(seqStart)
  local session = asU32(msg.session)
  local ack = asU32(msg.ack)
  local ackBits = asU32(msg.ackBits)
  local out = {}
  for i = 0, total - 1 do
    local chunk = json:sub(i * P.MAX_EVENT_CHUNK + 1, math.min((i + 1) * P.MAX_EVENT_CHUNK, len))
    local body = packU32(fragId) .. string.char(i, total) .. chunk
    local wire, e = buildPacket(P.T.EVENT, flags, ver, session, asU32(seqStart + i), ack, ackBits, body)
    if not wire then return nil, e or "TOO_LARGE" end
    out[#out + 1] = wire
  end
  return out
end

-- ---------------------------------------------------------------------------
-- reassembler
-- ---------------------------------------------------------------------------
function P.newAssembler()
  local asm = { active = nil }
  function asm:reset()
    self.active = nil
  end
  function asm:feed(pkt)
    if type(pkt) ~= "table" then return nil, "BAD_PKT" end
    if pkt.name == "EVENT" or pkt.type == P.T.EVENT and type(pkt.body) == "table"
        and pkt.body.fragId == nil and pkt.body.total == nil then
      return pkt
    end
    if pkt.name ~= "EVENT_FRAG" then return nil, "BAD_PKT" end
    local b = pkt.body
    if type(b) ~= "table" then return nil, "BAD_PKT" end
    local fragId, idx, total, chunk = b.fragId, b.idx, b.total, b.chunk
    if type(fragId) ~= "number" or type(idx) ~= "number" or type(total) ~= "number" or type(chunk) ~= "string" then
      return nil, "BAD_FRAG"
    end
    if total < 1 or total > P.MAX_FRAGMENTS or idx < 0 or idx >= total then
      self.active = nil
      return nil, "BAD_FRAG"
    end
    local st = self.active
    if not st then
      if idx ~= 0 then return nil, "BAD_FRAG" end
      st = { fragId = fragId, total = total, parts = {}, got = 0 }
      self.active = st
    else
      if st.fragId ~= fragId or st.total ~= total then
        self.active = nil
        return nil, "BAD_FRAG"
      end
      if idx ~= st.got or st.parts[idx + 1] ~= nil then
        self.active = nil
        return nil, "BAD_FRAG"
      end
    end
    st.parts[idx + 1] = chunk
    st.got = st.got + 1
    if st.got < st.total then return nil end
    local full = table.concat(st.parts)
    self.active = nil
    if #full > P.MAX_EVENT_JSON then return nil, "BAD_BODY" end
    local env, err = decodeJSONObject(full)
    if not env then return nil, err or "BAD_BODY" end
    return {
      type = P.T.EVENT, name = "EVENT", flags = pkt.flags, session = pkt.session,
      seq = pkt.seq, ack = pkt.ack, ackBits = pkt.ackBits, body = env,
    }
  end
  return asm
end

return P
