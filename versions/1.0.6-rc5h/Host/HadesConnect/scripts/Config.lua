-- Config.lua - HadesConnect beta 1.0 configuration (pure Lua 5.2).
-- key=value lines, '#' comments, CRLF tolerant, unknown keys ignored.
-- parse(text) -> cfg | nil, err ; load() -> cfg | nil, err.

local Config = {}

Config.defaults = {
  role = "off",        -- "off" | "host" | "join"
  port = 27015,
  host = "127.0.0.1",  -- IP or DNS name (e.g. SakuraFrp domain); only non-empty is required
  name = "player",
  autoStart = true,
  tickMs = 50,
  ghostView = false,   -- 1.0.7 optional world-space ghost labels + HP bars (GhostView.lua)
  ENABLE_REMOTE_LOG = true,  -- remote log switch: false disables RemoteLog.lua load and writer
}

local function copyDefaults()
  local t = {}
  for k, v in pairs(Config.defaults) do t[k] = v end
  return t
end

local function trim(s)
  return (s:match("^%s*(.-)%s*$")) or s
end

local function scriptDir()
  local src = ""
  if type(debug) == "table" and type(debug.getinfo) == "function" then
    local ok, info = pcall(debug.getinfo, 1, "S")
    if ok and type(info) == "table" and type(info.source) == "string" then src = info.source end
  end
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  src = src:gsub("\\", "/")
  return src:match("^(.*)/[^/]*$") or "."
end

local validators = {
  role = function(v, line)
    if v == "host" or v == "join" or v == "off" then return v end
    return nil, "line " .. line .. ": invalid role '" .. v .. "'"
  end,
  port = function(v, line)
    if not v:match("^%d+$") then return nil, "line " .. line .. ": invalid port '" .. v .. "'" end
    local n = tonumber(v)
    if not n or n < 0 or n > 65535 then return nil, "line " .. line .. ": port out of range '" .. v .. "'" end
    return n
  end,
  host = function(v, line)
    if #v == 0 then return nil, "line " .. line .. ": empty host" end
    return v
  end,
  name = function(v, line)
    if #v == 0 then return nil, "line " .. line .. ": empty name" end
    return v
  end,
  fakeGhost = function(v, line)
    if v == "true" then return true end
    if v == "false" then return false end
    return nil, "line " .. line .. ": invalid fakeGhost '" .. v .. "'"
  end,
  ghostView = function(v, line)
    if v == "true" then return true end
    if v == "false" then return false end
    return nil, "line " .. line .. ": invalid ghostView '" .. v .. "'"
  end,
  ENABLE_REMOTE_LOG = function(v, line)
    if v == "true" then return true end
    if v == "false" then return false end
    return nil, "line " .. line .. ": invalid ENABLE_REMOTE_LOG '" .. v .. "'"
  end,
  autoStart = function(v, line)
    if v == "true" then return true end
    if v == "false" then return false end
    return nil, "line " .. line .. ": invalid autoStart '" .. v .. "'"
  end,
  tickMs = function(v, line)
    local n = tonumber(v)
    if not n or n ~= n or n == math.huge or n == -math.huge or n <= 0 then
      return nil, "line " .. line .. ": invalid tickMs '" .. v .. "'"
    end
    return n
  end,
}

-- True when the raw text contains a real (uncommented) key assignment for
-- keyName. Mirrors Config.parse's line/trim rules so comments and values that
-- merely mention the key do not count as an explicit setting.
local function hasExplicitKey(text, keyName)
  for raw in (text .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local line = trim(raw)
    if #line > 0 and line:sub(1, 1) ~= "#" then
      local eq = line:find("=", 1, true)
      if eq then
        local key = trim(line:sub(1, eq - 1))
        if key == keyName then return true end
      end
    end
  end
  return false
end

function Config.parse(text)
  if type(text) ~= "string" then return nil, "BAD_INPUT" end
  local cfg = copyDefaults()
  local lineNo = 0
  for raw in (text .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    lineNo = lineNo + 1
    local line = trim(raw)
    if #line > 0 and line:sub(1, 1) ~= "#" then
      local eq = line:find("=", 1, true)
      if not eq then return nil, "line " .. lineNo .. ": missing '='" end
      local key = trim(line:sub(1, eq - 1))
      local val = trim(line:sub(eq + 1))
      if #key == 0 then return nil, "line " .. lineNo .. ": empty key" end
      local check = validators[key]
      if check then
        local v, err = check(val, lineNo)
        if err then return nil, err end
        cfg[key] = v
      end
      -- unknown keys are ignored
    end
  end
  return cfg
end

function Config.load()
  local text
  if type(HC) == "table" and type(HC.ConfigText) == "function" then
    local ok, res = pcall(HC.ConfigText)
    if ok and type(res) == "string" then text = res end
  end
  if text == nil then
    if type(io) ~= "table" or type(io.open) ~= "function" then return copyDefaults() end
    local f = io.open(scriptDir() .. "/config.txt", "rb")
    if not f then return copyDefaults() end
    text = f:read("*a") or ""
    f:close()
  end
  if text == nil or #text == 0 then return copyDefaults() end
  local cfg, err = Config.parse(text)
  if not cfg then return nil, err end
  -- 1.0.7 compatibility: a non-empty legacy config predates ghostView. Keep
  -- explicit true/false and parse errors intact, but treat an absent key as
  -- opt-in so existing players get teammate HP bars without editing disk.
  if not hasExplicitKey(text, "ghostView") then cfg.ghostView = true end
  return cfg
end

return Config
