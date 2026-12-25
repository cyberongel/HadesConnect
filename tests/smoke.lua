-- smoke test: native HC bindings are reachable from Lua
assert(HC, "global HC table missing")
assert(type(HC.NetHost) == "function")
assert(type(HC.NetPoll) == "function")
print("HC.Version=" .. tostring(HC.Version()))
print("time=" .. tostring(HC.NetTime()))
print("port(closed)=" .. tostring(HC.NetPort()))
local ok = HC.NetHost(0)
print("NetHost(0)=" .. tostring(ok) .. " port=" .. tostring(HC.NetPort()))
local ips = HC.NetIPs()
print("ips=" .. #ips .. " first=" .. tostring(ips[1]))
HC.Log("smoke ok")
-- self send/recv loopback
local port = HC.NetPort()
assert(HC.NetSend("hello-hades", "127.0.0.1", port), "send failed")
local got = nil
for i = 1, 50 do
  local packets = HC.NetPoll()
  if packets then got = packets[1]; break end
end
assert(got and got.data == "hello-hades" and got.ip == "127.0.0.1" and got.port == port, "loopback recv mismatch")
print("loopback ok: " .. got.data .. " from " .. got.ip .. ":" .. tostring(got.port))
HC.NetClose()
print("smoke ok")
