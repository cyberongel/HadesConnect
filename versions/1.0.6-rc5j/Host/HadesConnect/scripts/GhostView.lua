-- GhostView.lua - HadesConnect 1.0.8 optional world-space teammate view.
-- Standalone, removable module: renders each visible same-room teammate as a
-- feet-anchored cyan "player<pid>" label and an independent scaled
-- BlankObstacle model that reuses loaded original hero weapon animations.
-- Never attaches to the local hero and never spawns units or touches
-- CurrentRun.Hero.
--
-- Engine globals may be exposed late, or only through _G's __index
-- metatable (rawget returns nil). All lookups therefore resolve raw first
-- and fall back to a protected _G[name] read. Missing API is a pending
-- state (base UI kept, retried each update), never a permanent degradation.
-- Real call errors still degrade once, restore baseline UI labels and log.
-- After creating/moving an anchor the world location is read back through
-- GetLocation (when present) and a mismatching anchor is teleported back.
-- Remote teammate HP bars/values are intentionally not rendered; original
-- local hero HP is untouched. Dead / stale / other-room / hidden-map /
-- disconnected ghosts are removed on the same tick.
-- While actively rendering it asks UI.lua to stop drawing its own ghost
-- markers (self label stays in UI). With fakeGhost active it yields to UI.

local GhostView = {}
GhostView.version = "1.0.8"
GhostView.GROUPS = { "Combat_UI_World", "FX_Terrain", "FX_Standing" }
GhostView.MAX_LOGS = 20
GhostView.READBACK_TOL = 2.0
GhostView.READBACK_RETRY_MS = 350
GhostView.READBACK_MAX_FIX = 2
GhostView.DIAG_INTERVAL_MS = 5000
-- World model: an independent BlankObstacle per visible ghost, placed in the
-- hero draw group "Standing" and driven with loaded hero animations. It is
-- never a player unit, enemy, weapon, or attached to the local hero.
GhostView.MODEL_GROUP = "Standing"
GhostView.MODEL_IDLE = "ZagreusIdle"
GhostView.MODEL_WALK = "ZagreusWalk"
GhostView.MODEL_RETRY_MS = 2000
GhostView.MODEL_SCALE = 0.7
GhostView.LABEL_FONT_SIZE = 16
GhostView.LABEL_OFFSET_Y = 14
GhostView.WEAPON_PENDING_MS = 30000
GhostView.MOVE_HOLD_MS = 220
GhostView.MOVE_EPS = 0.25
GhostView.ACTION_HOLD_MS = {
  attack = 600, special = 750, cast = 500, dash = 350, hit = 450,
}

-- Whitelisted, loaded hero animation names (Content/Game/Animations/
-- CharacterAnimationsHero.sjson). Universal actions need no weapon lookup.
local UNIVERSAL_ACTIONS = {
  cast = "ZagreusRangedWeapon_Fire",
  dash = "ZagreusDash",
  hit = "ZagreusOnHit",
}
local WEAPON_ACTIONS = {
  sword = { attack = "ZagreusSwordAttack1", special = "ZagreusSwordParryFire" },
  spear = { attack = "ZagreusSpearAttack1", special = "ZagreusSpearThrowFire" },
  shield = { attack = "ZagreusShieldPunch", special = "ZagreusShieldThrow" },
  bow = { attack = "ZagreusBowFire", special = "ZagreusBowRapidFire_Fire" },
  fist = { attack = "ZagreusFistFlurryPunch_Fire1", special = "ZagreusFistAerialUpperCut_Fire" },
  gun = { attack = "ZagreusGunFire", special = "ZagreusGunGrenadeTossFire" },
}

-- Original weapon-holding idles/runs (verified in base WeaponData WeaponBinks
-- and CharacterAnimationsHero.sjson). Used whenever the synced remote player
-- has a weapon; unarmed ZagreusIdle/ZagreusWalk remain the fallback.
local WEAPON_ANIMS = {
  sword = { idle = "ZagreusSwordAttack1_ReturnToIdle_Loop", move = "ZagreusSwordRun" },
  spear = { idle = "ZagreusSpearAttackReturnToIdle_Loop", move = "ZagreusSpearRun" },
  shield = { idle = "ZagreusShieldIdle", move = "ZagreusShieldRun" },
  bow = { idle = "ZagreusBowCharge", move = "ZagreusBowRun" },
  fist = { idle = "ZagreusFistIdle", move = "ZagreusFistRun" },
  gun = { idle = "ZagreusGunIdleLoop", move = "ZagreusGunRun" },
}
GhostView.WEAPON_ANIMS = WEAPON_ANIMS

local function weaponAnimPair(weapon)
  local w = type(weapon) == "string" and WEAPON_ANIMS[weapon] or nil
  if w ~= nil then return w.idle, w.move end
  return GhostView.MODEL_IDLE, GhostView.MODEL_WALK
end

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
    if c.Cyan ~= nil then return c.Cyan end
    if c.White ~= nil then return c.White end
    if c.Yellow ~= nil then return c.Yellow end
  end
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

local function boolText(v)
  if v == nil then return "nil" end
  if v then return "true" end
  return "false"
end

local function coordText(v)
  local n = tonumber(v)
  if finite(n) then return fmtNum(n) end
  return tostring(v)
end

-- Count connected remote roster entries (used only for diagnostics; never
-- gates rendering).
local function otherPeerCount(inst)
  local net = inst.net
  local n = 0
  if type(net) == "table" and type(net.players) == "function" then
    local ok, players = pcall(net.players, net)
    if ok and type(players) == "table" then
      local selfPid = peerId(inst)
      for pid, pl in pairs(players) do
        if type(pl) == "table" and pl.self ~= true and pid ~= selfPid and pl.playerId ~= selfPid then
          n = n + 1
        end
      end
    end
  end
  return n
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

function GV:setAspect(pid, weapon, index)
    if type(pid) == "nil" or type(weapon) ~= "string" then return end
    if type(index) ~= "number" or index ~= math.floor(index) or index < 1 or index > 4 then return end
    local cur = self.aspects[pid]
    if cur and cur.weapon == weapon and cur.index == index then return end
    self.aspects[pid] = {weapon = weapon, index = index}
end

function GV:_skin(pid, weapon)
    local aspect = self.aspects[pid]
    if not aspect or aspect.weapon ~= weapon then return nil end
if aspect and aspect.skin then
  return aspect.skin
end
    local index = aspect.index
    if index == 1 then return nil end
    local bases = {
        sword = "SwordWeapon",
        gun = "GunWeapon",
        bow = "BowWeapon",
        fist = "FistWeapon",
        shield = "ShieldWeapon",
        spear = "SpearWeapon",
    }
    local base = bases[weapon]
    if not base then return nil end

    local wup = rawGlobal("WeaponUpgradeData")
    local td = rawGlobal("TraitData")
    if type(wup) ~= "table" or type(td) ~= "table" then return nil end
    local baseData = wup[base]
    if type(baseData) ~= "table" then return nil end
    local idxData = baseData[index]
    if type(idxData) ~= "table" then return nil end
    local traitName = idxData.TraitName
    if type(traitName) ~= "string" then return nil end
    local trait = td[traitName]
    if type(trait) ~= "table" then return nil end

    local preload = rawGlobal("PreLoadBinks")
    if type(preload) == "function" then
        if type(trait.Binks) == "table" and #trait.Binks > 0 then
            pcall(preload, {Names = trait.Binks})
        end
        if type(trait.WeaponBinks) == "table" and #trait.WeaponBinks > 0 then
            pcall(preload, {Names = trait.WeaponBinks})
        end
    end

    local weaponCap = weapon:sub(1, 1):upper() .. weapon:sub(2)
    local suffixes = {
        sword = {[2] = "Alt01", [3] = "Alt02", [4] = "Arthur"},
        spear = {[2] = "Alt01", [3] = "Alt02", [4] = "Alt03"},
        gun = {[2] = "Alt02", [3] = "Alt01", [4] = "Lucifer"},
        fist = {[2] = "Alt02", [3] = "Alt01", [4] = "Alt03"},
        shield = {[2] = "Alt01", [3] = "Alt02", [4] = "Beowulf"},
        bow = {[2] = "Alt01", [3] = "Alt02", [4] = "Rama"},
    }
    local suffix = suffixes[weapon] and suffixes[weapon][index]
    if not suffix then return nil end

    local prefix = "Zagreus" .. weaponCap .. suffix
    local skin = {
        idle = prefix .. "Idle",
        move = prefix .. "Run",
        attack = prefix .. "Attack1",
        special = prefix .. "ParryFire",
    }

    if weapon == "sword" then
        if suffix ~= "Arthur" then
            skin.idle = prefix .. "Attack1_ReturnToIdle_Loop"
            skin.special = prefix .. "ParryFire"
        else
            skin.idle = prefix .. "Idle"
            skin.attack = prefix .. "Attack1_Fire"
            skin.special = "ZagreusSwordAlt03ParryFire"
        end
    elseif weapon == "spear" then
        skin.idle = prefix .. "AttackReturnToIdle_Loop"
        skin.attack = prefix .. "Attack1"
        skin.special = prefix .. "ThrowFire"
    elseif weapon == "gun" then
        if suffix ~= "Lucifer" then
            skin.idle = prefix .. "IdleLoop"
            skin.attack = prefix .. "Fire"
            skin.special = prefix .. "GrenadeTossFire"
        else
            skin.idle = prefix .. "Idle"
            skin.attack = prefix .. "_Fire"
            skin.special = prefix .. "GrenadeTossFire"
        end
    elseif weapon == "shield" then
        skin.idle = prefix .. "Idle"
        skin.attack = prefix .. "Punch"
        skin.special = prefix .. "Throw"
    elseif weapon == "fist" then
        if suffix ~= "Alt03" then
            skin.idle = prefix .. "Idle"
            skin.attack = prefix .. "FlurryPunch_Fire1"
            skin.special = prefix .. "AerialUpperCut_Fire"
        else
            skin.idle = prefix .. "Idle"
            skin.attack = prefix .. "ClawL_Fire"
            skin.special = prefix .. "AerialUpperCut_Fire"
        end
    elseif weapon == "bow" then
        if suffix ~= "Rama" then
            skin.idle = prefix .. "FireEndLoop"
            skin.attack = prefix .. "Fire"
            skin.special = prefix .. "RapidFire_Fire"
        else
            skin.idle = prefix .. "HeavyShotFireEndLoop"
            skin.attack = prefix .. "HeavyShotFire"
            skin.special = prefix .. "RapidLoop_Fire"
        end
    else
        return nil
    end

if aspect then
  aspect.skin = skin
end
    return skin
end
local function aspectPair(self,pid,weapon)
  local skin=self:_skin(pid,weapon)
  if skin then return skin.idle,skin.move end
  return weaponAnimPair(weapon)
end
function GV:_log(text)
  local msg = tostring(text)
  self.logs[#self.logs + 1] = msg
  while #self.logs > GhostView.MAX_LOGS do table.remove(self.logs, 1) end
  local sink = self.logSink
  if type(sink) == "function" then pcall(sink, "ghostView: " .. msg) end
end

-- Render-stage diagnostic: logs the first occurrence of a non-drawing stage
-- and every reason change immediately; an unchanged reason repeats at most
-- once per DIAG_INTERVAL_MS and reports how many ticks were suppressed.
-- Only values already read for this tick are included.
function GV:_diag(stage, detail, nowMs)
  local text = "view stage=" .. tostring(stage)
  if type(detail) == "string" and detail ~= "" then text = text .. " " .. detail end
  local now = finite(tonumber(nowMs)) and tonumber(nowMs) or nowOf(self, nil)
  local key = text
  if self._diagKey == key and finite(self._diagAt)
      and (now - self._diagAt) < GhostView.DIAG_INTERVAL_MS then
    self._diagSuppressed = (self._diagSuppressed or 0) + 1
    return false
  end
  local repeats = 0
  if self._diagKey == key then repeats = self._diagSuppressed or 0 end
  self._diagKey = key
  self._diagAt = now
  self._diagSuppressed = 0
  self.lastDiag = { stage = tostring(stage), detail = detail, at = now }
  if repeats > 0 then text = text .. " repeats=" .. tostring(repeats) end
  self:_log(text)
  return true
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

-- Model anchors have no text box, so only Destroy is called for them.
local function destroyModelAnchor(anchor)
  if not validAnchor(anchor) then return end
  local destroy = rawGlobal("Destroy")
  if type(destroy) == "function" then pcall(destroy, { Id = anchor }) end
end

local function spawnModelAnchor(x, y)
  local spawn = rawGlobal("SpawnObstacle")
  if type(spawn) ~= "function" then return nil, nil, "SpawnObstacle missing" end
  local group = GhostView.MODEL_GROUP
  local ok, res = pcall(spawn, {
    Name = "BlankObstacle", Group = group,
    LocationX = x, LocationY = y, TriggerOnSpawn = false,
  })
  if ok and validAnchor(res) then return res, group, nil end
  if ok then return nil, nil, "invalid anchor " .. tostring(res) end
  return nil, nil, tostring(res)
end

local function setAnchorAnimation(anchor, name)
  local fn = rawGlobal("SetAnimation")
  if type(fn) ~= "function" then return false, "SetAnimation missing" end
  local ok, res = pcall(fn, { Name = name, DestinationId = anchor })
  if not ok then return false, tostring(res) end
  if res == false then return false, "SetAnimation returned false" end
  return true, nil
end

local function setAnchorScale(anchor, fraction)
  local fn = rawGlobal("SetScale")
  if type(fn) ~= "function" then return false, "SetScale missing" end
  local ok, res = pcall(fn, { Id = anchor, Fraction = fraction })
  if not ok then return false, tostring(res) end
  if res == false then return false, "SetScale returned false" end
  return true, nil
end

local function setAnchorAngle(anchor, angle)
  local fn = rawGlobal("SetAngle")
  if type(fn) ~= "function" then return false, "SetAngle missing" end
  local ok, res = pcall(fn, { Id = anchor, Angle = angle })
  if not ok then return false, tostring(res) end
  if res == false then return false, "SetAngle returned false" end
  return true, nil
end

local function angleDelta(a, b)
  local d = (a - b) % 360
  if d > 180 then d = d - 360 end
  return math.abs(d)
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

local function removeModel(model)
  if type(model) ~= "table" then return end
  local anchor = model.anchor
  model.anchor = nil
  if validAnchor(anchor) then destroyModelAnchor(anchor) end
end

function GV:_clearBoxesReason(reason, keepWeapons)
  local n = 0
  for pid, entry in pairs(self.boxes) do
    if type(entry) == "table" then
      removeBox(entry.label)
      removeModel(entry.model)
      n = n + 1
    end
    self.boxes[pid] = nil
  end
  self.ghostCount = 0
  self.modelCount = 0
  if not keepWeapons then
    self.weapons = {}
    self.weaponAt = {}
  end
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
  local box, err = createAnchorWithText(x, y, "player" .. tostring(pid),
    GhostView.LABEL_FONT_SIZE, color, GhostView.LABEL_OFFSET_Y)
  if box == nil then return nil, err end
  box.room = room
  return box
end

function GV:_warnOnce(key, text)
  self._warned = self._warned or {}
  if self._warned[key] then return end
  self._warned[key] = true
  self:_log(text)
end

function GV:_createModel(pid, x, y, room, facing, weapon)
  local anchor, group, err = spawnModelAnchor(x, y)
  if anchor == nil then return nil, err end
  local placed, perr = placeAnchor(anchor, x, y)
  if not placed then
    destroyModelAnchor(anchor)
    return nil, "place failed: " .. tostring(perr)
  end
  local scaled, serr = setAnchorScale(anchor, GhostView.MODEL_SCALE)
  if not scaled then
    if tostring(serr) == "SetScale missing" then
      self:_warnOnce("scale-missing", "SetScale missing; model scale left at default")
    else
      destroyModelAnchor(anchor)
      return nil, "scale failed: " .. tostring(serr)
    end
  end
local baseIdle,baseWalk=aspectPair(self,pid,weapon)
  local animOk, animErr = setAnchorAnimation(anchor, baseIdle)
  if not animOk and baseIdle ~= GhostView.MODEL_IDLE then
    self:_warnOnce("weapon-idle:" .. tostring(baseIdle) .. ":" .. tostring(animErr),
      "weapon idle failed pid=" .. tostring(pid) .. " anim=" .. tostring(baseIdle)
        .. " err=" .. tostring(animErr) .. "; falling back to unarmed idle")
    baseIdle, baseWalk = GhostView.MODEL_IDLE, GhostView.MODEL_WALK
    animOk, animErr = setAnchorAnimation(anchor, baseIdle)
  end
  if not animOk then
    destroyModelAnchor(anchor)
    return nil, "idle animation failed: " .. tostring(animErr)
  end
  local model = {
    anchor = anchor, group = group, x = x, y = y, room = room,
    anim = baseIdle, base = baseIdle, baseWalk = baseWalk, weapon = weapon,
    facing = nil, action = nil, actionName = nil, actionUntil = nil,
    actionFacing = nil,
  }
  if finite(facing) then
    local okA, aerr = setAnchorAngle(anchor, facing)
    if okA then
      model.facing = facing
    else
      self:_warnOnce("angle:" .. tostring(aerr), "model facing failed pid=" .. tostring(pid)
        .. " id=" .. tostring(anchor) .. " err=" .. tostring(aerr))
    end
  end
  return model, nil
end

function GV:_animateModel(entry, model, g, now)
  local last = entry.lastPos
  if last ~= nil then
    local dx, dy = model.x - last.x, model.y - last.y
    local eps = GhostView.MOVE_EPS
    if dx * dx + dy * dy > eps * eps then
      entry.walkUntil = now + GhostView.MOVE_HOLD_MS
    end
  end
  entry.lastPos = { x = model.x, y = model.y }

  local actionActive = type(model.action) == "string" and finite(model.actionUntil)
    and now < model.actionUntil
  if not actionActive and model.action ~= nil then
    model.action = nil; model.actionName = nil; model.actionUntil = nil; model.actionFacing = nil
  end
  local moving = finite(entry.walkUntil) and now <= entry.walkUntil
local baseIdle,baseWalk=aspectPair(self,entry.pid,entry.weapon)
  model.base = baseIdle
  model.baseWalk = baseWalk
  model.weapon = entry.weapon
  local desired
  if actionActive then
    desired = model.actionName
  elseif moving then
    desired = baseWalk
  else
    desired = baseIdle
  end
  if desired ~= nil and desired ~= model.anim then
    local ok, err = setAnchorAnimation(model.anchor, desired)
    if ok then
      model.anim = desired
    else
      self:_warnOnce("anim:" .. tostring(desired) .. ":" .. tostring(err),
        "model animation failed pid=" .. tostring(entry.pid) .. " anim=" .. tostring(desired)
          .. " err=" .. tostring(err))
      local fallback = nil
      if desired == baseWalk then
        fallback = baseIdle
      elseif desired ~= GhostView.MODEL_IDLE then
        fallback = GhostView.MODEL_IDLE
      end
      if fallback ~= nil and fallback ~= desired then
        local okF, ferr = setAnchorAnimation(model.anchor, fallback)
        if okF then
          model.anim = fallback
        else
          self:_warnOnce("anim-fallback:" .. tostring(fallback) .. ":" .. tostring(ferr),
            "model fallback animation failed pid=" .. tostring(entry.pid)
              .. " anim=" .. tostring(fallback) .. " err=" .. tostring(ferr))
        end
      end
    end
  end

  local wantFacing = nil
  if actionActive and finite(model.actionFacing) then
    wantFacing = model.actionFacing
  else
    local gf = tonumber(g.facing)
    if finite(gf) then wantFacing = gf end
  end
  if wantFacing ~= nil and (model.facing == nil
      or angleDelta(model.facing, wantFacing) > 0.05) then
    local ok, err = setAnchorAngle(model.anchor, wantFacing)
    if ok then
      model.facing = wantFacing
    else
      self:_warnOnce("angle:" .. tostring(err), "model facing failed pid=" .. tostring(entry.pid)
        .. " id=" .. tostring(model.anchor) .. " err=" .. tostring(err))
    end
  end
end

function GV:_maintainModel(entry, pid, g, x, y, room, now)
  local nowMs = finite(now) and now or 0
  if type(entry.model) ~= "table" then
    if entry.modelRetryAt ~= nil and nowMs < entry.modelRetryAt then return "failed" end
    entry.modelRetryAt = nil
    local model, err = self:_createModel(pid, x, y, room, tonumber(g.facing), entry.weapon)
    if model == nil then
      entry.modelRetryAt = nowMs + GhostView.MODEL_RETRY_MS
      entry.modelFailed = true
      self:_warnOnce("model-create:" .. tostring(err), "model create failed pid=" .. tostring(pid)
        .. " room=" .. tostring(room) .. " reason=" .. tostring(err)
        .. "; retry in " .. tostring(GhostView.MODEL_RETRY_MS) .. "ms")
      return "failed"
    end
    entry.model = model
    if entry.modelFailed then
      entry.modelFailed = false
      self:_log("model recovered pid=" .. tostring(pid) .. " room=" .. tostring(room)
        .. " id=" .. tostring(model.anchor))
    end
    entry.modelFailed = false
  end
  local model = entry.model
  local moved, merr = self:_move(model, x, y)
  if not moved then
    local oldId = model.anchor
    removeModel(model)
    entry.model = nil
    entry.modelRetryAt = nowMs + GhostView.MODEL_RETRY_MS
    entry.modelFailed = true
    self:_warnOnce("model-move:" .. tostring(merr), "model move failed pid=" .. tostring(pid)
      .. " room=" .. tostring(room) .. " id=" .. tostring(oldId) .. " reason=" .. tostring(merr)
      .. "; retry in " .. tostring(GhostView.MODEL_RETRY_MS) .. "ms")
    return "failed"
  end
  self:_animateModel(entry, model, g, nowMs)
  return "ok"
end

-- Smooth presentation only. The sync snapshot and hit tests keep their original coordinates.
function GV:present(now)
  if self.closed or self.suspended or self.degraded or not self.visible then return end
  for _,entry in pairs(self.boxes) do
    local path=entry.path
    if path and entry.model then
      local f=math.max(0,math.min(1,(now-path.at)/path.span))
      local x=path.x+(path.tx-path.x)*f
      local y=path.y+(path.ty-path.y)*f
      self:_move(entry.label,x,y)
      self:_move(entry.model,x,y)
      if f>=1 then entry.path=nil end
    end
  end
end

function GV:_trainingLead(pid,g,x,y,now)
  local hist=self and self.rt and self.rt.sync and self.rt.sync.hist and self.rt.sync.hist[pid]
  if not (g and g.room=="RoomPreRun" and g.alive==true) then return x,y end
  if type(hist)~="table" or #hist~=3 then return x,y end
  local a,b,c=hist[1],hist[2],hist[3]
  if not (a and b and c) then return x,y end
  local box=self.boxes and self.boxes[pid]
  local model=box and box.model
  if model and model.action then return x,y end
  for _,s in ipairs(hist) do
    if s.room~="RoomPreRun" or s.alive~=true or (s.animState~=0 and s.animState~=1) then return x,y end
    if type(s.x)~="number" or type(s.y)~="number" or type(s.t)~="number" or type(s.recvMs)~="number" then return x,y end
  end
  local dt1=c.t-b.t
  local dt2=b.t-a.t
  if not (dt1>=1 and dt1<=180 and dt2>=1 and dt2<=180) then return x,y end
  local dx1,dy1=c.x-b.x,c.y-b.y
  local dx2,dy2=b.x-a.x,b.y-a.y
  local speed=math.sqrt(dx1*dx1+dy1*dy1)/(dt1/1000)
  if not (speed>=5 and speed<=900) then return x,y end
  local len1=math.sqrt(dx1*dx1+dy1*dy1)
  local len2=math.sqrt(dx2*dx2+dy2*dy2)
  if g.stale or len2*1000/dt2>900 or len2*1000/dt2<5 then return x,y end
  if len1<=0 or len2<=0 then return x,y end
  if (dx1*dx2+dy1*dy2)/(len1*len2)<=0.85 then return x,y end
  if type(now)~="number" or type(c.recvMs)~="number" then return x,y end
  local delay=tonumber(self.rt.sync.interpDelayMs) or 100
  local rem=now-c.recvMs-delay
  if rem<=0 then return x,y end
  local dt=rem/1000
  local horizon=math.min(0.15,96/speed)
  local elapsed=math.min(dt,horizon)
  local lead=elapsed*(1-0.5*elapsed/horizon)
  local vx,vy=dx1/(dt1/1000),dy1/(dt1/1000)
  return x+vx*lead,y+vy*lead
end

function GV:_renderGhost(pid, g, x, y, room, now)
  x,y=self:_trainingLead(pid,g,x,y,now)
  if self.degraded then return nil end
  local entry = self.boxes[pid]
  if type(entry) == "table" and entry.room ~= room then
    removeBox(entry.label); removeModel(entry.model)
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
    entry = { pid = pid, room = room, label = label, weapon = self.weapons[pid] }
    self.boxes[pid] = entry
    created = true
  else
    if entry.model and not (self.rt.combat and self.rt.combat:owns(room)) then
      local mx,my=entry.model.x,entry.model.y
      local dt=now-(entry.sampleAt or now-60)
      if finite(mx) and finite(my) and dt>=0 and dt<=220 and (mx-x)^2+(my-y)^2<180^2 then
        if x~=entry.targetX or y~=entry.targetY then
          entry.path={x=mx,y=my,tx=x,ty=y,at=now,span=math.max(40,math.min(95,dt))}
          entry.sampleAt,entry.targetX,entry.targetY=now,x,y
          entry.walkUntil=now+GhostView.MOVE_HOLD_MS
        end
        self:present(now)
        if entry.path then x,y=entry.model.x,entry.model.y end
      else
        entry.path,entry.sampleAt,entry.targetX,entry.targetY=nil,now,x,y
      end
    else
      entry.path=nil
    end
    self:_setText(entry.label, "player" .. tostring(pid))
    local moved, mErr = self:_move(entry.label, x, y)
    if not moved then
      self:_degrade("render-unavailable", "pid=" .. tostring(pid) .. " room=" .. tostring(room)
        .. " label move failed: " .. tostring(mErr))
      return nil
    end
  end
  entry.weapon = self.weapons[pid]
  if self.rt.combat and self.rt.combat:owns(room) then
    if entry.model then removeModel(entry.model); entry.model=nil end
    return entry
  end
  local modelState = self:_maintainModel(entry, pid, g, x, y, room, now)
  if created then
    self:_log("created pid=" .. tostring(pid) .. " room=" .. tostring(room)
      .. " x=" .. fmtNum(x) .. " y=" .. fmtNum(y) .. " label=ok model=" .. tostring(modelState)
      .. " weapon=" .. tostring(entry.weapon))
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
  self:_clearBoxesReason(nil, true)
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
  local now = nowOf(self, nowMs)
  self.lastNow = now
  if self.suspended then
    self:_diag("suspended", "suspended=true local=" .. tostring(localRoom(self))
      .. " self=" .. tostring(peerId(self)), now)
    return false
  end

  -- fakeGhost compatibility: while UI's fake ghost is active let UI draw all
  -- ghosts (including the fake one) and stay out of its way.
  if self:_uiFakeGhostActive() then
    if self.uiSuppressed then self:_syncUiSuppression(false) end
    self.fakeDeferred = true
    self.pendingApi = false
    self:_diag("fake-deferred", "fakeGhost=true self=" .. tostring(peerId(self)), now)
    self:_clearForHidden("fakeGhost")
    return true
  end
  self.fakeDeferred = false

  local state = netState(self)
  if state ~= "hosting" and state ~= "connected" then
    self:_restoreUiAndClear("offline")
    self:_diag("offline", "state=" .. tostring(state) .. " local=" .. tostring(localRoom(self))
      .. " self=" .. tostring(peerId(self)), now)
    return true
  end
  local myRoom = localRoom(self)
  if myRoom == nil then
    self:_restoreUiAndClear("no-map")
    self:_diag("no-map", "state=" .. tostring(state) .. " local=nil self=" .. tostring(peerId(self)), now)
    return true
  end
  if isHiddenMap(myRoom) then
    self:_restoreUiAndClear("hidden")
    self:_diag("hidden-map", "local=" .. tostring(myRoom) .. " self=" .. tostring(peerId(self)), now)
    return true
  end
  self.hidden = false
  self.mapName = myRoom

  -- Engine API availability: late/__index-bound APIs are a pending state,
  -- not a failure. Baseline UI stays in charge while waiting.
  local missing = renderApiStatus()
  if #missing > 0 then
    local key = table.concat(missing, ",")
    self:_clearBoxesReason("api-pending", true)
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
    self:_diag("api-pending", "local=" .. tostring(myRoom) .. " self=" .. tostring(peerId(self))
      .. " missing=" .. key .. " peers=" .. tostring(otherPeerCount(self)), now)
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
    self:_clearBoxesReason("no-data", true)
    self.reason = "no-data"
    self.noData = true
    self:_diag("no-data", "local=" .. tostring(myRoom) .. " self=" .. tostring(peerId(self))
      .. " ok=" .. boolText(okG) .. " list=" .. type(ghostList), now)
    return true
  end
  self.noData = false
  local selfPid = peerId(self)
  local desired, order = {}, {}
  local rejected = {}
  local function rejectGhost(g, pid, reason)
    if #rejected < 4 then
      local x, y = tonumber(g.x), tonumber(g.y)
      rejected[#rejected + 1] = "pid=" .. tostring(pid)
        .. " remote=" .. tostring(g.room)
        .. " stale=" .. boolText(g.stale)
        .. " alive=" .. boolText(g.alive)
        .. " xy=" .. coordText(g.x) .. "," .. coordText(g.y)
        .. " xyOk=" .. boolText(finite(x) and finite(y))
        .. " why=" .. tostring(reason)
    end
  end
  for i = 1, #ghostList do
    local g = ghostList[i]
    if type(g) == "table" then
      local pid = g.playerId
      local x, y = tonumber(g.x), tonumber(g.y)
      local room = g.room
      local reason = nil
      if pid == nil then reason = "pid-missing"
      elseif pid == selfPid then reason = "self"
      elseif desired[pid] then reason = "duplicate"
      elseif not finite(x) or not finite(y) then reason = "invalid-coords"
      elseif type(room) ~= "string" or room == "" then reason = "remote-room-missing"
      elseif isHiddenMap(room) then reason = "remote-room-hidden"
      elseif room ~= myRoom then reason = "room-mismatch"
      elseif g.stale == true then reason = "stale"
      elseif g.alive == false then reason = "dead"
      end
      if reason == nil then
        desired[pid] = { g = g, x = x, y = y, room = room }
        order[#order + 1] = pid
      else
        rejectGhost(g, pid, reason)
      end
    end
  end

  -- Same-room diagnosis: when nothing is drawn (or some entries are refused)
  -- report the exact stage and values on first occurrence / reason change.
  if #order == 0 then
    if #ghostList == 0 then
      local peers = otherPeerCount(self)
      local st = nil
      local okS, resS = callMethod(self.sync, "status")
      if okS and type(resS) == "table" then st = resS end
      if peers > 0 or (st ~= nil and (st.sameRoom == true or st.hostRoom == myRoom
          or (tonumber(st.ghosts) or 0) > 0)) then
        self:_diag("empty-list", "local=" .. tostring(myRoom) .. " self=" .. tostring(selfPid)
          .. " list=0 peers=" .. tostring(peers)
          .. " hostRoom=" .. tostring(st and st.hostRoom)
          .. " sameRoom=" .. boolText(st and st.sameRoom)
          .. " ghosts=" .. tostring(st and st.ghosts), now)
      end
    else
      self:_diag("filtered", "local=" .. tostring(myRoom) .. " self=" .. tostring(selfPid)
        .. " list=" .. tostring(#ghostList) .. " drawn=0 " .. table.concat(rejected, " | "), now)
    end
  elseif #rejected > 0 then
    self:_diag("filtered-partial", "local=" .. tostring(myRoom) .. " self=" .. tostring(selfPid)
      .. " list=" .. tostring(#ghostList) .. " drawn=" .. tostring(#order)
      .. " " .. table.concat(rejected, " | "), now)
  else
    self._diagKey = nil
    self._diagAt = nil
    self._diagSuppressed = 0
  end

  for pid, entry in pairs(self.boxes) do
    if desired[pid] == nil then
      removeBox(entry.label); removeModel(entry.model)
      self.boxes[pid] = nil
      self.weapons[pid] = nil
      self.weaponAt[pid] = nil
      self:_log("removed pid=" .. tostring(pid) .. " reason=other-room-or-stale")
    end
  end
  -- Expire only pre-model weapon state that never got a ghost model; real
  -- departures clear immediately in the removal loop above.
  for pid, at in pairs(self.weaponAt) do
    if self.boxes[pid] == nil and desired[pid] == nil and finite(at)
        and now - at > GhostView.WEAPON_PENDING_MS then
      self.weapons[pid] = nil
      self.weaponAt[pid] = nil
    end
  end

  table.sort(order, function(a, b) return tostring(a) < tostring(b) end)
  local ghosts, models = 0, 0
  for i = 1, #order do
    local pid = order[i]
    local d = desired[pid]
    local entry = self:_renderGhost(pid, d.g, d.x, d.y, d.room, now)
    if self.degraded then break end
    if entry ~= nil then
      ghosts = ghosts + 1
      if entry.model ~= nil then models = models + 1 end
    end
  end
  if self.degraded then
    self.ghostCount = 0
    self.modelCount = 0
    return false
  end
  -- Readback correction pass for every live anchor (label + model).
  for pid, entry in pairs(self.boxes) do
    if entry.label ~= nil then self:_verifyBox(entry.label, pid, entry.room, now) end
    if entry.model ~= nil then self:_verifyBox(entry.model, pid, entry.room, now) end
  end
  self.ghostCount = ghosts
  self.modelCount = models
  if ghosts > 0 and not self.degraded then
    self.lastDiag = { stage = "rendered", at = now,
      detail = "local=" .. tostring(myRoom) .. " self=" .. tostring(selfPid)
        .. " ghosts=" .. tostring(ghosts)
        .. " models=" .. tostring(models) }
  end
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
  self:_diag("suspended", "suspended=true local=" .. tostring(localRoom(self))
    .. " self=" .. tostring(peerId(self)), self.lastNow)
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

-- Sync the remote player's currently equipped weapon (O87). The weapon may
-- arrive before the first ghost/model exists; it is cached per pid and used
-- when the model is created. Unknown/empty clears back to unarmed base
-- animations. Invalid names are ignored.
function GV:setWeapon(pid, weapon)
  if self.closed or self.degraded then return false end
  if pid == nil then return false end
  if weapon == nil or weapon == "" then
    self.weapons[pid] = nil
    self.weaponAt[pid] = nil
    local entry = self.boxes[pid]
    if type(entry) == "table" then
      entry.weapon = nil
      local model = entry.model
      if type(model) == "table" and validAnchor(model.anchor) then
        model.weapon = nil
        self:_animateModel(entry, model, {}, nowOf(self, nil))
      end
    end
    return true
  end
  if type(weapon) ~= "string" or WEAPON_ANIMS[weapon] == nil then
    self:_warnOnce("weapon:" .. tostring(weapon), "setWeapon ignored pid=" .. tostring(pid)
      .. " weapon=" .. tostring(weapon) .. " (not whitelisted)")
    return false
  end
  local now = nowOf(self, nil)
  self.weapons[pid] = weapon
  self.weaponAt[pid] = finite(now) and now or 0
  local entry = self.boxes[pid]
  if type(entry) == "table" then
    entry.weapon = weapon
    local model = entry.model
    if type(model) == "table" and validAnchor(model.anchor) then
      model.weapon = weapon
      self:_animateModel(entry, model, {}, now)
    end
  end
  return true
end

-- Play a whitelisted hero action on an existing visible ghost model.
-- action: attack / special / cast / dash / hit; weapon: sword / spear /
-- shield / bow / fist / gun. Returns the existing model anchor id, or nil
-- when no visible model exists or the action/weapon is not whitelisted.
function GV:playAction(pid, action, weapon, facing)
  if self.closed or self.degraded then return nil end
  local entry = self.boxes[pid]
  local model = type(entry) == "table" and entry.model or nil
  if type(model) ~= "table" or not validAnchor(model.anchor) then return nil end
  local now = self.lastNow
  if not finite(now) then now = nowOf(self, nil) end
  if not finite(now) then now = 0 end
  if type(weapon) == "string" and WEAPON_ANIMS[weapon] ~= nil then
    self.weapons[pid] = weapon
    self.weaponAt[pid] = now
    entry.weapon = weapon
    model.weapon = weapon
local baseIdle,baseWalk=aspectPair(self,pid,weapon)
    model.base = baseIdle
    model.baseWalk = baseWalk
  end
  local anim = nil
  if type(action) == "string" then
    anim = UNIVERSAL_ACTIONS[action]
    if anim == nil then
local byWeapon=self:_skin(pid,weapon) or WEAPON_ACTIONS[weapon]
      if byWeapon ~= nil then anim = byWeapon[action] end
    end
  end
  if type(anim) ~= "string" then
    self:_warnOnce("play-invalid:" .. tostring(action) .. ":" .. tostring(weapon),
      "playAction ignored pid=" .. tostring(pid) .. " action=" .. tostring(action)
        .. " weapon=" .. tostring(weapon) .. " (not whitelisted)")
    return nil
  end
  local ok, err = setAnchorAnimation(model.anchor, anim)
  if not ok then
    self:_warnOnce("action:" .. tostring(anim) .. ":" .. tostring(err),
      "action animation failed pid=" .. tostring(pid) .. " anim=" .. tostring(anim)
        .. " reason=" .. tostring(err))
    return nil
  end
  local hold = GhostView.ACTION_HOLD_MS[action] or 500
  model.anim = anim
  model.action = action
  model.actionName = anim
  model.actionUntil = now + hold
  local f = tonumber(facing)
  if finite(f) then
    model.actionFacing = f
    if model.facing == nil or angleDelta(model.facing, f) > 0.05 then
      local okA, aerr = setAnchorAngle(model.anchor, f)
      if okA then
        model.facing = f
      else
        self:_warnOnce("angle:" .. tostring(aerr), "model facing failed pid=" .. tostring(pid)
          .. " id=" .. tostring(model.anchor) .. " err=" .. tostring(aerr))
      end
    end
  else
    model.actionFacing = nil
  end
  return model.anchor
end

function GV:modelId(pid)
  if self.closed or self.degraded then return nil end
  local entry = self.boxes[pid]
  local model = type(entry) == "table" and entry.model or nil
  if type(model) ~= "table" or not validAnchor(model.anchor) then return nil end
  return model.anchor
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
      weapon = entry.weapon,
      modelId = entry.model and entry.model.anchor or nil,
      modelWeapon = entry.model and entry.model.weapon or nil,
      modelAnim = entry.model and entry.model.anim or nil,
      modelAction = entry.model and entry.model.action or nil,
      modelGroup = entry.model and entry.model.group or nil,
    }
  end
  table.sort(list, function(a, b) return tostring(a.pid) < tostring(b.pid) end)
  local labelCount, modelCount = 0, 0
  for pid, entry in pairs(self.boxes) do
    if entry.label ~= nil then labelCount = labelCount + 1 end
    if entry.model ~= nil then modelCount = modelCount + 1 end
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
    hpBars = 0,
    models = modelCount,
    boxes = labelCount,
    entries = list,
    fakeDeferred = self.fakeDeferred == true,
    uiSuppressed = self.uiSuppressed == true,
    noData = self.noData == true,
    pendingApi = self.pendingApi == true,
    apiMissing = self.apiMissing and table.concat(self.apiMissing, ",") or nil,
    degraded = self.degraded == true,
    degradeReason = self.degradeReason,
    lastDiag = self.lastDiag,
    diagSuppressed = self._diagSuppressed or 0,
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
self.aspects = {}
  self.rt = rt
  self.net = type(rt) == "table" and rt.net or nil
  self.sync = type(rt) == "table" and rt.sync or nil
  self.ui = type(rt) == "table" and rt.ui or nil
  self.cfg = type(rt) == "table" and rt.cfg or {}
  self.logSink = type(rt) == "table" and rt.log or nil
  self.boxes = {}
  self.weapons = {}
  self.weaponAt = {}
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
  self.modelCount = 0
  self.uiSuppressed = false
  self.uiToggled = false
  self.fakeDeferred = false
  self.noData = false
  self.pendingApi = false
  self.apiMissing = nil
  self.degraded = false
  self.degradeReason = nil
  self.lastDiag = nil
  self._diagKey = nil
  self._diagAt = nil
  self._diagSuppressed = 0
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
