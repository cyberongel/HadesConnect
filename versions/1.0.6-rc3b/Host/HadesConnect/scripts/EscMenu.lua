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

-- Game APIs may be exposed through _G.__index (table or function) or through
-- _G's metatable instead of raw fields. Every lookup is pcall-isolated so a
-- throwing/missing __index behaves exactly like a missing API.
local function safeIndex(tbl, key)
  if type(tbl) ~= "table" then return nil end
  local ok, v = pcall(rawget, tbl, key)
  if ok and v ~= nil then return v end
  local ok2, v2 = pcall(function() return tbl[key] end)
  if ok2 then return v2 end
  return nil
end

local function globalValue(name)
  local ok, v = pcall(rawget, _G, name)
  if ok and v ~= nil then return v end
  local okIdx, idx = pcall(rawget, _G, "__index")
  if okIdx and idx ~= nil then
    if type(idx) == "table" then
      local v2 = safeIndex(idx, name)
      if v2 ~= nil then return v2 end
    elseif type(idx) == "function" then
      local ok3, v3 = pcall(idx, _G, name)
      if ok3 and v3 ~= nil then return v3 end
    end
  end
  local ok4, v4 = pcall(function() return _G[name] end)
  if ok4 then return v4 end
  return nil
end

local function globalFn(name)
  local v = globalValue(name)
  if type(v) == "function" then return v end
  return nil
end

local function appendLog(self, msg)
  local tail = self.logTail
  tail[#tail + 1] = msg
  if #tail > LOG_TAIL_MAX then table.remove(tail, 1) end
  local rt = self.rt
  if type(rt) == "table" and type(rt.log) == "function" then
    pcall(rt.log, "esc: " .. msg)
    return
  end
  local hc = globalValue("HC")
  local hcLog = safeIndex(hc, "Log")
  if type(hc) == "table" and type(hcLog) == "function" then
    pcall(hcLog, "[HadesConnect][esc] " .. msg)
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
  local get = globalFn("GetConfigOptionValue")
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
  local set = globalFn("SetConfigOption")
  if type(set) ~= "function" then return false, "no_set_api" end
  local ok = pcall(set, { Name = KEY, Value = true })
  if not ok then return false, "set_error" end
  return true, nil
end

local function observeMenu(self)
  local fn = globalFn("IsScreenOpen")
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
  local fn2 = globalValue("IsPauseBlocked")
  if self.onlineWrapInstalled and fn2 == self.onlineWrapper
    and type(self.onlineOriginalPauseBlocked) == "function" then
    fn2 = self.onlineOriginalPauseBlocked
  end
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

-- ===========================================================================
-- Online Esc: lightweight non-pausing menu (online established only)
-- ===========================================================================
local ONLINE_FREEZE_FLAG = "HadesConnect_OnlineEscMenu"
local ONLINE_NOTIFY = "HadesConnect_OnlineEscMenu_Input"
-- All custom components share one layer. Hades draws same-Group screen
-- obstacles in creation order (SeedControlScreen.lua / CodexScripts.lua), so
-- the full-screen dim background is created first and buttons later; the
-- background swallows clicks outside the buttons and buttons stay clickable.
local ONLINE_GROUP = "Combat_Menu"
-- Hades colors are 0-255 (G/UIData.lua, G/Color.lua); backgrounds are dimmed
-- with SetAlpha fractions like CodexScripts.lua BackgroundTint.
local ONLINE_COLORS = {
  dim = { 0, 0, 0, 255 },
  panel = { 24, 28, 38, 255 },
  title = { 255, 224, 150, 255 },
  warn = { 255, 120, 110, 255 },
  help = { 220, 230, 245, 255 },
  cont = { 255, 255, 255, 255 },
  disc = { 255, 205, 195, 255 },
}
local ONLINE_TEXT = {
  title = "联机暂停 · ONLINE ESC",
  warning = "仍在战斗 · 游戏与联机继续 · STILL IN COMBAT",
  help = "Esc 或「继续」关闭；不暂停，不断线。 Esc / Continue",
  helpConfirm = "断开将结束联机会话；取消保持运行。 Confirm Disconnect / Cancel",
  cont = "继续 Continue",
  disc = "断开 Disconnect",
  cancel = "取消 Cancel",
  confirm = "确认断开 Confirm",
}

local onlineClose, onlineWorker, onlineSetConfirm, onlineOpenMenu
local onlineHoldsWrapper, ensureOnlineWrapper

local function onlineEscapeDown(self)
  local hc = globalValue("HC")
  if type(hc) ~= "table" then return false, false end
  local fn = safeIndex(hc, "GameEscapeDown")
  if type(fn) ~= "function" then return false, false end
  local ok, v = pcall(fn)
  if not ok or type(v) ~= "boolean" then return false, false end
  return v, true
end

local function onlineEligible(self)
  local rt = self.rt
  if type(rt) ~= "table" then return false end
  if rt.phase ~= "ready" then return false end
  if rt.inMap ~= true then return false end
  local net = rt.net
  if type(net) ~= "table" then return false end
  if type(net.isConnected) ~= "function" then return false end
  local ok, conn = pcall(net.isConnected, net)
  if not ok or conn ~= true then return false end
  if type(net.confirmedCount) ~= "function" then return false end
  local ok2, count = pcall(net.confirmedCount, net)
  if not ok2 then return false end
  count = tonumber(count)
  if count == nil or count < 2 then return false end
  return true
end

local function onlineMissingApi(self)
  local needed = {
    "IsPauseBlocked",
    "CreateScreenComponent", "CreateTextBox", "ModifyTextBox", "DestroyTextBox",
    "Destroy", "SetScale", "SetColor", "SetAlpha",
    "FreezePlayerUnit", "UnfreezePlayerUnit", "thread", "waitUntil",
    "NotifyOnInteract", "killWaitUntilThreads",
  }
  for i = 1, #needed do
    local name = needed[i]
    if type(globalValue(name)) ~= "function" then return name end
  end
  if type(globalValue("NotifyResultsTable")) ~= "table" then return "NotifyResultsTable" end
  local hc = globalValue("HC")
  if type(hc) ~= "table" or type(safeIndex(hc, "GameEscapeDown")) ~= "function" then
    return "HC.GameEscapeDown"
  end
  local rt = self.rt
  if type(rt) ~= "table" or type(safeIndex(rt, "requestDisconnect")) ~= "function" then
    return "rt.requestDisconnect"
  end
  return nil
end

onlineHoldsWrapper = function(self)
  if type(self) ~= "table" or self.onlineWrapInstalled ~= true then return false end
  if type(self.onlineWrapper) ~= "function" then return false end
  return rawget(_G, "IsPauseBlocked") == self.onlineWrapper
end

local function onlineShouldSwallow(self)
  if self.closed or not self.enabled then return false end
  if not onlineHoldsWrapper(self) then return false end
  if self.onlineWrapReplaced then return false end
  if self.policy ~= nil and self.policy.conflict ~= nil then return false end
  if self.onlineFailed then return false end
  if onlineMissingApi(self) ~= nil then return false end
  if not onlineEligible(self) then return false end
  if self.onlineOpen then return true end
  local down, hasDown = onlineEscapeDown(self)
  return hasDown and down == true
end

local function onlineNativeBlocked(self)
  local fn = globalValue("IsPauseBlocked")
  if onlineHoldsWrapper(self) and type(self.onlineOriginalPauseBlocked) == "function" then
    fn = self.onlineOriginalPauseBlocked
  end
  if type(fn) ~= "function" then return false end
  local ok, v = pcall(fn)
  return ok and v == true
end

local function onlinePrimeEscEdge(self)
  local down, hasDown = onlineEscapeDown(self)
  if hasDown then
    self.onlineEscSeen = true
    self.onlineEscWasDown = down
  else
    self.onlineEscSeen = false
    self.onlineEscWasDown = false
  end
end

onlineClose = function(self, why)
  local had = self.onlineOpen == true or self.onlineFrozen == true
    or (type(self.onlineUiIds) == "table" and #self.onlineUiIds > 0)
  self.onlineToken = (self.onlineToken or 0) + 1
  local notify = self.onlineNotify
  if notify ~= nil then
    local kill = globalFn("killWaitUntilThreads")
    if kill ~= nil then pcall(kill, notify) end
    local results = globalValue("NotifyResultsTable")
    if type(results) == "table" then results[notify] = nil end
    self.onlineNotify = nil
  end
  local ids = self.onlineUiIds
  if type(ids) == "table" then
    local dtext = globalFn("DestroyTextBox")
    local destroy = globalFn("Destroy")
    for i = #ids, 1, -1 do
      local id = ids[i]
      if dtext ~= nil then pcall(dtext, { Id = id }) end
      if destroy ~= nil then pcall(destroy, { Id = id }) end
    end
  end
  self.onlineUiIds = {}
  if self.onlineFrozen then
    local unfreeze = globalFn("UnfreezePlayerUnit")
    local flag = self.onlineFreezeFlag or ONLINE_FREEZE_FLAG
    if unfreeze ~= nil then
      local ok = pcall(unfreeze, flag)
      if ok then
        self.onlineFrozen = false
        self.onlineFreezeFlag = nil
      else
        appendLog(self, "online unfreeze failed [" .. tostring(why) .. "]")
      end
    else
      appendLog(self, "online unfreeze unavailable [" .. tostring(why) .. "]")
    end
  end
  self.onlineOpen = false
  self.onlineConfirm = false
  self.onlineContinueId = nil
  self.onlineDisconnectId = nil
  self.onlineHelperTextId = nil
  self.onlineOpenLoadGen = nil
  if had then
    appendLog(self, "online menu closed (" .. tostring(why) .. ")")
  end
end

-- UI/input failure path: close UI, release the dedicated freeze, clear the
-- waiter/result slot and latch native Esc fallback until the next load.
local function onlineAbort(self, why, msg)
  local rt = self.rt
  onlineClose(self, why)
  self.onlineFailed = true
  self.onlineFailLoadGen = type(rt) == "table" and rt.loadGen or nil
  appendLog(self, tostring(msg) .. "; native Esc fallback")
end

onlineSetConfirm = function(self, value)
  self.onlineConfirm = value == true
  local modify = globalFn("ModifyTextBox")
  local function setText(id, text)
    if id == nil then return end
    if modify == nil then
      appendLog(self, "online label update unavailable")
      return
    end
    local ok, err = pcall(modify, { Id = id, Text = text })
    if not ok then
      appendLog(self, "online label update failed: " .. tostring(err))
    end
  end
  if self.onlineConfirm then
    setText(self.onlineContinueId, ONLINE_TEXT.cancel)
    setText(self.onlineDisconnectId, ONLINE_TEXT.confirm)
    setText(self.onlineHelperTextId, ONLINE_TEXT.helpConfirm)
  else
    setText(self.onlineContinueId, ONLINE_TEXT.cont)
    setText(self.onlineDisconnectId, ONLINE_TEXT.disc)
    setText(self.onlineHelperTextId, ONLINE_TEXT.help)
  end
end

onlineWorker = function(self, token, notify)
  while self.onlineOpen == true and self.onlineToken == token do
    local notifyFn = globalFn("NotifyOnInteract")
    local waitFn = globalFn("waitUntil")
    if notifyFn == nil or waitFn == nil then
      onlineAbort(self, "input_api_missing", "online menu failed: input API missing")
      return
    end
    local okNotify, notifyErr = pcall(notifyFn, {
      Ids = { self.onlineContinueId, self.onlineDisconnectId },
      Notify = notify,
    })
    if not okNotify then
      onlineAbort(self, "input_notify_failed",
        "online menu failed: input notify " .. tostring(notifyErr))
      return
    end
    -- Real Main.lua waitUntil yields {wait=-1,event=notify} or immediately
    -- consumes a pending _events[notify]; killWaitUntilThreads only clears
    -- _eventListeners[notify], so stale results are read-and-cleared here and
    -- unknown ids are ignored.
    -- Lua 5.2 target: pcall is yieldable, so a broken waitUntil/wait
    -- implementation is caught and the UI/freeze is rolled back too.
    local okWait, waitErr = pcall(waitFn, notify)
    if not okWait then
      if self.onlineOpen ~= true or self.onlineToken ~= token then return end
      onlineAbort(self, "input_wait_failed",
        "online menu failed: waitUntil " .. tostring(waitErr))
      return
    end
    if self.onlineOpen ~= true or self.onlineToken ~= token then return end
    local results = globalValue("NotifyResultsTable")
    if type(results) ~= "table" then
      onlineAbort(self, "input_results_missing", "online menu failed: NotifyResultsTable unavailable")
      return
    end
    local id = results[notify]
    results[notify] = nil
    if id == self.onlineContinueId then
      if self.onlineConfirm then
        onlineSetConfirm(self, false)
      else
        onlineClose(self, "continue")
        return
      end
    elseif id == self.onlineDisconnectId then
      if self.onlineConfirm then
        local rt = self.rt
        onlineClose(self, "disconnect_confirm")
        local req = type(rt) == "table" and safeIndex(rt, "requestDisconnect") or nil
        if type(req) == "function" then
          local okReq, reqErr = pcall(req, "esc_disconnect")
          if not okReq then
            appendLog(self, "requestDisconnect failed: " .. tostring(reqErr))
          end
        else
          appendLog(self, "requestDisconnect unavailable")
        end
        return
      else
        onlineSetConfirm(self, true)
      end
    end
  end
end

onlineOpenMenu = function(self)
  local rt = self.rt
  if not onlineHoldsWrapper(self) then
    logOnce(self, "online_fallback", "online menu fallback: IsPauseBlocked wrapper not held")
    return false
  end
  self.onlineUiIds = {}
  self.onlineConfirm = false
  self.onlineContinueId = nil
  self.onlineDisconnectId = nil
  self.onlineHelperTextId = nil

  local function need(name)
    local fn = globalFn(name)
    if fn == nil then error(name .. " unavailable") end
    return fn
  end

  local function addComponent(params)
    local comp = need("CreateScreenComponent")(params)
    if type(comp) ~= "table" or comp.Id == nil then
      error("CreateScreenComponent returned no Id")
    end
    self.onlineUiIds[#self.onlineUiIds + 1] = comp.Id
    return comp.Id
  end

  local function addText(parentId, text, size, color)
    local create = need("CreateTextBox")
    create({
      Id = parentId, Text = text, FontSize = size,
      OffsetX = 0, OffsetY = 0, Width = 780,
      Color = color, Font = "AlegreyaSansSCBold",
      Justification = "Center", ShadowBlur = 0,
      ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 },
    })
  end

  local function style(id, scale, color, alpha)
    need("SetScale")({ Id = id, Fraction = scale })
    need("SetColor")({ Id = id, Color = color })
    need("SetAlpha")({ Id = id, Fraction = alpha, Duration = 0 })
  end

  local ok, err = pcall(function()
    local cx = tonumber(globalValue("ScreenCenterX")) or 960
    local cy = tonumber(globalValue("ScreenCenterY")) or 540
    -- Backgrounds and buttons share ONLINE_GROUP and are created in draw/input
    -- order: full-screen dim obstacle first (blocks world clicks), panel, text,
    -- then ButtonDefault components on top.
    local bg = addComponent({ Name = "rectangle01", Group = ONLINE_GROUP, X = cx, Y = cy })
    style(bg, 8, ONLINE_COLORS.dim, 0.72)
    local panel = addComponent({ Name = "rectangle01", Group = ONLINE_GROUP, X = cx, Y = cy })
    style(panel, 4, ONLINE_COLORS.panel, 0.94)

    local title = addComponent({ Name = "BlankObstacle", Group = ONLINE_GROUP, X = cx, Y = cy - 150 })
    addText(title, ONLINE_TEXT.title, 30, ONLINE_COLORS.title)
    local warn = addComponent({ Name = "BlankObstacle", Group = ONLINE_GROUP, X = cx, Y = cy - 85 })
    addText(warn, ONLINE_TEXT.warning, 22, ONLINE_COLORS.warn)
    local help = addComponent({ Name = "BlankObstacle", Group = ONLINE_GROUP, X = cx, Y = cy - 30 })
    self.onlineHelperTextId = help
    addText(help, ONLINE_TEXT.help, 18, ONLINE_COLORS.help)

    local cont = addComponent({ Name = "ButtonDefault", Group = ONLINE_GROUP, X = cx - 160, Y = cy + 70, Scale = 1.0 })
    self.onlineContinueId = cont
    addText(cont, ONLINE_TEXT.cont, 22, ONLINE_COLORS.cont)
    local disc = addComponent({ Name = "ButtonDefault", Group = ONLINE_GROUP, X = cx + 160, Y = cy + 70, Scale = 1.0 })
    self.onlineDisconnectId = disc
    addText(disc, ONLINE_TEXT.disc, 22, ONLINE_COLORS.disc)

    local freeze = need("FreezePlayerUnit")
    freeze(ONLINE_FREEZE_FLAG, {})
    self.onlineFrozen = true
    self.onlineFreezeFlag = ONLINE_FREEZE_FLAG
  end)

  if not ok then
    onlineAbort(self, "open_failed", "online menu failed: " .. tostring(err))
    return false
  end

  self.onlineFailed = false
  self.onlineFailLoadGen = nil
  self.onlineOpen = true
  self.onlineConfirm = false
  self.onlineOpenLoadGen = type(rt) == "table" and rt.loadGen or nil
  self.onlineToken = (self.onlineToken or 0) + 1
  local token = self.onlineToken
  self.onlineNotify = ONLINE_NOTIFY
  local results = globalValue("NotifyResultsTable")
  if type(results) == "table" then results[ONLINE_NOTIFY] = nil end
  local threadFn = globalFn("thread")
  if threadFn == nil then
    onlineAbort(self, "open_failed", "online menu failed: thread unavailable")
    return false
  end
  local okThread, threadErr = pcall(threadFn, function()
    onlineWorker(self, token, ONLINE_NOTIFY)
  end)
  if not okThread then
    onlineAbort(self, "open_failed", "online menu failed: " .. tostring(threadErr))
    return false
  end
  -- Real thread() resumes the coroutine immediately; the worker may have
  -- aborted synchronously (input failure) and already closed/cleaned up.
  if self.onlineOpen ~= true or self.onlineToken ~= token then
    return false
  end
  self.lastLog["online_fallback"] = nil
  appendLog(self, "online menu opened (lightweight; world/net continue; freeze=" .. ONLINE_FREEZE_FLAG .. ")")
  return true
end

local function installOnlineWrapper(self)
  if self.closed or not self.enabled then return false end
  if self.policy ~= nil and self.policy.conflict ~= nil then return false end
  if self.onlineWrapReplaced then return false end
  if self.onlineWrapInstalled then
    if onlineHoldsWrapper(self) then return true end
    -- Lost our wrapper without going through ensure: never overwrite external.
    self.onlineWrapInstalled = false
    self.onlineWrapReplaced = true
    self.onlineWrapper = nil
    self.onlineOriginalPauseBlocked = nil
    self.onlineOriginalWasRaw = nil
    logOnce(self, "online_wrap_lost",
      "online IsPauseBlocked wrapper replaced externally; preserving external and native Esc")
    return false
  end
  local rawOrig = rawget(_G, "IsPauseBlocked")
  local orig, wasRaw = nil, false
  if type(rawOrig) == "function" then
    orig = rawOrig
    wasRaw = true
  else
    orig = globalFn("IsPauseBlocked")
    wasRaw = false
  end
  if type(orig) ~= "function" then return false end
  local wrapper = function(...)
    local ok, v = pcall(orig, ...)
    if not ok then error(v, 0) end
    if v == true then return true end
    if onlineShouldSwallow(self) then return true end
    return v
  end
  self.onlineOriginalPauseBlocked = orig
  self.onlineOriginalWasRaw = wasRaw
  self.onlineWrapper = wrapper
  rawset(_G, "IsPauseBlocked", wrapper)
  if rawget(_G, "IsPauseBlocked") ~= wrapper then
    self.onlineWrapper = nil
    self.onlineOriginalPauseBlocked = nil
    self.onlineOriginalWasRaw = nil
    logOnce(self, "online_wrap_lost", "online IsPauseBlocked wrapper not held; native Esc")
    return false
  end
  self.onlineWrapInstalled = true
  return true
end

-- Deferred/loss handling: retries installation only when we never held a
-- wrapper. Once our wrapper was installed and later replaced/deleted by an
-- external owner, onlineWrapReplaced latches and we never write the global again.
ensureOnlineWrapper = function(self)
  if self.closed then return false end
  if self.onlineWrapInstalled then
    if onlineHoldsWrapper(self) then return true end
    self.onlineWrapInstalled = false
    self.onlineWrapReplaced = true
    self.onlineWrapper = nil
    self.onlineOriginalPauseBlocked = nil
    self.onlineOriginalWasRaw = nil
    logOnce(self, "online_wrap_lost",
      "online IsPauseBlocked wrapper replaced externally; preserving external and native Esc")
    return false
  end
  if self.onlineWrapReplaced then return false end
  return installOnlineWrapper(self)
end

local function uninstallOnlineWrapper(self)
  if self.onlineWrapInstalled then
    if self.onlineWrapper ~= nil and rawget(_G, "IsPauseBlocked") == self.onlineWrapper then
      if self.onlineOriginalWasRaw then
        rawset(_G, "IsPauseBlocked", self.onlineOriginalPauseBlocked)
      else
        rawset(_G, "IsPauseBlocked", nil)
      end
    end
  end
  self.onlineWrapInstalled = false
  self.onlineWrapper = nil
  self.onlineOriginalPauseBlocked = nil
  self.onlineOriginalWasRaw = nil
end

local function onlineUpdate(self)
  local rt = self.rt
  if type(rt) ~= "table" then return end
  local down, hasDown = onlineEscapeDown(self)
  local edge = false
  if hasDown then
    if self.onlineEscSeen then
      edge = down and not self.onlineEscWasDown
    else
      self.onlineEscSeen = true
    end
    self.onlineEscWasDown = down
  else
    self.onlineEscSeen = false
    self.onlineEscWasDown = false
  end

  -- Install at install time when possible; otherwise retry on every update.
  ensureOnlineWrapper(self)

  if not onlineEligible(self) then
    self.onlineFailed = false
    self.onlineFailLoadGen = nil
    if self.onlineOpen then onlineClose(self, "ineligible") end
    return
  end

  if self.onlineFailed and self.onlineFailLoadGen ~= rt.loadGen then
    self.onlineFailed = false
    self.onlineFailLoadGen = nil
  end

  if self.onlineOpen then
    if not onlineHoldsWrapper(self) then onlineClose(self, "wrapper_lost") return end
    if onlineNativeBlocked(self) then onlineClose(self, "native_block") return end
    if onlineMissingApi(self) ~= nil then onlineClose(self, "api_missing") return end
    if self.onlineOpenLoadGen ~= rt.loadGen then onlineClose(self, "load_change") return end
    if edge then onlineClose(self, "second_esc") return end
    return
  end

  if self.onlineFrozen then
    onlineClose(self, "orphan_freeze")
  end
  if not edge then return end
  local missing = onlineMissingApi(self)
  if missing ~= nil then
    logOnce(self, "online_fallback", "online menu fallback: missing " .. missing)
    return
  end
  if not onlineHoldsWrapper(self) then
    logOnce(self, "online_fallback", "online menu fallback: IsPauseBlocked wrapper not held")
    return
  end
  if self.onlineFailed then return end
  if self.menuOpen == true then
    logOnce(self, "online_native_open", "online menu deferred: native PauseScreen already open")
    return
  end
  if onlineNativeBlocked(self) then
    logOnce(self, "online_native_block", "online menu deferred: native IsPauseBlocked=true")
    return
  end
  onlineOpenMenu(self)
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
    if self.onlineOpen then onlineClose(self, "policy_conflict") end
    self.onlineFailed = false
    return true
  end
  if holding then
    guardHolding(self, t)
  else
    release(self, why or "not_holding", t)
  end
  onlineUpdate(self)
  return true
end

local function instClose(self)
  if self.closed then return true end
  local t = self.lastUpdateAt or 0
  onlineClose(self, "runtime_close")
  uninstallOnlineWrapper(self)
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
    onlineOpen = self.onlineOpen == true,
    onlineConfirm = self.onlineConfirm == true,
    onlineFailed = self.onlineFailed == true,
    onlineFreezeFlag = self.onlineFreezeFlag,
    onlineWrapInstalled = self.onlineWrapInstalled == true,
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
    onlineOpen = false,
    onlineConfirm = false,
    onlineFailed = false,
    onlineFailLoadGen = nil,
    onlineOpenLoadGen = nil,
    onlineFreezeFlag = nil,
    onlineFrozen = false,
    onlineUiIds = {},
    onlineContinueId = nil,
    onlineDisconnectId = nil,
    onlineHelperTextId = nil,
    onlineNotify = nil,
    onlineToken = 0,
    onlineEscSeen = false,
    onlineEscWasDown = false,
    onlineWrapInstalled = false,
    onlineWrapReplaced = false,
    onlineWrapper = nil,
    onlineOriginalPauseBlocked = nil,
    onlineOriginalWasRaw = nil,
  }
  self.update = instUpdate
  self.close = instClose
  self.status = instStatus
  installOnlineWrapper(self)
  onlinePrimeEscEdge(self)
  if self.enabled then
    local suffix = ""
    if policy.conflict ~= nil then suffix = " conflict=" .. policy.conflict end
    appendLog(self, "installed key=AllowPause desired=true only source=" .. tostring(policy.source) .. suffix)
  end
  return self
end

return EscMenu
