-- GhostView.lua - HadesConnect beta 1.0.7 optional world-space teammate view.
-- Standalone, removable module: renders each visible same-room teammate as a
-- world-space "player<pid>" label plus a world-space HP bar built from a
-- second BlankObstacle anchor and text box. Never attaches to the local hero.
-- Unknown / invalid HP never renders an HP bar; dead / stale / other-room /
-- hidden-map / disconnected ghosts are removed on the same tick.
-- While active it asks UI.lua to stop drawing its own ghost markers (self
-- label stays in UI). When fakeGhost is active it yields to UI so the old
-- fake ghost debug path keeps working. All globals are read via rawget; no
-- new globals are created.

local GhostView = {}
GhostView.version = "1.0.7"
GhostView.GROUPS = { "Combat_UI_World", "FX_Terrain", "FX_Standing" }
GhostView.MAX_LOGS = 20

local GV = {}
GV.__index = GV

local function rawGlobal(name)
  local ok, v = pcall(function() return rawget(_G, name) end)
  if ok then return v end
  return rawget(_G, name)
end

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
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

local function pickColor(inst)
  local c = rawGlobal("Color")
  if type(c) == "table" then
    if inst.hpColor then
      if c.White ~= nil then return c.White end
      if c.Yellow ~= nil then return c.Yellow end
    else
      if c.Cyan ~= nil then return c.Cyan end
      if c.Yellow ~= nil then return c.Yellow end
    end
  end
  if inst.hpColor then return { 1, 1, 1, 1 } end
  return { 0.75, 0.95, 1, 1 }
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
  if type(spawn) ~= "function" then return nil, nil end
  for i = 1, #GhostView.GROUPS do
    local group = GhostView.GROUPS[i]
    local ok, res = pcall(spawn, {
      Name = "BlankObstacle", Group = group,
      LocationX = x, LocationY = y, TriggerOnSpawn = false,
    })
    if ok and res ~= nil and res ~= false then return res, group end
  end
  return nil, nil
end

local function destroyAnchor(anchor)
  if anchor == nil then return end
  local dt = rawGlobal("DestroyTextBox")
  if type(dt) == "function" then pcall(dt, { Id = anchor }) end
  local destroy = rawGlobal("Destroy")
  if type(destroy) == "function" then pcall(destroy, { Id = anchor }) end
end

local function createAnchorWithText(x, y, text, fontSize, color, offsetY)
  local anchor, group = spawnAnchor(x, y)
  if anchor == nil then return nil end
  local create = rawGlobal("CreateTextBox")
  if type(create) ~= "function" then destroyAnchor(anchor); return nil end
  local ok, res = pcall(create, {
    Id = anchor, Text = text, FontSize = fontSize, Color = color,
    Font = "AlegreyaSansSCBold", Justification = "CENTER",
    OffsetX = 0, OffsetY = offsetY,
    ShadowBlur = 0, ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 },
  })
  if not ok or res == false then destroyAnchor(anchor); return nil end
  return { anchor = anchor, group = group, x = x, y = y, text = text,
    fontSize = fontSize, offsetY = offsetY }
end

local function removeBox(box)
  if type(box) ~= "table" then return end
  local dt = rawGlobal("DestroyTextBox")
  if type(dt) == "function" then pcall(dt, { Id = box.anchor }) end
  local destroy = rawGlobal("Destroy")
  if type(destroy) == "function" then pcall(destroy, { Id = box.anchor }) end
end

function GV:clearBoxes()
  for pid, entry in pairs(self.boxes) do
    if type(entry) == "table" then
      removeBox(entry.label)
      removeBox(entry.hp)
    end
    self.boxes[pid] = nil
  end
  self.ghostCount = 0
  self.hpCount = 0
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

function GV:_move(box, x, y)
  if type(box) ~= "table" then return end
  if math.abs((box.x or 0) - x) <= 0.5 and math.abs((box.y or 0) - y) <= 0.5 then return end
  local tp = rawGlobal("Teleport")
  if type(tp) ~= "function" then return end
  local ok, res = pcall(tp, { Id = box.anchor, OffsetX = x, OffsetY = y })
  if ok and res ~= false then box.x = x; box.y = y end
end

function GV:_createLabel(pid, x, y, room)
  local color = pickColor(self)
  local box = createAnchorWithText(x, y, "player" .. tostring(pid), 12, color, -46)
  if box == nil then return nil end
  box.room = room
  return box
end

function GV:_createHp(x, y, hp, maxHp)
  local text = GhostView.barText(hp, maxHp)
  if text == nil then return nil end
  self.hpColor = true
  local color = pickColor(self)
  self.hpColor = false
  local box = createAnchorWithText(x, y, text, 11, color, -24)
  if box == nil then return nil end
  box.hp = hp; box.maxHp = maxHp
  return box
end

function GV:_warnOnce(key, text)
  self._warned = self._warned or {}
  if self._warned[key] then return end
  self._warned[key] = true
  self:_log(text)
end

function GV:_renderGhost(pid, g, x, y, room)
  if self.degraded then return nil end
  local entry = self.boxes[pid]
  if type(entry) == "table" and entry.room ~= room then
    removeBox(entry.label); removeBox(entry.hp)
    self.boxes[pid] = nil; entry = nil
  end
  if entry == nil then
    local label = self:_createLabel(pid, x, y, room)
    if label == nil then
      -- Rendering API unavailable/error: hand labels back to baseline UI
      -- instead of leaving UI ghost drawing suppressed with nothing drawn.
      self:_degrade("render-unavailable")
      return nil
    end
    entry = { pid = pid, room = room, label = label, hp = nil }
    self.boxes[pid] = entry
  else
    self:_setText(entry.label, "player" .. tostring(pid))
    self:_move(entry.label, x, y)
  end
  local hp, maxHp = tonumber(g.hp), tonumber(g.maxHp)
  if validHp(hp, maxHp) then
    if entry.hp == nil then
      entry.hp = self:_createHp(x, y, hp, maxHp)
      if entry.hp == nil then
        self:_warnOnce("hp", "CreateTextBox failed for HP bar")
      end
    else
      local text = GhostView.barText(hp, maxHp)
      if text ~= nil and entry.hp.text ~= text then
        if not self:_setText(entry.hp, text) then
          removeBox(entry.hp)
          entry.hp = self:_createHp(x, y, hp, maxHp)
        else
          entry.hp.hp = hp; entry.hp.maxHp = maxHp
        end
      end
      self:_move(entry.hp, x, y)
    end
  else
    -- Unknown / invalid HP: never fabricate a bar.
    if entry.hp ~= nil then removeBox(entry.hp); entry.hp = nil end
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
  self.reason = why
  pcall(self.clearBoxes, self)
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
  self:clearBoxes()
  self.visible = false
  self.hidden = reason == "hidden"
  self.reason = reason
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
    self:_clearForHidden("fakeGhost")
    return true
  end
  self.fakeDeferred = false
  if not self:_syncUiSuppression(true) then
    self:_degrade("ui-suppress-failed")
    return false
  end

  local state = netState(self)
  if state ~= "hosting" and state ~= "connected" then
    self:_clearForHidden("offline")
    return true
  end
  local myRoom = localRoom(self)
  if myRoom == nil then
    self:_clearForHidden("no-map")
    return true
  end
  if isHiddenMap(myRoom) then
    self.hidden = true
    self:_clearForHidden("hidden")
    return true
  end
  self.hidden = false
  self.visible = true
  self.mapName = myRoom
  self.reason = "ok"

  local okG, ghostList = callMethod(self.sync, "getGhosts", now)
  if not okG or type(ghostList) ~= "table" then
    -- No sync data available: hide rather than reusing stale labels.
    self:clearBoxes()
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
    end
  end

  table.sort(order, function(a, b) return tostring(a) < tostring(b) end)
  local ghosts, hps = 0, 0
  for i = 1, #order do
    local pid = order[i]
    local d = desired[pid]
    local entry = self:_renderGhost(pid, d.g, d.x, d.y, d.room)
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
