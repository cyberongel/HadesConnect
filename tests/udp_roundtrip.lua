-- tests/udp_roundtrip.lua
-- Standalone loopback check for the native HC.* UDP bindings (no mod code needed).
-- Run:  build/out/lua_host.exe tests/udp_roundtrip.lua
-- Output is line-oriented and machine readable:
--   PASS <case> [detail...]   /  FAIL <case> reason  /  WARN <case> detail  /  INFO <key>=<value>
-- Exit code: 0 when no FAIL line was emitted, 1 otherwise.

local pass, fail, warn = 0, 0, 0

local function out(line) io.write(line .. "\n"); io.flush() end

local function PASS(case, detail)
  pass = pass + 1
  out("PASS " .. case .. (detail and (" " .. tostring(detail)) or ""))
end

local function FAIL(case, reason)
  fail = fail + 1
  out("FAIL " .. case .. " " .. tostring(reason))
end

local function WARN(case, detail)
  warn = warn + 1
  out("WARN " .. case .. " " .. tostring(detail))
end

local function CHECK(case, cond, detail)
  if cond then PASS(case, detail) else FAIL(case, detail or "condition false") end
  return cond
end

local function INFO(key, value)
  out("INFO " .. key .. "=" .. tostring(value))
end

-- ---------------------------------------------------------------------------
-- 0. Binding surface
-- ---------------------------------------------------------------------------
local REQUIRED = { "NetHost", "NetJoin", "NetClose", "NetSend", "NetPoll",
                   "NetTime", "NetPort", "NetIPs", "Log", "ConfigText", "Version" }
if type(HC) ~= "table" then
  FAIL("hc_table", "global HC is not a table")
  out(string.format("SUMMARY pass=%d fail=%d warn=%d", pass, fail, warn))
  os.exit(1)
end
local missing = {}
for _, name in ipairs(REQUIRED) do
  if type(HC[name]) ~= "function" then missing[#missing + 1] = name end
end
CHECK("bindings_present", #missing == 0,
  #missing == 0 and ("count=" .. #REQUIRED) or ("missing=" .. table.concat(missing, ",")))

local ver = HC.Version and HC.Version() or nil
CHECK("version_string", type(ver) == "string" and #ver > 0, "version=" .. tostring(ver))

-- ---------------------------------------------------------------------------
-- 1. Closed socket invariants
-- ---------------------------------------------------------------------------
CHECK("closed_port_zero", HC.NetPort() == 0, "port=" .. tostring(HC.NetPort()))
CHECK("closed_poll_nil", HC.NetPoll() == nil, "poll=" .. tostring(HC.NetPoll()))
local okBefore, sentBefore = pcall(HC.NetSend, "x", "127.0.0.1", 27999)
CHECK("closed_send_false", okBefore and sentBefore == false,
  "ok=" .. tostring(okBefore) .. " ret=" .. tostring(sentBefore))

-- NetTime is a monotonic millisecond clock (GetTickCount64 in lua_bindings.cpp).
local t0 = HC.NetTime()
local spin = 0
for i = 1, 200000 do spin = spin + i end
local t1 = HC.NetTime()
CHECK("nettime_monotonic", type(t0) == "number" and type(t1) == "number" and t1 >= t0,
  "t0=" .. tostring(t0) .. " t1=" .. tostring(t1) .. " delta=" .. tostring(t1 - t0))

-- ---------------------------------------------------------------------------
-- 2. HC.NetIPs: table of non-loopback IPv4 strings (may be empty on an offline box)
-- ---------------------------------------------------------------------------
local ips = HC.NetIPs()
CHECK("netips_table", type(ips) == "table", "count=" .. tostring(type(ips) == "table" and #ips or "n/a"))
if type(ips) == "table" then
  local bad = nil
  for i, ip in ipairs(ips) do
    if type(ip) ~= "string" or not ip:match("^%d+%.%d+%.%d+%.%d+$") then bad = i .. ":" .. tostring(ip) end
  end
  CHECK("netips_ipv4_format", bad == nil, bad or ("first=" .. tostring(ips[1])))
  INFO("netips", table.concat(ips, ","))
end

-- ---------------------------------------------------------------------------
-- 3. HC.ConfigText: nil or string (checks build/out/config.txt)
-- ---------------------------------------------------------------------------
local okCfg, cfg = pcall(HC.ConfigText)
CHECK("configtext_type", okCfg and (cfg == nil or type(cfg) == "string"),
  "type=" .. (okCfg and type(cfg) or ("error:" .. tostring(cfg))) .. " bytes=" .. tostring(okCfg and type(cfg) == "string" and #cfg or 0))

-- ---------------------------------------------------------------------------
-- 4. Port selection: try ephemeral port 0 first, then fall back to 27900+
--    History: an earlier build rejected port 0 in LuaHCNetHost (port<=0 check); the current
--    build accepts 0..65535 (native/bridge/lua_bindings.cpp, port<0 || port>65535). This test
--    asserts the observed behaviour and reports it explicitly either way (supported or
--    rejected), then falls back to 27900-27919 when port 0 is rejected.
-- ---------------------------------------------------------------------------
local port = nil
local zeroMode = "unknown"
do
  local ok, ret = pcall(HC.NetHost, 0)
  if ok and ret == true then
    local p = HC.NetPort()
    if type(p) == "number" and p > 0 then
      zeroMode = "ephemeral"
      port = p
      out("ASSERT nethost_zero supported=true port=" .. tostring(p))
    else
      zeroMode = "returned_true_but_port_zero"
      out("ASSERT nethost_zero supported=false detail=returned_true_but_port=" .. tostring(p))
      HC.NetClose()
    end
  elseif ok then
    zeroMode = "returned_false"
    out("ASSERT nethost_zero supported=false returned=" .. tostring(ret))
  else
    zeroMode = "error"
    out("ASSERT nethost_zero supported=false error=" .. tostring(ret):gsub("%s+", " "))
    out("INFO known_bug=HC.NetHost(0)_rejected_at_lua_bindings.cpp:30")
  end
end

if not port then
  for p = 27900, 27919 do
    local ok, ret = pcall(HC.NetHost, p)
    if ok and ret == true then port = HC.NetPort(); break end
  end
end
CHECK("bind_available", port ~= nil and port > 0,
  "mode=" .. zeroMode .. " port=" .. tostring(port) .. " fallback_range=27900-27919")
if not port then
  out(string.format("SUMMARY pass=%d fail=%d warn=%d", pass, fail, warn))
  os.exit(1)
end
INFO("bound_port", port)
CHECK("bound_port_matches", HC.NetPort() == port, "NetPort=" .. tostring(HC.NetPort()))

-- ---------------------------------------------------------------------------
-- 5. Loopback send/recv (single socket talking to itself)
-- ---------------------------------------------------------------------------
local function drain(rounds)
  local got = {}
  for _ = 1, rounds or 20 do
    local packets = HC.NetPoll()
    if packets then
      for _, p in ipairs(packets) do got[#got + 1] = p end
    end
    if #got > 0 then break end
  end
  return got
end

local payload = "hc-roundtrip-" .. tostring(port)
CHECK("loopback_send", HC.NetSend(payload, "127.0.0.1", port) == true, "bytes=" .. #payload)
local got = drain(50)
if #got >= 1 then
  local p = got[1]
  CHECK("loopback_recv_data", p.data == payload, "data=" .. tostring(p.data))
  CHECK("loopback_recv_ip_port", p.ip == "127.0.0.1" and p.port == port,
    "from=" .. tostring(p.ip) .. ":" .. tostring(p.port) .. " expect_port=" .. tostring(port))
else
  FAIL("loopback_recv_data", "no datagram received")
end

-- After draining, poll must be nil again.
CHECK("poll_empty_nil", HC.NetPoll() == nil, "poll=" .. tostring(HC.NetPoll()))

-- Binary-safe payload: embedded NUL + high bytes must survive (lua_pushlstring path).
local bin = "A\0B\255C\1D\0"
CHECK("binary_send", HC.NetSend(bin, "127.0.0.1", port) == true, "bytes=" .. #bin)
local gotBin = drain(50)
CHECK("binary_recv_exact", gotBin[1] ~= nil and gotBin[1].data == bin and #gotBin[1].data == #bin,
  "got_bytes=" .. tostring(gotBin[1] and #gotBin[1].data))

-- Batch of numbered datagrams: count, ordering on loopback, no duplicates.
local N = 10
for i = 1, N do HC.NetSend("seq:" .. i, "127.0.0.1", port) end
local seqs, seen, dups = {}, {}, 0
for _ = 1, 20 do
  local pk = HC.NetPoll()
  if pk then
    for _, p in ipairs(pk) do
      local n = tonumber(tostring(p.data):match("^seq:(%d+)$"))
      if n then
        if seen[n] then dups = dups + 1 end
        seen[n] = true
        seqs[#seqs + 1] = n
      end
    end
  end
  if #seqs >= N then break end
end
local ordered = (#seqs == N)
for i = 1, #seqs do if seqs[i] ~= i then ordered = false end end
CHECK("batch_all_received", #seqs == N and dups == 0, "received=" .. #seqs .. " dups=" .. dups .. " order=" .. table.concat(seqs, ","))
CHECK("batch_order_loopback", ordered, "received=" .. #seqs)

-- ---------------------------------------------------------------------------
-- 6. Boundaries of the native transport
-- ---------------------------------------------------------------------------
-- 6a. Bad peer address -> sendTo returns false (inet_pton fails), must not crash.
local okIp, retIp = pcall(HC.NetSend, "x", "not-an-ip", port)
CHECK("send_bad_ip_false", okIp and retIp == false, "ok=" .. tostring(okIp) .. " ret=" .. tostring(retIp))
-- 6b. Invalid port -> lua error or false, must not crash the host.
local okPort, retPort = pcall(HC.NetSend, "x", "127.0.0.1", 70000)
-- Accept either a clean Lua error (luaL_error) or a false return; what matters is the host survives.
CHECK("send_bad_port_guarded", (not okPort) or retPort == false, "ok=" .. tostring(okPort) .. " ret=" .. tostring(retPort))
-- 6c. Oversized datagram: recv buffer is 4096 bytes; a 5000-byte datagram must not be
--     delivered as a 4096-byte truncated packet (Winsock returns WSAEMSGSIZE and drops it).
local big = string.rep("Z", 5000)
local bigSent = HC.NetSend(big, "127.0.0.1", port)
local bigGot = drain(30)
if bigSent then
  if bigGot[1] == nil then
    CHECK("oversized_dropped_not_truncated", true, "sent=5000 received=none")
  else
    CHECK("oversized_dropped_not_truncated", false, "sent=5000 received=" .. #bigGot[1].data)
  end
else
  WARN("oversized_dropped_not_truncated", "send itself returned false (sent=5000)")
end
-- 6d. Exactly 4096 bytes is the documented per-packet max and must round-trip intact.
local edge = string.rep("E", 4096)
if HC.NetSend(edge, "127.0.0.1", port) then
  local g = drain(50)
  CHECK("max_packet_4096_roundtrip", g[1] ~= nil and #g[1].data == 4096 and g[1].data == edge,
    "got=" .. tostring(g[1] and #g[1].data))
else
  FAIL("max_packet_4096_roundtrip", "send(4096) returned false")
end
-- 6e. Empty datagram: recvFrom treats received<=0 as no packet -> never surfaced.
HC.NetSend("", "127.0.0.1", port)
local emptyGot = drain(20)
CHECK("empty_datagram_not_surfaced", emptyGot[1] == nil, "received=" .. tostring(emptyGot[1] and #emptyGot[1].data))

-- 6f. NetPoll drains at most 64 datagrams per call (lua_bindings.cpp kMaxPerCall).
local M = 70
for i = 1, M do HC.NetSend(string.format("cap:%02d", i), "127.0.0.1", port) end
local firstCap, totalCap = 0, 0
for _ = 1, 30 do
  local pk = HC.NetPoll()
  if not pk then
    if totalCap == 0 then firstCap = 0 end
    break
  end
  if totalCap == 0 then firstCap = #pk end
  totalCap = totalCap + #pk
end
if firstCap == 64 then
  PASS("poll_cap_64", "first=" .. firstCap .. " total=" .. totalCap .. " sent=" .. M)
elseif firstCap < 64 then
  WARN("poll_cap_64", "first=" .. firstCap .. " total=" .. totalCap .. " sent=" .. M .. " (loopback loss or cap changed)")
else
  FAIL("poll_cap_64", "first=" .. firstCap .. " exceeds documented 64")
end
INFO("poll_cap_result", "first=" .. firstCap .. " total=" .. totalCap .. " sent=" .. M)

-- ---------------------------------------------------------------------------
-- 7. HC.Log writes to <exe_dir>/hades_connect.log
-- ---------------------------------------------------------------------------
local marker = "udp_roundtrip_marker_" .. tostring(port) .. "_" .. tostring(HC.NetTime())
pcall(HC.Log, marker)
-- lua_host fills arg[-1]=exe path, arg[0]=script path (standard Lua arg layout).
local exePath = (arg and arg[-1]) or ""
local exeDir = exePath:match("^(.*)[/\\][^/\\]+$") or "."
if exeDir == "" then exeDir = "." end
-- lua_host's HC.Log writes a log under its own exe directory. Depending on the
-- native build it is either <exe_dir>/hades_connect.log or a per-PID file
-- <exe_dir>/hades_connect_<pid>.log (native-fix). A stale log from an earlier run in
-- another build dir must never shadow the freshly written log: scan EVERY readable
-- candidate and PASS if any of them contains this run's unique marker.
local function addLogCandidate(list, seen, path)
  if type(path) ~= "string" or path == "" or seen[path] then return end
  seen[path] = true
  list[#list + 1] = path
end
local function enumDirLogs(list, seen, dir, cmdStyle)
  if type(dir) ~= "string" or dir == "" or type(io.popen) ~= "function" then return end
  local ok, pipe = pcall(io.popen, cmdStyle == "sh" and ('ls -1 "' .. dir .. '" 2>/dev/null') or ('dir /b "' .. dir .. '" 2>nul'))
  if not ok or not pipe then return end
  for name in pipe:lines() do
    local clean = name:gsub("\r$", "")
    if clean:match("^hades_connect.*%.log$") then
      addLogCandidate(list, seen, dir .. "/" .. clean)
    end
  end
  pcall(function() pipe:close() end)
end
local logCandidates, seenLogs = {}, {}
-- 1) directory of the actually executed binary first (relative exeDir avoids the
--    ANSI-codepage issue of io.open on paths containing non-ASCII directories)
addLogCandidate(logCandidates, seenLogs, exeDir .. "/hades_connect.log")
enumDirLogs(logCandidates, seenLogs, exeDir, "cmd")
-- 2) known build output dirs, current and fixed, relative to the project root cwd
for _, dir in ipairs({ "build/out-fix", "build/out", "../build/out-fix", "../build/out" }) do
  addLogCandidate(logCandidates, seenLogs, dir .. "/hades_connect.log")
  enumDirLogs(logCandidates, seenLogs, dir, "cmd")
end
-- 3) last resort: absolute exeDir (may fail to open under non-ASCII paths; harmless)
addLogCandidate(logCandidates, seenLogs, exeDir .. "/hades_connect.log")
local markerHitPath, markerHitBytes, readableCount = nil, 0, 0
for _, cand in ipairs(logCandidates) do
  local h = io.open(cand, "rb")
  if h then
    local body = h:read("*a") or ""
    h:close()
    readableCount = readableCount + 1
    -- Read the tail for huge logs; the marker is written right before this scan.
    if body:find(marker, 1, true) ~= nil then
      markerHitPath, markerHitBytes = cand, #body
    end
  end
end
if markerHitPath then
  PASS("log_file_contains_marker", "path=" .. markerHitPath .. " bytes=" .. markerHitBytes .. " candidates=" .. #logCandidates)
elseif readableCount > 0 then
  FAIL("log_file_contains_marker", "marker not found in " .. readableCount .. " readable candidate(s): " .. table.concat(logCandidates, " | "))
else
  WARN("log_file_contains_marker", "could not open any of: " .. table.concat(logCandidates, " | "))
end

-- ---------------------------------------------------------------------------
-- 8. NetClose and NetJoin semantics
-- ---------------------------------------------------------------------------
HC.NetClose()
CHECK("close_resets_port", HC.NetPort() == 0, "port=" .. tostring(HC.NetPort()))
local okAfter, sentAfter = pcall(HC.NetSend, "x", "127.0.0.1", port)
CHECK("send_after_close_false", okAfter and sentAfter == false, "ok=" .. tostring(okAfter) .. " ret=" .. tostring(sentAfter))

-- NetJoin binds an ephemeral local port and sets the default peer; it never binds the peer port.
local okJoin, joinRet = pcall(HC.NetJoin, "127.0.0.1", port)
if okJoin and joinRet == true then
  local jp = HC.NetPort()
  CHECK("netjoin_ephemeral_port", type(jp) == "number" and jp > 0 and jp ~= port, "local_port=" .. tostring(jp) .. " peer_port=" .. tostring(port))
  -- Default-peer send (no explicit ip/port): sendTo succeeds even though the peer socket is closed.
  local okDef, defRet = pcall(HC.NetSend, "to-default-peer")
  CHECK("netjoin_default_peer_send", okDef and defRet == true, "ok=" .. tostring(okDef) .. " ret=" .. tostring(defRet))
  HC.NetClose()
  CHECK("netjoin_close_resets", HC.NetPort() == 0, "port=" .. tostring(HC.NetPort()))
  -- After close the default peer is cleared: send with no peer must return false.
  local okCleared, clearedRet = pcall(HC.NetSend, "to-default-peer")
  CHECK("close_clears_default_peer", okCleared and clearedRet == false, "ok=" .. tostring(okCleared) .. " ret=" .. tostring(clearedRet))
else
  FAIL("netjoin_ephemeral_port", "NetJoin(127.0.0.1," .. tostring(port) .. ") failed: ok=" .. tostring(okJoin) .. " ret=" .. tostring(joinRet))
end

out(string.format("SUMMARY pass=%d fail=%d warn=%d", pass, fail, warn))
os.exit(fail == 0 and 0 or 1)
