-- GhostView.lua - HadesConnect 1.0.7 optional world-space teammate view.
-- Standalone, removable module: renders each visible same-room teammate as a
-- world-space "player<pid>" label plus a world-space HP bar built from a
-- second BlankObstacle anchor and text box. Never attaches to the local hero
-- and never spawns units or touches CurrentRun.Hero.
--
-- Engine globals may be exposed late, or only through _G's __index
-- metatable (rawget returns nil). All lookups therefore resolve raw first
-- and fall back to a protected _G[name] read. Missing API is a pending
-- state (base UI kept, retried each update), never a permanent degradation.
-- Real call errors still degrade once, restore baseline UI labels and log.
-- After creating/moving an anchor the world location is read back through
-- GetLocation (when present) and a mismatching anchor is teleported back.
-- Unknown / invalid HP never renders an HP bar; dead / stale / other-room /
-- hidden-map / disconnected ghosts are removed on the same tick.
-- While actively rendering it asks UI.lua to stop drawing its own ghost
-- markers (self label stays in UI). With fakeGhost active it yields to UI.

local GhostView = {}
GhostView.version = "1.0.7"
GhostView.GROUPS = { "Combat_UI_World", "FX_Terrain", "FX_Standing" }
GhostView.MAX_LOGS = 20
GhostView.READBACK_TOL = 2.0
GhostView.READBACK_RETRY_MS = 350
GhostView.HP_RETRY_MS = 2000
GhostView.READBACK_MAX_FIX = 2

local GV = {}
GV.__index = GV

-- Resolve an engine global safely: raw table first, then normal lookup via
-- _G.__index (late-bound engine exposure). Never raises.
local function rawGlobal(name)
  local okRaw, v = pcall(rawget, _G, name)
  if okRaw and v ~= nil then return v end
  local ok, v2 = pcall(function() return _G[name] end)
  if ok then return v2 end
  return nil
end

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function validAnchor(id)
  -- Engine handles are positive finite numbers only (matches UI.lua protection).
  return finite(id) and id > 0
end

local function callMethod(obj, name, ...)
  if type(obj) ~= "table" then return false, nil end
  local fn = obj[name]
  if type(fn) ~= "function" then return false, nil end
  return pcall(fn, obj, ...)
end

local function nowOf(inst, nowMs)
  if finite(tonumber(nowMs)) then return tonumber(nowMs) end
  local rt = inst.rt
  if type(rt) == "table" and type(rt.nowFn) == "function" then
    local ok, v = pcall(rt.nowFn)
    if ok and finite(tonumber(v)) then return tonumber(v) end
  end
  local sync = inst.sync
  if type(sync) == "table" and finite(tonumber(sync.lastNow)) then return tonumber(sync.lastNow) end
  return inst.lastNow or 0
end

local function netState(inst)
  local net = inst.net
  if type(net) == "table" then
    local ok, st = callMethod(net, "state")
    if ok then return st end
  end
  return nil
end

local function peerId(inst)
  local ok, id = callMethod(inst.net, "peerId")
  if ok and id ~= nil then return id end
  local ok2, st = callMethod(inst.sync, "status")
  if ok2 and type(st) == "table" then return st.selfId or st.peerId end
  return nil
end

local function isHiddenMap(name)
  return type(name) == "string" and (name == "DeathArea" or name:sub(1, 9) == "DeathArea")
end

local function takeName(v)
  if type(v) == "string" and v ~= "" then return v end
  return nil
end

-- Same precedence as UI.lua: real GetMapName first, run room, sync status.
local function localRoom(inst)
  local rt = inst.rt
  local opts = type(rt) == "table" and rt.opts or nil
  local hades = type(opts) == "table" and type(opts.hades) == "table" and opts.hades or nil
  local fn = hades and hades.GetMapName or rawGlobal("GetMapName")
  if type(fn) == "function" then
    local ok, res = pcall(fn, {})
    local r = takeName(ok and res or nil)
    if r ~= nil then return r end
  end
  local run = rawGlobal("CurrentRun")
  if type(run) == "table" and type(run.CurrentRoom) == "table" and run.CurrentRoom.Name ~= nil then
    local r = takeName(tostring(run.CurrentRoom.Name))
    if r ~= nil then return r end
  end
  local ok, st = callMethod(inst.sync, "status")
  if ok and type(st) == "table" then
    return takeName(st.mapName) or takeName(st.room)
  end
  return nil
end

-- Original Color.* entries are engine colors (0-255 channels); pass them
-- through unchanged. Only when Color is absent use 0-255 literals.
local function pickColor(inst)
  local c = rawGlobal("Color")
  if type(c) == "table" then
    if inst.hpColor then
      if c.White ~= nil then return c.White end
      if c.Yellow ~= nil then return c.Yellow end
      if c.LightGold ~= nil then return c.LightGold end
    else
      if c.Cyan ~= nil then return c.Cyan end
      if c.White ~= nil then return c.White end
      if c.Yellow ~= nil then return c.Yellow end
    end
  end
  if inst.hpColor then return { 255, 255, 255, 255 } end
  return { 90, 235, 255, 255 }
end

local function pickBlack()
  local c = rawGlobal("Color")
  if type(c) == "table" and c.Black ~= nil then return c.Black end
  return nil
end

local function fmtNum(v)
  if v == math.floor(v) then return string.format("%d", v) end
  return string.format("%.1f", v)
end

local function validHp(hp, maxHp)
  return finite(hp) and finite(maxHp) and hp >= 0 and maxHp > 0 and hp <= maxHp
end

function GhostView.barText(hp, maxHp)
  if not validHp(hp, maxHp) then return nil end
  local frac = hp / maxHp
  if frac < 0 then frac = 0 elseif frac > 1 then frac = 1 end
  local filled = math.floor(frac * 10 + 0.0001)
  if filled < 0 then filled = 0 elseif filled > 10 then filled = 10 end
  local bar = string.rep("#", filled) .. string.rep("-", 10 - filled)
  return "HP [" .. bar .. "] " .. fmtNum(hp) .. "/" .. fmtNum(maxHp)
end

-- Which engine entry points exist right now. SpawnObstacle, CreateTextBox,
-- Destroy and Teleport are mandatory for rendering/moving/cleanup; the rest
-- are optional with safe fallbacks.
local function renderApiStatus()
  local missing = {}
  if type(rawGlobal("SpawnObstacle")) ~= "function" then missing[#missing + 1] = "SpawnObstacle" end
  if type(rawGlobal("CreateTextBox")) ~= "function" then missing[#missing + 1] = "CreateTextBox" end
  if type(rawGlobal("Destroy")) ~= "function" then missing[#missing + 1] = "Destroy" end
  if type(rawGlobal("Teleport")) ~= "function" then missing[#missing + 1] = "Teleport" end
  return missing
end

function GV:_log(text)
  local msg = tostring(text)
  self.logs[#self.logs + 1] = msg
  while #self.logs > GhostView.MAX_LOGS do table.remove(self.logs, 1) end
  local sink = self.logSink
  if type(sink) == "function" then pcall(sink, "ghostView: " .. msg) end
end

-- Spawn a collision-free world-space BlankObstacle (never attached).
local function spawnAnchor(x, y)
  local spawn = rawGlobal("SpawnObstacle")
  if type(spawn) ~= "function" then return nil, nil, "SpawnObstacle missing" end
  local lastErr = nil
  for i = 1, #GhostView.GROUPS do
    local group = GhostView.GROUPS[i]
    local ok, res = pcall(spawn, {
      Name = "BlankObstacle", Group = group,
      LocationX = x, LocationY = y, TriggerOnSpawn = false,
    })
    if ok and validAnchor(res) then return res, group end
    if ok then lastErr = "invalid anchor " .. tostring(res)
    else lastErr = tostring(res) end
  end
  return nil, nil, lastErr or "SpawnObstacle returned no anchor"
end

local function destroyAnchor(anchor)
  if anchor == nil then return end
  local dt = rawGlobal("DestroyTextBox")
  if type(dt) == "function" then pcall(dt, { Id = anchor }) end
  local destroy = rawGlobal("Destroy")
  if type(destroy) == "function" then pcall(destroy, { Id = anchor }) end
end

local function placeAnchor(anchor, x, y)
  local tp = rawGlobal("Teleport")
  if type(tp) ~= "function" then return false, "Teleport missing" end
  local ok, res = pcall(tp, { Id = anchor, OffsetX = x, OffsetY = y })
  if not ok then return false, tostring(res) end
  if res == false then return false, "Teleport returned false" end
  return true, nil
end

local function createAnchorWithText(x, y, text, fontSize, color, offsetY)
  local anchor, group, err = spawnAnchor(x, y)
  if anchor == nil then return nil, err end
  -- Original RoomEvents.lua:219/229 pattern: SpawnObstacle(BlankObstacle)
  -- followed by Teleport{Id, OffsetX, OffsetY} for world placement.
  local placed, perr = placeAnchor(anchor, x, y)
  if not placed then destroyAnchor(anchor); return nil, "place failed: " .. tostring(perr) end
  local create = rawGlobal("CreateTextBox")
  if type(create) ~= "function" then destroyAnchor(anchor); return nil, "CreateTextBox missing" end
  local args = {
    Id = anchor, Text = text, FontSize = fontSize, Color = color,
    Font = "AlegreyaSansSCExtraBold", Justification = "CENTER",
    OffsetX = 0, OffsetY = offsetY,
    ShadowBlur = 0, ShadowOffset = { 0, 2 }, AutoSetDataProperties = false,
  }
  local black = pickBlack()
  if black ~= nil then
    args.OutlineThickness = 2
    args.OutlineColor = black
    args.ShadowColor = black
  end
  local ok, res = pcall(create, args)
  if not ok or res == false then
    destroyAnchor(anchor)
    return nil, tostring(res)
  end
  return {
    anchor = anchor, group = group, x = x, y = y, text = text,
    fontSize = fontSize, offsetY = offsetY, verifyAt = 0, fixes = 0,
  }
end

local function removeBox(box)
  if type(box) ~= "table" then return end
  local dt = rawGlobal("DestroyTextBox")
  if type(dt) == "function" then pcall(dt, { Id = box.anchor }) end
  local destroy = rawGlobal("Destroy")
  if type(destroy) == "function" then pcall(destroy, { Id = box.anchor }) end
end

function GV:_clearBoxesReason(reason)
  local n = 0
  for pid, entry in pairs(self.boxes) do
    if type(entry) == "table" then
      removeBox(entry.label)
      removeBox(entry.hp)
      n = n + 1
    end
    self.boxes[pid] = nil
  end
  self.ghostCount = 0
  self.hpCount = 0
  if n > 0 and reason ~= nil then
    self:_log("cleared " .. tostring(n) .. " marker(s) reason=" .. tostring(reason))
  end
  return n
end

function GV:clearBoxes()
  return self:_clearBoxesReason(nil)
end

function GV:_setText(box, text)
  if type(box) ~= "table" or box.text == text then return true end
  local modify = rawGlobal("ModifyTextBox")
  local done = false
  if type(modify) == "function" then
    local ok, res = pcall(modify, { Id = box.anchor, Text = text })
    done = ok and res ~= false
  end
  if done then box.text = text end
  return done
end

-- Move an anchor to world x,y. Returns true on success (or unchanged),
-- false plus error text when Teleport fails.
function GV:_move(box, x, y)
  if type(box) ~= "table" then return true, nil end
  if box.x == x and box.y == y and not box.forceMove then return true, nil end
  box.forceMove = nil
  local ok, err = placeAnchor(box.anchor, x, y)
  if not ok then return false, err end
  box.x = x; box.y = y
  -- Keep the existing verifyAt schedule: moving must not force a per-tick readback.
  return true, nil
end

-- Read the anchor's real world position back from the engine (optional API).
local function readLocation(anchor)
  local fn = rawGlobal("GetLocation")
  if type(fn) ~= "function" then return nil end
  local ok, res = pcall(fn, { Id = anchor })
  if not ok or type(res) ~= "table" then return nil end
  local x = tonumber(res.X or res.x)
  local y = tonumber(res.Y or res.y)
  if finite(x) and finite(y) then return x, y end
  return nil
end

-- Readback correction: if the engine reports the anchor somewhere else than
-- the desired world position, teleport it back (bounded retries per anchor so
-- an engine that reports unrelated coordinates can never cause a log storm).
function GV:_verifyBox(box, pid, room, now)
  if type(box) ~= "table" or box.verifyOff then return end
  if finite(now) and finite(box.verifyAt) and now < box.verifyAt then return end
  box.verifyAt = (finite(now) and now or 0) + GhostView.READBACK_RETRY_MS
  local rx, ry = readLocation(box.anchor)
  if rx == nil then return end
  local wx, wy = box.x or 0, box.y or 0
  if math.abs(rx - wx) <= GhostView.READBACK_TOL and math.abs(ry - wy) <= GhostView.READBACK_TOL then
    box.fixes = 0
    return
  end
  if (box.fixes or 0) >= GhostView.READBACK_MAX_FIX then
    box.verifyOff = true
    self:_log("readback mismatch persists pid=" .. tostring(pid) .. " room=" .. tostring(room)
      .. " want=" .. fmtNum(wx) .. "," .. fmtNum(wy) .. " read=" .. fmtNum(rx) .. "," .. fmtNum(ry)
      .. "; correction stopped")
    return
  end
  box.fixes = (box.fixes or 0) + 1
  local ok, err = placeAnchor(box.anchor, wx, wy)
  if ok then
    self:_log("corrected pid=" .. tostring(pid) .. " room=" .. tostring(room)
      .. " anchor=" .. tostring(box.anchor) .. " want=" .. fmtNum(wx) .. "," .. fmtNum(wy)
      .. " read=" .. fmtNum(rx) .. "," .. fmtNum(ry) .. " attempt=" .. tostring(box.fixes))
  else
    self:_log("correction failed pid=" .. tostring(pid) .. " room=" .. tostring(room)
      .. " anchor=" .. tostring(box.anchor) .. " err=" .. tostring(err))
  end
end

function GV:_createLabel(pid, x, y, room)
  local color = pickColor(self)
  local box, err = createAnchorWithText(x, y, "player" .. tostring(pid), 22, color, -46)
  if box == nil then return nil, err end
  box.room = room
  return box
end

function GV:_createHp(x, y, hp, maxHp)
  local text = GhostView.barText(hp, maxHp)
  if text == nil then return nil end
  self.hpColor = true
  local color = pickColor(self)
  self.hpColor = false
  local box, err = createAnchorWithText(x, y, text, 16, color, -24)
  if box == nil then return nil, err end
  box.hp = hp; box.maxHp = maxHp
  return box, nil
end

function GV:_warnOnce(key, text)
  self._warned = self._warned or {}
  if self._warned[key] then return end
  self._warned[key] = true
  self:_log(text)
end

function GV:_renderGhost(pid, g, x, y, room, now)
  if self.degraded then return nil end
  local entry = self.boxes[pid]
  if type(entry) == "table" and entry.room ~= room then
    removeBox(entry.label); removeBox(entry.hp)
    self.boxes[pid] = nil; entry = nil
    self:_log("removed pid=" .. tostring(pid) .. " reason=room-change")
  end
  local created = false
  if entry == nil then
    local label, err = self:_createLabel(pid, x, y, room)
    if label == nil then
      self:_degrade("render-unavailable", "pid=" .. tostring(pid) .. " room=" .. tostring(room)
        .. " at " .. fmtNum(x) .. "," .. fmtNum(y) .. " label create failed: " .. tostring(err))
      return nil
    end
    entry = { pid = pid, room = room, label = label, hp = nil }
    self.boxes[pid] = entry
    created = true
  else
    self:_setText(entry.label, "player" .. tostring(pid))
    local moved, mErr = self:_move(entry.label, x, y)
    if not moved then
      self:_degrade("render-unavailable", "pid=" .. tostring(pid) .. " room=" .. tostring(room)
        .. " label move failed: " .. tostring(mErr))
      return nil
    end
  end
  local hp, maxHp = tonumber(g.hp), tonumber(g.maxHp)
  local hpState = "none"
  local nowMs = finite(now) and now or 0
  -- HP creation failures are retried on a per-teammate cooldown (default 2s)
  -- instead of create/destroy churn every tick. Label following stays active.
  local function hpCreateFailed(reason)
    entry.hpRetryAt = nowMs + GhostView.HP_RETRY_MS
    entry.hpFailed = true
    hpState = "failed"
    self:_log("hp create failed pid=" .. tostring(pid) .. " room=" .. tostring(room)
      .. " reason=" .. tostring(reason) .. "; retry in " .. tostring(GhostView.HP_RETRY_MS) .. "ms")
  end
  local function hpCreated(box)
    entry.hp = box
    entry.hpRetryAt = nil
    hpState = "ok"
    if entry.hpFailed then
      entry.hpFailed = false
      self:_log("hp create recovered pid=" .. tostring(pid) .. " room=" .. tostring(room))
    end
  end
  if validHp(hp, maxHp) then
    if entry.hp == nil then
      if entry.hpRetryAt == nil or nowMs >= entry.hpRetryAt then
        entry.hpRetryAt = nil
        local box, hpErr = self:_createHp(x, y, hp, maxHp)
        if box == nil then hpCreateFailed(hpErr or "CreateTextBox failed")
        else hpCreated(box) end
      else
        hpState = "failed"
      end
    else
      local text = GhostView.barText(hp, maxHp)
      if text ~= nil and entry.hp.text ~= text then
        if not self:_setText(entry.hp, text) then
          removeBox(entry.hp)
          entry.hp = nil
          if entry.hpRetryAt == nil or nowMs >= entry.hpRetryAt then
            entry.hpRetryAt = nil
            local box, hpErr = self:_createHp(x, y, hp, maxHp)
            if box == nil then hpCreateFailed(hpErr or "CreateTextBox failed")
            else hpCreated(box) end
          else
            hpState = "failed"
          end
        else
          entry.hp.hp = hp; entry.hp.maxHp = maxHp
        end
      end
      if entry.hp ~= nil then
        local moved, mErr = self:_move(entry.hp, x, y)
        if not moved then
          self:_degrade("render-unavailable", "pid=" .. tostring(pid) .. " room=" .. tostring(room)
            .. " hp move failed: " .. tostring(mErr))
          return nil
        end
        if hpState == "none" then hpState = "ok" end
      end
    end
  else
    -- Unknown / invalid HP: never fabricate a bar.
    if entry.hp ~= nil then removeBox(entry.hp); entry.hp = nil end
    entry.hpRetryAt = nil
    entry.hpFailed = false
  end
  if created then
    self:_log("created pid=" .. tostring(pid) .. " room=" .. tostring(room)
      .. " x=" .. fmtNum(x) .. " y=" .. fmtNum(y) .. " label=ok hp=" .. hpState)
  end
  return entry
end

function GV:_syncUiSuppression(wantSuppress)
  local ui = self.ui
  if type(ui) ~= "table" or type(ui.setGhostsEnabled) ~= "function" then return false end
  if wantSuppress and not self.uiSuppressed then
    local ok, res = pcall(ui.setGhostsEnabled, false)
    if ok and res ~= false then self.uiSuppressed = true; self.uiToggled = true end
  elseif not wantSuppress and self.uiSuppressed then
    local ok, res = pcall(ui.setGhostsEnabled, true)
    if ok and res ~= false then self.uiSuppressed = false end
  end
  return self.uiSuppressed
end

-- Permanent safe fallback for this session: drop GhostView's markers and
-- restore baseline UI ghost labels. Retried only via reinstall so partial
-- rendering can never keep duplicate or missing labels.
function GV:_degrade(reason, err)
  if self.degraded then return end
  local why = tostring(reason or "render-error")
  self.degraded = true
  self.degradeReason = why
  self.visible = false
  self.hidden = false
  self.noData = false
  self.fakeDeferred = false
  self.pendingApi = false
  self.reason = why
  pcall(self._clearBoxesReason, self, nil)
  self:_syncUiSuppression(false)
  local msg = "ghostView degraded (" .. why .. ")"
  if err ~= nil then msg = msg .. ": " .. tostring(err) end
  msg = msg .. "; base UI ghost labels restored"
  pcall(self._warnOnce, self, "degrade:" .. why, msg)
end

function GV:_uiFakeGhostActive()
  local ok, st = callMethod(self.ui, "status")
  return ok and type(st) == "table" and st.fakeGhost == true
end

function GV:_clearForHidden(reason)
  self:_clearBoxesReason(nil)
  self.visible = false
  self.hidden = reason == "hidden"
  self.reason = reason
end

-- Clear markers, hand UI ghost labels back to baseline and leave any pending
-- state. Used for offline / no-map / hidden when nothing should be drawn.
function GV:_restoreUiAndClear(reason)
  local n = self:_clearBoxesReason(reason ~= "hidden" and reason or nil)
  self:_syncUiSuppression(false)
  self.visible = false
  self.hidden = reason == "hidden"
  self.reason = reason
  if self.pendingApi then
    self.pendingApi = false
    self._pendingKey = nil
  end
  return n
end

function GV:_updateInner(nowMs)
  if self.closed then return false end
  if self.suspended then return false end
  local now = nowOf(self, nowMs)
  self.lastNow = now

  -- fakeGhost compatibility: while UI's fake ghost is active let UI draw all
  -- ghosts (including the fake one) and stay out of its way.
  if self:_uiFakeGhostActive() then
    if self.uiSuppressed then self:_syncUiSuppression(false) end
    self.fakeDeferred = true
    self.pendingApi = false
    self:_clearForHidden("fakeGhost")
    return true
  end
  self.fakeDeferred = false

  local state = netState(self)
  if state ~= "hosting" and state ~= "connected" then
    self:_restoreUiAndClear("offline")
    return true
  end
  local myRoom = localRoom(self)
  if myRoom == nil then
    self:_restoreUiAndClear("no-map")
    return true
  end
  if isHiddenMap(myRoom) then
    self:_restoreUiAndClear("hidden")
    return true
  end
  self.hidden = false
  self.mapName = myRoom

  -- Engine API availability: late/__index-bound APIs are a pending state,
  -- not a failure. Baseline UI stays in charge while waiting.
  local missing = renderApiStatus()
  if #missing > 0 then
    local key = table.concat(missing, ",")
    self:_clearBoxesReason("api-pending")
    self:_syncUiSuppression(false)
    self.visible = false
    self.noData = false
    self.pendingApi = true
    self.apiMissing = missing
    self.reason = "api-pending"
    if self._pendingKey ~= key then
      self._pendingKey = key
      self:_log("render API pending (missing: " .. key .. "); waiting, base UI kept")
    end
    return true
  end
  if self.pendingApi then
    self.pendingApi = false
    self.apiMissing = nil
    self._pendingKey = nil
    self:_log("render API available; rendering world markers")
  end
  self.apiMissing = nil
  self._pendingKey = nil

  if not self:_syncUiSuppression(true) then
    self:_degrade("ui-suppress-failed")
    return false
  end
  self.visible = true
  self.reason = "ok"

  local okG, ghostList = callMethod(self.sync, "getGhosts", now)
  if not okG or type(ghostList) ~= "table" then
    -- No sync data available: hide rather than reusing stale labels.
    self:_clearBoxesReason("no-data")
    self.reason = "no-data"
    self.noData = true
    return true
  end
  self.noData = false
  local selfPid = peerId(self)
  local desired, order = {}, {}
  for i = 1, #ghostList do
    local g = ghostList[i]
    if type(g) == "table" then
      local pid = g.playerId
      local x, y = tonumber(g.x), tonumber(g.y)
      local room = g.room
      local okRoom = type(room) == "string" and room ~= "" and not isHiddenMap(room) and room == myRoom
      if pid ~= nil and pid ~= selfPid and not desired[pid]
        and finite(x) and finite(y) and okRoom
        and g.stale ~= true and g.alive ~= false then
        desired[pid] = { g = g, x = x, y = y, room = room }
        order[#order + 1] = pid
      end
    end
  end

  for pid, entry in pairs(self.boxes) do
    if desired[pid] == nil then
      removeBox(entry.label); removeBox(entry.hp)
      self.boxes[pid] = nil
      self:_log("removed pid=" .. tostring(pid) .. " reason=other-room-or-stale")
    end
  end

  table.sort(order, function(a, b) return tostring(a) < tostring(b) end)
  local ghosts, hps = 0, 0
  for i = 1, #order do
    local pid = order[i]
    local d = desired[pid]
    local entry = self:_renderGhost(pid, d.g, d.x, d.y, d.room, now)
    if self.degraded then break end
    if entry ~= nil then
      ghosts = ghosts + 1
      if entry.hp ~= nil then hps = hps + 1 end
    end
  end
  if self.degraded then
    self.ghostCount = 0
    self.hpCount = 0
    return false
  end
  -- Readback correction pass for every live anchor (label + HP bar).
  for pid, entry in pairs(self.boxes) do
    if entry.label ~= nil then self:_verifyBox(entry.label, pid, entry.room, now) end
    if entry.hp ~= nil then self:_verifyBox(entry.hp, pid, entry.room, now) end
  end
  self.ghostCount = ghosts
  self.hpCount = hps
  return true
end

-- Public update: never lets a render/update error leave baseline UI ghost
-- labels suppressed. Any unexpected error degrades to UI's own labels.
function GV:update(nowMs)
  if self.closed then return false end
  if self.suspended then return false end
  if self.degraded then
    if self.uiSuppressed then self:_syncUiSuppression(false) end
    self.visible = false
    self.hidden = false
    self.noData = false
    self.reason = self.degradeReason or "degraded"
    return false
  end
  local ok, res = pcall(self._updateInner, self, nowMs)
  if not ok then
    self:_degrade("update-error", res)
    return false
  end
  return res == true
end

function GV:suspend()
  if self.closed then return false end
  self:clearBoxes()
  self.suspended = true
  self.visible = false
  self.reason = "suspended"
  return true
end

function GV:resume(nowMs)
  if self.closed then return false end
  self.suspended = false
  self.visible = false
  if finite(tonumber(nowMs)) then self.lastNow = tonumber(nowMs) end
  return true
end

function GV:close()
  if self.closed then return false end
  self:clearBoxes()
  self:_syncUiSuppression(false)
  self.closed = true
  self.suspended = false
  self.visible = false
  self.reason = "closed"
  if type(self.rt) == "table" and self.rt.ghostView == self then self.rt.ghostView = nil end
  return true
end

function GV:status()
  local list = {}
  for pid, entry in pairs(self.boxes) do
    list[#list + 1] = {
      pid = pid,
      room = entry.room,
      label = entry.label and entry.label.text or nil,
      labelAnchor = entry.label and entry.label.anchor or nil,
      x = entry.label and entry.label.x or nil,
      y = entry.label and entry.label.y or nil,
      group = entry.label and entry.label.group or nil,
      hp = entry.hp and entry.hp.hp or nil,
      maxHp = entry.hp and entry.hp.maxHp or nil,
      hpText = entry.hp and entry.hp.text or nil,
      hpAnchor = entry.hp and entry.hp.anchor or nil,
      hasHp = entry.hp ~= nil,
    }
  end
  table.sort(list, function(a, b) return tostring(a.pid) < tostring(b.pid) end)
  local labelCount, hpBars = 0, 0
  for pid, entry in pairs(self.boxes) do
    if entry.label ~= nil then labelCount = labelCount + 1 end
    if entry.hp ~= nil then hpBars = hpBars + 1 end
  end
  return {
    installed = self.installed == true,
    closed = self.closed == true,
    version = GhostView.version,
    suspended = self.suspended == true,
    visible = self.visible == true,
    hidden = self.hidden == true,
    mapName = self.mapName,
    reason = self.reason,
    ghosts = labelCount,
    hpBars = hpBars,
    boxes = labelCount + hpBars,
    entries = list,
    fakeDeferred = self.fakeDeferred == true,
    uiSuppressed = self.uiSuppressed == true,
    noData = self.noData == true,
    pendingApi = self.pendingApi == true,
    apiMissing = self.apiMissing and table.concat(self.apiMissing, ",") or nil,
    degraded = self.degraded == true,
    degradeReason = self.degradeReason,
    logs = self.logs,
  }
end

function GV:on(name, fn)
  if type(fn) ~= "function" then return false end
  local list = self.listeners[name]
  if list == nil then list = {}; self.listeners[name] = list end
  list[#list + 1] = fn
  return true
end

function GV:emit(name, ...)
  local list = self.listeners and self.listeners[name]
  if type(list) ~= "table" then return end
  local args = table.pack(...)
  for i = 1, #list do
    pcall(list[i], table.unpack(args, 1, args.n))
  end
end

function GhostView.new(rt, opts)
  local self = setmetatable({}, GV)
  self.rt = rt
  self.net = type(rt) == "table" and rt.net or nil
  self.sync = type(rt) == "table" and rt.sync or nil
  self.ui = type(rt) == "table" and rt.ui or nil
  self.cfg = type(rt) == "table" and rt.cfg or {}
  self.logSink = type(rt) == "table" and rt.log or nil
  self.boxes = {}
  self.logs = {}
  self.listeners = {}
  self.lastNow = nil
  self.installed = true
  self.closed = false
  self.suspended = false
  self.visible = false
  self.hidden = false
  self.reason = "init"
  self.mapName = nil
  self.ghostCount = 0
  self.hpCount = 0
  self.uiSuppressed = false
  self.uiToggled = false
  self.fakeDeferred = false
  self.noData = false
  self.pendingApi = false
  self.apiMissing = nil
  self.degraded = false
  self.degradeReason = nil
  return self
end

function GhostView.install(rt)
  if type(rt) ~= "table" then error("GhostView.install: rt must be a table", 0) end
  if type(rt.net) ~= "table" then error("GhostView.install: rt.net missing", 0) end
  if type(rt.sync) ~= "table" then error("GhostView.install: rt.sync missing", 0) end
  if type(rt.ui) ~= "table" or type(rt.ui.setGhostsEnabled) ~= "function" then
    error("GhostView.install: UI.setGhostsEnabled missing (incompatible UI.lua)", 0)
  end
  if type(rt.ghostView) == "table" and type(rt.ghostView.close) == "function" then
    pcall(rt.ghostView.close, rt.ghostView)
  end
  local inst = GhostView.new(rt)
  rt.ghostView = inst
  if type(rt.log) == "function" then pcall(rt.log, "ghostView: installed version=" .. GhostView.version) end
  return inst
end

return GhostView
