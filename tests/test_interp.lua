-- tests/test_interp.lua - pure interpolation function tests.
-- Contract: docs/PROTOCOL.md §8.3 / §9.5 - Net.interpolate(a, b, alpha) and
-- Net.shortestAngle(a, b) are pure functions (no Net instance needed).
-- Missing exports -> explicit SKIP INTERP-000 (never a fake PASS).

local H = dofile("tests/harness.lua")
H.installModRequire()
package.path = H.scriptsDir() .. "/?.lua;" .. package.path

local Net, netErr = H.loadModule("Net.lua")
if type(Net) ~= "table" or type(Net.interpolate) ~= "function" or type(Net.shortestAngle) ~= "function" then
  H.skip("INTERP-000", "Net.interpolate / Net.shortestAngle not exported yet (Net.lua: " .. tostring(netErr or "loaded but missing functions") ..
    "); see docs/PROTOCOL.md §8.3; fallback manual check MANUAL-03")
  H.finish()
end

local function near(a, b, eps) return type(a) == "number" and type(b) == "number" and math.abs(a - b) <= (eps or 1e-6) end
local interp, shortest = Net.interpolate, Net.shortestAngle

local a = { playerId = 2, x = 0, y = 10, facing = 0, hp = 100, maxHp = 100, animState = 1, room = "R1", alive = true, inRun = true }
local b = { playerId = 2, x = 100, y = 20, facing = 1, hp = 50, maxHp = 80, animState = 2, room = "R1", alive = false, inRun = false }

local r0 = interp(a, b, 0)
H.check("INTERP-001-alpha0-position", near(r0.x, 0) and near(r0.y, 10) and near(r0.facing, 0), H.repr(r0))
H.check("INTERP-004-non-position-from-b", r0.hp == 50 and r0.maxHp == 80 and r0.animState == 2 and r0.room == "R1"
  and r0.alive == false and r0.inRun == false, H.repr(r0))

local r1 = interp(a, b, 1)
H.check("INTERP-002-alpha1", near(r1.x, 100) and near(r1.y, 20) and near(r1.facing, 1) and r1.hp == 50, H.repr(r1))

local rm = interp(a, b, 0.5)
H.check("INTERP-003-midpoint", near(rm.x, 50) and near(rm.y, 15) and near(rm.facing, 0.5) and rm.hp == 50, H.repr(rm))

-- rooms differ -> snap straight to b (no crossing rooms)
local other = { playerId = 2, x = 999, y = 999, facing = 2, hp = 10, maxHp = 100, animState = 1, room = "R2", alive = true, inRun = true }
local rr = interp(a, other, 0.5)
H.check("INTERP-005-room-change-snaps-to-b", near(rr.x, 999) and near(rr.y, 999) and rr.room == "R2", H.repr(rr))

-- teleport distance > 600 -> b
local far = { playerId = 2, x = 700, y = 0, facing = 0, hp = 100, maxHp = 100, animState = 1, room = "R1", alive = true, inRun = true }
H.check("INTERP-006-teleport-snaps-to-b", near(interp(a, far, 0.5).x, 700), H.repr(interp(a, far, 0.5)))

-- nil side handling
local rn = interp(nil, b, 0.5)
local ra = interp(a, nil, 0.5)
H.check("INTERP-007-nil-sides-copy", near(rn.x, 100) and near(ra.x, 0), "nil,b=" .. tostring(rn and rn.x) .. " a,nil=" .. tostring(ra and ra.x))

-- facing shortest-angle wrap: a.facing=3, b.facing=-3 -> delta ~ +0.283185 (not -6)
local wrap = { playerId = 2, x = 0, y = 0, facing = -3, hp = 100, maxHp = 100, animState = 1, room = "R1", alive = true, inRun = true }
local aa = { playerId = 2, x = 0, y = 0, facing = 3, hp = 100, maxHp = 100, animState = 1, room = "R1", alive = true, inRun = true }
local delta = shortest(3, -3)
local mid = interp(aa, wrap, 0.5)
H.check("INTERP-008-shortest-angle-wrap", near(delta, (2 * math.pi - 6), 1e-6) and near(mid.facing, 3 + delta * 0.5, 1e-6),
  "delta=" .. tostring(delta) .. " facing=" .. tostring(mid.facing))
H.check("INTERP-009-shortest-angle-basic", near(shortest(0, math.pi / 2), math.pi / 2) and near(shortest(0, 0), 0)
  and near(shortest(0, 2 * math.pi - 0.1), -0.1), "s=" .. tostring(shortest(0, 2 * math.pi - 0.1)))

-- pure: inputs are not mutated and output is a fresh table
local okPure = near(a.x, 0) and near(b.x, 100) and rm ~= a and rm ~= b
H.check("INTERP-010-pure-no-mutate", okPure, "a.x=" .. tostring(a.x) .. " b.x=" .. tostring(b.x))
H.finish()
