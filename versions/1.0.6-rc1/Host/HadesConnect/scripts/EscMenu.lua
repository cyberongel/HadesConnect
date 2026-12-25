-- EscMenu.lua - HadesConnect 1.0.6 batch1: standalone, optional Esc-menu
-- operability module (pure Lua 5.2). Separate from continuous running
-- (Focus.lua owns RequireFocusToUpdate; this module never touches it) and
-- separate from networking (no Net/Sync calls, never gates a tick).
--
-- Real-game evidence (read-only Hades scripts):
--   * UIScripts.lua:84  OnMenuOpened{'PauseScreen', ...}
--     UIScripts.lua:97  OnMenuCloseFinished{'PauseScreen', ...}
--     UIScripts.lua:2431 OnScreenOpened(args) -> ActiveScreens[flag] = {...}
--     UIScripts.lua:2444 function IsScreenOpen( flag ) return ActiveScreens[flag] ~= nil end
--     UIScripts.lua:2454 OnScreenClosed clears ActiveScreens[flag]
--     UIScripts.lua:2477 function IsPauseBlocked()
--   * GetConfigOptionValue({Name=...}) / SetConfigOption({Name=..., Value=bool})
--     are the only option APIs (DebugScripts.lua:60-67); no cache API exists.
--   * Real-machine test 2026-12-22 (docs/06): the pause-blocking option left
--     the Esc (PauseScreen) menu unresponsive/unshown. This module therefore
--     never writes the pause-blocking value; it only keeps/restores the known
--     original allowed value (true) while the mod holds a multiplayer session.
--
-- Hard rules honoured:
--   * Never calls OpenMenu/ExitMenu/FreezePlayerUnit/UnfreezePlayerUnit/
--     AddInputBlock/RemoveInputBlock/PauseGame/AutoPlayOn/AutoPlayOff/
--     ToggleConfigOption/UseMouse/FastForward.
--   * Only option write in this file is SetConfigOption({Name="AllowPause",
--     Value=true}); no code path can write any other value or key.
--   * No cross-thread calls; all work happens in inst:update(now) on the game
--     Lua thread. No new _G globals; no writes to rt.
--   * Baseline is kept in this instance's own memory (not HC.FocusBaseline),
--     so co-resident Focus.lua never sees or clears an AllowPause baseline it
--     does not own, and this module never touches the native baseline slot.
--   * Read-only menu observation (IsScreenOpen("PauseScreen"), IsPauseBlocked)
--     is optional and pcall-isolated: missing APIs simply report nil.
--   * This module never changes freshness/stall state and never makes a
--     stopped engine look alive.
--
-- Opt-in / disable:
--   rt.opts.esc == false (or "off"/"disabled"/"false"/"none", or
--   {enabled=false}) disables the module: install returns a disabled instance
--   whose update/close are no-ops and which never writes options.
--   Any other value (including nil) enables the module.
--   Conflict guard: if rt.opts.focus explicitly opts into pause management
--   (allowPause=true / pause / allowpause / both, or keys including
--   "AllowPause"), EscMenu stays passive and reports
--   blocked="focus_allowpause_conflict" (default Focus policy never touches
--   AllowPause, so the default combination is clean and disjoint).
--
-- Instance API: install(rt) -> { update(now), close(), status() }
--   update(now) -> true while enabled and not closed; false when disabled/closed.
--   close() -> true; restores true if this instance changed the value and
--   clears local state; idempotent.

local EscMenu = { version = "1.0.6-b1" }

EscMenu.KEY_PAUSE = "AllowPause"
EscMenu.DESIRED_VALUE = true

local KEY = "AllowPause"
local HOLD_NET = { hosting = true, connected = true, connecting = true, reconnecting = true }
local LOG_TAIL_MAX = 40
local RECENT_LOG_MAX = 8

local function appendLog(self, msg)
  local tail = self.logTail
  tail[#tail + 1] = msg
  if #tail > LOG_TAIL_MAX then table.remove(tail, 1) end
  local rt = self.rt
  if type(rt) == "table" and type(rt.log) == "function" then
    pcall(rt.log, "esc: " .. msg)
    return
  end
  local hc = rawget(_G, "HC")
  if type(hc) == "table" and type(hc.Log) == "function" then
    pcall(hc.Log, "[HadesConnect][esc] " .. msg)
  end
end

local function logOnce(self, tag, msg)
  if self.lastLog[tag] == msg then return end
  self.lastLog[tag] = msg
  appendLog(self, msg)
end

local function truthyTrue(v)
  if v == true then return true end
  if type(v) == "string" then
    local s = v:match("^%s*(.-)%s*$"):lower()
    return s == "true" or s == "1" or s == "on" or s == "yes"
  end
  return false
end

local function truthyFalse(v)
  if v == false then return true end
  if type(v) == "string" then
    local s = v:match("^%s*(.-)%s*$"):lower()
    return s == "false" or s == "0" or s == "off" or s == "no" or s == "none" or s == "disabled"
  end
  return false
end

local function focusOwnsAllowPause(rt)
  local opts = nil
  if type(rt) == "table" then opts = rt.opts end
  local fo = nil
  if type(opts) == "table" then fo = opts.focus end
  if fo == nil or fo == false then return false end
  if type(fo) == "string" then
    local s = fo:match("^%s*(.-)%s*$"):lower()
    return s == "allowpause" or s == "pause" or s == "both"
  end
  if type(fo) == "table" then
    if truthyTrue(fo.allowPause) then return true end
    if type(fo.keys) == "table" then
      for i = 1, #fo.keys do
        if fo.keys[i] == KEY then return true end
      end
    end
  end
  return false
end

local function resolvePolicy(rt)
  local opts = nil
  if type(rt) == "table" then opts = rt.opts end
  local v = nil
  if type(opts) == "table" then v = opts.esc end
  local disabled = false
  local unknown = nil
  if v == false then
    disabled = true
  elseif type(v) == "string" then
    local s = v:match("^%s*(.-)%s*$"):lower()
    if s == "" or s == "on" or s == "true" or s == "default" or s == "enabled" then
      disabled = false
    elseif truthyFalse(s) then
      disabled = true
    else
      unknown = s
    end
  elseif type(v) == "table" then
    if truthyFalse(v.enabled) then disabled = true end
  end
  local conflict = nil
  if focusOwnsAllowPause(rt) then conflict = "focus_allowpause_conflict" end
  local source = "default"
  if v ~= nil then source = "opts" end
  return {
    enabled = not disabled,
    conflict = conflict,
    unknown = unknown,
    source = source,
  }
end

local function readOptionTwice(key)
  local get = rawget(_G, "GetConfigOptionValue")
  if type(get) ~= "function" then return nil, "no_get_api" end
  local ok1, v1 = pcall(get, { Name = key })
  if not ok1 then return nil, "get_error" end
  if v1 == nil then return nil, "key_missing" end
  if type(v1) ~= "boolean" then return nil, "non_boolean" end
  local ok2, v2 = pcall(get, { Name = key })
  if not ok2 then return nil, "get_error" end
  if v2 == nil then return nil, "key_missing" end
  if type(v2) ~= "boolean" then return nil, "non_boolean" end
  if v1 ~= v2 then return nil, "unstable_read" end
  return v1, nil
end

-- The ONLY write in this module. Literal true, literal key only.
local function writeOptionTrue()
  local set = rawget(_G, "SetConfigOption")
  if type(set) ~= "function" then return false, "no_set_api" end
  local ok = pcall(set, { Name = KEY, Value = true })
  if not ok then return false, "set_error" end
  return true, nil
end

local function observeMenu(self)
  local fn = rawget(_G, "IsScreenOpen")
  if type(fn) ~= "function" then
    self.menuOpen = nil
    self.menuApiMissing = true
  else
    local ok, v = pcall(fn, "PauseScreen")
    if ok and type(v) == "boolean" then
      self.menuOpen = v
      self.menuApiMissing = false
    else
      self.menuOpen = nil
      self.menuApiMissing = true
    end
  end
  local fn2 = rawget(_G, "IsPauseBlocked")
  if type(fn2) ~= "function" then
    self.pauseBlocked = nil
    self.pauseBlockedApiMissing = true
  else
    local ok, v = pcall(fn2)
    if ok and type(v) == "boolean" then
      self.pauseBlocked = v
      self.pauseBlockedApiMissing = false
    else
      self.pauseBlocked = nil
      self.pauseBlockedApiMissing = true
    end
  end
end

local function holdingReason(self)
  local rt = self.rt
  if type(rt) ~= "table" then return false, nil end
  if rt.phase == "stopped" then return false, "stopped" end
  if self.netState ~= nil and HOLD_NET[self.netState] == true then
    return true, "net:" .. tostring(self.netState)
  end
  local intent = rt.intent
  if intent ~= nil and intent ~= false then return true, "intent" end
  return false, self.netState or "idle"
end

-- Keep the pause option operable while holding. The only value ever written
-- is true, and only when this instance has observed the original true.
local function guardHolding(self, now)
  local cur, rerr = readOptionTwice(KEY)
  if cur == nil then
    self.retryApply = true
    self.blocked = rerr
    logOnce(self, "guard", "blocked AllowPause: " .. tostring(rerr))
    return false
  end
  if cur == true then
    self.blocked = nil
    self.retryApply = nil
    if self.baselineValue == nil then
      self.baselineValue = true
      appendLog(self, "observe AllowPause=true (local baseline; no native slot used)")
    end
    self.applied = true
    self.lastLog["guard"] = nil
    return true
  end
  -- cur is boolean false here.
  if self.baselineValue == true then
    local okw, werr = writeOptionTrue()
    if not okw then
      self.retryApply = true
      self.blocked = werr
      logOnce(self, "guard", "blocked AllowPause: write failed (" .. tostring(werr) .. ")")
      return false
    end
    local back, bErr = readOptionTwice(KEY)
    if back ~= true then
      self.retryApply = true
      self.blocked = bErr or "readback_mismatch"
      logOnce(self, "guard", "blocked AllowPause: readback " .. tostring(back) .. " (" .. tostring(bErr) .. ")")
      return false
    end
    self.applied = true
    self.guardWrites = self.guardWrites + 1
    self.lastWriteAt = now
    self.retryApply = nil
    self.blocked = nil
    self.lastLog["guard"] = nil
    appendLog(self, "guarded AllowPause=true (Esc menu kept operable, local baseline true)")
    return true
  end
  -- Original value is false (or unknown): respect it, never write the blocking value.
  self.sawFalse = true
  self.blocked = "allowpause_false_untouched"
  logOnce(self, "guard", "blocked AllowPause: " .. tostring(self.blocked))
  return false
end

-- Release on disconnect/stop/close: if this instance guarded the option and it
-- is currently false, restore true (only true) and drop local state.
local function release(self, why, now)
  if not self.applied then
    self.baselineValue = nil
    self.retryApply = nil
    self.blocked = nil
    self.lastLog["release"] = nil
    return true
  end
  local cur, rerr = readOptionTwice(KEY)
  if cur == nil then
    self.blocked = rerr
    logOnce(self, "release", "release pending AllowPause: cannot read (" .. tostring(rerr) .. ")")
    return false
  end
  if cur ~= true then
    local okw, werr = writeOptionTrue()
    if not okw then
      self.blocked = werr
      logOnce(self, "release", "release pending AllowPause: restore write failed (" .. tostring(werr) .. ")")
      return false
    end
    local back, bErr = readOptionTwice(KEY)
    if back ~= true then
      self.blocked = bErr or "restore_readback_mismatch"
      logOnce(self, "release", "release pending AllowPause: restore not confirmed (" .. tostring(back) .. "/" .. tostring(bErr) .. ")")
      return false
    end
  end
  self.applied = false
  self.baselineValue = nil
  self.retryApply = nil
  self.blocked = nil
  self.lastLog["release"] = nil
  self.lastLog["guard"] = nil
  appendLog(self, "release AllowPause: restored true [" .. tostring(why) .. "]")
  return true
end

local function instUpdate(self, now)
  if self.closed then return false end
  if not self.enabled then return false end
  local rt = self.rt
  if type(rt) ~= "table" then return false end
  now = tonumber(now)
  self.updateCount = self.updateCount + 1
  if now ~= nil then self.lastUpdateAt = now end
  observeMenu(self)
  local net = rt.net
  if type(net) == "table" and type(net.state) == "function" then
    local ok, v = pcall(net.state, net)
    if ok and type(v) == "string" then self.netState = v end
  end
  local holding, why = holdingReason(self)
  self.holding = holding
  self.holdReason = why
  local t = now or self.lastUpdateAt or 0
  if self.policy.conflict ~= nil then
    self.blocked = self.policy.conflict
    return true
  end
  if holding then
    guardHolding(self, t)
  else
    release(self, why or "not_holding", t)
  end
  return true
end

local function instClose(self)
  if self.closed then return true end
  local t = self.lastUpdateAt or 0
  if self.applied then
    release(self, "close", t)
  end
  self.baselineValue = nil
  self.closed = true
  self.holding = false
  self.holdReason = "closed"
  self.menuOpen = nil
  self.pauseBlocked = nil
  appendLog(self, "closed")
  return true
end

local function instStatus(self)
  local cur, rerr = readOptionTwice(KEY)
  local out = {
    version = self.version,
    enabled = self.enabled,
    closed = self.closed,
    policySource = self.policy.source,
    policyUnknown = self.policy.unknown,
    conflict = self.policy.conflict,
    holding = self.holding,
    holdReason = self.holdReason,
    netState = self.netState,
    menuOpen = self.menuOpen,
    pauseBlocked = self.pauseBlocked,
    menuApiMissing = self.menuApiMissing == true,
    pauseBlockedApiMissing = self.pauseBlockedApiMissing == true,
    desiredValue = true,
    applied = self.applied == true,
    baselinePresent = self.baselineValue ~= nil,
    baseline = self.baselineValue,
    baselineError = nil,
    current = cur,
    readError = rerr,
    guardWrites = self.guardWrites or 0,
    retryApply = self.retryApply == true,
    blocked = self.blocked,
    sawFalse = self.sawFalse == true,
    updateCount = self.updateCount,
    lastUpdateAt = self.lastUpdateAt,
    lastWriteAt = self.lastWriteAt,
    recentLogs = {},
  }
  local n = #self.logTail
  local start = n - RECENT_LOG_MAX + 1
  if start < 1 then start = 1 end
  for i = start, n do
    out.recentLogs[#out.recentLogs + 1] = self.logTail[i]
  end
  return out
end

function EscMenu.install(rt)
  local policy = resolvePolicy(rt)
  local self = {
    version = EscMenu.version,
    rt = rt,
    enabled = policy.enabled,
    policy = policy,
    closed = false,
    netState = nil,
    holding = false,
    holdReason = nil,
    menuOpen = nil,
    pauseBlocked = nil,
    menuApiMissing = false,
    pauseBlockedApiMissing = false,
    applied = false,
    baselineValue = nil,
    guardWrites = 0,
    lastWriteAt = nil,
    retryApply = false,
    blocked = nil,
    sawFalse = false,
    lastLog = {},
    logTail = {},
    updateCount = 0,
    lastUpdateAt = nil,
  }
  self.update = instUpdate
  self.close = instClose
  self.status = instStatus
  if self.enabled then
    local suffix = ""
    if policy.conflict ~= nil then suffix = " conflict=" .. policy.conflict end
    appendLog(self, "installed key=AllowPause desired=true only source=" .. tostring(policy.source) .. suffix)
  end
  return self
end

return EscMenu
