-- UI.lua - HadesConnect beta 1.0.1 minimal in-world player labels.
-- Pure Lua 5.2. API: UI.install(net, sync, opts) / UI.uninstall() / UI.tick(now).
--
-- Design notes:
--  * The old HUD created/destroyed a text box every 250ms and attached it directly
--    to the hero, which made a white text flash under the player's feet and spammed
--    hades_connect.log. Now each label lives on its own BlankObstacle anchor,
--    text changes go through ModifyTextBox, and the status line is written to the
--    log only when it actually changes.
--  * Labels are deliberately terse: "player1" (host/self id 1) and "player2"
--    (client id 2, or a remote ghost's playerId).
--  * Every game API call is pcall-guarded + existence-checked.

local UI = {}
UI.version = "1.0.1"

local S = {
  installed = false, net = nil, sync = nil, opts = {}, refreshMs = 250,
  lastRefresh = nil, lastNow = nil, lastText = nil, currentText = "",
  hasTextApi = false, degraded = false, boxes = {}, logs = {},
  fallbackNow = 0, logSink = nil, labelWarned = false, anchorGroup = "Combat_UI_World",
}

local function hcLog(msg)
  local hc = rawget(_G, "HC")
  if type(hc) == "table" and type(hc.Log) == "function" then
    pcall(hc.Log, "[HadesConnect][UI] " .. tostring(msg))
  end
end

local function emitLog(msg)
  if type(S.logSink) == "function" then
    local ok = pcall(S.logSink, msg)
    if ok then return end
  end
  hcLog(msg)
end

local function nowMs(now)
  local n = tonumber(now)
  if n ~= nil and n == n then return n end
  local hc = rawget(_G, "HC")
  if type(hc) == "table" and type(hc.NetTime) == "function" then
    local ok, v = pcall(hc.NetTime)
    if ok and type(v) == "number" then return v end
  end
  S.fallbackNow = (S.fallbackNow or 0) + (S.refreshMs or 250)
  return S.fallbackNow
end

local function netCall(method, ...)
  local net = S.net
  if type(net) ~= "table" or type(net[method]) ~= "function" then return nil end
  local r = table.pack(pcall(net[method], net, ...))
  if r[1] then return r[2], r[3] end
  return nil
end

local function heroParentId()
  local run = rawget(_G, "CurrentRun")
  if type(run) == "table" and type(run.Hero) == "table" and run.Hero.ObjectId ~= nil then
    return run.Hero.ObjectId
  end
  return nil
end

local function destroyBox(box)
  if type(box) ~= "table" or box.anchor == nil then return end
  local destroy = rawget(_G, "DestroyTextBox")
  if type(destroy) ~= "function" then return end
  pcall(destroy, { Id = box.anchor })
end

local function clearBoxes()
  for key, box in pairs(S.boxes) do
    destroyBox(box)
    S.boxes[key] = nil
  end
end

local function labelTextColor()
  local c = rawget(_G, "Color")
  if type(c) == "table" and type(c.White) == "table" then return c.White end
  return { 1, 1, 1, 1 }
end

-- Create a BlankObstacle anchor attached to the hero, then put a text box on it.
-- Returns box record or nil, err.
local function createLabelBox(key, text, heroId, offsetY, fontSize)
  local spawn = rawget(_G, "SpawnObstacle")
  local attach = rawget(_G, "Attach")
  local create = rawget(_G, "CreateTextBox")
  if type(spawn) ~= "function" or type(attach) ~= "function" or type(create) ~= "function" then
    return nil, "missing game text API"
  end
  local groups = { S.anchorGroup, "Combat_UI", "Standing" }
  local anchor, lastErr = nil, nil
  for gi = 1, #groups do
    local ok, res = pcall(spawn, {
      Name = "BlankObstacle", Group = groups[gi],
      DestinationId = heroId, Attach = true,
      OffsetX = 0, OffsetY = offsetY or 200, TriggerOnSpawn = false,
    })
    if ok and res ~= nil and res ~= false then
      anchor = res
      S.anchorGroup = groups[gi]
      break
    end
    lastErr = (not ok) and res or "SpawnObstacle returned nil"
  end
  if anchor == nil then return nil, "SpawnObstacle failed: " .. tostring(lastErr) end

  -- Explicit Attach for engines that ignore Attach=true + offsets.
  local okA, errA = pcall(attach, { Id = anchor, DestinationId = heroId, OffsetX = 0, OffsetY = offsetY or 200 })
  local okC, errC = pcall(create, {
    Id = anchor, Text = tostring(text),
    FontSize = fontSize or 14, OffsetX = 0, OffsetY = 0,
    Color = labelTextColor(), Font = "AlegreyaSansSCBold",
    ShadowBlur = 0, ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 },
    Justification = "CENTER",
  })
  if not okC then
    local destroy = rawget(_G, "DestroyTextBox")
    if type(destroy) == "function" then pcall(destroy, { Id = anchor }) end
    return nil, "CreateTextBox failed: " .. tostring(errC)
  end
  if not okA then
    -- anchor still usable at its spawn position; don't fail hard
  end
  return { anchor = anchor, text = tostring(text), parent = heroId, offsetY = offsetY, fontSize = fontSize }, nil
end

local function ensureLabel(key, text, heroId, offsetY, fontSize)
  if S.degraded or not S.hasTextApi then return end
  local box = S.boxes[key]
  if box ~= nil then
    if box.parent == heroId then
      if box.text == text then return end
      -- Same parent, only text changed: use ModifyTextBox (no flicker). If that
      -- function is unavailable, fall back to destroy + recreate once.
      local modify = rawget(_G, "ModifyTextBox")
      if type(modify) == "function" then
        local ok = pcall(modify, { Id = box.anchor, Text = tostring(text) })
        if ok then box.text = text; return end
      end
      destroyBox(box)
      S.boxes[key] = nil
    else
      destroyBox(box)
      S.boxes[key] = nil
    end
  end
  local rec, err = createLabelBox(key, text, heroId, offsetY, fontSize)
  if rec ~= nil then
    S.boxes[key] = rec
  elseif not S.labelWarned then
    S.labelWarned = true
    emitLog("UI: label unavailable (" .. tostring(err) .. "); labels stay off")
  end
end

function UI.install(net, sync, opts)
  UI.uninstall()
  opts = type(opts) == "table" and opts or {}
  S.installed = true
  S.net = type(net) == "table" and net or nil
  S.sync = type(sync) == "table" and sync or nil
  S.opts = opts
  S.logSink = type(opts.log) == "function" and opts.log or nil
  S.refreshMs = tonumber(opts.refreshMs) or 250
  if S.refreshMs <= 0 then S.refreshMs = 250 end
  S.lastRefresh = nil
  S.lastNow = nil
  S.lastText = nil
  S.currentText = ""
  S.boxes = {}
  S.logs = {}
  S.fallbackNow = 0
  S.degraded = false
  S.labelWarned = false
  S.anchorGroup = "Combat_UI_World"
  local g = _G
  local hasCreate = type(rawget(g, "CreateTextBox")) == "function"
  local hasSpawn = type(rawget(g, "SpawnObstacle")) == "function"
  local hasAttach = type(rawget(g, "Attach")) == "function"
  S.hasTextApi = hasCreate and hasSpawn and hasAttach
  if not S.hasTextApi then
    S.degraded = true
    emitLog("UI: text/label API unavailable, running in log-only mode")
  end
  local myNet = S.net
  if myNet and type(myNet.on) == "function" then
    pcall(myNet.on, myNet, "log", function(text)
      if not S.installed or S.net ~= myNet then return end
      S.logs[#S.logs + 1] = tostring(text)
      while #S.logs > 6 do table.remove(S.logs, 1) end
    end)
  end
  -- Module state lives on HC (SaveIgnores.HC); no new globals.
  local hc = rawget(_G, "HC")
  if type(hc) == "table" then
    pcall(function() hc.UIState = S end)
  end
  return UI
end

local function buildHudText()
  local stateStr = netCall("state") or "unknown"
  local rtt = netCall("rttMs")
  local rttStr = "--"
  if type(rtt) == "number" then rttStr = string.format("%dms", math.floor(rtt + 0.5)) end
  local players = netCall("players")
  local total, remotes = 0, {}
  if type(players) == "table" then
    local ids = {}
    for id, pl in pairs(players) do if type(pl) == "table" then ids[#ids + 1] = id end end
    table.sort(ids, function(a, b) return tostring(a) < tostring(b) end)
    for i = 1, #ids do
      local id = ids[i]
      local pl = players[id]
      if pl.connected ~= false then
        total = total + 1
        if not pl.self then
          remotes[#remotes + 1] = "player" .. tostring(id)
        end
      end
    end
  end
  local text = "HadesConnect [" .. tostring(stateStr) .. "] RTT " .. rttStr ..
    " | players " .. tostring(total)
  if #remotes > 0 then text = text .. " | remote: " .. table.concat(remotes, ", ") end
  if #S.logs > 0 then text = text .. " | " .. tostring(S.logs[#S.logs]) end
  return text, players
end

-- In-world labels: self "player<selfId>" at the hero's feet and one short
-- "player<pid>" per remote ghost, placed under the self label.
local function updateLabels(players, ghostList)
  if S.degraded or not S.hasTextApi then return end
  local stateStr = netCall("state")
  if stateStr == nil or stateStr == "idle" or stateStr == "closed" or stateStr == "off" then
    clearBoxes()
    return
  end
  local heroId = heroParentId()
  if heroId == nil then
    clearBoxes()
    return
  end
  local desired, order = {}, {}
  local selfId = netCall("peerId")
  if type(selfId) == "number" then
    local key = "self"
    desired[key] = { text = "player" .. tostring(selfId), offsetY = 200, fontSize = 14 }
    order[#order + 1] = key
  end
  local seen = {}
  for i = 1, #ghostList do
    local g = ghostList[i]
    local pid = type(g) == "table" and g.playerId or nil
    if pid ~= nil and pid ~= selfId and not seen[pid] then
      seen[pid] = true
      local key = "player:" .. tostring(pid)
      desired[key] = { text = "player" .. tostring(pid), offsetY = 222 + #order * 22, fontSize = 12 }
      order[#order + 1] = key
    end
  end
  -- Drop labels whose player left / no longer needed.
  for key, box in pairs(S.boxes) do
    if desired[key] == nil then
      destroyBox(box)
      S.boxes[key] = nil
    end
  end
  for i = 1, #order do
    local key = order[i]
    local d = desired[key]
    ensureLabel(key, d.text, heroId, d.offsetY, d.fontSize)
  end
end

function UI.tick(now)
  if not S.installed then return false end
  local t = nowMs(now)
  S.lastNow = t
  if S.lastRefresh ~= nil and t >= S.lastRefresh and (t - S.lastRefresh) < S.refreshMs then return false end
  S.lastRefresh = t
  local ok, err = pcall(function()
    local text, players = buildHudText()
    S.currentText = text
    -- Status goes to the log only when something changed (no 4Hz spam).
    if text ~= S.lastText then
      S.lastText = text
      emitLog(text)
    end
    local ghosts = {}
    local sync = S.sync
    if type(sync) == "table" and type(sync.getGhosts) == "function" then
      local gok, gres = pcall(sync.getGhosts, sync, t)
      if gok and type(gres) == "table" then ghosts = gres end
    elseif type(players) == "table" then
      local rs = netCall("getRemoteState")
      if type(rs) == "table" then ghosts[1] = rs end
    end
    updateLabels(players, ghosts)
  end)
  if not ok then emitLog("UI.tick error: " .. tostring(err)) end
  return true
end

function UI.uninstall()
  if S.installed then clearBoxes() end
  S.installed = false
  S.net = nil
  S.sync = nil
  S.opts = {}
  S.boxes = {}
  S.lastRefresh = nil
  S.lastText = nil
  S.currentText = ""
  S.degraded = false
  S.hasTextApi = false
  S.logSink = nil
  local hc = rawget(_G, "HC")
  if type(hc) == "table" and rawget(hc, "UIState") == S then
    pcall(function() hc.UIState = nil end)
  end
  return UI
end

function UI.status()
  local n = 0
  for _ in pairs(S.boxes) do n = n + 1 end
  return {
    installed = S.installed, degraded = S.degraded, text = S.currentText,
    lastNow = S.lastNow, boxes = n, logs = #S.logs,
  }
end

return UI
