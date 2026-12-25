-- scripts/UI.lua - HadesConnect in-game labels (beta 1.0.3).
-- Self label "player<id>" is attached at the local hero's feet. Each remote
-- ghost is drawn in WORLD SPACE: a collision-free BlankObstacle in FX_Terrain
-- anchors a text box at the remote player's interpolated feet (smaller cyan
-- label, positive foot offset). Teammate HP bars/text are not drawn. The
-- overlay window (Overlay.lua) is the place for connection status; UI.lua
-- only owns in-world labels and the throttled log line.

local UI = {}
UI.version = "1.0.3"

local S = {
  installed = false, suspended = false, net = nil, sync = nil, opts = {},
  refreshMs = 250, lastRefresh = nil, lastNow = nil,
  lastText = nil, currentText = nil,
  hasTextApi = false, degraded = false,
  boxes = {}, logs = {}, fallbackNow = 0, logSink = nil,
  labelWarned = false, anchorGroup = "Combat_UI_World",
  fakeGhost = false, fakeT = 0, fakeUntil = nil, fakeExpired = false, worldGhosts = 0, ghostWarned = false,
  drawGhosts = true,
  _canShow = false, _visible = false, _mapName = nil, _hidden = false, heroWaitLogged = false,
  _apiMissing = false,
}

local SELF_FONT_SIZE = 18
local GHOST_FONT_SIZE = 16
local SELF_OFFSET_Y = 16
local GHOST_OFFSET_Y = 14
local POSITION_TOLERANCE = 1.0

-- Engine API may be exposed lazily through _G's metatable __index. Read it
-- through normal global lookup under pcall; rawget is only a last resort.
local function rawGlobal(name)
  if type(_G) ~= "table" then return nil end
  local ok, v = pcall(function() return _G[name] end)
  if ok and v ~= nil then return v end
  local rok, rv = pcall(rawget, _G, name)
  if rok then return rv end
  return nil
end

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function validAnchor(v)
  return finite(v) and v > 0
end

local function netCall(what, ...)
  local net = S.net
  if type(net) ~= "table" then return nil end
  local fn = net[what]
  if type(fn) ~= "function" then return nil end
  local r = { pcall(fn, net, ...) }
  if not r[1] then return nil end
  return r[2]
end

local function syncCall(what, ...)
  local sync = S.sync
  if type(sync) ~= "table" then return nil end
  local fn = sync[what]
  if type(fn) ~= "function" then return nil end
  local r = { pcall(fn, sync, ...) }
  if not r[1] then return nil end
  return r[2]
end

local function logOnce(text)
  if S.labelWarned then return end
  S.labelWarned = true
  S:logLine(text)
end

function S:logLine(text)
  if type(S.logSink) == "function" then pcall(S.logSink, tostring(text)) end
end

local function nowMs()
  if type(S.opts.now) == "function" then
    local ok, v = pcall(S.opts.now)
    if ok and type(v) == "number" then return v end
  end
  local sync = S.sync
  if type(sync) == "table" and type(sync.lastNow) == "number" then return sync.lastNow end
  if type(sync) == "table" and type(sync.status) == "function" then
    local ok, st = pcall(sync.status, sync)
    if ok and type(st) == "table" and type(st.now) == "number" then return st.now end
  end
  if type(S.lastNow) == "number" then return S.lastNow end
  S.fallbackNow = S.fallbackNow + 1
  return S.fallbackNow
end

local function heroId()
  local run = rawGlobal("CurrentRun")
  local hero = type(run) == "table" and run.Hero or nil
  if type(hero) == "table" then return hero.ObjectId end
  return nil
end

-- Probe the engine world before spawning/attaching labels. While a map is
-- loading (World::Begin) CurrentRun.Hero already exists in Lua run data but
-- the engine object is not spawned yet; SpawnObstacle{Attach=true,
-- DestinationId=hero} then dereferences a null owner inside the engine.
local function heroReady(hero)
  if hero == nil then return false end
  local getLoc = rawGlobal("GetLocation")
  if type(getLoc) ~= "function" then return true end
  local ok, loc = pcall(getLoc, { Id = hero })
  if not ok or type(loc) ~= "table" then return false end
  local x = tonumber(loc.X); if x == nil then x = tonumber(loc.x) end
  local y = tonumber(loc.Y); if y == nil then y = tonumber(loc.y) end
  return finite(x) and finite(y)
end

local function isHiddenMap(name)
  return type(name) == "string" and (name == "DeathArea" or name:sub(1, 9) == "DeathArea")
end

local function localRoom()
  local run = rawGlobal("CurrentRun")
  local function take(v)
    if type(v) == "string" and v ~= "" then return v end
    return nil
  end
  -- Real map name first (CO2): GetMapName({}) reflects the engine map. The
  -- run room can lag during/after a room switch, so use it only as fallback.
  local opts = S.opts
  local hades = type(opts) == "table" and type(opts.hades) == "table" and opts.hades or nil
  local fn = hades and hades.GetMapName or rawGlobal("GetMapName")
  if type(fn) == "function" then
    local ok, res = pcall(fn, {})
    local r = take(ok and res or nil)
    if r ~= nil then return r end
  end
  if type(run) == "table" and type(run.CurrentRoom) == "table" and run.CurrentRoom.Name ~= nil then
    local r = take(tostring(run.CurrentRoom.Name))
    if r ~= nil then return r end
  end
  local st = syncCall("status")
  if type(st) == "table" then
    local r = take(st.mapName) or take(st.room)
    if r ~= nil then return r end
  end
  return nil
end

local function releaseAnchor(anchor, hasText)
  if anchor == nil then return end
  if hasText ~= false then
    local dt = rawGlobal("DestroyTextBox")
    if type(dt) == "function" then pcall(dt, { Id = anchor }) end
  end
  local destroy = rawGlobal("Destroy")
  if type(destroy) == "function" then pcall(destroy, { Id = anchor }) end
end

local function destroyBox(box)
  if type(box) ~= "table" or box.dead then return end
  if box.kind == "ghost" then
    -- Ghost markers own a world-space anchor: remove text and anchor.
    releaseAnchor(box.anchor, box.hasText ~= false)
  elseif box.hasText ~= false then
    -- The self label's anchor is attached to the local hero object. Clear
    -- only its text; Destroy on this anchor would delete a live hero child.
    local dt = rawGlobal("DestroyTextBox")
    if type(dt) == "function" then pcall(dt, { Id = box.anchor }) end
  end
  box.dead = true
end

function S:clearBoxes()
  for key, box in pairs(self.boxes) do
    destroyBox(box)
    self.boxes[key] = nil
  end
  self.worldGhosts = 0
end

local function labelsAvailable()
  return type(rawGlobal("CreateTextBox")) == "function" and type(rawGlobal("SpawnObstacle")) == "function"
end

-- Re-probe on every throttled tick and on resume; log only transitions.
local function refreshTextApi()
  local available = labelsAvailable()
  local wasAvailable = S.hasTextApi == true
  local wasMissing = S._apiMissing == true
  S.hasTextApi = available
  S.degraded = not available
  if available then
    if wasMissing then
      S._apiMissing = false
      S:logLine("UI: text API available, labels enabled")
    end
  else
    if wasAvailable or not wasMissing then
      S:logLine("UI: CreateTextBox unavailable, running in log-only mode")
    end
    S._apiMissing = true
  end
  return available
end

local function pickColor()
  local c = rawGlobal("Color")
  if type(c) == "table" then
    if c.White ~= nil then return c.White end
    if c.Yellow ~= nil then return c.Yellow end
  end
  return { 255, 255, 255, 255 }
end

local function pickGhostColor()
  local c = rawGlobal("Color")
  if type(c) == "table" then
    if c.Cyan ~= nil then return c.Cyan end
    if c.Yellow ~= nil then return c.Yellow end
    if c.White ~= nil then return c.White end
  end
  return { 90, 235, 255, 255 }
end

local function readLocation(id)
  local getLoc = rawGlobal("GetLocation")
  if type(getLoc) ~= "function" then return nil, false end
  local ok, loc = pcall(getLoc, { Id = id })
  if not ok or type(loc) ~= "table" then return nil, true end
  local x = tonumber(loc.X); if x == nil then x = tonumber(loc.x) end
  local y = tonumber(loc.Y); if y == nil then y = tonumber(loc.y) end
  if finite(x) and finite(y) then return { x = x, y = y }, true end
  return nil, true
end

local function teleportAnchor(anchor, x, y)
  local tp = rawGlobal("Teleport")
  if type(tp) ~= "function" then return false, "Teleport unavailable" end
  local ok, res = pcall(tp, { Id = anchor, OffsetX = x, OffsetY = y })
  if not ok then return false, tostring(res) end
  if res == false then return false, "Teleport returned false" end
  return true
end

-- World coordinates are authoritative: query GetLocation when available and
-- correct drift with Teleport. Without GetLocation, preserve the original
-- move-triggered Teleport fallback.
local function verifyGhostAnchor(box, x, y, moved)
  local loc, api = readLocation(box.anchor)
  local needTp, drift = false, false
  if api then
    if loc ~= nil then
      if math.abs(loc.x - x) <= POSITION_TOLERANCE and math.abs(loc.y - y) <= POSITION_TOLERANCE then
        box.x = x; box.y = y
        box._driftLogged = false; box._positionLogged = false
        return true
      end
      needTp = true
      drift = not moved
    elseif moved then
      needTp = true
    end
  elseif moved then
    needTp = true
  end
  if not needTp then return not moved end
  local ok, err = teleportAnchor(box.anchor, x, y)
  if ok then
    box.x = x; box.y = y
    box._positionLogged = false
    if drift and not box._driftLogged then
      box._driftLogged = true
      S:logLine("UI: ghost label corrected player" .. tostring(box.pid)
        .. " to " .. tostring(x) .. "," .. tostring(y))
    elseif not drift then
      box._driftLogged = false
    end
    return true
  end
  if not box._positionLogged then
    box._positionLogged = true
    S:logLine("UI: ghost label update failed player" .. tostring(box.pid)
      .. " (" .. tostring(err) .. ")")
  end
  return false
end

-- Create the self label: BlankObstacle attached to the local hero at feet.
local function createSelfBox(key, text, hero, offsetY, fontSize)
  if not heroReady(hero) then return nil end
  local spawn = rawGlobal("SpawnObstacle")
  local create = rawGlobal("CreateTextBox")
  local attach = rawGlobal("Attach")
  local anchor, group, lastBad, lastErr
  local groups = { S.anchorGroup, "Combat_UI", "Standing" }
  for i = 1, #groups do
    local ok, res = pcall(spawn, {
      Name = "BlankObstacle", Group = groups[i], DestinationId = hero,
      Attach = true, OffsetX = 0, OffsetY = offsetY, TriggerOnSpawn = false,
    })
    if ok and validAnchor(res) then anchor = res; group = groups[i]; break end
    if not ok then lastErr = tostring(res) elseif lastBad == nil then lastBad = tostring(res) end
  end
  if anchor == nil then
    local why = lastErr and ("error=" .. lastErr) or ("invalid anchor id=" .. tostring(lastBad))
    logOnce("UI: SpawnObstacle failed for self label (" .. why .. "); log-only mode")
    return nil
  end
  if type(attach) == "function" then
    pcall(attach, { Id = anchor, DestinationId = hero, OffsetX = 0, OffsetY = offsetY })
  end
  local fs = tonumber(fontSize) or SELF_FONT_SIZE
  if not finite(fs) or fs <= 0 then fs = SELF_FONT_SIZE end
  local ok, res = pcall(create, {
    Id = anchor, Text = text, FontSize = fs, Color = pickColor(),
    Font = "AlegreyaSansSCBold", Justification = "CENTER",
    OffsetX = 0, OffsetY = 0,
    ShadowBlur = 0, ShadowColor = { 0, 0, 0, 255 }, ShadowOffset = { 0, 2 },
  })
  if not ok or (res == false) then
    releaseAnchor(anchor, true)
    local why = ok and ("returned " .. tostring(res)) or tostring(res)
    logOnce("UI: CreateTextBox failed for self label (" .. why .. "); log-only mode")
    return nil
  end
  S.labelWarned = false
  return { kind = "self", anchor = anchor, text = text, parent = hero,
    offsetY = offsetY, fontSize = fs, group = group, hasText = true }
end

-- Create a world-space ghost marker: BlankObstacle at (x, y) in the
-- Combat_UI_World layer (renders above world geometry, no collision, no
-- aggro, no projectile blocking; FX_Terrain/FX_Standing kept as fallbacks).
local function createGhostBox(key, text, x, y, fontSize, pid)
  local spawn = rawGlobal("SpawnObstacle")
  local create = rawGlobal("CreateTextBox")
  local anchor, group, lastBad, lastErr
  local groups = { "Combat_UI_World", "FX_Terrain", "FX_Standing" }
  for i = 1, #groups do
    local ok, res = pcall(spawn, {
      Name = "BlankObstacle", Group = groups[i],
      LocationX = x, LocationY = y, TriggerOnSpawn = false,
    })
    if ok and validAnchor(res) then anchor = res; group = groups[i]; break end
    if not ok then lastErr = tostring(res) elseif lastBad == nil then lastBad = tostring(res) end
  end
  if anchor == nil then
    if not S.ghostWarned then
      S.ghostWarned = true
      local why = lastErr and ("error=" .. lastErr) or ("invalid anchor id=" .. tostring(lastBad))
      S:logLine("UI: SpawnObstacle failed for ghost marker (" .. why .. "; world ghosts unavailable)")
    end
    return nil
  end
  local fs = tonumber(fontSize) or GHOST_FONT_SIZE
  if not finite(fs) or fs <= 0 then fs = GHOST_FONT_SIZE end
  local ok, res = pcall(create, {
    Id = anchor, Text = text, FontSize = fs,
    Color = pickGhostColor(),
    Font = "AlegreyaSansSCBold", Justification = "CENTER",
    OffsetX = 0, OffsetY = GHOST_OFFSET_Y,
    ShadowBlur = 0, ShadowColor = { 0, 0, 0, 255 }, ShadowOffset = { 0, 2 },
  })
  if not ok or (res == false) then
    releaseAnchor(anchor, true)
    if not S.ghostWarned then
      S.ghostWarned = true
      local why = ok and ("returned " .. tostring(res)) or tostring(res)
      S:logLine("UI: CreateTextBox failed for ghost marker (" .. why .. ")")
    end
    return nil
  end
  S.ghostWarned = false
  local box = { kind = "ghost", anchor = anchor, text = text,
    x = x, y = y, room = nil, fontSize = fs, group = group, hasText = true, pid = pid }
  verifyGhostAnchor(box, x, y, false)
  return box
end

local function ensureSelf(key, text, hero, offsetY, fontSize)
  local box = S.boxes[key]
  if box ~= nil and (box.kind ~= "self" or box.parent ~= hero) then
    destroyBox(box); S.boxes[key] = nil; box = nil
  end
  if box == nil then
    box = createSelfBox(key, text, hero, offsetY, fontSize)
    if box == nil then return nil end
    S.boxes[key] = box
    return box
  end
  if box.text ~= text then
    local modify = rawGlobal("ModifyTextBox")
    local done, why = false, "ModifyTextBox unavailable"
    if type(modify) == "function" then
      local ok, res = pcall(modify, { Id = box.anchor, Text = text })
      done = ok and res ~= false
      why = ok and ("returned " .. tostring(res)) or tostring(res)
    end
    if not done then
      destroyBox(box); S.boxes[key] = nil
      box = createSelfBox(key, text, hero, offsetY, fontSize)
      if box ~= nil then
        S.boxes[key] = box
        S:logLine("UI: ModifyTextBox failed for self label (" .. tostring(why) .. "); rebuilt")
      end
    else
      box.text = text
    end
  end
  return box
end

local function noteGhostCreated(box, pid, room)
  S:logLine("UI: ghost label created player" .. tostring(pid)
    .. " room=" .. tostring(room))
end

local function ensureGhost(key, text, x, y, room, fontSize, pid)
  local box = S.boxes[key]
  if box ~= nil and box.kind ~= "ghost" then
    destroyBox(box); S.boxes[key] = nil; box = nil
  end
  if box == nil then
    box = createGhostBox(key, text, x, y, fontSize, pid)
    if box == nil then return nil end
    box.room = room
    S.boxes[key] = box
    noteGhostCreated(box, pid, room)
    return box
  end
  -- Room changed under the same player id: rebuild marker in the new room.
  if box.room ~= room then
    destroyBox(box); S.boxes[key] = nil
    box = createGhostBox(key, text, x, y, fontSize, pid)
    if box == nil then return nil end
    box.room = room
    S.boxes[key] = box
    noteGhostCreated(box, pid, room)
    return box
  end
  if box.text ~= text then
    local modify = rawGlobal("ModifyTextBox")
    local done, why = false, "ModifyTextBox unavailable"
    if type(modify) == "function" then
      local ok, res = pcall(modify, { Id = box.anchor, Text = text })
      done = ok and res ~= false
      why = ok and ("returned " .. tostring(res)) or tostring(res)
    end
    if done then
      box.text = text
    else
      destroyBox(box); S.boxes[key] = nil
      box = createGhostBox(key, text, x, y, fontSize, pid)
      if box == nil then return nil end
      box.room = room
      S.boxes[key] = box
      S:logLine("UI: ModifyTextBox failed for ghost player" .. tostring(pid)
        .. " (" .. tostring(why) .. "); rebuilt")
      noteGhostCreated(box, pid, room)
    end
  end
  local moved = box.x == nil or box.y == nil
    or math.abs(box.x - x) > 0.5 or math.abs(box.y - y) > 0.5
  verifyGhostAnchor(box, x, y, moved)
  return box
end

local function updateLabels(players, ghostList)
  local state = netCall("state")
  local myRoom = localRoom()
  local hidden = isHiddenMap(myRoom)
  local canShow = S.installed and not S.suspended
    and (state == "hosting" or state == "connected")
    and myRoom ~= nil and not hidden
  S._visible = canShow
  S._mapName = myRoom
  S._hidden = hidden
  if not canShow then
    local had = S._canShow == true or next(S.boxes) ~= nil
    S:clearBoxes()
    S.heroWaitLogged = false
    if had and S._canShow == true then
      S:logLine("UI: labels hidden state=" .. tostring(state) .. " map=" .. tostring(myRoom))
    end
    S._canShow = false
    return
  end
  S._canShow = true
  local hero = heroId()
  if hero == nil then S:clearBoxes(); return end
  if not heroReady(hero) then
    S:clearBoxes()
    if not S.heroWaitLogged then
      S.heroWaitLogged = true
      S:logLine("UI: hero object not spawned yet, label creation deferred")
    end
    return
  end
  local wasWaiting = S.heroWaitLogged == true
  S.heroWaitLogged = false
  if wasWaiting then S:logLine("UI: hero object ready, labels enabled") end
  local selfId = netCall("peerId")
  if selfId == nil then selfId = 1 end
  local desired, order = {}, {}
  desired["self"] = { kind = "self", text = "player" .. tostring(selfId), offsetY = SELF_OFFSET_Y, fontSize = SELF_FONT_SIZE }
  order[#order + 1] = "self"

  local seenPid = {}
  if S.drawGhosts ~= false and type(ghostList) == "table" then
    for i = 1, #ghostList do
      local g = ghostList[i]
      if type(g) == "table" then
        local pid = g.playerId
        local x, y = tonumber(g.x), tonumber(g.y)
        if pid ~= nil and pid ~= selfId and not seenPid[pid] and finite(x) and finite(y) then
          local gRoom = g.room
          local roomOk = type(gRoom) == "string" and gRoom ~= ""
            and not isHiddenMap(gRoom) and gRoom == myRoom
          if g.stale == true then roomOk = false end
          if g.alive == false then roomOk = false end
          if S._hidden then roomOk = false end
          if roomOk then
            seenPid[pid] = true
            local key = "player:" .. tostring(pid)
            desired[key] = { kind = "ghost", text = "player" .. tostring(pid),
              x = x, y = y, room = g.room, fontSize = GHOST_FONT_SIZE, pid = pid }
            order[#order + 1] = key
          end
        end
      end
    end
  end

  -- Remove boxes that are no longer wanted (left / different room / dead).
  for key, box in pairs(S.boxes) do
    if desired[key] == nil then
      destroyBox(box)
      S.boxes[key] = nil
    end
  end

  -- Keep self first so player<selfId> always exists even if a ghost spawn fails.
  local d = desired["self"]
  if d ~= nil then ensureSelf("self", d.text, hero, d.offsetY, d.fontSize) end

  local world = 0
  local ghostKeys = {}
  for i = 1, #order do
    local key = order[i]
    if key ~= "self" then ghostKeys[#ghostKeys + 1] = key end
  end
  table.sort(ghostKeys)
  for i = 1, #ghostKeys do
    local key = ghostKeys[i]
    local gd = desired[key]
    local box = ensureGhost(key, gd.text, gd.x, gd.y, gd.room, gd.fontSize, gd.pid)
    if box ~= nil then world = world + 1 end
  end
  S.worldGhosts = world
end

local function buildHudText()
  local state = netCall("state") or "off"
  local rtt = netCall("rttMs")
  local players = netCall("players")
  local count = 0
  if type(players) == "table" then for _ in pairs(players) do count = count + 1 end end
  local st = syncCall("status")
  local roomBit = ""
  if type(st) == "table" then
    if type(st.hostRoom) == "string" and st.hostRoom ~= "" and st.sameRoom == false then
      roomBit = " | host:" .. st.hostRoom .. " you:" .. tostring(st.room or "?")
    end
  end
  local text = "HadesConnect [" .. tostring(state) .. "] RTT "
    .. (rtt ~= nil and (tostring(rtt) .. "ms") or "--")
    .. " | players " .. tostring(count) .. roomBit
  local last = S.logs[#S.logs]
  if last ~= nil then text = text .. " | " .. last end
  return text
end

function UI.install(net, sync, opts)
  if S.installed then UI.uninstall() end
  opts = type(opts) == "table" and opts or {}
  S.net = net; S.sync = sync; S.opts = opts
  S.logSink = opts.log
  S.refreshMs = tonumber(opts.refreshMs) or 250
  S.installed = true
  S.suspended = false
  S.lastRefresh = nil; S.lastNow = nil
  S.lastText = nil; S.currentText = nil
  S.boxes = {}; S.logs = {}; S.fallbackNow = 0
  S.labelWarned = false; S.worldGhosts = 0; S.ghostWarned = false
  S._canShow = false; S._visible = false; S._mapName = nil; S._hidden = false
  S.heroWaitLogged = false; S._tickWarned = false
  S.drawGhosts = opts.drawGhosts ~= false
  S.fakeGhost = opts.fakeGhost == true
  S.fakeT = 0
  S.fakeUntil = nil
  S.fakeExpired = false
  S.hasTextApi = labelsAvailable()
  S.degraded = not S.hasTextApi
  S._apiMissing = S.degraded
  if not S.hasTextApi then
    S:logLine("UI: CreateTextBox unavailable, running in log-only mode")
  end
  if type(net) == "table" and type(net.on) == "function" then
    pcall(net.on, net, "log", function(text)
      if not S.installed then return end
      S.logs[#S.logs + 1] = tostring(text)
      while #S.logs > 6 do table.remove(S.logs, 1) end
    end)
  end
  local hc = rawGlobal("HC")
  if type(hc) == "table" then hc.UIState = S end
  return true
end

local function fakeGhostList(now)
  local run = rawGlobal("CurrentRun")
  local hero = type(run) == "table" and run.Hero or nil
  local hx, hy = nil, nil
  if type(hero) == "table" then
    hx = tonumber(hero.X); hy = tonumber(hero.Y)
    if hx == nil or hy == nil then
      local ok, loc = pcall(rawGlobal("GetLocation"), { Id = hero.ObjectId })
      if ok and type(loc) == "table" then hx = tonumber(loc.X); hy = tonumber(loc.Y) end
    end
  end
  if hx == nil or hy == nil then return {} end
  local t = (tonumber(now) or 0) / 1000
  local x = hx + 120 + math.cos(t * 1.6) * 70
  local y = hy + math.sin(t * 1.6) * 90
  return { { playerId = 9, x = x, y = y, hp = 50, maxHp = 50, room = localRoom(), alive = true, _fake = true } }
end

-- Optional GhostView.lua handoff: while remote ghost markers are drawn by the
-- standalone module, UI keeps its self label but drops ghost boxes. Default
-- true preserves the 1.0.2-1.0.6 UI-only rendering path.
function UI.setGhostsEnabled(enabled)
  S.drawGhosts = enabled ~= false
  if not S.drawGhosts then
    for key, box in pairs(S.boxes) do
      if type(box) == "table" and box.kind == "ghost" then
        destroyBox(box)
        S.boxes[key] = nil
      end
    end
    S.worldGhosts = 0
    if S.installed then S.lastRefresh = nil end
  else
    if S.installed then S.lastRefresh = nil end
  end
  return true
end

function UI.suspend()
  if not S.installed then return false end
  pcall(function() S:clearBoxes() end)
  S.boxes = {}
  S.suspended = true
  S._canShow = false; S._visible = false
  S.lastRefresh = nil; S.lastNow = nil; S.lastText = nil; S.currentText = nil
  S.worldGhosts = 0; S.heroWaitLogged = false
  return true
end

function UI.resume(now)
  if not S.installed then return false end
  S.suspended = false
  S.lastRefresh = nil
  S.lastNow = tonumber(now) or S.lastNow
  S.currentText = nil
  if not refreshTextApi() then
    if next(S.boxes) ~= nil then S:clearBoxes() end
    S._canShow = false; S._visible = false; S.worldGhosts = 0
  end
  return true
end

function UI.tick(now)
  if not S.installed then return end
  if S.suspended then return end
  local t = tonumber(now) or nowMs()
  S.lastNow = t
  if S.lastRefresh ~= nil and (t - S.lastRefresh) < S.refreshMs then return end
  S.lastRefresh = t
  local text = buildHudText()
  if text ~= S.currentText then
    S.currentText = text
    S:logLine(text)
  end
  if not refreshTextApi() then
    if next(S.boxes) ~= nil then S:clearBoxes() end
    S._visible = false; S.worldGhosts = 0
    return
  end
  local ghostList = syncCall("getGhosts", t)
  if type(ghostList) ~= "table" then ghostList = {} end
  if S.fakeGhost then
    if S.fakeUntil == nil then S.fakeUntil = t + 10000 end
    if t >= S.fakeUntil then
      S.fakeGhost = false
      S.fakeExpired = true
      S:logLine("fakeGhost expired, cleaning up")
    else
      local fake = fakeGhostList(t)
      for i = 1, #fake do ghostList[#ghostList + 1] = fake[i] end
    end
  end
  local players = netCall("players")
  local ok, err = pcall(updateLabels, players, ghostList)
  if not ok then
    if not S._tickWarned then S._tickWarned = true; S:logLine("UI tick error: " .. tostring(err)) end
  end
end

function UI.uninstall()
  if not S.installed then return end
  S:clearBoxes()
  S.installed = false
  S.suspended = false
  S.net = nil; S.sync = nil; S.degraded = false; S.hasTextApi = false
  S.currentText = nil; S.lastRefresh = nil; S.logs = {}
  S._canShow = false; S._visible = false; S._mapName = nil; S._hidden = false
  S.heroWaitLogged = false; S._apiMissing = false
  local hc = rawGlobal("HC")
  if type(hc) == "table" and hc.UIState == S then hc.UIState = nil end
end

function UI.status()
  local n = 0
  for _ in pairs(S.boxes) do n = n + 1 end
  return {
    installed = S.installed, suspended = S.suspended == true, degraded = S.degraded,
    hasTextApi = S.hasTextApi == true, text = S.currentText,
    lastNow = S.lastNow, boxes = n, ghosts = S.worldGhosts or 0,
    visible = S._visible == true, mapName = S._mapName, hidden = S._hidden == true,
    fakeGhost = S.fakeGhost, drawGhosts = S.drawGhosts ~= false, logs = S.logs,
  }
end

return UI
