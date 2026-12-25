-- tests/fake_transport.lua - deterministic in-memory transport for Net.lua unit tests.
-- Implements the transport contract of docs/PROTOCOL.md §9.5.1:
--   transport.openHost(port), transport.openClient(ip, port), transport.close(),
--   transport.send(data, ip, port), transport.poll(), transport.now(),
--   transport.localPort(), transport.localIps()
-- Methods are plain closures (dot-call per PROTOCOL.md) and also tolerate a
-- leading self argument (colon-call) for compatibility. Time is a virtual
-- clock owned by World; nothing sleeps.

local World = {}
World.__index = World

function World.new()
  return setmetatable({
    time = 100000,
    endpoints = {},        -- port -> transport
    nextEphemeral = 41000,
    inflight = {},         -- datagrams not yet delivered (due <= time is flushed)
    held = {},             -- datagrams captured by holdNext
    dropNext = 0,          -- drop the next N datagrams passing through flush
    holdNext = 0,          -- hold the next N datagrams instead of delivering
    dupNext = 0,           -- duplicate the next N delivered datagrams
    latency = 0,           -- ms each datagram spends in flight
    blackhole = false,     -- drop everything from now on
    maxDatagram = 4096,    -- receiver drops datagrams larger than this (native recv buffer)
    stats = { sent = 0, delivered = 0, dropped = 0, duplicated = 0, held = 0 },
  }, World)
end

local function allocEphemeral(world)
  while world.endpoints[world.nextEphemeral] do world.nextEphemeral = world.nextEphemeral + 1 end
  local p = world.nextEphemeral
  world.nextEphemeral = world.nextEphemeral + 1
  return p
end

function World:deliver(dg)
  local target = self.endpoints[dg.toPort]
  local reachable = target and target.open and (dg.toIp == "127.0.0.1" or dg.toIp == target.ip)
  if not reachable or #dg.data > self.maxDatagram then
    self.stats.dropped = self.stats.dropped + 1
    return false
  end
  target.queue[#target.queue + 1] = { data = dg.data, ip = dg.fromIp, port = dg.fromPort }
  self.stats.delivered = self.stats.delivered + 1
  return true
end

-- Move every due datagram out of inflight, applying the world's impairment knobs.
function World:flush()
  local i = 1
  while i <= #self.inflight do
    local dg = self.inflight[i]
    if self.time < dg.due then
      i = i + 1
    else
      table.remove(self.inflight, i)
      if self.blackhole or self.dropNext > 0 then
        if self.dropNext > 0 then self.dropNext = self.dropNext - 1 end
        self.stats.dropped = self.stats.dropped + 1
      elseif self.holdNext > 0 then
        self.holdNext = self.holdNext - 1
        self.held[#self.held + 1] = dg
        self.stats.held = self.stats.held + 1
      else
        self:deliver(dg)
        if self.dupNext > 0 then
          self.dupNext = self.dupNext - 1
          self.stats.duplicated = self.stats.duplicated + 1
          self:deliver(dg)
        end
      end
    end
  end
end

function World:advance(ms)
  self.time = self.time + (ms or 0)
  self:flush()
end

-- Release up to n held datagrams (index order = original send order); nil releases all.
function World:releaseHeld(n)
  local count = n or #self.held
  for _ = 1, count do
    local dg = table.remove(self.held, 1)
    if not dg then break end
    self:deliver(dg)
  end
end

-- Release held datagrams in reverse order (reordering).
function World:releaseHeldReversed()
  local held = self.held
  self.held = {}
  for i = #held, 1, -1 do self:deliver(held[i]) end
end

-- Inject a raw datagram as if sent by (fromIp, fromPort); bypasses impairment knobs.
function World:inject(fromIp, fromPort, data, toIp, toPort)
  return self:deliver({ data = data, fromIp = fromIp, fromPort = fromPort, toIp = toIp or "127.0.0.1", toPort = toPort })
end

function World:newEndpoint(ip)
  local world = self
  local tr = {
    world = world,
    ip = ip or "127.0.0.1",
    port = nil,
    open = false,
    queue = {},
    peerIp = nil,
    peerPort = nil,
  }
  local function isSelf(a) return type(a) == "table" and a == tr end

  tr.openHost = function(a, b)
    local port = isSelf(a) and b or a
    if tr.open then return false, "ALREADY_OPEN" end
    if port == nil or port == 0 then port = allocEphemeral(world) end
    if world.endpoints[port] then return false, "ADDR_IN_USE" end
    tr.port = port
    tr.open = true
    world.endpoints[port] = tr
    return true
  end

  tr.openClient = function(a, b, c)
    local hostIp, port
    if isSelf(a) then hostIp, port = b, c else hostIp, port = a, b end
    if tr.open then return false, "ALREADY_OPEN" end
    local p = allocEphemeral(world)
    tr.port = p
    tr.open = true
    tr.peerIp = hostIp
    tr.peerPort = port
    world.endpoints[p] = tr
    return true
  end

  tr.close = function(a)
    if tr.open and tr.port and world.endpoints[tr.port] == tr then world.endpoints[tr.port] = nil end
    tr.open = false
    tr.port = nil
  end

  tr.send = function(a, b, c, d)
    local data, toIp, toPort
    if isSelf(a) then data, toIp, toPort = b, c, d else data, toIp, toPort = a, b, c end
    if not tr.open then return false end
    toIp = toIp or tr.peerIp
    toPort = toPort or tr.peerPort
    if toIp == nil or toPort == nil or type(data) ~= "string" then return false end
    world.stats.sent = world.stats.sent + 1
    local dg = {
      data = data, fromIp = tr.ip, fromPort = tr.port,
      toIp = toIp, toPort = toPort, due = world.time + world.latency,
    }
    world.inflight[#world.inflight + 1] = dg
    world:flush()
    return true
  end

  tr.poll = function(a)
    if #tr.queue == 0 then return nil end
    local out = tr.queue
    tr.queue = {}
    return out
  end

  tr.now = function(a) return world.time end
  tr.localPort = function(a) return tr.port or 0 end
  tr.localIps = function(a) return { tr.ip } end
  return tr
end

return { World = World }
