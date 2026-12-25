-- tests/net_udp_node.lua - real-UDP integration node for HadesConnect.
-- Usage: build/out/lua_host.exe tests/net_udp_node.lua <host|client|garbage> <port> [hostIp] [durationMs]
-- Loads the real mod scripts (mod/HadesConnect/scripts/Net.lua) with the HC.*
-- native bindings as transport, runs a live session for durationMs and prints
-- machine-readable OBS lines that tests/verify_all.sh asserts against.
-- Missing module -> prints NODE_SKIP and exits 0 (never fakes PASS).

local H = dofile("tests/harness.lua")
local role = arg[1] or ""
local port = tonumber(arg[2] or "")
local hostIp = arg[3] or "127.0.0.1"
local durationMs = tonumber(arg[4] or "3500") or 3500

local function obs(fmt, ...)
  print(string.format("OBS role=%s " .. fmt, role, ...))
  io.stdout:flush()
end
local function die(fmt, ...)
  print(string.format("OBS_ERR role=%s " .. fmt, role, ...))
  io.stdout:flush()
  os.exit(3)
end

if not (role == "host" or role == "client" or role == "garbage") then die("bad_role=%s", tostring(role)) end
if not port or port <= 0 then die("bad_port=%s", tostring(arg[2])) end

H.installModRequire()
package.path = H.scriptsDir() .. "/?.lua;" .. package.path

-- Garbage generator does not need the mod modules at all.
local function makeHcTransport()
  local function firstNonSelf(a, b) if type(a) == "table" then return b else return a end end
  return {
    openHost = function(a, b) local p = firstNonSelf(a, b); return HC.NetHost(p) end,
    openClient = function(a, b, c)
      local ip, p
      if type(a) == "table" then ip, p = b, c else ip, p = a, b end
      return HC.NetJoin(ip, p)
    end,
    close = function() return HC.NetClose() end,
    send = function(a, b, c, d)
      if type(a) == "table" then return HC.NetSend(b, c, d) else return HC.NetSend(a, b, c) end
    end,
    poll = function() return HC.NetPoll() end,
    now = function() return HC.NetTime() end,
  }
end

if role == "garbage" then
  if not HC or not HC.NetJoin then die("hc_bindings_missing") end
  local ok = HC.NetJoin("127.0.0.1", port)
  if not ok then die("garbage_join_failed port=%d", port) end
  obs("event=start local_port=%s", tostring(HC.NetPort()))
  local junk = {
    "garbage", "", "{\"t\":", "\0\1\2\3", string.rep("X", 5000),
    "HC\x01\x00", "\255\254\253\252", "null", "[]", "{\"v\":99999}",
  }
  local sent = 0
  for i = 1, 24 do
    local g = junk[(i % #junk) + 1]
    if HC.NetSend(g) then sent = sent + 1 end
  end
  local t0 = HC.NetTime()
  while HC.NetTime() - t0 < 300 do HC.NetPoll() end
  obs("event=sent count=%d", sent)
  HC.NetClose()
  os.exit(0)
end

local Net, loadErr = H.loadModule("Net.lua")
if not Net or type(Net.new) ~= "function" then
  print("NODE_SKIP reason=Net.lua missing or invalid: " .. tostring(loadErr))
  os.exit(0)
end

local transport = Net.defaultTransport or makeHcTransport()
local okN, net = pcall(Net.new, transport, {})
if not okN or type(net) ~= "table" then die("net_new_failed err=%s", tostring(net)) end

local function firstTable(...)
  for i = 1, select("#", ...) do
    local v = select(i, ...)
    if type(v) == "table" then return v end
  end
end
local function firstString(...)
  for i = 1, select("#", ...) do
    local v = select(i, ...)
    if type(v) == "string" then return v end
  end
end
local function wrapperArgs(...)
  local t = firstTable(...)
  return t or { ... }
end

local rxEvents, rxStates = 0, 0
local function on(name, fn)
  pcall(net.on, net, name, function(...)
    local okc, err = pcall(fn, ...)
    if not okc then obs("event=cb_error name=%s err=%s", name, tostring(err):gsub("%s+", "_")) end
  end)
end
on("log", function(...) local s = firstString(...) or ""; if #s > 160 then s = s:sub(1, 160) end; obs("event=log msg=%s", s:gsub("%s+", "_")) end)
on("connected", function() obs("event=connected") end)
on("closed", function() obs("event=closed") end)
on("peer_joined", function(...) obs("event=peer_joined") end)
on("peer_left", function(...) obs("event=peer_left") end)
on("state", function(...)
  rxStates = rxStates + 1
  local s = wrapperArgs(...)
  if s.state and type(s.state) == "table" then s = s.state end
  if type(s) == "table" and s.x ~= nil then
    obs("event=state x=%.3f y=%.3f hp=%s n=%d", tonumber(s.x) or 0, tonumber(s.y) or 0, tostring(s.hp), rxStates)
  else
    obs("event=state n=%d", rxStates)
  end
end)
on("event", function(...)
  rxEvents = rxEvents + 1
  local args = { n = select("#", ...), ... }
  local kind, seq, payload = nil, nil, nil
  for i = 1, args.n do
    local v = args[i]
    if type(v) == "table" then
      if payload == nil then
        if type(v.payload) == "table" then payload = v.payload
        elseif type(v.data) == "table" then payload = v.data
        end
      end
      if kind == nil then
        kind = v.kind or v.type or v.name
        if kind == nil and (v.id ~= nil or v.eventId ~= nil) and v.s == nil then
          -- single-table event form without an explicit kind field
        end
      end
      if seq == nil then seq = v.id or v.eventId or v.seq or v.n end
    elseif type(v) == "string" and kind == nil then
      kind = v
    elseif type(v) == "number" and seq == nil then
      seq = v
    end
  end
  if payload == nil then for i = 1, args.n do if type(args[i]) == "table" and args[i].n ~= nil then payload = args[i] end end end
  local nval = (payload and (payload.n or payload.amount)) or "?"
  obs("event=reliable kind=%s n=%s id=%s rx=%d", tostring(kind), tostring(nval), tostring(seq), rxEvents)
end)

local t0 = HC.NetTime()
local deadline = t0 + durationMs

if role == "host" then
  local okh, rh = pcall(net.host, net, port)
  if not okh or rh == false then die("net_host_failed err=%s", tostring(rh)) end
  obs("event=ready port=%d", port)
  local nextState, nextRtt = t0, t0 + 500
  local sentEvents = 0
  local eventAt = { [t0 + 250] = 1, [t0 + 500] = 2, [t0 + 750] = 3 }
  local stepMs = 40
  local x = 0
  while HC.NetTime() < deadline do
    local now = HC.NetTime()
    net:update(now)
    if now >= nextState then
      x = x + 1
      pcall(net.sendState, net, { x = x, y = -x * 0.5, hp = 100 - (x % 50), maxHp = 100, room = "Tartarus-01", facing = 1 })
      nextState = now + 50
    end
    if now >= nextRtt then
      local okr, rtt = pcall(function() return net:rttMs() end)
      obs("rtt_ms=%s", tostring(okr and rtt or "n/a"))
      nextRtt = now + 500
    end
    for at, nval in pairs(eventAt) do
      if now >= at and nval > sentEvents then
        local id = net:sendEvent("host_evt", { n = nval })
        obs("event=sent_reliable n=%d id=%s", nval, tostring(id))
        sentEvents = nval
      end
    end
  end
  obs("event=done states_sent_x=%d events_sent=%d rx_states=%d rx_events=%d", x, sentEvents, rxStates, rxEvents)
  pcall(net.close, net)
  os.exit(0)
else
  local okj, rj = pcall(net.join, net, hostIp, port)
  if not okj or rj == false then die("net_join_failed err=%s", tostring(rj)) end
  obs("event=ready target=%s:%d", hostIp, port)
  local nextState = t0
  local x = 0
  while HC.NetTime() < deadline do
    local now = HC.NetTime()
    net:update(now)
    if net:isConnected() and now >= nextState then
      x = x + 1
      pcall(net.sendState, net, { x = 100 + x, y = 5, hp = 77, maxHp = 100, room = "Tartarus-01", facing = -1 })
      nextState = now + 100
    end
  end
  local okr, rtt = pcall(function() return net:rttMs() end)
  obs("event=done connected=%s rtt_ms=%s rx_states=%d rx_events=%d states_sent=%d", tostring(net:isConnected()), tostring(okr and rtt or "n/a"), rxStates, rxEvents, x)
  pcall(net.close, net)
  os.exit(0)
end
