-- tests/pick_port.lua - probe a free UDP port in 27900..27919 using HC.NetHost.
for p = 27900, 27919 do
  local ok, r = pcall(HC.NetHost, p)
  if ok and r then
    local bound = HC.NetPort()
    HC.NetClose()
    print(bound and bound > 0 and bound or p)
    os.exit(0)
  end
end
print("")
