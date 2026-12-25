-- GamePanel.lua - HadesConnect in-game fallback panel (pure Lua 5.2).
-- Screen-space status panel built only from real Hades UI primitives
-- (CreateScreenObstacle / CreateTextBox / ModifyTextBox / DestroyTextBox /
-- Destroy) and real runtime data from Panel.build(rt, now).
--
-- Visibility policy (per lead ruling + N2 visibility contract):
--   * HC.OverlayVisible is the real OS visibility (N1/N2); HC.OverlayOwned
--     (when present) is native presentation ownership. F8 hide/minimize keeps
--     owned=true while visible=false. Older bridges without OverlayOwned fall
--     back to nativeCapable() and nativeVisible().
--   * Native capability unavailable (no HC.OverlayStart/Config/Status/Stop/
--     OverlayVisible) => fallback panel is shown automatically while a real
--     active snapshot exists.
--   * Native capable => hidden by default. If HC.OverlayOwned exists and stays
--     false for >=800ms (timer starts at first observation), the native window
--     failed to start/show: automatically fall back while the snapshot is
--     active. Once owned becomes true the timer clears and default hiding
--     resumes. Old bridges without OverlayOwned keep the old policy.
--   * Explicit toggle: if native is truly visible, HC.OverlayShow(false)
--     first, wait (<=600ms) for visible=false, then draw and remember
--     hidNative=true. If owned=true but visible=false (F8 hide/minimize),
--     draw directly without touching native and never call OverlayShow(true)
--     on close/disconnect. If GamePanel is already showing and native becomes
--     truly visible (F8 re-show / restore from minimized), yield immediately:
--     clear HUD, hidNative=false, toggleOverride=false, no OverlayShow(false).
--     If the hide confirmation times out, yield to native but keep a pending
--     explicit-toggle intent: when the delayed hide later lands
--     (owned=false, visible=false), the next tick draws GamePanel and marks
--     hidNative=true so closing restores native. F8 hide (owned=true,
--     visible=false) cancels that pending intent and stays hidden.
--   * OnKeyPressed callbacks never do UI/network work: they only set pending
--     flags consumed on the next GamePanel.update tick.
--
-- Disabled (explicit opts/cfg flag) or missing UI/Panel API => zero side
-- effects: no objects, no hotkey, no globals. State lives in local S only.
-- Offline tests may inject UI primitives through opts.gamePanelApi and
-- native availability through opts.gamePanelNativeAvailable.

local GamePanel = { version = "1.1.0" }

local PANEL_X = 30
local PANEL_Y = 150
local LINE_H = 26
local FONT_SIZE = 18
local MAX_LINES = 8
local FONT = "AlegreyaSansSCBold"
local DEFAULT_DISCONNECT_HOTKEY = "ControlShift D"
local DEFAULT_TOGGLE_HOTKEY = "ControlShift H"
local HIDE_CONFIRM_MS = 600
local NATIVE_UNOWNED_GRACE_MS = 800
local HOTKEY_DISCONNECT_NAME = "HadesConnect_GamePanelDisconnect"
local HOTKEY_TOGGLE_NAME = "HadesConnect_GamePanelToggle"
local GROUP = "Combat_UI"

local COLOR_HEADER = { 1, 0.9, 0.72, 1 }
local COLOR_BODY = { 0.95, 0.95, 0.92, 1 }
local COLOR_HINT = { 0.72, 0.82, 1, 1 }

local ACTIVE_STATES = {
  connected = true, hosting = true, connecting = true,
  reconnecting = true, waiting_map = true,
}

local S = {
  installed = false, enabled = false, available = false, reason = "",
  rt = nil, opts = {}, cfg = {}, injected = nil,
  hotkey = DEFAULT_DISCONNECT_HOTKEY, toggleHotkey = DEFAULT_TOGGLE_HOTKEY,
  hotkeyRegistered = false, toggleRegistered = false,
  hotkeyCalls = 0, hotkeyTriggered = 0, togglePressed = 0, toggleTriggered = 0,
  hotkeyIgnored = 0,
  pendingDisconnect = false, pendingToggle = false, toggleOverride = nil,
  nativeReady = false, nativeOwned = false, hasOwnedApi = false,
  notOwnedSince = nil, hidNative = false, hideRequestAt = nil, lateHideShow = false,
  nativeRestores = 0,
  boxes = {}, visible = false,
  lastSnap = nil, lastSnapActive = false, lastNow = nil, lastLineCount = 0,
  renderCount = 0, renderErrors = 0, clearCount = 0, lastClearReason = nil,
  lastError = nil, renderFailedAt = nil, fallbackNow = 0, reprobeAt = nil, warned = {},
}

-- Engine OnKeyPressed has no Lua-side unregister API (verified in Hades
-- Content/Scripts: only OnKeyPressed{...} call sites exist, no Remove*).
-- Cache the last successful registration per hotkey kind (engine callback fn
-- object + combo + unique Name) so repeated install() in the same Lua VM
-- does not append duplicate engine callbacks; stale callbacks stay inert via
-- the guards in onKeyEvent.
local registeredHotkeys = {}

local function loadSibling(name)
  if type(ModRequire) == "function" then
    local ok, mod = pcall(function() return ModRequire(name) end)
    if ok and mod ~= nil then return mod end
  end
  local info = debug and debug.getinfo and debug.getinfo(1, "S")
  local src = info and info.source or ""
  local dir = "./"
  if type(src) == "string" and src:sub(1, 1) == "@" then
    local d = src:sub(2):match("^(.*[\\/])")
    if d ~= nil and d ~= "" then dir = d end
  end
  local f = loadfile(dir .. name)
  if f == nil then return nil end
  local ok, mod = pcall(f)
  if ok then return mod end
  return nil
end

local Panel = loadSibling("Panel.lua")

local function logOnce(rt, key, msg)
  if S.warned[key] then return end
  S.warned[key] = true
  if type(rt) == "table" and type(rt.log) == "function" then
    pcall(rt.log, msg)
  end
end

local function apiValue(name)
  local injected = S.injected
  if type(injected) == "table" then
    local v = injected[name]
    if v ~= nil then
      if v == false then return nil end
      return v
    end
  end
  local ok, v = pcall(function() return rawget(_G, name) end)
  if ok then return v end
  return nil
end

local function hcTable()
  local ok, hc = pcall(function() return rawget(_G, "HC") end)
  if ok and type(hc) == "table" then return hc end
  return nil
end

-- Native overlay is considered available only when all native overlay
-- entry points used by Overlay plus the visibility query exist. Missing
-- OverlayVisible means we cannot distinguish F8/manual hide, so it counts as
-- unavailable and the game-internal fallback is used.
local function nativeCapable()
  if type(S.opts) == "table" and S.opts.gamePanelNativeAvailable ~= nil then
    return S.opts.gamePanelNativeAvailable == true
  end
  local hc = hcTable()
  if type(hc) ~= "table" then return false end
  local need = { "OverlayStart", "OverlaySetConfig", "OverlaySetStatus",
    "OverlayStop", "OverlayVisible" }
  for i = 1, #need do
    if type(hc[need[i]]) ~= "function" then return false end
  end
  return true
end

local function hasOwnedApi()
  local hc = hcTable()
  return type(hc) == "table" and type(hc.OverlayOwned) == "function"
end

-- Real OS visibility in the N1/N2 contract. Old bridges used OverlayVisible
-- as ownership (including F8 hide/minimize), handled by nativeOwned fallback.
local function nativeVisible()
  local hc = hcTable()
  if type(hc) == "table" and type(hc.OverlayVisible) == "function" then
    local ok, v = pcall(hc.OverlayVisible)
    return ok and v == true
  end
  return false
end

-- Presentation ownership (true even when F8-hidden/minimized). With the new
-- bridge use HC.OverlayOwned directly; old bridges approximate it with
-- nativeCapable() and nativeVisible().
local function nativeOwned()
  local hc = hcTable()
  if type(hc) == "table" and type(hc.OverlayOwned) == "function" then
    local ok, v = pcall(hc.OverlayOwned)
    return ok and v == true
  end
  return nativeCapable() and nativeVisible()
end

local function overlayShow(v)
  local hc = hcTable()
  if type(hc) == "table" and type(hc.OverlayShow) == "function" then
    return (pcall(hc.OverlayShow, v))
  end
  return false
end

local function restoreNativeIfHid()
  if not S.hidNative then return false end
  S.hidNative = false
  S.hideRequestAt = nil
  -- Native is already actually visible (for example the user pressed F8
  -- again): do not call OverlayShow(true) and disturb that state.
  if nativeVisible() then return false end
  local ok = overlayShow(true)
  if ok then S.nativeRestores = (S.nativeRestores or 0) + 1 end
  return ok
end

local function resolveNow(rt, now)
  local n = tonumber(now)
  if n ~= nil and n == n and n ~= math.huge and n ~= -math.huge then return n end
  if type(rt) == "table" then
    if type(rt.nowFn) == "function" then
      local ok, v = pcall(rt.nowFn)
      if ok then
        n = tonumber(v)
        if n ~= nil and n == n and n ~= math.huge and n ~= -math.huge then return n end
      end
    end
    if type(rt.opts) == "table" and type(rt.opts.now) == "function" then
      local ok, v = pcall(rt.opts.now)
      if ok then
        n = tonumber(v)
        if n ~= nil and n == n and n ~= math.huge and n ~= -math.huge then return n end
      end
    end
  end
  S.fallbackNow = (S.fallbackNow or 0) + 50
  return S.fallbackNow
end

local function resolveEnabled(rt, cfg, opts)
  if type(opts) == "table" then
    if opts.gamePanel == false or opts.inGamePanel == false or opts.hudPanel == false then
      return false, "DISABLED"
    end
  end
  if type(cfg) == "table" then
    if cfg.gamePanel == false or cfg.inGamePanel == false or cfg.hudPanel == false then
      return false, "DISABLED"
    end
  end
  if type(rt) == "table" and rt.gamePanel == false then return false, "DISABLED" end
  return true, "ENABLED"
end

local function normalizeHotkey(v, fallback)
  local s = tostring(v or "")
  s = s:gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" then s = fallback end
  return s
end

local function prettyHotkey(combo)
  local tokens = tostring(combo or ""):match("^%s*(.-)%s*$")
  if tokens == "" then return "" end
  local out = {}
  for word in tokens:gmatch("%S+") do
    local mods, key = {}, word
    while true do
      local p, label = nil, nil
      local candidates = {
        { "Control", "Ctrl" }, { "Ctrl", "Ctrl" },
        { "Shift", "Shift" }, { "Alt", "Alt" },
      }
      for i = 1, #candidates do
        local pre = candidates[i][1]
        if key:sub(1, #pre) == pre and #key > #pre then
          p, label = pre, candidates[i][2]
          break
        end
      end
      if p == nil then break end
      mods[#mods + 1] = label
      key = key:sub(#p + 1)
    end
    if #mods > 0 then
      out[#out + 1] = table.concat(mods, "+") .. "+" .. key
    else
      out[#out + 1] = key
    end
  end
  return table.concat(out, "+")
end

local function cleanText(v, maxLen)
  if type(v) ~= "string" then return "" end
  -- keep printable ASCII only; Hades TextBox raw-string localization is not
  -- verified for arbitrary/CJK text, so we avoid emitting non-ASCII glyphs.
  local s = v:gsub("[^%w%p ]", " ")
  s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if maxLen ~= nil and #s > maxLen then s = s:sub(1, maxLen) end
  return s
end

local ERROR_TEXT_MAX_BYTES = 48

local function decodeUtf8(s, i)
  local b1 = s:byte(i)
  if b1 == nil then return nil end
  if b1 < 0x80 then return b1, i + 1 end
  local need, cp, minCp
  if b1 >= 0xC2 and b1 <= 0xDF then
    need, cp, minCp = 1, b1 - 0xC0, 0x80
  elseif b1 >= 0xE0 and b1 <= 0xEF then
    need, cp, minCp = 2, b1 - 0xE0, 0x800
  elseif b1 >= 0xF0 and b1 <= 0xF4 then
    need, cp, minCp = 3, b1 - 0xF0, 0x10000
  else
    return nil
  end
  if i + need > #s then return nil end
  for k = 1, need do
    local b = s:byte(i + k)
    if b == nil or b < 0x80 or b > 0xBF then return nil end
    cp = cp * 64 + (b - 0x80)
  end
  if cp < minCp or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then
    return nil
  end
  return cp, i + need + 1
end

local function encodeUtf8(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
  end
  if cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 0x1000),
      0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
  end
  return string.char(0xF0 + math.floor(cp / 0x40000),
    0x80 + math.floor(cp / 0x1000) % 0x40,
    0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

local function isErrorSpace(cp)
  return cp == 0x20 or cp == 0x09 or cp == 0x0A or cp == 0x0D
    or cp == 0xA0 or cp == 0x3000
    or (cp >= 0x2000 and cp <= 0x200A)
    or cp == 0x2028 or cp == 0x2029 or cp == 0x202F or cp == 0x205F
end

-- Only glyphs that the fallback panel font can display safely. Rejecting
-- anything else makes the caller fall back to the ASCII code instead of
-- emitting tofu or a broken UTF-8 byte sequence.
local function isSupportedErrorCp(cp)
  if cp >= 0x20 and cp <= 0x7E then return true end
  if cp >= 0x4E00 and cp <= 0x9FFF then return true end
  if cp >= 0x3400 and cp <= 0x4DBF then return true end
  if cp >= 0x3001 and cp <= 0x303F then return true end
  if cp >= 0xFF01 and cp <= 0xFF5E then return true end
  return false
end

-- Normalize a single-line readable reason. Invalid UTF-8, control bytes,
-- unsupported glyphs, and pure whitespace yield "" so the caller uses the
-- legacy ASCII error code. Truncation happens on UTF-8 code-point boundaries
-- and reserves bytes for a trailing "...".
local function sanitizeErrorText(raw, maxBytes)
  if type(raw) ~= "string" or raw == "" then return "" end
  local max = tonumber(maxBytes) or ERROR_TEXT_MAX_BYTES
  if max < 1 then max = ERROR_TEXT_MAX_BYTES end
  local chunks, total = {}, 0
  local pendingSpace = false
  local started = false
  local i = 1
  while i <= #raw do
    local cp, ni = decodeUtf8(raw, i)
    if cp == nil then return "" end
    if isErrorSpace(cp) then
      if started then pendingSpace = true end
    elseif isSupportedErrorCp(cp) then
      if pendingSpace then
        chunks[#chunks + 1] = " "
        total = total + 1
        pendingSpace = false
      end
      local enc = encodeUtf8(cp)
      chunks[#chunks + 1] = enc
      total = total + #enc
      started = true
    else
      return ""
    end
    i = ni
  end
  if #chunks == 0 then return "" end
  if total <= max then return table.concat(chunks) end

  local suffix = max >= 4 and "..." or ""
  local limit = max - #suffix
  local out, used = {}, 0
  for k = 1, #chunks do
    local ch = chunks[k]
    if used + #ch > limit then break end
    out[#out + 1] = ch
    used = used + #ch
  end
  while #out > 0 and out[#out] == " " do out[#out] = nil end
  if #out == 0 then return "" end
  return table.concat(out) .. suffix
end

local ERROR_SUPPRESSED_STATES = {
  connected = true, hosting = true, waiting_map = true,
  loading = true, idle = true,
}

local function errorDisplayText(snap, state)
  if ERROR_SUPPRESSED_STATES[state] == true then return "" end
  local code = cleanText(snap.error, ERROR_TEXT_MAX_BYTES)
  if code == "" then return "" end
  local readable = sanitizeErrorText(snap.errorText, ERROR_TEXT_MAX_BYTES)
  if readable ~= "" then return readable end
  return code
end

local function displayAvailable()
  if type(Panel) ~= "table" or type(Panel.build) ~= "function" then
    return false, "NO_PANEL"
  end
  if type(apiValue("CreateScreenObstacle")) ~= "function"
    or type(apiValue("CreateTextBox")) ~= "function"
    or type(apiValue("ModifyTextBox")) ~= "function"
    or type(apiValue("DestroyTextBox")) ~= "function"
    or type(apiValue("Destroy")) ~= "function" then
    return false, "NO_HADES_UI_API"
  end
  return true, "READY"
end

local function destroyOne(box)
  if type(box) ~= "table" or box.id == nil then return end
  local dt = apiValue("DestroyTextBox")
  if type(dt) == "function" then pcall(dt, { Id = box.id }) end
  local d = apiValue("Destroy")
  if type(d) == "function" then pcall(d, { Id = box.id }) end
end

local function clearObjects()
  local boxes = S.boxes
  if type(boxes) ~= "table" then boxes = {}; S.boxes = boxes end
  local had = false
  for i = #boxes, 1, -1 do
    if boxes[i] ~= nil then had = true end
    destroyOne(boxes[i])
    boxes[i] = nil
  end
  S.boxes = {}
  S.lastLineCount = 0
  return had
end

local function isActiveSnapshot(rt, snap)
  if type(rt) == "table" then
    if rt.phase == "loading" or rt.phase == "stopped" then return false end
  end
  if type(snap) ~= "table" then return false end
  return ACTIVE_STATES[tostring(snap.state)] == true
end

local function memberLine(m, idx)
  local name = cleanText(m.name, 24)
  if name == "" then name = "player" .. tostring(m.id or idx) end
  local reason = tostring(m.reason or "waiting")
  local hpText
  if reason == "ok" then
    local hp, maxHp = tonumber(m.hp), tonumber(m.maxHp)
    if hp ~= nil and maxHp ~= nil and hp == hp and maxHp == maxHp
      and maxHp > 0 and hp >= 0 then
      hpText = string.format("%d/%d", math.floor(hp + 0.5), math.floor(maxHp + 0.5))
      if m.alive == false then hpText = hpText .. " dead" end
    else
      hpText = "unknown"
    end
  elseif reason == "unknown" then hpText = "unknown"
  elseif reason == "waiting" then hpText = "waiting"
  elseif reason == "hidden" then hpText = "hidden room"
  elseif reason == "other" then hpText = "other room"
  else hpText = "unknown (" .. cleanText(reason, 16) .. ")"
  end
  return "ally " .. name .. " | HP " .. hpText
end

local function buildLines(snap, toggleHint, disconnectHint)
  local raw = {}
  local state = cleanText(snap.state, 24)
  if state == "" then state = "unknown" end
  local role = cleanText(snap.role, 12)
  if role == "" then role = "off" end
  local rtt = tonumber(snap.rttMs)
  local rttText = "unknown"
  if rtt ~= nil and rtt == rtt and rtt ~= math.huge and rtt >= 0 then
    rttText = string.format("%dms", math.floor(rtt + 0.5))
  end
  raw[#raw + 1] = { text = "HadesConnect | " .. state .. " | role " .. role .. " | RTT " .. rttText, color = COLOR_HEADER }

  local room = cleanText(snap.room, 48)
  if room == "" then room = "unknown" end
  local localPort = tonumber(snap.localPort)
  local portText = "unknown"
  if localPort ~= nil and localPort == localPort and localPort > 0 then
    portText = tostring(math.floor(localPort))
  end
  local info = "room " .. room .. " | port " .. portText
  local host = cleanText(snap.host, 64)
  local tp = tonumber(snap.targetPort)
  if host ~= "" or (tp ~= nil and tp == tp and tp > 0) then
    local tpText = "?"
    if tp ~= nil and tp == tp and tp > 0 then tpText = tostring(math.floor(tp)) end
    info = info .. " | target " .. (host ~= "" and host or "?") .. ":" .. tpText
  end
  raw[#raw + 1] = { text = info, color = COLOR_BODY }

  local players = tonumber(snap.players)
  local roster = "players " .. (players ~= nil and tostring(math.floor(players)) or "unknown")
  local members = type(snap.members) == "table" and snap.members or {}
  roster = roster .. " | allies " .. tostring(#members)
  local err = errorDisplayText(snap, state)
  if err ~= "" then roster = roster .. " | error " .. err end
  raw[#raw + 1] = { text = roster, color = COLOR_BODY }

  local hints = {}
  if toggleHint ~= nil and tostring(toggleHint) ~= "" then
    hints[#hints + 1] = { text = "toggle hotkey: " .. prettyHotkey(toggleHint), color = COLOR_HINT }
  end
  if disconnectHint ~= nil and tostring(disconnectHint) ~= "" then
    hints[#hints + 1] = { text = "disconnect hotkey: " .. prettyHotkey(disconnectHint), color = COLOR_HINT }
  end
  local memberCap = MAX_LINES - 3 - #hints
  if memberCap < 0 then memberCap = 0 end
  for i = 1, #members do
    if i > memberCap then break end
    local m = members[i]
    if type(m) == "table" then
      raw[#raw + 1] = { text = memberLine(m, i), color = COLOR_BODY }
    end
  end
  for i = 1, #hints do raw[#raw + 1] = hints[i] end
  while #raw > MAX_LINES do raw[#raw] = nil end
  return raw
end

local function renderLines(rt, spec)
  local boxes = S.boxes
  if type(boxes) ~= "table" then boxes = {}; S.boxes = boxes end
  local changed = false
  local function createBox(i, item)
    local obs = apiValue("CreateScreenObstacle")
    local ct = apiValue("CreateTextBox")
    local ok1, id = pcall(obs, {
      Name = "BlankObstacle", Group = GROUP,
      X = PANEL_X, Y = PANEL_Y + (i - 1) * LINE_H,
    })
    if not ok1 or id == nil then
      return nil, "CreateScreenObstacle: " .. tostring(id)
    end
    local params = {
      Id = id, Text = item.text, Font = FONT, FontSize = FONT_SIZE,
      Color = item.color, ShadowColor = { 0, 0, 0, 1 },
      ShadowOffset = { 0, 2 }, ShadowBlur = 0,
      OutlineColor = { 0, 0, 0, 1 }, OutlineThickness = 1,
      Justification = "Left", OffsetX = 0, OffsetY = 0,
    }
    local ok2, err2 = pcall(ct, params)
    if not ok2 then
      local d = apiValue("Destroy")
      if type(d) == "function" then pcall(d, { Id = id }) end
      return nil, "CreateTextBox: " .. tostring(err2)
    end
    return { id = id, text = item.text, index = i }, nil
  end
  for i = 1, #spec do
    local item = spec[i]
    local box = boxes[i]
    if box == nil then
      local nb, err = createBox(i, item)
      if nb == nil then return false, err end
      boxes[i] = nb
      changed = true
    elseif box.text ~= item.text then
      local modify = apiValue("ModifyTextBox")
      local okM, errM = pcall(modify, { Id = box.id, Text = item.text })
      if okM then
        box.text = item.text
        changed = true
      else
        destroyOne(box)
        boxes[i] = nil
        local nb, err2 = createBox(i, item)
        if nb == nil then
          return false, tostring(errM) .. "; " .. tostring(err2)
        end
        boxes[i] = nb
        changed = true
      end
    end
  end
  for i = #boxes, #spec + 1, -1 do
    if boxes[i] ~= nil then
      destroyOne(boxes[i])
      boxes[i] = nil
      changed = true
    end
  end
  S.lastLineCount = #boxes
  return true, changed
end

-- Callback only flips pending flags; GamePanel.update consumes them in the
-- main tick. Combo mismatch marks stale callbacks from earlier registrations.
local function onKeyEvent(kind, combo)
  local current = (kind == "toggle") and S.toggleHotkey or S.hotkey
  if combo ~= nil and combo ~= current then
    S.hotkeyIgnored = (S.hotkeyIgnored or 0) + 1
    return false
  end
  if not S.installed or not S.enabled or not S.available then
    S.hotkeyIgnored = (S.hotkeyIgnored or 0) + 1
    return false
  end
  local rt = S.rt
  if type(rt) ~= "table" or S.lastSnapActive ~= true then
    S.hotkeyIgnored = (S.hotkeyIgnored or 0) + 1
    return false
  end
  if rt.phase == "loading" or rt.phase == "stopped" then
    S.hotkeyIgnored = (S.hotkeyIgnored or 0) + 1
    return false
  end
  if kind == "toggle" then
    S.pendingToggle = true
    S.togglePressed = (S.togglePressed or 0) + 1
    return true
  elseif kind == "disconnect" then
    if S.pendingDisconnect then
      S.hotkeyIgnored = (S.hotkeyIgnored or 0) + 1
      return false
    end
    S.pendingDisconnect = true
    return true
  end
  S.hotkeyIgnored = (S.hotkeyIgnored or 0) + 1
  return false
end

local function registerHotkey(kind, name, combo, reg)
  if type(reg) ~= "function" then return false, false end
  local cached = registeredHotkeys[kind]
  if type(cached) == "table" and cached.fn == reg and cached.combo == combo
    and cached.name == name then
    return true, true
  end
  S.hotkeyCalls = (S.hotkeyCalls or 0) + 1
  -- Positional callback is the LAST array item, matching the engine form
  -- OnKeyPressed{ "ControlShift K", Name="...", function(triggerArgs) ... end }.
  local okReg, errReg = pcall(reg, {
    combo, Name = name, Safe = true,
    function(triggerArgs) return onKeyEvent(kind, combo) end,
  })
  if okReg then
    registeredHotkeys[kind] = { fn = reg, combo = combo, name = name }
    return true, false
  end
  S.lastError = "HOTKEY_REG(" .. tostring(kind) .. "): " .. tostring(errReg)
  logOnce(S.rt, "hotkeyreg:" .. tostring(kind),
    "game panel: hotkey registration failed (" .. tostring(kind) .. "): " .. tostring(errReg))
  return false, false
end

function GamePanel.install(rt)
  if type(rt) ~= "table" then return false end
  if S.installed then GamePanel.uninstall() end
  S.rt = rt
  S.opts = type(rt.opts) == "table" and rt.opts or {}
  S.cfg = type(rt.cfg) == "table" and rt.cfg or {}
  S.injected = type(S.opts.gamePanelApi) == "table" and S.opts.gamePanelApi or nil
  S.boxes = {}
  S.visible = false
  S.hidNative = false
  S.hideRequestAt = nil
  S.lateHideShow = false
  S.nativeRestores = 0
  S.nativeReady = false
  S.nativeOwned = false
  S.hasOwnedApi = false
  S.notOwnedSince = nil
  S.lastSnap = nil
  S.lastSnapActive = false
  S.lastNow = nil
  S.lastLineCount = 0
  S.renderCount = 0
  S.renderErrors = 0
  S.clearCount = 0
  S.lastClearReason = nil
  S.lastError = nil
  S.renderFailedAt = nil
  S.fallbackNow = 0
  S.reprobeAt = nil
  S.warned = {}
  S.hotkeyRegistered = false
  S.toggleRegistered = false
  S.hotkeyCalls = 0
  S.hotkeyTriggered = 0
  S.togglePressed = 0
  S.toggleTriggered = 0
  S.hotkeyIgnored = 0
  S.pendingDisconnect = false
  S.pendingToggle = false
  S.toggleOverride = nil
  local enabled, why = resolveEnabled(rt, S.cfg, S.opts)
  S.enabled = enabled
  S.hotkey = normalizeHotkey(S.opts.gamePanelHotkey or S.cfg.gamePanelHotkey,
    DEFAULT_DISCONNECT_HOTKEY)
  S.toggleHotkey = normalizeHotkey(S.opts.gamePanelToggleHotkey or S.cfg.gamePanelToggleHotkey,
    DEFAULT_TOGGLE_HOTKEY)
  if not enabled then
    S.installed = false
    S.available = false
    S.reason = why or "DISABLED"
    S.rt = nil
    return false
  end
  local avail, whyAvail = displayAvailable()
  S.available = avail
  if not avail then
    S.installed = false
    S.available = false
    S.reason = whyAvail or "NO_HADES_UI_API"
    -- Keep S.rt so update() can lazily re-probe the engine globals every
    -- second; Hades may expose UI globals only after scripts finish loading.
    S.rt = rt
    return false
  end
  S.installed = true
  S.reason = "READY"
  local reg = apiValue("OnKeyPressed")
  local okD = registerHotkey("disconnect", HOTKEY_DISCONNECT_NAME, S.hotkey, reg)
  local okT = registerHotkey("toggle", HOTKEY_TOGGLE_NAME, S.toggleHotkey, reg)
  S.hotkeyRegistered = okD
  S.toggleRegistered = okT
  if type(reg) ~= "function" then
    S.lastError = "HOTKEY_REG: OnKeyPressed unavailable"
  elseif okD or okT then
    S.lastError = nil
  end
  pcall(GamePanel.update, rt, nil, true)
  return true
end

local function currentShowDecision(nativeReadyNow)
  if S.toggleOverride ~= nil then return S.toggleOverride == true end
  if not nativeReadyNow then return true end
  -- New bridge only: native capability exists but ownership never arrived
  -- after the startup grace => native failed to start/show, auto fall back.
  if S.hasOwnedApi and S.nativeOwned == false and S.notOwnedSince ~= nil
    and S.lastNow ~= nil
    and (S.lastNow - S.notOwnedSince) >= NATIVE_UNOWNED_GRACE_MS then
    return true
  end
  return false
end

function GamePanel.update(rt, now, force)
  if type(rt) ~= "table" then rt = S.rt end
  if not S.installed then
    -- Lazy recovery: UI/Panel globals may appear after the initial mod load.
    -- Re-probe at most once per second; never create objects while missing.
    if S.enabled == true and type(rt) == "table" and rt == S.rt
      and (S.reason == "NO_HADES_UI_API" or S.reason == "NO_PANEL") then
      local t0 = resolveNow(rt, now)
      if S.reprobeAt == nil or t0 >= S.reprobeAt then
        S.reprobeAt = t0 + 1000
        local availNow, whyNow = displayAvailable()
        if availNow then
          return GamePanel.install(rt)
        end
        S.reason = whyNow or S.reason
      end
    end
    return false
  end
  if not S.enabled or not S.available then return false end
  if type(rt) ~= "table" then return false end
  if S.rt ~= nil and rt ~= S.rt then return false end
  local t = resolveNow(rt, now)
  S.lastNow = t
  local nativeReadyNow = nativeCapable()
  S.nativeReady = nativeReadyNow
  local ownedApiNow = hasOwnedApi()
  local ownedNow = nativeOwned()
  S.hasOwnedApi = ownedApiNow
  S.nativeOwned = ownedNow
  if nativeReadyNow and ownedApiNow then
    if ownedNow then
      S.notOwnedSince = nil
    elseif S.notOwnedSince == nil then
      S.notOwnedSince = t
    end
  else
    S.notOwnedSince = nil
  end

  -- Always read the real snapshot, even when native mode hides the panel, so
  -- the independent disconnect hotkey knows whether a real connection exists.
  local okB, snap = pcall(Panel.build, rt, t)
  if not okB or type(snap) ~= "table" then
    logOnce(rt, "build", "game panel: Panel.build failed: " .. tostring(snap))
    restoreNativeIfHid()
    clearObjects()
    S.visible = false
    S.lastSnapActive = false
    return false
  end
  S.lastSnap = snap
  local active = isActiveSnapshot(rt, snap)
  S.lastSnapActive = active

  if S.pendingToggle then
    S.pendingToggle = false
    if active then
      local effective = currentShowDecision(nativeReadyNow)
      S.toggleOverride = not effective
      S.lateHideShow = nil
      S.toggleTriggered = (S.toggleTriggered or 0) + 1
      if type(rt.log) == "function" then
        pcall(rt.log, "game panel: toggle -> " .. tostring(S.toggleOverride))
      end
    else
      S.hotkeyIgnored = (S.hotkeyIgnored or 0) + 1
    end
  end

  if S.pendingDisconnect then
    S.pendingDisconnect = false
    if active and rt.phase ~= "loading" and rt.phase ~= "stopped" then
      S.hotkeyTriggered = (S.hotkeyTriggered or 0) + 1
      local ok = false
      local errDetail = nil
      if type(rt.requestDisconnect) == "function" then
        local okCall, res = pcall(rt.requestDisconnect, "game_panel_hotkey")
        if not okCall then
          errDetail = "requestDisconnect error: " .. tostring(res)
        elseif res == false then
          errDetail = "requestDisconnect returned false"
        else
          ok = true
        end
      elseif type(rt.net) == "table" and type(rt.net.close) == "function" then
        local okCall, res = pcall(rt.net.close, rt.net)
        if not okCall then
          errDetail = "net.close error: " .. tostring(res)
        elseif res == false then
          errDetail = "net.close returned false"
        else
          ok = true
        end
      else
        errDetail = "no disconnect API"
      end
      restoreNativeIfHid()
      pcall(clearObjects)
      S.visible = false
      S.lastSnapActive = false
      S.toggleOverride = nil
      S.lateHideShow = nil
      if type(rt.log) == "function" then
        if ok then
          pcall(rt.log, "game panel: disconnect hotkey (" .. tostring(S.hotkey) .. ")")
        else
          pcall(rt.log, "game panel: disconnect hotkey (" .. tostring(S.hotkey)
            .. ") failed: " .. tostring(errDetail or "unknown"))
        end
      end
      if ok then
        S.lastError = nil
      else
        S.lastError = "DISCONNECT_FAILED: " .. tostring(errDetail or "unknown")
      end
      return ok
    end
    S.hotkeyIgnored = (S.hotkeyIgnored or 0) + 1
  end

  if not active then
    restoreNativeIfHid()
    local had = clearObjects()
    S.visible = false
    S.toggleOverride = nil
    S.lateHideShow = nil
    S.lastError = nil
    return had
  end

  -- S-1: the 600ms hide-confirm window only yields to native temporarily.
  -- A delayed OverlayShow(false) may still land after that timeout; if native
  -- ownership/visibility actually drops (owned=false, visible=false), resume
  -- the explicit toggle on this tick instead of leaving both panels hidden.
  -- F8 hide keeps owned=true, visible=false and cancels the pending intent.
  if S.lateHideShow then
    if nativeReadyNow and not ownedNow and not nativeVisible() then
      S.lateHideShow = nil
      S.toggleOverride = true
      S.hidNative = true -- our delayed hide landed; restore native on close
    elseif nativeReadyNow and ownedNow and not nativeVisible() then
      S.lateHideShow = nil
    end
  end

  -- Our HUD is already showing and native became truly visible again (F8
  -- re-show or restored from minimized): yield immediately. Do not call
  -- OverlayShow(false) to fight the user, and never restore anything later.
  if S.visible and nativeReadyNow and nativeVisible() then
    S.hidNative = false
    S.hideRequestAt = nil
    S.toggleOverride = false
    S.lateHideShow = nil
    local had = clearObjects()
    S.visible = false
    return had
  end

  local wantShow = currentShowDecision(nativeReadyNow)
  if wantShow and nativeReadyNow then
    local vis = nativeVisible()
    if vis then
      if S.hidNative then
        if S.hideRequestAt ~= nil and t >= S.hideRequestAt
          and (t - S.hideRequestAt) < HIDE_CONFIRM_MS then
          -- HC.OverlayShow(false) posts a window message and is asynchronous.
          -- Wait for the native thread to actually hide before drawing so the
          -- two panels never overlap; bounds the wait with HIDE_CONFIRM_MS.
          local had = clearObjects()
          S.visible = false
          return had
        end
        -- Native is still (or again) visible after our hide request: either
        -- the user explicitly re-showed it (F8) or the hide did not apply.
        -- Respect the native window and yield without drawing on top of it.
        S.hidNative = false
        S.hideRequestAt = nil
        S.toggleOverride = false
        -- Keep the explicit-toggle intent alive for a delayed hide (S-1).
        S.lateHideShow = true
        wantShow = false
      else
        local okHide = overlayShow(false)
        if okHide then
          S.hidNative = true
          S.hideRequestAt = t
          if nativeVisible() == false then
            S.hideRequestAt = nil
          else
            local had = clearObjects()
            S.visible = false
            return had
          end
        else
          wantShow = false
          S.lastError = "NATIVE_HIDE_FAILED"
          logOnce(rt, "nativehide",
            "game panel: native overlay visible and OverlayShow(false) failed; not drawing")
        end
      end
    elseif S.hideRequestAt ~= nil then
      S.hideRequestAt = nil
    end
  end

  if not wantShow then
    restoreNativeIfHid()
    local had = clearObjects()
    S.visible = false
    return had
  end

  if S.renderFailedAt ~= nil and t >= S.renderFailedAt and (t - S.renderFailedAt) < 1000 then
    return false
  end
  local toggleHint = S.toggleRegistered and S.toggleHotkey or nil
  local disconnectHint = S.hotkeyRegistered and S.hotkey or nil
  local spec = buildLines(snap, toggleHint, disconnectHint)
  local okR, changed = renderLines(rt, spec)
  if not okR then
    S.renderErrors = (S.renderErrors or 0) + 1
    S.renderFailedAt = t
    S.lastError = tostring(changed)
    restoreNativeIfHid()
    clearObjects()
    S.visible = false
    logOnce(rt, "render", "game panel: render failed: " .. tostring(changed))
    return false
  end
  S.renderFailedAt = nil
  S.visible = true
  if changed then S.renderCount = (S.renderCount or 0) + 1 end
  return true
end

function GamePanel.clear(reason)
  restoreNativeIfHid()
  local had = clearObjects()
  S.visible = false
  S.lastSnapActive = false
  S.pendingToggle = false
  S.pendingDisconnect = false
  S.toggleOverride = nil
  S.hideRequestAt = nil
  S.lateHideShow = false
  S.lastClearReason = tostring(reason or "")
  S.clearCount = (S.clearCount or 0) + 1
  return had
end

function GamePanel.uninstall()
  restoreNativeIfHid()
  clearObjects()
  S.installed = false
  S.enabled = false
  S.available = false
  S.reason = "STOPPED"
  S.visible = false
  S.lastSnapActive = false
  S.hotkeyRegistered = false
  S.toggleRegistered = false
  S.pendingDisconnect = false
  S.pendingToggle = false
  S.toggleOverride = nil
  S.lastSnap = nil
  S.lastLineCount = 0
  S.nativeReady = false
  S.nativeOwned = false
  S.hasOwnedApi = false
  S.notOwnedSince = nil
  S.hidNative = false
  S.hideRequestAt = nil
  S.lateHideShow = false
  S.lastNow = nil
  S.rt = nil
  S.opts = {}
  S.cfg = {}
  S.injected = nil
  S.warned = {}
  S.boxes = {}
  S.lastClearReason = "stop"
  S.reprobeAt = nil
  return true
end

function GamePanel.status()
  local n = 0
  if type(S.boxes) == "table" then
    for i = 1, #S.boxes do if S.boxes[i] ~= nil then n = n + 1 end end
  end
  local state = nil
  if type(S.lastSnap) == "table" then state = S.lastSnap.state end
  return {
    version = GamePanel.version,
    installed = S.installed == true,
    enabled = S.enabled == true,
    available = S.available == true,
    visible = S.visible == true,
    boxes = n,
    lines = S.lastLineCount or 0,
    reason = S.reason,
    hotkey = S.hotkey,
    toggleHotkey = S.toggleHotkey,
    hotkeyRegistered = S.hotkeyRegistered == true,
    toggleRegistered = S.toggleRegistered == true,
    hotkeyCalls = S.hotkeyCalls or 0,
    hotkeyTriggered = S.hotkeyTriggered or 0,
    togglePressed = S.togglePressed or 0,
    toggleTriggered = S.toggleTriggered or 0,
    hotkeyIgnored = S.hotkeyIgnored or 0,
    pendingToggle = S.pendingToggle == true,
    pendingDisconnect = S.pendingDisconnect == true,
    toggleOverride = S.toggleOverride,
    nativeReady = S.nativeReady == true,
    nativeOwned = S.nativeOwned == true,
    nativeNotOwnedSince = S.notOwnedSince,
    nativeHidden = S.hidNative == true,
    hidePending = S.hideRequestAt ~= nil,
    lateHidePending = S.lateHideShow == true,
    nativeRestores = S.nativeRestores or 0,
    lastState = state,
    lastNow = S.lastNow,
    renderCount = S.renderCount or 0,
    renderErrors = S.renderErrors or 0,
    clearCount = S.clearCount or 0,
    lastClearReason = S.lastClearReason,
    lastError = S.lastError,
  }
end

GamePanel.stop = GamePanel.uninstall
GamePanel.tick = GamePanel.update
GamePanel.prettyHotkey = prettyHotkey
GamePanel.isActiveState = function(st) return ACTIVE_STATES[tostring(st)] == true end

return GamePanel
