-- StallWatch.lua - HadesConnect 1.0.6 batch1: standalone, optional
-- stale-update / minimized detection (pure Lua 5.2). Separate from both
-- EscMenu (option operability) and Net keep-alive (network timers).
--
-- What it does:
--   * Tracks wall-clock gaps between calls to inst:update(now). A gap
--     >= stallGapMs (default 2000 ms) is recorded as a bounded stall episode
--     and the instance reports observedStalled=true for that tick.
--   * status(now) derives freshness ONLY from the wall clock at call time:
--       - no tick yet                -> freshness="no_ticks", fresh=false
--       - now invalid / before tick  -> freshness="invalid_now" / "clock_backward"
--       - observed gap at last tick  -> freshness="observed_gap", fresh=false, stalled=true
--       - age >= stallGapMs          -> freshness="stale_timeout", fresh=false, stale=true, stalled=true
--       - otherwise                  -> freshness="fresh", fresh=true, stale=false, stalled=false
--     A stale tick is never reported as fresh.
--   * observe({minimized=bool, foreground=bool}, at) records optional
--     external observations (only real booleans are stored). Observations
--     older than maxObservationAgeMs (stallGapMs * 5) are marked stale and
--     never used to attribute a cause. Cause priority when stale/observed gap:
--       minimized==true -> "minimized"; foreground==false -> "unfocused";
--       else "timeout_cause_unknown" / "observed_gap_cause_unknown".
--     NOTE (evidence): Hades 1.0.6 Lua scripts expose no window / focus /
--     minimize query API (read-only grep of Content/Scripts). Therefore this
--     module does not invent one; an embedder must feed observe() from a
--     verified source, otherwise cause stays *_unknown. Real-machine data
--     (docs/06) showed minimized-window inactivity; pure unfocused behavior
--     was not isolated, so "unfocused" is only reported when explicitly
--     observed, never assumed from a timeout.
--   * This module never calls any engine option API, never changes
--     AllowPause/RequireFocusToUpdate, never gates Net/Sync, never calls
--     native frame hooks, and never writes _G or rt.
--
-- Opt-in / disable:
--   rt.opts.stall == false (or "off"/"disabled"/"false"/"none", or
--   {enabled=false}) disables it: update/observe return false, status reports
--   freshness="disabled"; close is a no-op and no state is ever touched.
--   rt.opts.stall == { stallGapMs=ms, maxEpisodes=n, maxObservationAgeMs=ms }
--   or a positive number (gap) tunes it. Defaults: gap 2000, maxEpisodes 32,
--   observation age 5 * gap.
--
-- Instance API: install(rt) -> { update(now), observe(obs, at), close(), status(now) }

local StallWatch = { version = "1.0.6-b1" }

StallWatch.DEFAULT_GAP_MS = 2000
StallWatch.DEFAULT_MAX_EPISODES = 32
StallWatch.DEFAULT_OBS_MULT = 5

local function isFiniteNumber(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function toPositiveInt(v, fallback, minValue)
  local n = tonumber(v)
  if not isFiniteNumber(n) then return fallback end
  n = math.floor(n)
  if n < minValue then return fallback end
  return n
end

local function appendLog(self, msg)
  local rt = self.rt
  if type(rt) == "table" and type(rt.log) == "function" then
    pcall(rt.log, "stall: " .. msg)
  end
end

local function resolvePolicy(rt)
  local opts = nil
  if type(rt) == "table" then opts = rt.opts end
  local v = nil
  if type(opts) == "table" then v = opts.stall end
  local disabled = false
  local gapMs = StallWatch.DEFAULT_GAP_MS
  local maxEpisodes = StallWatch.DEFAULT_MAX_EPISODES
  local maxObservationAgeMs = nil
  local unknown = nil
  local source = "default"
  if v ~= nil then source = "opts" end
  if v == false then
    disabled = true
  elseif type(v) == "string" then
    local s = v:match("^%s*(.-)%s*$"):lower()
    if s == "" or s == "on" or s == "true" or s == "default" or s == "enabled" then
      disabled = false
    elseif s == "false" or s == "0" or s == "off" or s == "no" or s == "none" or s == "disabled" then
      disabled = true
    else
      unknown = s
    end
  elseif type(v) == "table" then
    if v.enabled == false then
      disabled = true
    elseif type(v.enabled) == "string" then
      local s = v.enabled:match("^%s*(.-)%s*$"):lower()
      if s == "false" or s == "0" or s == "off" or s == "no" or s == "none" or s == "disabled" then
        disabled = true
      end
    end
    gapMs = toPositiveInt(v.stallGapMs, gapMs, 1)
    maxEpisodes = toPositiveInt(v.maxEpisodes, maxEpisodes, 1)
    if v.maxObservationAgeMs ~= nil then
      maxObservationAgeMs = toPositiveInt(v.maxObservationAgeMs, nil, 1)
    end
  elseif type(v) == "number" then
    gapMs = toPositiveInt(v, gapMs, 1)
  end
  if maxObservationAgeMs == nil then
    maxObservationAgeMs = gapMs * StallWatch.DEFAULT_OBS_MULT
  end
  return {
    enabled = not disabled,
    source = source,
    unknown = unknown,
    gapMs = gapMs,
    maxEpisodes = maxEpisodes,
    maxObservationAgeMs = maxObservationAgeMs,
  }
end

local function copyEpisodes(self)
  local out = {}
  for i = 1, #self.episodes do
    local ep = self.episodes[i]
    out[i] = { index = ep.index, from = ep["from"], to = ep.to, gapMs = ep.gapMs }
  end
  return out
end

local function recordEpisode(self, from, to, gap)
  local ep = { index = self.stallCount, ["from"] = from, to = to, gapMs = gap }
  if #self.episodes >= self.policy.maxEpisodes then
    table.remove(self.episodes, 1)
    self.episodesDropped = self.episodesDropped + 1
  end
  self.episodes[#self.episodes + 1] = ep
end

local function observeCause(self, now, timeoutCause, freshCause)
  local obs = self.observation
  if type(obs) == "table" and isFiniteNumber(obs.at) then
    local age = now - obs.at
    if age >= 0 and age <= self.policy.maxObservationAgeMs then
      if obs.minimized == true then return "minimized" end
      if obs.foreground == false then return "unfocused" end
      return freshCause
    end
  end
  return timeoutCause
end

local function observationIsFresh(self, now)
  local obs = self.observation
  if type(obs) ~= "table" or not isFiniteNumber(obs.at) then return false end
  local age = now - obs.at
  return age >= 0 and age <= self.policy.maxObservationAgeMs
end

local function instUpdate(self, now)
  if self.closed then return false end
  if not self.policy.enabled then return false end
  if not isFiniteNumber(now) then
    self.invalidNowCount = self.invalidNowCount + 1
    return false
  end
  self.updateCount = self.updateCount + 1
  local prev = self.lastTickAt
  if prev == nil then
    self.lastTickAt = now
    self.lastGapMs = nil
    return true
  end
  if now < prev then
    self.clockBackCount = self.clockBackCount + 1
    self.lastTickAt = now
    self.lastGapMs = nil
    self.observedStalled = false
    return true
  end
  local gap = now - prev
  self.lastGapMs = gap
  self.lastTickAt = now
  if gap >= self.policy.gapMs then
    self.stallCount = self.stallCount + 1
    self.observedStalled = true
    self.lastStallAt = now
    self.lastStallFrom = prev
    self.lastStallGapMs = gap
    recordEpisode(self, prev, now, gap)
    appendLog(self, "stall gap " .. tostring(gap) .. "ms (from " .. tostring(prev) .. " to " .. tostring(now) .. ")")
    return false
  end
  if self.observedStalled then
    self.observedStalled = false
    self.recoveryCount = self.recoveryCount + 1
    self.lastRecoveryAt = now
    appendLog(self, "recovered after stall at " .. tostring(now))
  end
  return true
end

local function instObserve(self, obs, at)
  if self.closed then return false end
  if not self.policy.enabled then return false end
  if type(obs) ~= "table" then
    self.invalidObsCount = self.invalidObsCount + 1
    return false
  end
  local t = at
  if t == nil then t = self.lastTickAt end
  if t ~= nil and not isFiniteNumber(t) then
    self.invalidObsCount = self.invalidObsCount + 1
    return false
  end
  local rec = { at = t, minimized = nil, foreground = nil }
  local stored = false
  if type(obs.minimized) == "boolean" then
    rec.minimized = obs.minimized
    stored = true
  elseif obs.minimized ~= nil then
    self.invalidObsCount = self.invalidObsCount + 1
  end
  if type(obs.foreground) == "boolean" then
    rec.foreground = obs.foreground
    stored = true
  elseif obs.foreground ~= nil then
    self.invalidObsCount = self.invalidObsCount + 1
  end
  self.observation = rec
  self.observeCount = self.observeCount + 1
  return stored
end

local function instStatus(self, now)
  local out = {
    version = self.version,
    enabled = self.policy.enabled,
    closed = self.closed,
    gapMs = self.policy.gapMs,
    maxEpisodes = self.policy.maxEpisodes,
    maxObservationAgeMs = self.policy.maxObservationAgeMs,
    policySource = self.policy.source,
    policyUnknown = self.policy.unknown,
    updateCount = self.updateCount,
    observeCount = self.observeCount,
    invalidObsCount = self.invalidObsCount,
    invalidNowCount = self.invalidNowCount,
    clockBackCount = self.clockBackCount,
    stallCount = self.stallCount,
    recoveryCount = self.recoveryCount,
    episodesDropped = self.episodesDropped,
    lastTickAt = self.lastTickAt,
    lastGapMs = self.lastGapMs,
    lastStallAt = self.lastStallAt,
    lastStallFrom = self.lastStallFrom,
    lastStallGapMs = self.lastStallGapMs,
    lastRecoveryAt = self.lastRecoveryAt,
    observedStalled = self.observedStalled == true,
    episodes = {},
    ageMs = nil,
    fresh = nil,
    stale = nil,
    stalled = nil,
    freshness = "unknown_no_now",
    cause = nil,
    observation = nil,
    observationFresh = nil,
    observationStale = nil,
  }
  if now ~= nil then
    if not isFiniteNumber(now) then
      out.fresh = false
      out.freshness = "invalid_now"
    elseif self.closed then
      out.fresh = nil
      out.freshness = "closed"
    elseif not self.policy.enabled then
      out.fresh = false
      out.freshness = "disabled"
    elseif self.lastTickAt == nil then
      out.fresh = false
      out.stale = nil
      out.stalled = nil
      out.freshness = "no_ticks"
      out.cause = "no_ticks"
    else
      local age = now - self.lastTickAt
      out.ageMs = age
      local obs = self.observation
      if type(obs) == "table" then
        local freshObs = observationIsFresh(self, now)
        out.observationFresh = freshObs
        out.observationStale = not freshObs
        out.observation = {
          at = obs.at,
          minimized = obs.minimized,
          foreground = obs.foreground,
          ageMs = (obs.at ~= nil) and (now - obs.at) or nil,
          fresh = freshObs,
        }
      end
      if age < 0 then
        out.fresh = false
        out.stale = nil
        out.stalled = nil
        out.freshness = "clock_backward"
        out.cause = "clock_backward"
      elseif self.observedStalled and age < self.policy.gapMs then
        out.fresh = false
        out.stale = false
        out.stalled = true
        out.freshness = "observed_gap"
        out.cause = observeCause(self, now, "observed_gap_cause_unknown", "observed_gap")
      elseif age >= self.policy.gapMs then
        out.fresh = false
        out.stale = true
        out.stalled = true
        out.freshness = "stale_timeout"
        out.cause = observeCause(self, now, "timeout_cause_unknown", "timeout_cause_unknown")
      else
        out.fresh = true
        out.stale = false
        out.stalled = false
        out.freshness = "fresh"
        out.cause = "running"
      end
    end
  elseif self.closed then
    out.freshness = "closed"
  elseif not self.policy.enabled then
    out.freshness = "disabled"
  end
  out.episodes = copyEpisodes(self)
  return out
end

local function instClose(self)
  if self.closed then return true end
  if not self.policy.enabled then return true end
  self.closed = true
  self.lastTickAt = nil
  self.lastGapMs = nil
  self.lastStallAt = nil
  self.lastStallFrom = nil
  self.lastStallGapMs = nil
  self.lastRecoveryAt = nil
  self.observedStalled = false
  self.episodes = {}
  self.observation = nil
  self.stallCount = 0
  self.recoveryCount = 0
  self.episodesDropped = 0
  appendLog(self, "closed")
  return true
end

function StallWatch.install(rt)
  local policy = resolvePolicy(rt)
  local self = {
    version = StallWatch.version,
    rt = rt,
    policy = policy,
    closed = false,
    updateCount = 0,
    observeCount = 0,
    invalidObsCount = 0,
    invalidNowCount = 0,
    clockBackCount = 0,
    stallCount = 0,
    recoveryCount = 0,
    episodesDropped = 0,
    lastTickAt = nil,
    lastGapMs = nil,
    lastStallAt = nil,
    lastStallFrom = nil,
    lastStallGapMs = nil,
    lastRecoveryAt = nil,
    observedStalled = false,
    episodes = {},
    observation = nil,
  }
  self.update = instUpdate
  self.observe = instObserve
  self.close = instClose
  self.status = instStatus
  return self
end

return StallWatch
