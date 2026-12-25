-- Features.lua - HadesConnect 1.0.6 optional feature lifecycle (pure Lua 5.2).
-- Owns the per-runtime lifecycle of four modules without adding any game
-- hooks of its own (Focus ticks in every phase; the three world modules tick
-- only while rt.phase == "ready" and rt.inMap):
--   Focus.lua      -> rt.focus (instance owned by Features)
--   WorldBus.lua   -> rt.worldBus  (published BEFORE WorldRooms/WorldLoot install)
--   WorldRooms.lua -> WorldRooms instance (uses rt.worldBus)
--   WorldLoot.lua  -> WorldLoot instance  (uses rt.worldBus)
-- Every module exposes install(rt) returning an instance with :update(now)
-- and :close(). Installs are isolated (one pcall each): a missing or broken
-- module is logged and skipped, the remaining modules still install. Update
-- order == install order; close order == reverse install order; a failing
-- module never blocks the others. Instances are called with Lua colon syntax.
-- No globals are created; state lives in rt.features (and rt.worldBus).

local Features = { version = "1.0.6" }

-- Fixed order. Keep Focus first, WorldBus second (it must be installed and
-- published on rt.worldBus before Rooms/Loot), then Rooms and Loot.
local SPECS = {
  { name = "Focus", file = "Focus.lua" },
  { name = "WorldBus", file = "WorldBus.lua", rtField = "worldBus" },
  { name = "WorldRooms", file = "WorldRooms.lua" },
  { name = "WorldLoot", file = "WorldLoot.lua" },
}

Features.order = { "Focus", "WorldBus", "WorldRooms", "WorldLoot" }

local function rtLog(rt, msg)
  if type(rt) == "table" and type(rt.log) == "function" then
    pcall(rt.log, msg)
    return
  end
  local hc = rawget(_G, "HC")
  if type(hc) == "table" and type(hc.Log) == "function" then
    pcall(hc.Log, "[HadesConnect][Features] " .. tostring(msg))
  end
end

-- Mirrors Main.loadSibling: ModRequire must be called from a Lua frame (the
-- closure below), never via pcall(ModRequire, ...) directly. A ModRequire
-- error is propagated as-is (never re-run a module outside the caller's env);
-- loadfile is only a fallback when ModRequire does not exist.
local function loadSibling(name)
  if type(ModRequire) == "function" then
    local ok, mod = pcall(function() return ModRequire(name) end)
    if ok then return mod end
    error(tostring(mod), 0)
  end
  local src = ""
  local dbg = rawget(_G, "debug")
  if type(dbg) == "table" and type(dbg.getinfo) == "function" then
    for lvl = 2, 5 do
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
  if not chunk then error("HadesConnect Features: load " .. tostring(name) .. " failed: " .. tostring(err)) end
  return chunk()
end

local function installOne(rt, spec)
  local okLoad, mod = pcall(loadSibling, spec.file)
  if not okLoad then return nil, "load failed: " .. tostring(mod) end
  if type(mod) ~= "table" then return nil, "module returned " .. type(mod) end
  if type(mod.install) ~= "function" then return nil, "install missing" end
  local okIns, inst = pcall(mod.install, rt)
  if not okIns then return nil, "install error: " .. tostring(inst) end
  if type(inst) ~= "table" then return nil, "install returned " .. type(inst) end
  if type(inst.update) ~= "function" then return nil, "instance missing :update" end
  return inst
end

-- Idempotent per runtime: a second install on the same live rt returns the
-- existing state and never installs duplicates.
function Features.install(rt, opts)
  if type(rt) ~= "table" then return nil, "BAD_RT" end
  local prev = rt.features
  if type(prev) == "table" and not prev.closed then
    return prev
  end
  local st = {
    installed = true,
    closed = false,
    rt = rt,
    entries = {},
    byName = {},
    errors = {},
    updateErrLogged = {},
    closeErrLogged = {},
  }
  rt.features = st
  rt.worldBus = nil
  for i = 1, #SPECS do
    local spec = SPECS[i]
    local inst, err = installOne(rt, spec)
    local entry = { name = spec.name, file = spec.file, rtField = spec.rtField, inst = inst }
    st.entries[i] = entry
    st.byName[spec.name] = entry
    if inst ~= nil then
      if spec.rtField ~= nil then rt[spec.rtField] = inst end
      rtLog(rt, "features: " .. spec.name .. " installed")
    else
      st.errors[spec.name] = err
      rtLog(rt, "features: " .. spec.name .. " skipped: " .. tostring(err))
    end
  end
  return st
end

-- World features (WorldBus/Rooms/Loot) may only refresh while the runtime is
-- actually in a ready map. Outside that window (loading/connecting/paused/
-- disconnected/stopped) only Focus keeps ticking; world modules neither tick,
-- send, nor touch world state. They resume automatically once ready.
local function worldReady(rt)
  return rt.phase == "ready" and rt.inMap and true or false
end
Features.worldReady = worldReady

-- Instances are updated in install order with Lua colon calls; each call is
-- isolated so one failing module never starves the others. Focus always runs;
-- the rest run only when worldReady(rt). Returns the number updated.
function Features.update(rt, now)
  if type(rt) ~= "table" then return 0 end
  local st = rt.features
  if type(st) ~= "table" or st.closed then return 0 end
  local ready = worldReady(rt)
  local n = 0
  for i = 1, #st.entries do
    local e = st.entries[i]
    local inst = e.inst
    if inst ~= nil and (e.name == "Focus" or ready) then
      local ok, err = pcall(function() inst:update(now) end)
      if ok then
        n = n + 1
      elseif not st.updateErrLogged[e.name] then
        st.updateErrLogged[e.name] = true
        st.errors[e.name] = tostring(err)
        rtLog(rt, "features: " .. e.name .. " update error: " .. tostring(err))
      end
    end
  end
  return n
end

-- Reverse install order close; idempotent; clears rt.worldBus afterwards.
function Features.close(rt)
  if type(rt) ~= "table" then return false end
  local st = rt.features
  if type(st) ~= "table" or st.closed then return false end
  st.closed = true
  for i = #st.entries, 1, -1 do
    local e = st.entries[i]
    local inst = e.inst
    if inst ~= nil and type(inst.close) == "function" then
      local ok, err = pcall(function() inst:close() end)
      if not ok and not st.closeErrLogged[e.name] then
        st.closeErrLogged[e.name] = true
        rtLog(rt, "features: " .. e.name .. " close error: " .. tostring(err))
      end
    end
    e.inst = nil
  end
  rt.worldBus = nil
  rt.features = nil
  return true
end

function Features.status(rt)
  local st = type(rt) == "table" and rt.features or nil
  if type(st) ~= "table" then return nil end
  local out = { installed = true, closed = st.closed == true, modules = {} }
  for i = 1, #st.entries do
    local e = st.entries[i]
    out.modules[i] = {
      name = e.name,
      ready = e.inst ~= nil and not st.closed,
      error = st.errors[e.name],
    }
  end
  return out
end

return Features
