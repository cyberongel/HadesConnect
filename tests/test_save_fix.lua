-- tests/test_save_fix.lua - regression test for the Hades Save() black screen.
-- Hades Save() walks pairs(_G), skips functions, and serialises every other
-- global table with luabins. The native HC table contains C functions, so it
-- must be listed in SaveIgnores before the game saves (room transition).

local H = dofile("tests/harness.lua")
local Main, loadErr = H.loadModule("Main.lua")
if not Main then
  H.skip("SAVE-000", "Main.lua not loadable: " .. tostring(loadErr))
  H.finish()
end

H.check("SAVE-001-helper-exported", type(Main._ensureSaveIgnores) == "function", "type=" .. type(Main._ensureSaveIgnores))

-- 1) direct helper: SaveIgnores exists -> HC gets marked.
_G.HC = { Log = function() end }
_G.SaveIgnores = { debug = true }
Main._ensureSaveIgnores()
H.check("SAVE-002-direct-mark", _G.SaveIgnores.HC == true, "HC=" .. tostring(_G.SaveIgnores.HC))

-- 2) deferred __newindex path: SaveIgnores is defined AFTER Main.start.
--    The game's Main.lua assigns "SaveIgnores = ToLookup({...})" as a normal
--    global, which must trigger the mod's metatable and set HC = true.
local transport = {
  openHost = function() return true end,
  openClient = function() return true end,
  close = function() end,
  send = function() return true end,
  poll = function() return nil end,
  now = function() return 0 end,
  localPort = function() return 27015 end,
  localIps = function() return {} end,
}
rawset(_G, "SaveIgnores", nil)
rawset(_G, "update", nil)
rawset(_G, "draw", nil)
rawset(_G, "CurrentRun", nil)
rawset(_G, "CreateTextBox", nil)
rawset(_G, "SpawnObstacle", nil)
local cfg = { role = "off", port = 27015, host = "127.0.0.1", name = "t", autoStart = false, tickMs = 50 }
local logs = {}
local okStart, rt, errStart = pcall(Main.start, { cfg = cfg, transport = transport, log = function(t) logs[#logs + 1] = t end })
H.check("SAVE-003-main-start", okStart and type(rt) == "table", tostring(errStart or rt))
H.check("SAVE-004-deferred-meta", getmetatable(_G) ~= nil and type(getmetatable(_G).__newindex) == "function",
  "mt=" .. tostring(getmetatable(_G)))

-- Game defines SaveIgnores now (ordinary global assignment -> __newindex).
_G.SaveIgnores = { debug = true, table = true }
H.check("SAVE-005-newindex-marks-HC", _G.SaveIgnores.HC == true, "HC=" .. tostring(_G.SaveIgnores.HC))

-- Simulate Hades Save() global filtering: HC is excluded, so no table with
-- nested functions reaches the serialiser.
local savedTables = {}
for k, v in pairs(_G) do
  if v ~= nil and not _G.SaveIgnores[k] and type(v) == "table" and (k == "HC" or rawget(v, "_nestedIsFunction") or true) then
    if k == "HC" then savedTables[#savedTables + 1] = k end
  end
end
H.check("SAVE-006-HC-skipped-by-save-filter", #savedTables == 0, "leaked=" .. table.concat(savedTables, ","))

-- 3) Main.update keeps marking if SaveIgnores was replaced later.
_G.SaveIgnores = { debug = true }
Main.update(1000)
H.check("SAVE-007-update-marks-HC", _G.SaveIgnores.HC == true, "HC=" .. tostring(_G.SaveIgnores.HC))

Main.stop()
rawset(_G, "SaveIgnores", nil)
H.finish()
