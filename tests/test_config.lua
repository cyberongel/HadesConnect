-- tests/test_config.lua - unit tests for mod/HadesConnect/scripts/Config.lua.
-- Contract (TEST-PLAN.md §2.1): Config.defaults table; Config.parse(text)->cfg|nil,err;
-- Config.load()->cfg (reads config.txt when present, otherwise defaults).
-- Keys: role ("host"|"join"|"off"), port, host, name, autoStart, tickMs.

local H = dofile("tests/harness.lua")
local Config, loadErr = H.loadModule("Config.lua")
if not Config then
  H.skip("CFG-000", "mod/HadesConnect/scripts/Config.lua not loadable: " .. tostring(loadErr))
  H.finish()
end

H.check("CFG-001a", type(Config.defaults) == "table", "defaults=" .. type(Config.defaults))
H.check("CFG-001b", type(Config.parse) == "function" and type(Config.load) == "function",
  "parse=" .. type(Config.parse) .. " load=" .. type(Config.load))
if type(Config.defaults) ~= "table" then H.finish() end

local d = Config.defaults
H.info("defaults", H.repr(d))
H.check("CFG-001c-role-default", d.role == "off" or d.role == "host" or d.role == "join", "role=" .. tostring(d.role))
H.check("CFG-001d-port-default", type(d.port) == "number" and d.port >= 1 and d.port <= 65535, "port=" .. tostring(d.port))
H.check("CFG-001e-host-default", type(d.host) == "string" and #d.host > 0, "host=" .. tostring(d.host))
H.check("CFG-001f-ticks", type(d.tickMs) == "number" and d.tickMs > 0, "tickMs=" .. tostring(d.tickMs))
H.check("CFG-001g-autostart", type(d.autoStart) == "boolean", "autoStart=" .. tostring(d.autoStart))

local function parse(text)
  local ok, cfg, err = pcall(Config.parse, text)
  if not ok then return nil, "raised: " .. tostring(cfg) end
  return cfg, err
end

-- CFG-002: key=value parsing.
do
  local cfg, err = parse("role=host\nport=28000\nhost=1.2.3.4\nname=夜鹭\nautoStart=false\ntickMs=50\n")
  H.check("CFG-002a-parse-basic", type(cfg) == "table", "cfg=" .. H.repr(cfg) .. " err=" .. tostring(err))
  if type(cfg) == "table" then
    H.check("CFG-002b-fields", cfg.role == "host" and tonumber(cfg.port) == 28000 and cfg.host == "1.2.3.4"
      and cfg.name == "夜鹭" and cfg.autoStart == false and tonumber(cfg.tickMs) == 50,
      "role=" .. tostring(cfg.role) .. " port=" .. tostring(cfg.port) .. " host=" .. tostring(cfg.host)
      .. " name=" .. tostring(cfg.name) .. " autoStart=" .. tostring(cfg.autoStart) .. " tickMs=" .. tostring(cfg.tickMs))
    H.check("CFG-002c-defaults-merged", type(cfg.tickMs) == "number", "tickMs=" .. tostring(cfg.tickMs))
  end
end

-- CFG-003: comments, blank lines, whitespace, CRLF.
do
  local cfg, err = parse("# comment\r\n\r\n  role = join \r\n host=10.0.0.5\r\nport=27777\r\n")
  H.check("CFG-003-syntax", type(cfg) == "table" and cfg.role == "join" and cfg.host == "10.0.0.5" and tonumber(cfg.port) == 27777,
    "cfg=" .. H.repr(cfg) .. " err=" .. tostring(err))
  local cfg2, err2 = parse("")
  H.check("CFG-003-empty-text", type(cfg2) == "table" and cfg2.role == d.role and tonumber(cfg2.port) == d.port,
    "cfg=" .. H.repr(cfg2) .. " err=" .. tostring(err2))
end

-- CFG-004: invalid values are rejected (nil + err) by parse.
do
  local bad = {
    "port=abc", "port=70000", "port=-1", "role=nonsense", "role=server",
    "autoStart=maybe", "tickMs=0", "tickMs=-5", "this-line-has-no-equals", "=noKey", "port=",
  }
  local accepted = {}
  for _, text in ipairs(bad) do
    local cfg, err = parse(text)
    if cfg ~= nil then accepted[#accepted + 1] = text .. " -> " .. H.repr(cfg) end
  end
  H.check("CFG-004-invalid-rejected", #accepted == 0,
    #accepted == 0 and ("n=" .. #bad) or ("accepted: " .. table.concat(accepted, " | ")))
end

-- CFG-005: unknown keys do not crash and do not overwrite defaults.
do
  local ok, cfg, err = pcall(Config.parse, "futureKey=abc\nrole=host\n")
  H.check("CFG-005-unknown-key", ok and type(cfg) == "table" and cfg.role == "host", "cfg=" .. H.repr(cfg) .. " err=" .. tostring(err))
end

-- CFG-006: load() falls back to defaults when no config.txt exists next to the module/exe.
do
  local ok, cfg = pcall(Config.load)
  H.check("CFG-006-load", ok and type(cfg) == "table" and (cfg.role == "off" or cfg.role == "host" or cfg.role == "join"),
    "cfg=" .. H.repr(cfg))
end

H.finish()
