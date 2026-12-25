-- HadesConnect boot entry.
-- HadesModLoader runs this file from the game Lua state right after calling
-- HadesModLuaCreated(luaState) on HadesConnect.dll (which registers HC.*).
-- The native side already logs HadesModInit / HadesModStart / HadesModLuaCreated
-- into Content/Mods/HadesConnect/hades_connect_<pid>.log (next to the DLL).

local TAG = "[HadesConnect] "

local function log(msg)
  if HC and HC.Log then pcall(HC.Log, TAG .. tostring(msg)) end
end

if not (HC and HC.Log) then
  return
end

-- Hades Save() serialises every global table; keep HC out of saves (black screen fix).
do
  local si = rawget(_G, "SaveIgnores")
  if type(si) == "table" then pcall(function() si.HC = true end) end
end

-- Old bridges may not register HC.Version: never let version logging abort boot.
local hcVersion = "unknown"
if type(HC.Version) == "function" then
  local okV, ver = pcall(HC.Version)
  if okV then hcVersion = tostring(ver) else hcVersion = "error:" .. tostring(ver) end
elseif HC.Version ~= nil then
  hcVersion = tostring(HC.Version)
end
log("init.lua entered: " .. hcVersion .. " ModRequire=" .. tostring(type(ModRequire)))

-- NOTE: ModRequire uses lua_getinfo(level 1) on its caller, so it must be called
-- from a Lua frame (the closure below), never via pcall(ModRequire, ...) directly
-- (level 1 would be pcall's C frame and return "Cannot get source path").
local mod, loadErr = nil, nil
if type(ModRequire) == "function" then
  local ok, res = pcall(function() return ModRequire("scripts/Main.lua") end)
  if ok then mod = res else loadErr = res end
end

if type(mod) == "table" and type(mod.start) == "function" then
  local okRun, ret, err = pcall(mod.start)
  if not okRun then
    log("Main.start error: " .. tostring(ret))
  elseif type(ret) == "table" then
    log("Main.start ok")
  else
    -- Main.start reports failure as (nil, err); record it accurately.
    log("Main.start failed: " .. tostring(err or ret))
  end
else
  -- Phase 0 probe mode: scripts/Main.lua is not there yet (or failed to load).
  log("Phase0 probe mode; ModRequire result=" .. tostring(mod) .. " err=" .. tostring(loadErr))
end
