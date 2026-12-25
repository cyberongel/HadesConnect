-- Codec.lua - pure Lua 5.2 JSON encoder/decoder for HadesConnect.
-- No string.pack, no bitwise operators, no //; deterministic sorted-key output.
-- encode(v) -> string | nil, errCode ; decode(s) -> value | nil, errCode (never raises).

local Codec = {}
local floor = math.floor
local fmt = string.format

local null = setmetatable({}, { __tostring = function() return "null" end })
Codec.null = null
-- Maximum container nesting depth (docs/PROTOCOL.md §3.2).
Codec.MAX_DEPTH = 8
local MAX_DEPTH = Codec.MAX_DEPTH
local MAX_INPUT = 16384
local MAX_SAFE_INT = 9007199254740992 -- 2^53

local function isNull(v) return v == null end
Codec.isNull = isNull

-- ---------------------------------------------------------------------------
-- encode
-- ---------------------------------------------------------------------------
local ESC = {
  ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f',
  ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t',
}

local function escapeString(s)
  return (s:gsub('[%z\1-\31"\\]', function(c)
    local e = ESC[c]
    if e then return e end
    return fmt("\\u%04x", c:byte())
  end))
end

local function encodeNumber(v)
  if v ~= v or v == math.huge or v == -math.huge then return nil, "NAN" end
  if v == 0 then return "0" end
  if v == floor(v) and math.abs(v) <= MAX_SAFE_INT then
    return fmt("%.0f", v)
  end
  local s = fmt("%.14g", v)
  if s:find(",", 1, true) then s = s:gsub(",", ".") end
  return s
end

-- classify a table: "array" (n) / "object" (0) / "bad"
local function classify(t)
  local count, maxn = 0, 0
  local allNum = true
  for k in pairs(t) do
    count = count + 1
    if type(k) == "number" then
      if k > maxn then maxn = k end
    else
      allNum = false
    end
  end
  if count == 0 then return "object", 0 end
  if allNum then
    if maxn == count and #t == count then
      for i = 1, count do
        if t[i] == nil then return "bad", count end
      end
      return "array", count
    end
    return "bad", count
  end
  -- no numeric (or other non-string) keys allowed in an object
  for k in pairs(t) do
    if type(k) ~= "string" then return "bad", count end
  end
  return "object", count
end

local function encValue(v, depth, buf, seen)
  if isNull(v) then
    buf[#buf + 1] = "null"
    return true
  end
  local tv = type(v)
  if tv == "boolean" then
    buf[#buf + 1] = v and "true" or "false"
    return true
  elseif tv == "number" then
    local s, err = encodeNumber(v)
    if not s then return nil, err end
    buf[#buf + 1] = s
    return true
  elseif tv == "string" then
    buf[#buf + 1] = '"' .. escapeString(v) .. '"'
    return true
  elseif tv == "table" then
    if depth >= MAX_DEPTH then return nil, "TOO_DEEP" end
    if seen[v] then return nil, "CYCLE" end
    seen[v] = true
    local kind, n = classify(v)
    if kind == "array" then
      buf[#buf + 1] = "["
      for i = 1, n do
        if i > 1 then buf[#buf + 1] = "," end
        local ok, err = encValue(v[i], depth + 1, buf, seen)
        if not ok then seen[v] = nil; return nil, err end
      end
      buf[#buf + 1] = "]"
    elseif kind == "object" then
      local keys = {}
      for k in pairs(v) do
        if type(k) ~= "string" or #k > 32 or not k:match("^[%w_]+$") then
          seen[v] = nil
          return nil, "BAD_KEY"
        end
        keys[#keys + 1] = k
      end
      table.sort(keys)
      buf[#buf + 1] = "{"
      for i = 1, #keys do
        local k = keys[i]
        if i > 1 then buf[#buf + 1] = "," end
        buf[#buf + 1] = '"' .. escapeString(k) .. '":'
        local ok, err = encValue(v[k], depth + 1, buf, seen)
        if not ok then seen[v] = nil; return nil, err end
      end
      buf[#buf + 1] = "}"
    else
      seen[v] = nil
      return nil, "BAD_ARRAY"
    end
    seen[v] = nil
    return true
  else
    return nil, "BAD_TYPE"
  end
end

local function encodeTop(v)
  local buf = {}
  local ok, err = encValue(v, 0, buf, {})
  if not ok then return nil, err end
  return table.concat(buf)
end

function Codec.encode(v)
  local ok, res, err = pcall(encodeTop, v)
  if not ok then return nil, "BAD_TYPE" end
  if res == nil then return nil, err or "BAD_TYPE" end
  return res
end

-- ---------------------------------------------------------------------------
-- decode
-- ---------------------------------------------------------------------------
local function utf8char(cp)
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 + floor(cp / 64), 0x80 + cp % 64)
  elseif cp < 0x10000 then
    return string.char(0xE0 + floor(cp / 4096), 0x80 + floor(cp / 64) % 64, 0x80 + cp % 64)
  else
    return string.char(0xF0 + floor(cp / 262144), 0x80 + floor(cp / 4096) % 64,
      0x80 + floor(cp / 64) % 64, 0x80 + cp % 64)
  end
end

local function decodeTop(s)
  if type(s) ~= "string" then return nil, "BAD_INPUT" end
  local n = #s
  if n > MAX_INPUT then return nil, "BAD_INPUT" end
  local i = 1

  local function skipWs()
    while i <= n do
      local c = s:byte(i)
      if c == 32 or c == 9 or c == 10 or c == 13 then i = i + 1 else break end
    end
  end

  local parseValue

  local function parseString()
    -- s:byte(i) == 34
    i = i + 1
    local out = {}
    while true do
      if i > n then return nil, "BAD_JSON" end
      local c = s:byte(i)
      if c == 34 then
        i = i + 1
        return table.concat(out)
      end
      if c < 0x20 then return nil, "BAD_CTRL" end
      if c == 92 then
        i = i + 1
        if i > n then return nil, "BAD_ESCAPE" end
        local e = s:sub(i, i)
        if e == '"' or e == '\\' or e == '/' then
          out[#out + 1] = e; i = i + 1
        elseif e == 'b' then out[#out + 1] = "\b"; i = i + 1
        elseif e == 'f' then out[#out + 1] = "\f"; i = i + 1
        elseif e == 'n' then out[#out + 1] = "\n"; i = i + 1
        elseif e == 'r' then out[#out + 1] = "\r"; i = i + 1
        elseif e == 't' then out[#out + 1] = "\t"; i = i + 1
        elseif e == 'u' then
          local hex = s:sub(i + 1, i + 4)
          if #hex < 4 or not hex:match("^%x%x%x%x$") then return nil, "BAD_ESCAPE" end
          local cp = tonumber(hex, 16)
          i = i + 5
          if cp >= 0xD800 and cp <= 0xDBFF then
            if s:sub(i, i + 1) ~= "\\u" then return nil, "BAD_ESCAPE" end
            local hex2 = s:sub(i + 2, i + 5)
            if #hex2 < 4 or not hex2:match("^%x%x%x%x$") then return nil, "BAD_ESCAPE" end
            local lo = tonumber(hex2, 16)
            if lo < 0xDC00 or lo > 0xDFFF then return nil, "BAD_ESCAPE" end
            cp = 0x10000 + (cp - 0xD800) * 1024 + (lo - 0xDC00)
            i = i + 6
          elseif cp >= 0xDC00 and cp <= 0xDFFF then
            return nil, "BAD_ESCAPE"
          end
          out[#out + 1] = utf8char(cp)
        else
          return nil, "BAD_ESCAPE"
        end
      else
        -- Fast-copy a run of ordinary bytes up to the next special byte.
        local start = i
        i = i + 1
        while i <= n do
          local b = s:byte(i)
          if b == 34 or b == 92 or b < 0x20 then break end
          i = i + 1
        end
        out[#out + 1] = s:sub(start, i - 1)
      end
    end
  end

  local function parseNumber()
    local start = i
    if s:byte(i) == 45 then i = i + 1 end
    if i > n then return nil, "BAD_NUMBER" end
    local c = s:byte(i)
    if c == 48 then
      i = i + 1
      if i <= n then
        local d = s:byte(i)
        if d >= 48 and d <= 57 then return nil, "BAD_NUMBER" end
      end
    elseif c >= 49 and c <= 57 then
      i = i + 1
      while i <= n do
        local d = s:byte(i)
        if d >= 48 and d <= 57 then i = i + 1 else break end
      end
    else
      return nil, "BAD_NUMBER"
    end
    if i <= n and s:byte(i) == 46 then
      i = i + 1
      local d0 = i
      while i <= n do
        local d = s:byte(i)
        if d >= 48 and d <= 57 then i = i + 1 else break end
      end
      if i == d0 then return nil, "BAD_NUMBER" end
    end
    if i <= n and (s:byte(i) == 101 or s:byte(i) == 69) then
      i = i + 1
      if i <= n and (s:byte(i) == 43 or s:byte(i) == 45) then i = i + 1 end
      local d0 = i
      while i <= n do
        local d = s:byte(i)
        if d >= 48 and d <= 57 then i = i + 1 else break end
      end
      if i == d0 then return nil, "BAD_NUMBER" end
    end
    local lit = s:sub(start, i - 1)
    if #lit > 32 then return nil, "BAD_NUMBER" end
    local num = tonumber(lit)
    if num == nil or num ~= num or num == math.huge or num == -math.huge then
      return nil, "BAD_NUMBER"
    end
    return num
  end

  parseValue = function(depth)
    skipWs()
    if i > n then return nil, "BAD_JSON" end
    local c = s:byte(i)
    if c == 123 then -- '{'
      if depth >= MAX_DEPTH then return nil, "TOO_DEEP" end
      i = i + 1
      skipWs()
      if i <= n and s:byte(i) == 125 then i = i + 1; return {} end
      local t = {}
      while true do
        skipWs()
        if i > n or s:byte(i) ~= 34 then return nil, "BAD_JSON" end
        local k, kerr = parseString()
        if k == nil then return nil, kerr end
        skipWs()
        if i > n or s:byte(i) ~= 58 then return nil, "BAD_JSON" end
        i = i + 1
        local v, verr = parseValue(depth + 1)
        if v == nil then return nil, verr end
        t[k] = v
        skipWs()
        if i > n then return nil, "BAD_JSON" end
        local d = s:byte(i)
        if d == 44 then
          i = i + 1
        elseif d == 125 then
          i = i + 1
          return t
        else
          return nil, "BAD_JSON"
        end
      end
    elseif c == 91 then -- '['
      if depth >= MAX_DEPTH then return nil, "TOO_DEEP" end
      i = i + 1
      skipWs()
      if i <= n and s:byte(i) == 93 then i = i + 1; return {} end
      local arr = {}
      local idx = 0
      while true do
        idx = idx + 1
        local v, verr = parseValue(depth + 1)
        if v == nil then return nil, verr end
        arr[idx] = v
        skipWs()
        if i > n then return nil, "BAD_JSON" end
        local d = s:byte(i)
        if d == 44 then
          i = i + 1
        elseif d == 93 then
          i = i + 1
          return arr
        else
          return nil, "BAD_JSON"
        end
      end
    elseif c == 34 then
      return parseString()
    elseif c == 45 or (c >= 48 and c <= 57) then
      return parseNumber()
    elseif c == 116 then -- true
      if s:sub(i, i + 3) == "true" then i = i + 4; return true end
      return nil, "BAD_JSON"
    elseif c == 102 then -- false
      if s:sub(i, i + 4) == "false" then i = i + 5; return false end
      return nil, "BAD_JSON"
    elseif c == 110 then -- null
      if s:sub(i, i + 3) == "null" then i = i + 4; return null end
      return nil, "BAD_JSON"
    else
      return nil, "BAD_JSON"
    end
  end

  local v, err = parseValue(0)
  if v == nil then return nil, err or "BAD_JSON" end
  skipWs()
  if i <= n then return nil, "TRAILING" end
  return v
end

function Codec.decode(s)
  local ok, v, err = pcall(decodeTop, s)
  if not ok then return nil, "BAD_JSON" end
  if v == nil then return nil, err or "BAD_JSON" end
  return v
end

return Codec
