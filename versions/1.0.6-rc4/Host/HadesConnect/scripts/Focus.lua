-- Focus.lua - HadesConnect 1.0.6 item 2: continuous running (focus / pause options).
-- Pure Lua 5.2. No game hooks of its own: Features.lua calls install(rt),
-- then inst:update(now) every Main.update (before the ready gate) and
-- inst:close() on stop / reload teardown.
--
-- What it does (1.0.6 default policy, corrected from real-machine test 2026-12-22)
--   While HadesConnect holds a multiplayer intent or live connection it sets
--   ONLY RequireFocusToUpdate=false by default, so the game keeps updating
--   (battle, timers, net sync) while the window is unfocused but still
--   restored (Alt-Tab; non-iconic). AllowPause is left untouched (default
--   true), preserving the original Esc pause menu; real testing showed
--   AllowPause=false made Esc unresponsive. On disconnect, connection failure,
--   Main.stop() or module close it restores the original value (verified by
--   read-back and native baseline clear).
--
--   Correction (2026-12-23, O20 / RC2 real-machine logs): RequireFocusToUpdate
--   does NOT solve minimization. A minimized (iconic) window stops the engine
--   from calling Lua update at all, whatever this option says, so the world
--   and the network stall while minimized. Keep-alive for minimization is a
--   separate native concern: as soon as Net itself reports an online state
--   (hosting / connecting / reconnecting / connected) this module asks the
--   native online window (HC.OnlineWindow(bool): same-thread subclass on this
--   process's Forge main window that swallows only WM_SIZE(SIZE_MINIMIZED), so
--   the engine does not see minimization and keeps updating; the OS window
--   itself is still really minimized, nothing is moved offscreen) to stay
--   active, and turns it off when Net reports idle/closed or on stop / close /
--   disable. Peer count is not required: a host waiting for the first guest
--   also stalls while minimized and misses the guest's HELLO (hello_timeout).
--   Room changes do not toggle it. An older bridge DLL without the binding is
--   tolerated: the online window is skipped and everything else still works.
--
-- Evidence for the options (read-only source: Content/Scripts/DebugScripts.lua)
--   * ToggleConfigOption (:60-67) reads with GetConfigOptionValue({Name=...})
--     and writes with SetConfigOption({Name=..., Value=bool}); no cache call.
--   * AutoPlayOn (:112-121) writes FastForward=true, RequireFocusToUpdate=false,
--     UseMouse=false; AutoPlayOff writes FastForward=false, RequireFocusToUpdate=true.
--   * "AllowPause" appears only in engine symbols (ConfigOptions::AllowPause).
--     Disassembly (EngineWin64s.dll, read-only) shows PauseScreen::IsValidQuitPoint
--     reads AllowPause only to pick the GiveUp/Quit checkpoint validity text;
--     Player::ShouldOpenPauseScreen gates the Esc menu on the Lua callback
--     "IsPauseBlocked" (not on AllowPause). Real-machine testing with
--     AllowPause=false nevertheless showed the Esc menu not appearing/responsive,
--     so AllowPause is never managed by default.
--   This module never calls OpenMenu/ExitMenu/FreezePlayerUnit/UnfreezePlayerUnit/
--   AddInputBlock/RemoveInputBlock/PauseGame/AutoPlayOn/AutoPlayOff, never forces
--   a quit, and never touches UseMouse / FastForward.
--
-- Ownership and baseline
--   The original value of every option this module changes is stored in the
--   process-wide native table through HC.FocusBaseline(key[, value]) (item 1,
--   native/bridge/lua_bindings.cpp). The table survives Lua reloads; a reloaded
--   Focus instance reads it instead of treating the modified value as default.
--   We only write the original value back while the current value is still the
--   one we wrote (or the option is already at its original value); a readback
--   that cannot be verified leaves the baseline in place for the next attempt.
--
-- Failure policy (fail closed)
--   Missing key (GetConfigOptionValue returns nil), missing / raising
--   GetConfigOptionValue, SetConfigOption or HC.FocusBaseline, non-boolean reads,
--   two consecutive reads that disagree, or a write that is not confirmed by
--   read-back => the option is NOT changed / restored now, status records the
--   reason ("key_missing", "no_get_api", "non_boolean", "unstable_read",
--   "baseline_error", "readback_mismatch", ...), and the attempt repeats later.
--
-- Game reset vs external change (decision -3)
--   While holding, if an option returns to its original value we only write
--   again after a confirmed load boundary (rt.loadGen change, inMap false->true,
--   or phase -> "ready", i.e. LoadMap / resumeAfterLoad / death reload). A value
--   that changed without such a boundary is treated as an external change: not
--   overwritten, recorded as blocked ("unexpected_reset") until the next boundary.
--   The engine rewrites AllowPause=true when starting/continuing a game
--   (RemoteProfileScreen::StartOrContinueGame) and after QuitToMainMenu, so the
--   boundary reset path is what re-applies it in multiplayer.
--   After a Lua reload the baseline is kept; if an option still holds our value
--   we keep holding without writing, if it is back at the original value we wait
--   for the next confirmed load boundary.
--
-- Policy (1.0.6 corrected after real-machine test 2026-12-22):
--   Default manages ONLY RequireFocusToUpdate -> false (unfocused battle/sync
--   bypass of ScreenManager's focus gate). AllowPause is NEVER touched by
--   default and is not set to false: the real game showed AllowPause=false
--   left the Esc (PauseScreen) menu unresponsive/unshown on both peers.
--   The native pause menu and IsPauseBlocked stay fully intact.
--   AllowPause can only be requested explicitly by a caller/test via
--   rt.opts.focus = { allowPause = true } or { keys = { "AllowPause", ... } }.
--   No config.txt switch and no environment variable can enable AllowPause.
--   rt.opts.focus = false disables the module; { requireFocus = false } drops
--   RequireFocusToUpdate; unknown key names are ignored.
--
-- Esc / focus investigation: static engine evidence shows AllowPause only
-- selects PauseScreen checkpoint-quit text validity (PauseScreen::IsValidQuitPoint),
-- but real-machine testing is authoritative: with AllowPause=false the Esc menu
-- failed. Therefore Esc-menu availability takes priority. Keeping the world
-- running WHILE the Esc pause menu is open, without AllowPause=false, has no
-- official API (native menu keeps its own pause semantics); RequireFocusToUpdate=false
-- only covers unfocused-but-restored windows, not minimization (see the
-- correction above and the online-window section below).

local Focus = { version = "1.0.6" }

Focus.KEY_FOCUS = "RequireFocusToUpdate"
Focus.KEY_PAUSE = "AllowPause"

local KEY_FOCUS = Focus.KEY_FOCUS
local KEY_PAUSE = Focus.KEY_PAUSE
local ALL_KEYS = { KEY_FOCUS, KEY_PAUSE }
local DESIRED = { [KEY_FOCUS] = false, [KEY_PAUSE] = false }
-- Default managed policy: RequireFocusToUpdate only; AllowPause untouched.
local HOLD_NET = { hosting = true, connected = true, connecting = true, reconnecting = true }
local LOG_TAIL_MAX = 40
local RECENT_LOG_MAX = 8
-- Low-frequency retry after a failed/rejected HC.OnlineWindow call (ms).
local ONLINE_RETRY_MS = 1000
-- Low-frequency re-assert while the online window is believed active (ms):
-- a destroyed+rebuilt game window clears the native guard silently
-- (WM_NCDESTROY), so confirm/repair the install about every 5 seconds instead
-- of calling every frame.
local ONLINE_REASSERT_MS = 5000

local function appendLog(self, msg)
  local tail = self.logTail
  tail[#tail + 1] = msg
  if #tail > LOG_TAIL_MAX then table.remove(tail, 1) end
  local rt = self.rt
  if type(rt) == "table" and type(rt.log) == "function" then
    pcall(rt.log, "focus: " .. msg)
    return
  end
  local hc = rawget(_G, "HC")
  if type(hc) == "table" and type(hc.Log) == "function" then
    pcall(hc.Log, "[HadesConnect][focus] " .. msg)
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
    return s == "false" or s == "0" or s == "off" or s == "no"
  end
  return false
end

local function focusScriptDir()
  local src = ""
  if type(debug) == "table" and type(debug.getinfo) == "function" then
    local ok, info = pcall(debug.getinfo, 1, "S")
    if ok and type(info) == "table" and type(info.source) == "string" then src = info.source end
  end
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  src = src:gsub("\\", "/")
  return src:match("^(.*)/[^/]*$") or "."
end

local function resolvePolicy(rt)
  local opts = nil
  if type(rt) == "table" and type(rt.opts) == "table" then opts = rt.opts end
  local fo = nil
  local source = "default"
  if opts ~= nil and opts.focus ~= nil then
    fo = opts.focus
    source = "opts"
  end
  local disabled = false
  local wantFocus, wantPause = true, false
  local explicitKeys = false
  local unknown = nil
  if fo == false then
    disabled = true
  elseif type(fo) == "string" then
    local s = fo:match("^%s*(.-)%s*$"):lower()
    if s == "off" or s == "disabled" or s == "none" or s == "false" then
      disabled = true
    elseif s == "requirefocus" or s == "single" or s == "legacy" or s == "focus" then
      wantPause = false
    elseif s == "allowpause" or s == "pause" then
      wantFocus = false
      wantPause = true
    elseif s == "both" then
      wantPause = true
    elseif s == "" or s == "on" or s == "true" or s == "default" then
      -- default: single focus key only
    else
      unknown = s
    end
  elseif type(fo) == "table" then
    if truthyFalse(fo.requireFocus) then wantFocus = false end
    -- AllowPause is opt-in only; false/absent leaves it untouched.
    if truthyTrue(fo.allowPause) then wantPause = true end
    if fo.focus == false then
      disabled = true
    elseif type(fo.focus) == "string" then
      local l = fo.focus:match("^%s*(.-)%s*$"):lower()
      if l == "off" or l == "false" or l == "disabled" then
        disabled = true
      elseif l == "requirefocus" or l == "single" or l == "legacy" then
        wantPause = false
      elseif l == "allowpause" or l == "pause" then
        wantFocus = false
        wantPause = true
      elseif l == "both" then
        wantPause = true
      end
    end
    if type(fo.keys) == "table" then
      explicitKeys = true
      wantFocus, wantPause = false, false
      for i = 1, #fo.keys do
        local k = fo.keys[i]
        if k == KEY_FOCUS then wantFocus = true
        elseif k == KEY_PAUSE then wantPause = true end
      end
    end
  end
  if disabled then
    return { enabled = false, keys = {}, allowPause = false, source = source, unknown = unknown }
  end
  local keys = {}
  if wantFocus then keys[#keys + 1] = KEY_FOCUS end
  if wantPause then keys[#keys + 1] = KEY_PAUSE end
  return { enabled = #keys > 0, keys = keys, allowPause = wantPause, explicitKeys = explicitKeys, source = source, unknown = unknown }
end

-- Native in-process baseline: HC.FocusBaseline(key) -> bool|nil
--                                  HC.FocusBaseline(key, bool|nil) -> bool|nil
local function baselineFn()
  local hc = rawget(_G, "HC")
  if type(hc) ~= "table" then return nil, "no_hc" end
  local fn = rawget(hc, "FocusBaseline")
  if type(fn) ~= "function" then return nil, "no_focusbaseline_api" end
  return fn, nil
end

local function baselinePeek(key)
  local fn, ferr = baselineFn()
  if fn == nil then return false, nil, ferr end
  local ok, v = pcall(fn, key)
  if not ok then return false, nil, "baseline_error" end
  if v == nil then return false, nil, nil end
  if type(v) ~= "boolean" then return false, nil, "baseline_non_boolean" end
  return true, v, nil
end

local function baselineSet(key, value)
  local fn, ferr = baselineFn()
  if fn == nil then return false, ferr end
  local ok, res = pcall(fn, key, value)
  if not ok then return false, "baseline_error" end
  if res ~= value then return false, "baseline_mismatch" end
  return true, nil
end

local function baselineClear(key)
  local fn, ferr = baselineFn()
  if fn == nil then return false, ferr end
  local ok, res = pcall(fn, key, nil)
  if not ok then return false, "baseline_error" end
  if res ~= nil then return false, "baseline_clear_mismatch" end
  return true, nil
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

local function writeOption(key, value)
  local set = rawget(_G, "SetConfigOption")
  if type(set) ~= "function" then return false, "no_set_api" end
  local ok = pcall(set, { Name = key, Value = value })
  if not ok then return false, "set_error" end
  return true, nil
end

-- Apply (hold) one managed key while the mod holds multiplayer control.
local function applyOne(self, key, now, boundaryFresh)
  local desired = DESIRED[key]
  local present, base, berr = baselinePeek(key)
  if berr ~= nil then
    -- transient baseline failure: keep a retry flag so a boundary tick that
    -- could not read/verify does not lose its re-apply on the next tick.
    self.retryApply[key] = true
    self.blocked[key] = berr
    logOnce(self, key, "blocked " .. key .. ": " .. berr)
    return false
  end
  local cur, rerr = readOptionTwice(key)
  if cur == nil then
    -- transient read failure (including key_missing): retry on a later tick
    -- even after boundaryPending has been cleared (review item A-001..004).
    self.retryApply[key] = true
    self.blocked[key] = rerr
    logOnce(self, key, "blocked " .. key .. ": " .. rerr)
    return false
  end
  local why = nil
  if not present then
    if cur == desired then
      self.blocked[key] = nil
      self.retryApply[key] = nil
      logOnce(self, key, "hold " .. key .. ": already " .. tostring(desired) .. " (no write, no baseline claim)")
      return true
    end
    local ok, err = baselineSet(key, cur)
    if not ok then
      self.retryApply[key] = true
      self.blocked[key] = err
      logOnce(self, key, "blocked " .. key .. ": " .. tostring(err))
      return false
    end
    local p2, v2, e2 = baselinePeek(key)
    if not p2 or v2 ~= cur then
      baselineClear(key)
      self.retryApply[key] = true
      self.blocked[key] = "baseline_verify_failed"
      logOnce(self, key, "blocked " .. key .. ": baseline verify failed " .. tostring(e2))
      return false
    end
    base = cur
    appendLog(self, "claim " .. key .. ": baseline=" .. tostring(base) .. " -> " .. tostring(desired))
    why = "claim"
  elseif cur == desired then
    self.blocked[key] = nil
    self.retryApply[key] = nil
    local prev = self.applied[key]
    if prev == nil then
      self.applied[key] = { baseline = base, since = now, lastWriteAt = nil }
      appendLog(self, "resume hold " .. key .. ": baseline=" .. tostring(base) .. " (already " .. tostring(desired) .. ")")
    else
      prev.baseline = base
    end
    self.lastLog[key] = nil
    return true
  elseif cur == base then
    -- Back at the original value while a baseline is held.
    local retry = self.retryApply[key] == true
    if not (retry or boundaryFresh == true) then
      self.blocked[key] = "unexpected_reset"
      logOnce(self, key, "blocked " .. key .. ": back at baseline outside a confirmed load boundary; not overwriting until next load")
      return false
    end
    why = boundaryFresh and "boundary" or "retry"
  else
    self.blocked[key] = "external_value"
    logOnce(self, key, "blocked " .. key .. ": value " .. tostring(cur) .. " is neither desired nor baseline; hands off")
    return false
  end
  local okw, werr = writeOption(key, desired)
  if not okw then
    self.retryApply[key] = true
    self.blocked[key] = werr
    logOnce(self, key, "blocked " .. key .. ": write failed (" .. tostring(werr) .. ")")
    return false
  end
  local back, bErr = readOptionTwice(key)
  if back ~= desired then
    self.retryApply[key] = true
    self.blocked[key] = bErr or "readback_mismatch"
    logOnce(self, key, "blocked " .. key .. ": readback " .. tostring(back) .. " (" .. tostring(bErr) .. ")")
    return false
  end
  self.retryApply[key] = nil
  self.blocked[key] = nil
  local since = (self.applied[key] and self.applied[key].since) or now
  self.applied[key] = { baseline = base, since = since, lastWriteAt = now }
  self.lastLog[key] = nil
  appendLog(self, "apply " .. key .. "=" .. tostring(desired) .. " (baseline " .. tostring(base) .. ", " .. tostring(why) .. ")")
  return true
end

-- Restore one key to its native baseline (no-op when no baseline exists).
local function releaseOne(self, key, why, now)
  local present, base, berr = baselinePeek(key)
  if berr ~= nil then
    self.blocked[key] = berr
    logOnce(self, "rel:" .. key, "release pending " .. key .. ": " .. berr)
    return false
  end
  if not present then
    self.applied[key] = nil
    self.retryApply[key] = nil
    self.blocked[key] = nil
    self.lastLog["rel:" .. key] = nil
    return true
  end
  local cur, rerr = readOptionTwice(key)
  if cur == nil then
    self.blocked[key] = rerr
    logOnce(self, "rel:" .. key, "release pending " .. key .. ": cannot read (" .. tostring(rerr) .. ")")
    return false
  end
  if cur ~= base then
    local okw, werr = writeOption(key, base)
    if not okw then
      self.blocked[key] = werr
      logOnce(self, "rel:" .. key, "release pending " .. key .. ": restore write failed (" .. tostring(werr) .. ")")
      return false
    end
    local back, bErr = readOptionTwice(key)
    if back ~= base then
      self.blocked[key] = bErr or "restore_readback_mismatch"
      logOnce(self, "rel:" .. key, "release pending " .. key .. ": restore not confirmed (" .. tostring(back) .. "/" .. tostring(bErr) .. ")")
      return false
    end
  end
  local okc, cerr = baselineClear(key)
  if not okc then
    self.blocked[key] = cerr
    logOnce(self, "rel:" .. key, "release pending " .. key .. ": baseline clear failed (" .. tostring(cerr) .. ")")
    return false
  end
  self.applied[key] = nil
  self.retryApply[key] = nil
  self.blocked[key] = nil
  self.lastLog["rel:" .. key] = nil
  self.lastLog[key] = nil
  appendLog(self, "release " .. key .. ": restored " .. tostring(base) .. " [" .. tostring(why) .. "]")
  return true
end

-- Connection / intent observation ------------------------------------------------

local function observeNetState(self)
  local rt = self.rt
  local net = type(rt) == "table" and rt.net or nil
  if type(net) == "table" and type(net.state) == "function" then
    local ok, v = pcall(net.state, net)
    if ok and type(v) == "string" then self.netState = v end
  end
  return self.netState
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

-- Confirmed game reset boundary (LoadMap / resumeAfterLoad / death reload).
local function observeBoundary(self)
  local rt = self.rt
  local seen = self.seen
  local loadGen = type(rt.loadGen) == "number" and rt.loadGen or 0
  local phase = rt.phase
  local inMap = rt.inMap == true
  local fresh = false
  if seen.init then
    if loadGen ~= seen.loadGen then fresh = true end
    if phase ~= seen.phase and phase == "ready" then fresh = true end
    if seen.inMap ~= true and inMap == true then fresh = true end
  end
  seen.init = true
  seen.loadGen = loadGen
  seen.phase = phase
  seen.inMap = inMap
  return fresh
end

-- Native online window (SIZE_MINIMIZED guard for this process's Forge window) --
-- HC.OnlineWindow(active:boolean) -> boolean. Optional binding: an older bridge
-- DLL does not expose it; this module then skips the feature and keeps managing
-- RequireFocusToUpdate exactly as before. The native side installs/removes a
-- same-thread ComCtl32 subclass on the Hades "The Forge" main window and only
-- swallows WM_SIZE(SIZE_MINIMIZED); every other message (restore, maximize,
-- move) is passed through and the OS window is still really minimized.
--
-- Opened from Net's real connection state (Net:state(), never config/intent):
-- hosting (the host is waiting for the first guest too), connecting,
-- reconnecting or connected. Peer count / confirmedCount is NOT consulted, so
-- a host minimized while waiting for its guest still updates and answers
-- HELLO. Crossing a door changes phase / inMap / loadGen but not Net's state,
-- so room changes do not flicker it. Closed when Net reports idle/closed, or on
-- stopped runtime / close / disabled policy (suspend or exit restores it). A
-- failed or rejected call is tolerated (it never blocks the option handling)
-- and retried at low frequency (ONLINE_RETRY_MS). While it stays active, the
-- call is re-asserted every ONLINE_REASSERT_MS (5000ms) so a game window that
-- was destroyed and rebuilt (WM_NCDESTROY clears the native state without
-- telling Lua) gets the subclass reinstalled; a failed re-assert drops back to
-- the pending-retry path. Lua reload clears the process-lifetime native state
-- (ShutdownHadesConnectBindings calls HCSetOnlineWindow(false)); a fresh
-- instance therefore re-asserts "open" on its first update while Net is still
-- in one of those online states.
local function onlineApi()
  local hc = rawget(_G, "HC")
  if type(hc) ~= "table" then return nil, "no_hc" end
  local fn = rawget(hc, "OnlineWindow")
  if type(fn) ~= "function" then return nil, "no_onlinewindow_api" end
  return fn, nil
end

local function callOnline(active)
  local fn, ferr = onlineApi()
  if fn == nil then return false, ferr, true end
  local ok, res = pcall(fn, active)
  if not ok then return false, "onlinewindow_error", false end
  if res ~= true then return false, "onlinewindow_rejected", false end
  return true, nil, false
end

local function onlineDesired(self)
  if self.closed then return false, "closed" end
  if self.policy.enabled ~= true then return false, "disabled" end
  local rt = self.rt
  if type(rt) ~= "table" then return false, "no_rt" end
  if rt.phase == "stopped" then return false, "stopped" end
  local net = rt.net
  if type(net) ~= "table" then return false, "no_net" end
  -- Net.lua's real state machine wins over focus config / join intent.
  if type(net.state) == "function" then
    local okS, st = pcall(net.state, net)
    if not okS then return false, "net_error" end
    if type(st) == "string" and HOLD_NET[st] == true then
      return true, "net:" .. st
    end
    return false, "net:" .. tostring(st)
  end
  -- Fallback only for a legacy Net without state(): isConnected() is true for
  -- hosting / connected, but has no visibility into connecting / reconnecting.
  if type(net.isConnected) ~= "function" then return false, "net_api_missing" end
  local okC, conn = pcall(net.isConnected, net)
  if not okC then return false, "net_error" end
  if conn ~= true then return false, "not_connected" end
  return true, "net:connected"
end

local function ensureOnline(self, t)
  local want, why = onlineDesired(self)
  self.onlineDesired = want
  self.onlineReason = why
  local fn, ferr = onlineApi()
  if fn == nil then
    if self.onlineSupported ~= false then
      self.onlineSupported = false
      logOnce(self, "online_unavail", "online window unavailable (" .. tostring(ferr) .. "); focus options unaffected")
    end
    self.onlinePending = false
    self.onlineActive = false
    return
  end
  self.onlineSupported = true
  if want == self.onlineActive then
    if want == true then
      -- Periodic re-assert (about every 5s): a rebuilt game window cleared the
      -- native guard silently while onlineActive is still true here. Never on
      -- every frame; a rejected re-assert falls back to the pending-retry path.
      local last = self.onlineLastAttemptAt
      if type(last) ~= "number" or t < last or (t - last) >= ONLINE_REASSERT_MS then
        self.onlineLastAttemptAt = t
        self.onlineAttempts = self.onlineAttempts + 1
        local ok, err = callOnline(true)
        if ok then
          self.onlineLastError = nil
          self.lastLog.online_reassert = nil
        else
          self.onlineActive = false
          self.onlinePending = true
          self.onlineLastError = err
          logOnce(self, "online_reassert", "online window reassert failed: " .. tostring(err))
        end
      end
    else
      self.onlinePending = false
    end
    return
  end
  if self.onlinePending == true then
    local last = self.onlineLastAttemptAt
    if type(last) == "number" and t >= last and (t - last) < ONLINE_RETRY_MS then
      return
    end
  end
  self.onlineLastAttemptAt = t
  self.onlineAttempts = self.onlineAttempts + 1
  local ok, err = callOnline(want)
  if ok then
    self.onlineActive = want
    self.onlinePending = false
    self.onlineLastError = nil
    self.lastLog.online_retry = nil
    appendLog(self, "online window " .. (want and "open" or "close") .. " (" .. why .. ")")
  else
    self.onlinePending = true
    self.onlineLastError = err
    logOnce(self, "online_retry", "online window " .. (want and "open" or "close") .. " failed: " ..
      tostring(err) .. " (retry every " .. ONLINE_RETRY_MS .. "ms)")
  end
end

local function instUpdate(self, now)
  if self.closed then return false end
  local rt = self.rt
  if type(rt) ~= "table" then return false end
  now = tonumber(now)
  self.updateCount = self.updateCount + 1
  if now ~= nil then self.lastUpdateAt = now end
  observeNetState(self)
  local boundaryFresh = observeBoundary(self)
  local holding, why = holdingReason(self)
  self.holding = holding
  self.holdReason = why
  if holding then
    if boundaryFresh then self.boundaryPending = true end
  else
    self.boundaryPending = false
  end
  local t = now or self.lastUpdateAt or 0
  if holding then
    local inPolicy = {}
    for i = 1, #self.policy.keys do inPolicy[self.policy.keys[i]] = true end
    local useBoundary = self.boundaryPending == true
    for i = 1, #ALL_KEYS do
      local key = ALL_KEYS[i]
      if inPolicy[key] then
        applyOne(self, key, t, useBoundary)
      else
        local present = baselinePeek(key)
        if present then releaseOne(self, key, "policy", t) end
      end
    end
    if useBoundary then self.boundaryPending = false end
  else
    for i = #ALL_KEYS, 1, -1 do
      releaseOne(self, ALL_KEYS[i], why or "not_holding", t)
    end
  end
  ensureOnline(self, t)
  return true
end

local function instClose(self)
  if self.closed then return true end
  self.closed = true
  self.holding = false
  self.holdReason = "closed"
  self.boundaryPending = false
  local t = self.lastUpdateAt or 0
  if self.onlineActive then
    local ok, err, unsupported = callOnline(false)
    if ok then
      appendLog(self, "online window close (close)")
    elseif not unsupported then
      self.onlineLastError = err
      appendLog(self, "online window close failed: " .. tostring(err))
    end
    self.onlineActive = false
    self.onlinePending = false
  end
  for i = #ALL_KEYS, 1, -1 do
    releaseOne(self, ALL_KEYS[i], "close", t)
  end
  appendLog(self, "closed")
  return true
end

local function instStatus(self)
  local out = {
    version = self.version,
    enabled = self.policy.enabled == true,
    allowPause = self.policy.allowPause == true,
    policySource = self.policy.source,
    policyUnknown = self.policy.unknown,
    policyKeys = {},
    holding = self.holding == true,
    holdReason = self.holdReason,
    netState = self.netState,
    closed = self.closed == true,
    boundaryPending = self.boundaryPending == true,
    updateCount = self.updateCount,
    lastUpdateAt = self.lastUpdateAt,
    keys = {},
    recentLogs = {},
  }
  for i = 1, #self.policy.keys do out.policyKeys[i] = self.policy.keys[i] end
  for i = 1, #ALL_KEYS do
    local key = ALL_KEYS[i]
    local present, base = baselinePeek(key)
    local cur = readOptionTwice(key)
    local kv = {
      baselinePresent = present == true,
      baseline = nil,
      current = cur,
      applied = self.applied[key] ~= nil,
      retryApply = self.retryApply[key] == true,
      blocked = self.blocked[key],
      inPolicy = false,
    }
    if present == true then kv.baseline = base end
    for j = 1, #self.policy.keys do
      if self.policy.keys[j] == key then kv.inPolicy = true end
    end
    out.keys[key] = kv
  end
  local n = #self.logTail
  local start = n - RECENT_LOG_MAX + 1
  if start < 1 then start = 1 end
  for i = start, n do
    out.recentLogs[#out.recentLogs + 1] = self.logTail[i]
  end
  out.online = {
    supported = self.onlineSupported,
    desired = self.onlineDesired == true,
    active = self.onlineActive == true,
    reason = self.onlineReason,
    pendingRetry = self.onlinePending == true,
    retryMs = ONLINE_RETRY_MS,
    reassertMs = ONLINE_REASSERT_MS,
    attempts = self.onlineAttempts,
    lastAttemptAt = self.onlineLastAttemptAt,
    lastError = self.onlineLastError,
  }
  return out
end


-- Public API -------------------------------------------------------------------

function Focus.install(rt)
  local self = {
    version = Focus.version,
    rt = rt,
    closed = false,
    policy = resolvePolicy(rt),
    netState = nil,
    holding = false,
    holdReason = nil,
    applied = {},
    retryApply = {},
    blocked = {},
    lastLog = {},
    logTail = {},
    seen = { init = false },
    boundaryPending = false,
    updateCount = 0,
    lastUpdateAt = nil,
    onlineSupported = nil,
    onlineDesired = false,
    onlineActive = false,
    onlinePending = false,
    onlineReason = "install",
    onlineAttempts = 0,
    onlineLastAttemptAt = nil,
    onlineLastError = nil,
    update = instUpdate,
    close = instClose,
    status = instStatus,
  }
  if self.policy.enabled ~= true then
    -- Disabled module: never open; clear any native online window left over.
    local fn = onlineApi()
    if fn ~= nil then
      self.onlineSupported = true
      self.onlineAttempts = 1
      local ok, err = callOnline(false)
      if ok then
        appendLog(self, "online window disabled: cleared native state")
      else
        self.onlineLastError = err
        appendLog(self, "online window disabled: clear failed: " .. tostring(err))
      end
    else
      self.onlineSupported = false
    end
  end
  appendLog(self, "installed policy=[" .. table.concat(self.policy.keys, ",") .. "]" ..
    (self.policy.allowPause and " AllowPause=explicit-opt-in" or " AllowPause=untouched") ..
    " source=" .. tostring(self.policy.source) ..
    (self.policy.unknown and (" unknown=" .. tostring(self.policy.unknown)) or ""))
  return self
end

return Focus
