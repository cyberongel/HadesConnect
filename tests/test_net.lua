-- tests/test_net.lua - unit tests for mod/HadesConnect/scripts/Net.lua using an
-- injected deterministic fake transport (tests/fake_transport.lua). No real sockets,
-- no sleeping: all timing comes from Net:update(nowMs) with the fake world clock.
--
-- Contract (TEST-PLAN.md §2.3): Net.new(transport, opts) -> net;
-- net:host(port) / net:join(ip,port) / net:close() / net:update(nowMs) /
-- net:on(name, fn) with names log, peer_joined, peer_left, state, event, connected, closed /
-- net:isHost(), net:isConnected(), net:peerId(), net:players(), net:rttMs(), net:lastPeer(),
-- net:getRemoteState(), net:sendEvent(kind, payloadTbl)->eventId|nil, net:sendState(tbl).
-- Callback argument shapes are inspected generically (single table or positional args).

local H = dofile("tests/harness.lua")
local Fake = dofile("tests/fake_transport.lua")
local hreq = H.installModRequire()
package.path = H.scriptsDir() .. "/?.lua;" .. package.path

local Net, loadErr = H.loadModule("Net.lua")
if not Net then
  H.skip("NET-000", "mod/HadesConnect/scripts/Net.lua not loadable: " .. tostring(loadErr))
  H.finish()
end
H.check("NET-001a-exports", type(Net.new) == "function", "Net.new=" .. type(Net.new))

local function pack(...) return { n = select("#", ...), ... } end

local function attach(net)
  local rec = { events = {}, states = {}, joined = {}, left = {}, logs = {}, connected = {}, closed = {}, errors = {} }
  local function on(name, bucket, transform)
    local ok, err = pcall(net.on, net, name, function(...)
      local args = pack(...)
      if transform then args = transform(args) end
      bucket[#bucket + 1] = args
    end)
    if not ok then rec.errors[#rec.errors + 1] = name .. ": " .. tostring(err) end
  end
  on("connected", rec.connected)
  on("closed", rec.closed)
  on("peer_joined", rec.joined)
  on("peer_left", rec.left)
  on("event", rec.events)
  on("state", rec.states)
  on("log", rec.logs, function(args) return pack(tostring(args[1])) end)
  return rec
end

local function newPair(opts)
  local world = Fake.World.new()
  local htr = world:newEndpoint("127.0.0.1")
  local ctr = world:newEndpoint("127.0.0.1")
  local okH, host = pcall(Net.new, htr, opts or {})
  local okC, client = pcall(Net.new, ctr, opts or {})
  return world, host, client, htr, ctr, (not okH) and host or nil, (not okC) and client or nil
end

local function pump(world, nets, ms, step)
  step = step or 10
  local left = ms
  while left > 0 do
    local d = math.min(step, left)
    world:advance(d)
    for i = 1, #nets do nets[i]:update(world.time) end
    left = left - d
  end
end

local function waitFor(world, nets, cond, maxMs, step)
  step = step or 10
  local waited = 0
  while waited < maxMs do
    world:advance(step)
    for i = 1, #nets do nets[i]:update(world.time) end
    waited = waited + step
    if cond() then return true, waited end
  end
  return false, waited
end

local function countKeys(t)
  if type(t) ~= "table" then return -1 end
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

local function argsMatch(args, spec)
  local foundId = (spec.id == nil)
  local foundKind = (spec.kind == nil)
  local foundPayload = (spec.payload == nil)
  for i = 1, args.n do
    local v = args[i]
    if type(v) == "table" then
      if spec.id ~= nil and (v.id == spec.id or v.eventId == spec.id or v.seq == spec.id or v.eid == spec.id) then foundId = true end
      if spec.kind ~= nil and (v.kind == spec.kind or v.type == spec.kind or v.name == spec.kind) then foundKind = true end
      if spec.payload ~= nil then
        if H.deepeq(v.payload, spec.payload) or H.deepeq(v.data, spec.payload) or H.deepeq(v, spec.payload) then foundPayload = true end
        if not foundPayload then
          local flat, any = true, false
          for k, val in pairs(spec.payload) do
            any = true
            if v[k] ~= val then flat = false; break end
          end
          if any and flat then foundPayload = true end
        end
      end
    elseif spec.kind ~= nil and v == spec.kind and type(v) == "string" then
      foundKind = true
    elseif spec.id ~= nil and v == spec.id and type(v) ~= "table" then
      foundId = true
    end
  end
  if spec.payload ~= nil and not foundPayload then
    for i = 1, args.n do
      if type(args[i]) == "table" and H.deepeq(args[i], spec.payload) then foundPayload = true end
    end
  end
  return foundId and foundKind and foundPayload
end

local function countEvents(rec, spec)
  local n = 0
  for _, args in ipairs(rec.events) do if argsMatch(args, spec) then n = n + 1 end end
  return n
end

local function eventInts(rec, kind, key)
  local out = {}
  for _, args in ipairs(rec.events) do
    if argsMatch(args, { kind = kind }) then
      local v = nil
      for i = 1, args.n do
        local a = args[i]
        if type(a) == "table" then
          if a[key] ~= nil and type(a[key]) == "number" then v = a[key]; break end
          if type(a.payload) == "table" and type(a.payload[key]) == "number" then v = a.payload[key]; break end
        end
      end
      if v ~= nil then out[#out + 1] = v end
    end
  end
  return out
end

-- Handshake both sides; returns true when client is connected and host saw the peer.
local function connect(world, host, client, hrec, crec, maxMs)
  local ok1, r1 = pcall(host.host, host, 27777)
  if not ok1 or r1 == false then return false, "host() failed: " .. tostring(r1) end
  local ok2, r2 = pcall(client.join, client, "127.0.0.1", 27777)
  if not ok2 or r2 == false then return false, "join() failed: " .. tostring(r2) end
  local ok = waitFor(world, { host, client }, function()
    return client:isConnected() and host:isHost() and #hrec.joined >= 1
  end, maxMs or 3000, 10)
  return ok
end

-- ===========================================================================
-- NET-002..004 handshake
-- ===========================================================================
local world, host, client, htr, ctr, errH, errC = newPair()
if errH or errC then
  H.fail("NET-002-handshake", "Net.new error: " .. tostring(errH or errC))
else
  local hrec, crec = attach(host), attach(client)
  local ok, why = connect(world, host, client, hrec, crec)
  H.check("NET-002-handshake", ok, tostring(why or "") .. " clientConnected=" .. tostring(client:isConnected()) ..
    " joined=" .. #hrec.joined .. " connected_events=" .. #crec.connected)
  H.check("NET-003-identities", client:peerId() ~= nil and host:peerId() ~= nil and client:lastPeer() ~= nil,
    "client.peerId=" .. tostring(client:peerId()) .. " host.peerId=" .. tostring(host:peerId()) .. " lastPeer=" .. H.repr(client:lastPeer()))
  H.check("NET-004-players", countKeys(host:players()) == 2, "host players=" .. countKeys(host:players()) .. " " .. H.repr(host:players()))
  if #hrec.errors > 0 or #crec.errors > 0 then
    H.info("on_errors", table.concat(hrec.errors, ";") .. "|" .. table.concat(crec.errors, ";"))
  end
end

-- ===========================================================================
-- NET-005..007 state snapshots (client->host, host->client, nil before state)
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  local ok = connect(w, h, c, hr, cr)
  if not ok then
    H.fail("NET-005-state-client-to-host", "handshake failed, cannot test state")
  else
    H.check("NET-005a-no-remote-state-before-snapshot", h:getRemoteState() == nil,
      "getRemoteState=" .. H.repr(h:getRemoteState()))
    local snap = { x = 12.5, y = -3.25, hp = 88, maxHp = 100, room = "Tartarus-01", facing = 1 }
    c:sendState(snap)
    local got = waitFor(w, { h, c }, function()
      local rs = h:getRemoteState()
      return rs ~= nil and math.abs((rs.x or 1e9) - 12.5) < 1e-6 and math.abs((rs.y or 1e9) + 3.25) < 1e-6
    end, 1500, 10)
    local rs = h:getRemoteState()
    H.check("NET-005b-state-client-to-host", got and rs ~= nil and rs.hp == 88 and rs.room == "Tartarus-01" and rs.maxHp == 100 and rs.facing == 1,
      "remote=" .. H.repr(rs) .. " state_callbacks=" .. #hr.states)
    H.check("NET-006-state-host-to-client", (function()
      h:sendState({ x = -7, y = 4.5, hp = 50, maxHp = 50, room = "Asphodel-02", facing = -1 })
      local ok2 = waitFor(w, { h, c }, function()
        local r = c:getRemoteState()
        return r ~= nil and math.abs((r.x or 1e9) + 7) < 1e-6 and r.hp == 50 and r.room == "Asphodel-02"
      end, 1500, 10)
      local r = c:getRemoteState()
      return ok2 and r ~= nil and r.maxHp == 50 and r.facing == -1
    end)(), "client remote=" .. H.repr(c:getRemoteState()) .. " state_callbacks=" .. #cr.states)
  end
end

-- ===========================================================================
-- NET-008..009 reliable event: basic delivery and multi-event ordering
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  local ok = connect(w, h, c, hr, cr)
  if not ok then
    H.fail("NET-008-event-basic", "handshake failed")
  else
    local payload = { amount = 7, src = "hero1", text = "夜鹭" }
    local okSend, id = pcall(h.sendEvent, h, "damage", payload)
    H.check("NET-008a-sendEvent-returns-id", okSend and id ~= nil, "ok=" .. tostring(okSend) .. " id=" .. tostring(id))
    local got = waitFor(w, { h, c }, function() return countEvents(cr, { id = id, kind = "damage", payload = payload }) >= 1 end, 1500, 10)
    local n = countEvents(cr, { id = id, kind = "damage", payload = payload })
    H.check("NET-008b-event-delivered-once", got and n == 1, "matches=" .. n .. " total_events=" .. #cr.events)
    pump(w, { h, c }, 300)
    H.check("NET-008c-event-not-duplicated", countEvents(cr, { id = id, kind = "damage", payload = payload }) == 1,
      "matches=" .. countEvents(cr, { id = id, kind = "damage", payload = payload }))

    local ids = {}
    for i = 1, 5 do ids[i] = h:sendEvent("hit", { n = i }) end
    waitFor(w, { h, c }, function() return #eventInts(cr, "hit", "n") >= 5 end, 1500, 10)
    pump(w, { h, c }, 300)
    local gotN = eventInts(cr, "hit", "n")
    local ordered = (#gotN == 5)
    for i = 1, 5 do if gotN[i] ~= i then ordered = false end end
    H.check("NET-009-multi-event-ordered", ordered, "n=" .. table.concat(gotN, ","))
  end
end

-- ===========================================================================
-- NET-010 loss + retransmission (blackhole window), delivered exactly once
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  local ok = connect(w, h, c, hr, cr)
  if not ok then
    H.fail("NET-010-loss-retransmit", "handshake failed")
  else
    local payload = { amount = 9, src = "hero2" }
    w.blackhole = true
    local before = w.stats.dropped
    local id = h:sendEvent("damage", payload)
    pump(w, { h, c }, 200, 5)          -- initial + at least one retransmit are dropped
    local droppedDuring = w.stats.dropped - before
    w.blackhole = false
    local got = waitFor(w, { h, c }, function() return countEvents(cr, { id = id, kind = "damage", payload = payload }) >= 1 end, 4000, 5)
    pump(w, { h, c }, 300)
    local n = countEvents(cr, { id = id, kind = "damage", payload = payload })
    H.check("NET-010-loss-retransmit", got and n == 1 and droppedDuring > 0,
      "id=" .. tostring(id) .. " delivered=" .. n .. " dropped_in_blackhole=" .. droppedDuring .. " got=" .. tostring(got))
  end
end

-- ===========================================================================
-- NET-011 duplicate packets -> one delivery
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  local ok = connect(w, h, c, hr, cr)
  if not ok then
    H.fail("NET-011-duplicate-suppressed", "handshake failed")
  else
    w.dupNext = 4
    local payload = { n = 1 }
    local id = h:sendEvent("dupme", payload)
    local got = waitFor(w, { h, c }, function() return countEvents(cr, { id = id, kind = "dupme", payload = payload }) >= 1 end, 2000, 5)
    pump(w, { h, c }, 300)
    local n = countEvents(cr, { id = id, kind = "dupme", payload = payload })
    H.check("NET-011-duplicate-suppressed", got and n == 1 and w.stats.duplicated > 0,
      "delivered=" .. n .. " duplicated_datagrams=" .. w.stats.duplicated .. " got=" .. tostring(got))
  end
end

-- ===========================================================================
-- NET-012 out-of-order packet -> ordered delivery
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  local ok = connect(w, h, c, hr, cr)
  if not ok then
    H.fail("NET-012-reorder-buffered", "handshake failed")
  else
    w.holdNext = 1
    local id1 = h:sendEvent("seqev", { n = 1 })
    local id2 = h:sendEvent("seqev", { n = 2 })
    pump(w, { h, c }, 100, 5)
    w:releaseHeld()
    waitFor(w, { h, c }, function() return #eventInts(cr, "seqev", "n") >= 2 end, 2000, 5)
    pump(w, { h, c }, 300)
    local gotN = eventInts(cr, "seqev", "n")
    H.check("NET-012-reorder-buffered", #gotN == 2 and gotN[1] == 1 and gotN[2] == 2,
      "order=" .. table.concat(gotN, ",") .. " held=" .. w.stats.held .. " ids=" .. tostring(id1) .. "," .. tostring(id2))
  end
end

-- ===========================================================================
-- NET-013 duplicate handshake (HELLO duplicated) -> one peer, one peer_joined
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  w.dupNext = 6
  local ok, why = connect(w, h, c, hr, cr, 5000)
  pump(w, { h, c }, 600, 10)
  H.check("NET-013-duplicate-handshake", ok and #hr.joined == 1 and countKeys(h:players()) == 2 and c:isConnected(),
    "connected=" .. tostring(ok) .. " joined=" .. #hr.joined .. " players=" .. countKeys(h:players()) ..
    " dup=" .. w.stats.duplicated .. " why=" .. tostring(why))
end

-- ===========================================================================
-- NET-014 wrong PROTO_VERSION client is rejected (JOIN_REJECT), host accepts a good client
-- ===========================================================================
do
  local okSetup, setup = pcall(function()
    local w = Fake.World.new()
    local htr = w:newEndpoint("127.0.0.1")
    local ctr = w:newEndpoint("127.0.0.1")
    local okA, hO = pcall(Net.new, htr, {})
    if not (okA and hO) then error("host Net.new failed: " .. tostring(hO)) end
    local okB, bO = pcall(Net.new, ctr, { protoVersion = 2, name = "bad", clientId = "bbbbbbbbbbbbbbbb" })
    if not (okB and bO) then error("wrong-version client rejected at construction: " .. tostring(bO)) end
    return { w = w, h = hO, bad = bO }
  end)
  if not okSetup then
    H.skip("NET-014-wrong-version-rejected", "cannot instantiate protoVersion=2 client via public opts: " .. tostring(setup))
    H.skip("NET-014b-host-still-accepts-good-client", "depends on NET-014 setup")
  else
    local w, hO, bO = setup.w, setup.h, setup.bad
    local hr2, cr2 = attach(hO), attach(bO)
    local okHost = hO:host(27777)
    local okJoin = bO:join("127.0.0.1", 27777)
    pump(w, { hO, bO }, 2500, 10)
    local rejected = okHost and okJoin and (not bO:isConnected()) and #hr2.joined == 0 and countKeys(hO:players()) == 1
    H.check("NET-014-wrong-version-rejected", rejected,
      "host=" .. tostring(okHost) .. " join=" .. tostring(okJoin) .. " badConnected=" .. tostring(bO:isConnected()) ..
      " joined=" .. #hr2.joined .. " players=" .. countKeys(hO:players()) .. " closed=" .. tostring(cr2.closed[1]))
    -- Host must still accept a correct client afterwards.
    local ctr2 = w:newEndpoint("127.0.0.1")
    local okC3, c3 = pcall(Net.new, ctr2, {})
    if okC3 and c3 then
      local cr3 = attach(c3)
      local okJ = pcall(c3.join, c3, "127.0.0.1", 27777)
      local good = waitFor(w, { hO, c3 }, function() return c3:isConnected() and #hr2.joined >= 1 end, 3000, 10)
      H.check("NET-014b-host-still-accepts-good-client", okJ and good,
        "connected=" .. tostring(c3:isConnected()) .. " joined=" .. #hr2.joined .. " players=" .. countKeys(hO:players()))
    else
      H.fail("NET-014b-host-still-accepts-good-client", "Net.new failed: " .. tostring(c3))
    end
  end
end

-- ===========================================================================
-- NET-015 host closes -> client detects, host closed state is clean
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  local ok = connect(w, h, c, hr, cr)
  if not ok then
    H.fail("NET-015-host-close-detected", "handshake failed")
  else
    local okClose = pcall(h.close, h)
    local detected = waitFor(w, { h, c }, function()
      return (not c:isConnected()) or #cr.closed >= 1 or #cr.left >= 1
    end, 36000, 10)
    H.check("NET-015-host-close-detected", okClose and detected,
      "clientConnected=" .. tostring(c:isConnected()) .. " closed_events=" .. #cr.closed .. " left_events=" .. #cr.left)
    H.check("NET-016-host-closed-clean", h:isHost() == false and h:isConnected() == false and h:sendEvent("afterclose", {}) == nil,
      "isHost=" .. tostring(h:isHost()) .. " isConnected=" .. tostring(h:isConnected()))
  end
end

-- ===========================================================================
-- NET-017 client goes silent/closed -> host times it out and fires peer_left
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  local ok = connect(w, h, c, hr, cr)
  if not ok then
    H.fail("NET-017-client-timeout", "handshake failed")
  else
    pcall(c.close, c)
    local dropped = waitFor(w, { h }, function()
      return #hr.left >= 1 or countKeys(h:players()) < 2
    end, 36000, 10)
    H.check("NET-017-client-timeout", dropped and (not h:getRemoteState() or true),
      "peer_left=" .. #hr.left .. " players=" .. countKeys(h:players()))
  end
end

-- ===========================================================================
-- NET-018 heartbeat keeps idle link alive; rttMs is numeric; idle traffic flows
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  local ok = connect(w, h, c, hr, cr)
  if not ok then
    H.fail("NET-018-heartbeat-idle", "handshake failed")
  else
    local sentBefore = w.stats.sent
    pump(w, { h, c }, 3500, 10)
    local delta = w.stats.sent - sentBefore
    local rtt = c:rttMs()
    H.check("NET-018-heartbeat-idle", c:isConnected() and h:isHost() and #hr.left == 0 and delta > 2,
      "sent_delta=" .. delta .. " left=" .. #hr.left .. " connected=" .. tostring(c:isConnected()))
    H.check("NET-019-rtt-numeric", type(rtt) == "number" and rtt >= 0, "client.rttMs=" .. tostring(rtt))
  end
end

-- ===========================================================================
-- NET-020 out-of-order state snapshots: newest wins
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  local ok = connect(w, h, c, hr, cr)
  if not ok then
    H.fail("NET-020-state-newest-wins", "handshake failed")
  else
    w.holdNext = 1
    c:sendState({ x = 1, y = 1, hp = 10, maxHp = 100, room = "R", facing = 1 })
    c:sendState({ x = 2, y = 2, hp = 20, maxHp = 100, room = "R", facing = 1 })
    pump(w, { h, c }, 100, 5)
    w:releaseHeld()
    local settled = waitFor(w, { h, c }, function()
      local rs = h:getRemoteState()
      return rs ~= nil and rs.x ~= nil and math.abs(rs.x - 2) < 0.05
    end, 4000, 10)
    local rs = h:getRemoteState()
    H.check("NET-020-state-newest-wins", settled, "remote=" .. H.repr(rs) .. " held=" .. w.stats.held)
  end
end

-- ===========================================================================
-- NET-021 sendEvent before hosting/joining returns nil and does not crash
-- ===========================================================================
do
  local w, h, c = newPair()
  local okA, rA = pcall(h.sendEvent, h, "early", { n = 1 })
  local okB, rB = pcall(c.sendEvent, c, "early", { n = 1 })
  H.check("NET-021-send-before-connect-nil", okA and okB and rA == nil and rB == nil,
    "host=" .. tostring(rA) .. " client=" .. tostring(rB))
  local okU = pcall(h.update, h, w.time)
  local okU2 = pcall(c.update, c, w.time)
  H.check("NET-022-update-before-start-safe", okU and okU2, "host=" .. tostring(okU) .. " client=" .. tostring(okU2))
end

-- ===========================================================================
-- NET-023 oversized event payload: clean reject or fragmented delivery, no crash
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  local ok = connect(w, h, c, hr, cr)
  if not ok then
    H.fail("NET-023-oversized-event", "handshake failed")
  else
    local medium = string.rep("m", 1500)
    local idM = h:sendEvent("medium", { s = medium })
    local gotM = waitFor(w, { h, c }, function() return countEvents(cr, { id = idM, kind = "medium", payload = { s = medium } }) >= 1 end, 2000, 10)
    H.check("NET-023a-medium-event", gotM, "id=" .. tostring(idM) .. " bytes=" .. #medium)

    local big = string.rep("z", 6000)
    local okS, idB = pcall(h.sendEvent, h, "big", { s = big })
    if not okS then
      H.fail("NET-023b-oversized-event", "sendEvent raised: " .. tostring(idB))
    elseif idB == nil then
      H.pass("NET-023b-oversized-event", "rejected cleanly (nil eventId), host alive=" .. tostring(h:isHost()))
    else
      local gotB = waitFor(w, { h, c }, function() return countEvents(cr, { id = idB, kind = "big", payload = { s = big } }) >= 1 end, 4000, 10)
      pump(w, { h, c }, 300)
      local nB = countEvents(cr, { id = idB, kind = "big", payload = { s = big } })
      H.check("NET-023b-oversized-event", gotB and nB == 1, "accepted id=" .. tostring(idB) .. " delivered=" .. nB .. " (fragmentation)")
    end
  end
end

-- ===========================================================================
-- NET-024 garbage / oversized / truncated raw datagrams injected -> link survives
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  local ok = connect(w, h, c, hr, cr)
  if not ok then
    H.fail("NET-024-garbage-packets-ignored", "handshake failed")
  else
    local garbage = { "garbage", "", "{\"bad\":", "\0\1\2\3", string.rep("X", 5000), "HC?", Protocol and Protocol.MAGIC or "MAG" }
    for i = 1, 12 do
      local g = garbage[(i % #garbage) + 1]
      w:inject("6.6.6.6", 9999, g, "127.0.0.1", 27777)
      if ctr.port then w:inject("6.6.6.6", 9999, g, "127.0.0.1", ctr.port) end
    end
    pump(w, { h, c }, 400, 10)
    local alive = c:isConnected() and h:isHost() and #hr.left == 0
    local id = h:sendEvent("aftergarbage", { ok = true })
    local delivered = waitFor(w, { h, c }, function() return countEvents(cr, { id = id, kind = "aftergarbage", payload = { ok = true } }) >= 1 end, 2000, 10)
    H.check("NET-024-garbage-packets-ignored", alive and delivered,
      "connected=" .. tostring(c:isConnected()) .. " delivered=" .. tostring(delivered) .. " left=" .. #hr.left)
  end
end

-- ===========================================================================
-- NET-025 reconnect keeps the same nonce (no HELLO replace storm) and the
-- host guards same-clientId replacement inside replaceGuardMs.
-- ===========================================================================
do
  local w, h, c = newPair()
  local hr, cr = attach(h), attach(c)
  local ok = connect(w, h, c, hr, cr)
  if not ok then
    H.fail("NET-025a-reconnect-keeps-nonce", "handshake failed")
  else
    local pid0 = c:peerId()
    local nonce0 = c.nonce
    -- New nonce immediately after connect must be ignored by the host guard.
    local leftBefore = #hr.left
    c.nonce = nonce0 + 777
    pcall(c._sendHello, c, w.time)
    pump(w, { h, c }, 120)
    H.check("NET-025b-replace-guard", #hr.left == leftBefore and countKeys(h:players()) == 2,
      "left=" .. #hr.left .. " before=" .. leftBefore .. " players=" .. countKeys(h:players()))
    c.nonce = nonce0
    -- Client loses host: timeout -> reconnecting with the SAME nonce.
    w.blackhole = true
    pump(w, { h, c }, 7000, 50)
    local state1 = c:state()
    H.check("NET-025a-reconnect-keeps-nonce", state1 == "reconnecting" and c.nonce == nonce0,
      "state=" .. tostring(state1) .. " nonce_same=" .. tostring(c.nonce == nonce0))
    w.blackhole = false
    local back = waitFor(w, { h, c }, function() return c:isConnected() and countKeys(h:players()) == 2 end, 15000, 50)
    local replaced = false
    for i = 1, #hr.left do
      local args = hr.left[i]
      for j = 1, #args do if tostring(args[j]) == "replaced" then replaced = true end end
    end
    H.check("NET-025c-reconnect-no-replace", back and not replaced and c:peerId() == pid0,
      "back=" .. tostring(back) .. " replaced=" .. tostring(replaced) .. " pid=" .. tostring(c:peerId()) .. " pid0=" .. tostring(pid0))
  end
end

H.finish()
