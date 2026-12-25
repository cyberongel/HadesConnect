-- WorldEncounter.lua - HadesConnect 1.0.6 room encounter plain-data codec.
-- Pure Lua 5.2, no game hooks, no dynamic load, no userdata/functions copied.
-- Internal helper owned by WorldRooms.lua (number 6): capture the host's real
-- encounter fields (enemy kinds, waves, spawns and generator inputs), validate
-- them within a bounded JSON budget and apply them in place while preserving
-- the local player's runtime progress fields (Completed/InProgress/StartTime...).

local WorldEncounter = { version = "1.0.6" }

WorldEncounter.MAX_BYTES = 11000
WorldEncounter.MAX_STRING = 512
WorldEncounter.MAX_ITEMS = 900
-- Nested table depth relative to one whitelisted data field. The published
-- envelope adds two tables (payload + data), so depth 12 becomes at most 14
-- on the bus, inside WorldBus's canonical-JSON limit of 16. Raw nested Codec
-- encoding is not used for encounter payloads; the bus pre-serializes the
-- whole payload to a JSON string field first.
WorldEncounter.MAX_DEPTH = 12
-- Keys must survive the bus/Codec canonical contract unchanged. Longer or
-- non-alphanumeric game keys stay inside CORE_FIELDS fallback or in excluded
-- fields; a value that violates the limit is rejected, never rewritten.
WorldEncounter.MAX_KEY = 32

-- Encounter fields that are safe, useful data for spawning the same enemies.
-- Deliberately excludes event/script fields (UnthreadedEvents, DistanceTriggers,
-- Binks, ObjectiveSets, WrappingData, ...) and every runtime progress field
-- (Completed, InProgress, StartTime, ClearTime, ProcessedOnRoomClear, ...).
WorldEncounter.DATA_FIELDS = {
  "Name", "EncounterType", "Generated", "RequiredIntroEncounter",
  "EnemySet", "Spawns", "SpawnWaves", "WaveTemplate", "ManualWaveTemplates",
  "WaveDifficultyPatterns",
  "MinWaves", "MaxWaves", "MinTypes", "MaxTypes", "MaxTypesCap",
  "TypeCountDepthRamp", "BaseDifficulty", "BaseDifficultyMin", "BaseDifficultyMax",
  "DepthDifficultyRamp", "MetaPointStoreRamp", "MoneyDropCapMin", "MoneyDropCapMax",
  "MoneyDropCapDepthRamp", "MoneyDropCap", "SpawnIntervalMin", "SpawnIntervalMax",
  "SpawnDelay", "SpawnCapHitReleaseDuration", "SpawnThreadName", "SpawnAggroed",
  "RequireNearPlayerDistance", "IgnoreSpawnPreferences",
  "ActiveEnemyCap", "ActiveEnemyCapBase", "ActiveEnemyCapMin", "ActiveEnemyCapMax",
  "ActiveEnemyCapDepthRamp", "PreSpawnEnemies", "PreSpawnMinPlayerDistance",
  "PreSpawnAIWakeDelay", "GroupReinforcements", "NoFirstWaveStartDelay",
  "HardEncounterOverrideValues", "BlockSpawnMultipliers", "BlockEliteAttributes",
  "RewardPreviewIcon", "RewardBoostedAnimation", "IsHardEncounter", "FastClearThreshold",
  "MaxEliteTypes", "MinEliteTypes", "SkipIntroEncounterCheck",
  "SkipLastKillPresentation", "SkipExitReadyCheckpoint", "SkipCombatBeginsVoiceLines",
  "SkipDisableTrapsOnEnd", "DifficultyRating", "StartDelay", "OverrideValues",
}

-- Minimal battle-critical subset used only when the full whitelist would not
-- fit the bus budget. Still carries every actual wave/enemy entry.
WorldEncounter.CORE_FIELDS = {
  "Name", "EncounterType", "Generated", "SpawnWaves", "Spawns", "EnemySet",
  "SpawnDelay", "SpawnThreadName", "NoFirstWaveStartDelay", "PreSpawnEnemies",
  "SpawnIntervalMin", "SpawnIntervalMax", "EncounterType", "IsHardEncounter",
}

local DATA_SET = {}
for _, k in ipairs(WorldEncounter.DATA_FIELDS) do DATA_SET[k] = true end

local function finiteNumber(n)
  return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function cleanValue(v, state, depth)
  local t = type(v)
  if t == "string" then
    if #v > WorldEncounter.MAX_STRING then return nil, "string-too-long" end
    return v
  elseif t == "number" then
    if not finiteNumber(v) then return nil, "bad-number" end
    return v
  elseif t == "boolean" then
    return v
  elseif t == "table" then
    if state.stack[v] then return nil, "cycle" end
    if depth > WorldEncounter.MAX_DEPTH then return nil, "too-deep" end
    state.items = state.items + 1
    if state.items > WorldEncounter.MAX_ITEMS then return nil, "too-many-items" end
    state.stack[v] = true
    local out = {}
    local numeric, strings, arrayLen = 0, 0, 0
    -- First pass: enforce the same canonical key shapes as WorldBus/Codec.
    -- Numeric keys must form a dense 1..n array; string keys must be short
    -- [A-Za-z0-9_]+ names; mixed or sparse tables are not serializable.
    for k in next, v do
      local kt = type(k)
      if kt == "string" then
        if #k == 0 or #k > WorldEncounter.MAX_KEY then
          state.stack[v] = nil; return nil, "key-too-long"
        end
        if not k:match("^[%w_]+$") then
          state.stack[v] = nil; return nil, "bad-key-char"
        end
        strings = strings + 1
      elseif kt == "number" then
        if not finiteNumber(k) or k ~= math.floor(k) or k < 1 then
          state.stack[v] = nil; return nil, "bad-key"
        end
        numeric = numeric + 1
        if k > arrayLen then arrayLen = k end
      else
        state.stack[v] = nil
        return nil, "bad-key"
      end
    end
    if numeric > 0 and strings > 0 then
      state.stack[v] = nil; return nil, "mixed-keys"
    end
    if numeric > 0 and numeric ~= arrayLen then
      state.stack[v] = nil; return nil, "sparse-array"
    end
    -- Second pass: recurse into already shape-checked values.
    for k, val in next, v do
      local ct, err = cleanValue(val, state, depth + 1)
      if err ~= nil then state.stack[v] = nil; return nil, err end
      out[k] = ct
    end
    state.stack[v] = nil
    return out
  end
  return nil, "unsupported-type:" .. t
end

local function escLen(s)
  local n = 2
  for i = 1, #s do
    local b = string.byte(s, i)
    if b == 34 or b == 92 then n = n + 2
    elseif b < 32 then n = n + 6
    else n = n + 1 end
  end
  return n
end

-- Exact-enough JSON byte estimate used for the 12KB bus budget. (Kept simple:
-- dense arrays and maps are counted key/value by key/value, so it is a safe
-- upper-ish estimate, never lower than the Codec's compact encoding.)
local function estimateJson(v)
  local t = type(v)
  if t == "nil" then return 4 end
  if t == "boolean" then return v and 4 or 5 end
  if t == "number" then
    if not finiteNumber(v) then return 1 end
    return #string.format("%.17g", v)
  elseif t == "string" then
    return escLen(v)
  elseif t == "table" then
    local n = 2
    for k, val in pairs(v) do
      if type(k) == "string" then
        n = n + escLen(k) + 1
      elseif type(k) == "number" then
        n = n + #string.format("%.17g", k) + 1
      else
        n = n + 2
      end
      n = n + estimateJson(val) + 1
    end
    return n
  end
  return 1
end

WorldEncounter.estimateJson = estimateJson

local function validateData(src)
  if type(src) ~= "table" then return nil, "data-not-table" end
  local out = {}
  local state = { items = 0, stack = {} }
  local sawSomething = false
  for _, field in ipairs(WorldEncounter.DATA_FIELDS) do
    local v = src[field]
    if v ~= nil then
      local cv, err = cleanValue(v, state, 0)
      if err ~= nil then return nil, err end
      out[field] = cv
      if field == "Name" or field == "EncounterType" or field == "SpawnWaves"
        or field == "Spawns" or field == "EnemySet" or field == "Generated" then
        sawSomething = true
      end
    end
  end
  if not sawSomething then return nil, "empty-data" end
  if out.Name ~= nil and (type(out.Name) ~= "string" or out.Name == "") then
    return nil, "bad-name"
  end
  if out.EncounterType ~= nil and type(out.EncounterType) ~= "string" then
    return nil, "bad-encounter-type"
  end
  if out.SpawnWaves ~= nil and type(out.SpawnWaves) ~= "table" then
    return nil, "bad-spawn-waves"
  end
  if out.Spawns ~= nil and type(out.Spawns) ~= "table" then
    return nil, "bad-spawns"
  end
  local bytes = estimateJson(out)
  if bytes > WorldEncounter.MAX_BYTES then return nil, "too-large", bytes end
  return out, bytes
end

WorldEncounter.validateData = validateData

local function cloneData(out)
  -- validated plain data: shallow-copy nested tables without executing anything
  local function cp(v)
    if type(v) ~= "table" then return v end
    local t = {}
    for k, val in pairs(v) do t[k] = cp(val) end
    return t
  end
  return cp(out)
end

local function summaryOf(data)
  local out = {
    name = type(data.Name) == "string" and data.Name or nil,
    encounterType = type(data.EncounterType) == "string" and data.EncounterType or nil,
    generated = data.Generated == true or nil,
    waves = {},
    enemyKinds = {},
  }
  local seen = {}
  local function addKind(name)
    if type(name) == "string" and name ~= "" and not seen[name] then
      seen[name] = true
      out.enemyKinds[#out.enemyKinds + 1] = name
    end
  end
  local waves = type(data.SpawnWaves) == "table" and data.SpawnWaves or {}
  local wi = 0
  for _, wave in ipairs(waves) do
    if type(wave) == "table" then
      wi = wi + 1
      if wi > 32 then break end
      local w = { index = wi, enemies = {} }
      local spawns = type(wave.Spawns) == "table" and wave.Spawns or {}
      local si = 0
      for _, sp in ipairs(spawns) do
        if type(sp) == "table" then
          si = si + 1
          if si > 64 then break end
          local name = sp.Name
          if type(name) == "string" then
            local count = sp.Count or sp.TotalCount or sp.CountMax or sp.CountMin
            if type(count) ~= "number" then count = nil end
            w.enemies[#w.enemies + 1] = { name = name, count = count }
            addKind(name)
          end
        end
      end
      out.waves[#out.waves + 1] = w
    end
  end
  if #waves == 0 and type(data.Spawns) == "table" then
    for _, sp in pairs(data.Spawns) do
      if type(sp) == "table" then
        local name = sp.Name
        if type(name) == "string" then addKind(name) end
      end
    end
  end
  return out
end

WorldEncounter.summary = summaryOf

-- Capture host encounter data. Tries the complete whitelist first; if that is
-- over budget, retries with the battle-critical core (still all waves/enemies).
-- Returns { data=..., bytes=..., core=bool, summary=... } or nil, err, bytes.
function WorldEncounter.capture(encounter, opts)
  if type(encounter) ~= "table" then return nil, "not-table" end
  opts = opts or {}
  local maxBytes = opts.maxBytes or WorldEncounter.MAX_BYTES
  local src = {}
  for _, field in ipairs(WorldEncounter.DATA_FIELDS) do
    if encounter[field] ~= nil then src[field] = encounter[field] end
  end
  local data, bytes, errOrBytes = validateData(src)
  if data and bytes <= maxBytes then
    return { data = data, bytes = bytes, core = false, summary = summaryOf(data) }
  end
  local firstErr = data and "too-large" or bytes
  local firstBytes = data and bytes or errOrBytes
  local coreSrc = {}
  for _, field in ipairs(WorldEncounter.CORE_FIELDS) do
    if encounter[field] ~= nil then coreSrc[field] = encounter[field] end
  end
  local core, coreBytes = validateData(coreSrc)
  if core and coreBytes <= maxBytes then
    return { data = core, bytes = coreBytes, core = true, summary = summaryOf(core) }
  end
  local err = firstErr
  if core == nil and coreBytes then err = coreBytes end
  if err == "string-too-long" or err == "too-many-items" or err == "too-deep"
    or err == "too-large" then
    return nil, "too-large", firstBytes or coreBytes
  end
  return nil, tostring(err), firstBytes or coreBytes
end

-- Validate an incoming payload envelope from the bus.
function WorldEncounter.validatePayload(payload, expectedRoom, opts)
  if type(payload) ~= "table" then return nil, "payload-not-table" end
  if payload.v ~= 1 then return nil, "bad-version" end
  if payload.kind ~= "encounter" then return nil, "bad-kind" end
  if type(payload.room) ~= "string" or payload.room == "" or #payload.room > 96 then
    return nil, "bad-room"
  end
  if expectedRoom ~= nil and payload.room ~= expectedRoom then
    return nil, "room-mismatch"
  end
  if type(payload.seq) ~= "number" or not finiteNumber(payload.seq)
    or payload.seq < 1 or payload.seq ~= math.floor(payload.seq) then
    return nil, "bad-seq"
  end
  local maxBytes = (opts and opts.maxBytes) or WorldEncounter.MAX_BYTES
  local data, bytes = validateData(payload.data)
  if not data then return nil, tostring(bytes) end
  if bytes > maxBytes then return nil, "too-large" end
  return {
    data = data,
    bytes = bytes,
    seq = payload.seq,
    room = payload.room,
    core = payload.core == true,
    summary = summaryOf(data),
  }
end

-- Build a new encounter table from validated host data.
function WorldEncounter.materialize(data)
  local clean, err = validateData(data)
  if not clean then return nil, err end
  return cloneData(clean)
end

-- Apply validated host data in place to an existing encounter table. Runtime
-- progress fields (Completed, InProgress, StartTime, ClearTime,
-- ProcessedOnRoomClear, EndedEarly, ...) are never in DATA_FIELDS and stay
-- exactly as the local player left them. Whitelisted fields absent from the
-- host payload are cleared so no local random wave/spawn survives.
function WorldEncounter.apply(target, data)
  if type(target) ~= "table" then return false, "target-not-table" end
  local clean, err = validateData(data)
  if not clean then return false, err end
  for _, field in ipairs(WorldEncounter.DATA_FIELDS) do
    local v = clean[field]
    if v == nil then
      target[field] = nil
    else
      local cp
      if type(v) == "table" then
        cp = cloneData(v)
      else
        cp = v
      end
      target[field] = cp
    end
  end
  return true, summaryOf(clean)
end

return WorldEncounter
