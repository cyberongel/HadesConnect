-- tests/test_protocol.lua - unit tests for mod/HadesConnect/scripts/Protocol.lua.
-- Contract: docs/PROTOCOL.md §4 (24-byte LE header, max 1200 B), §5 (packet
-- types 1..9 and bodies), §9.4 (Protocol exports), §11 C03-C07.
-- All failures are returned as (nil, errCode); nothing here should raise.

local H = dofile("tests/harness.lua")
H.installModRequire()
package.path = H.scriptsDir() .. "/?.lua;" .. package.path

local P, loadErr = H.loadModule("Protocol.lua")
if not P then
  H.skip("PROTO-000", "mod/HadesConnect/scripts/Protocol.lua not loadable: " .. tostring(loadErr))
  H.finish()
end

-- ---- tiny little-endian packers for hand-built packets ---------------------
local function u16(n) return string.char(n % 256, math.floor(n / 256) % 256) end
local function u32(n)
  n = math.floor(n)
  return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end
local function header(magic, ver, typ, flags, rsv, session, seq, ack, ackBits, bodyLen, body)
  return magic .. string.char(ver, typ, flags, rsv) .. u32(session) .. u32(seq) .. u32(ack) .. u32(ackBits) .. u16(bodyLen) .. (body or "")
end

local function g(pkt, k)
  if type(pkt) ~= "table" then return nil end
  if type(pkt.body) == "table" and pkt.body[k] ~= nil then return pkt.body[k] end
  return pkt[k]
end
local function near(a, b, eps) return type(a) == "number" and type(b) == "number" and math.abs(a - b) <= (eps or 1e-4) end
local function decode(s)
  local ok, a, b = pcall(P.decode, s)
  if not ok then return nil, "RAISED:" .. tostring(a), true end
  return a, b, false
end

-- PROTO-001: exports + constants (PROTOCOL.md §9.4)
local constantsOk = P.MAGIC == "HC" and P.PROTO_VERSION == 1 and P.HEADER_BYTES == 24 and P.MAX_PACKET_BYTES == 1200
  and P.MAX_BODY_BYTES == 1076 and P.MAX_STATE_ROOM == 24 and P.MAX_EVENT_CHUNK == 1024 and P.MAX_FRAGMENTS == 16
  and P.FLAG_ACK_REQ == 1
H.check("PROTO-001a-constants", constantsOk,
  "MAGIC=" .. tostring(P.MAGIC) .. " ver=" .. tostring(P.PROTO_VERSION) .. " HB=" .. tostring(P.HEADER_BYTES) ..
  " MAX=" .. tostring(P.MAX_PACKET_BYTES) .. " BODY=" .. tostring(P.MAX_BODY_BYTES) .. " ROOM=" .. tostring(P.MAX_STATE_ROOM) ..
  " CHUNK=" .. tostring(P.MAX_EVENT_CHUNK) .. " FRAG=" .. tostring(P.MAX_FRAGMENTS) .. " FLAG=" .. tostring(P.FLAG_ACK_REQ))
local typesOk = type(P.T) == "table" and P.T.HELLO == 1 and P.T.WELCOME == 2 and P.T.JOIN_REJECT == 3 and P.T.PING == 4
  and P.T.PONG == 5 and P.T.STATE == 6 and P.T.EVENT == 7 and P.T.EVENT_ACK == 8 and P.T.BYE == 9
local namesOk = type(P.TYPE_NAME) == "table" and P.TYPE_NAME[1] == "HELLO" and P.TYPE_NAME[3] == "JOIN_REJECT"
  and P.TYPE_NAME[7] == "EVENT" and P.TYPE_NAME[8] == "EVENT_ACK" and P.TYPE_NAME[9] == "BYE"
H.check("PROTO-001b-types-and-names", typesOk and namesOk,
  "T.EVENT=" .. tostring(P.T and P.T.EVENT) .. " TYPE_NAME[7]=" .. tostring(P.TYPE_NAME and P.TYPE_NAME[7]))
local fnsOk = type(P.encode) == "function" and type(P.decode) == "function" and type(P.decodePacket) == "function"
  and type(P.decodeHeader) == "function" and type(P.encodeFragments) == "function" and type(P.newAssembler) == "function"
  and (P.decode == P.decodePacket or type(P.decode) == "function")
H.check("PROTO-001c-functions", fnsOk, "encode=" .. type(P.encode) .. " decodeHeader=" .. type(P.decodeHeader))

-- PROTO-002: header gold sample + LE byte order (C03): u32(0x01020304) == "\4\3\2\1"
local gold = header("HC", 1, 8, 0, 0, 0x01020304, 0, 5, 1, 0)
H.check("PROTO-002a-le-u32", u32(0x01020304) == "\4\3\2\1" and #gold == 24, "u32=" .. string.format("%q", u32(0x01020304)))
local hd, herr = P.decodeHeader(gold)
local hdOk = type(hd) == "table" and hd.type == 8 and (hd.session == 0x01020304) and hd.ack == 5 and hd.ackBits == 1
  and hd.flags == 0 and #gold == 24
H.check("PROTO-002b-decodeHeader-gold", hdOk, H.repr(hd) .. " err=" .. tostring(herr))
local gpack, gerr = decode(gold)
H.check("PROTO-002c-decodePacket-gold", type(gpack) == "table" and gpack.type == 8 and gpack.name == "EVENT_ACK"
  and gpack.session == 0x01020304 and gpack.ack == 5 and gpack.ackBits == 1 and gpack.size == 24,
  H.repr(gpack) .. " err=" .. tostring(gerr))

-- PROTO-003: HELLO roundtrip, both encode(msg) and encode(type, fields)
local helloBody = { proto = 1, name = "夜鹭", clientId = "0123456789abcdef", nonce = 424242, prevPlayerId = 0, modVersion = "beta1.0" }
local hwire, herr2 = (function()
  local ok, s, e = pcall(P.encode, { type = P.T.HELLO, session = 0, seq = 0, body = helloBody })
  if not ok then return nil, s end
  return s, e
end)()
local hpkt = hwire and decode(hwire)
local helloOk = type(hwire) == "string" and #hwire <= 1200 and type(hpkt) == "table" and hpkt.type == 1 and hpkt.name == "HELLO"
  and hpkt.session == 0 and H.deepeq(hpkt.body, helloBody)
H.check("PROTO-003a-hello-msg-roundtrip", helloOk, tostring(herr2) .. " pkt=" .. H.repr(hpkt))
local hwire2, herr3 = (function()
  local ok, s, e = pcall(P.encode, "HELLO", { session = 0, seq = 0, body = helloBody })
  if (not ok or not s) then
    ok, s, e = pcall(P.encode, P.T.HELLO, { session = 0, seq = 0, body = helloBody })
  end
  if not ok then return nil, s end
  return s, e
end)()
local hpkt2 = hwire2 and decode(hwire2)
H.check("PROTO-003b-encode-type-fields", type(hpkt2) == "table" and hpkt2.name == "HELLO" and H.deepeq(hpkt2.body, helloBody),
  tostring(herr3) .. " pkt=" .. H.repr(hpkt2))

-- PROTO-004: WELCOME JSON body
local welcomeBody = {
  session = 0x11223344, nonce = 424242, playerId = 2, hostPlayerId = 1, hostName = "夜鹭",
  roster = { { playerId = 1, name = "夜鹭" }, { playerId = 2, name = "guest" } },
  hostConfig = { maxPlayers = 4 }, rejoin = false,
}
local ww, we = P.encode({ type = P.T.WELCOME, session = 0x11223344, seq = 0, body = welcomeBody })
local wp = type(ww) == "string" and decode(ww)
H.check("PROTO-004-welcome-roundtrip", type(wp) == "table" and wp.name == "WELCOME" and wp.session == 0x11223344
  and H.deepeq(wp.body, welcomeBody), tostring(we) .. " pkt=" .. H.repr(wp))

-- PROTO-005: JOIN_REJECT JSON body
local rejBody = { code = "VERSION_MISMATCH", reason = "Different mod protocol version", nonce = 77 }
local jw, je = P.encode({ type = P.T.JOIN_REJECT, session = 0, seq = 0, body = rejBody })
local jp = type(jw) == "string" and decode(jw)
H.check("PROTO-005-join-reject-roundtrip", type(jp) == "table" and jp.name == "JOIN_REJECT" and H.deepeq(jp.body, rejBody),
  tostring(je) .. " pkt=" .. H.repr(jp))

-- PROTO-006: PING / PONG binary 8-byte bodies
local pw, pe = P.encode({ type = P.T.PING, session = 1, seq = 5, t0 = 123.5, t1 = 0 })
local pp = type(pw) == "string" and decode(pw)
H.check("PROTO-006a-ping-binary8", type(pw) == "string" and #pw == 32 and pp and pp.name == "PING" and pp.size == 32
  and near(g(pp, "t0"), 123.5, 1e-4) and near(g(pp, "t1"), 0, 1e-4), "len=" .. tostring(pw and #pw) .. " pkt=" .. H.repr(pp) .. " err=" .. tostring(pe))
local pow, poe = P.encode({ type = "PONG", session = 1, seq = 5, t0 = 123.5, t1 = 456.25 })
local pop = type(pow) == "string" and decode(pow)
H.check("PROTO-006b-pong-binary8", type(pow) == "string" and #pow == 32 and pop and pop.name == "PONG" and pop.size == 32
  and near(g(pop, "t0"), 123.5, 1e-4) and near(g(pop, "t1"), 456.25, 1e-4), "pkt=" .. H.repr(pop) .. " err=" .. tostring(poe))
local pwb, pwe = P.encode({ type = P.T.PING, session = 1, seq = 6, body = { t0 = 1.5, t1 = 2.5 } })
local ppb = type(pwb) == "string" and decode(pwb)
H.check("PROTO-006c-ping-body-style", type(ppb) == "table" and ppb.name == "PING" and ppb.size == 32 and near(g(ppb, "t0"), 1.5) and near(g(ppb, "t1"), 2.5),
  tostring(pwe) .. " pkt=" .. H.repr(ppb))

-- PROTO-007: STATE fixed 28 + roomLen body (<= 76 bytes total)
local stateSnap = { playerId = 2, flags = 1, alive = true, inRun = true, animState = 1, room = "A_Combat12",
  x = 100.5, y = -200.25, facing = 1.5, hp = 75, maxHp = 100, t = 123456 }
local sw, se = P.encode({ type = P.T.STATE, session = 3, seq = 9, body = stateSnap })
local sp = type(sw) == "string" and decode(sw)
local stateOk = type(sp) == "table" and sp.name == "STATE" and #sw <= 76 and sp.size == #sw
  and g(sp, "room") == "A_Combat12" and g(sp, "playerId") == 2 and g(sp, "hp") == 75 and g(sp, "maxHp") == 100
  and g(sp, "alive") == true and g(sp, "inRun") == true and g(sp, "animState") == 1 and g(sp, "t") == 123456
  and near(g(sp, "x"), 100.5, 1e-4) and near(g(sp, "y"), -200.25, 1e-4) and near(g(sp, "facing"), 1.5, 1e-4)
H.check("PROTO-007a-state-roundtrip", stateOk, "len=" .. tostring(sw and #sw) .. " snap=" .. H.repr(sp and sp.body))
local sw2, se2 = P.encode({ type = P.T.STATE, session = 3, seq = 10, playerId = 2, flags = 1, alive = false, inRun = false,
  animState = 0, room = "R", x = 0.1, y = 0.2, facing = -3.0, hp = 100, maxHp = 100, t = 1 })
local sp2 = type(sw2) == "string" and decode(sw2)
H.check("PROTO-007b-state-top-level-fields", type(sp2) == "table" and g(sp2, "room") == "R" and near(g(sp2, "x"), 0.1, 1e-5)
  and g(sp2, "alive") == false and #sw2 <= 76, tostring(se2) .. " snap=" .. H.repr(sp2 and sp2.body))

-- PROTO-008: EVENT single packet, flags default FLAG_ACK_REQ=1
local evBody = { id = 42, k = "damage", src = 1, cid = 0, d = { amount = 7, text = "夜鹭" } }
local ew, ee = P.encode({ type = P.T.EVENT, session = 7, seq = 3, body = evBody })
local ep = type(ew) == "string" and decode(ew)
H.check("PROTO-008a-event-default-flags", type(ep) == "table" and ep.name == "EVENT" and ep.type == 7 and ep.flags == 1
  and ep.session == 7 and ep.seq == 3 and H.deepeq(ep.body, evBody), "err=" .. tostring(ee) .. " pkt=" .. H.repr(ep))
local ewf, eef = P.encode({ type = P.T.EVENT, session = 7, seq = 4, flags = 1, body = evBody })
local epf, eerr = decode(ewf)
local ep2, eerr2 = decode(ewf or "")
H.check("PROTO-008b-decode-alias", type(ewf) == "string" and epf and ep2 and epf.name == "EVENT", tostring(eef) .. "/" .. tostring(eerr) .. "/" .. tostring(eerr2))

-- PROTO-009: fragmentation (2500 B payload -> <= 1200 B packets) + reassembly
local bigText = string.rep("A", 2500)
local bigEvBody = { id = 7, k = "chat", src = 1, cid = 0, d = { text = bigText } }
local fok, frags, ferr = pcall(P.encodeFragments, { type = P.T.EVENT, session = 7, seq = 10, flags = 1, body = bigEvBody })
if not fok then H.fail("PROTO-009a-fragmentation", "encodeFragments raised: " .. tostring(frags)) else
  local fragOk = type(frags) == "table" and #frags >= 3 and #frags <= P.MAX_FRAGMENTS
  local allShort = true
  for i = 1, #frags do if type(frags[i]) ~= "string" or #frags[i] > 1200 then allShort = false end end
  H.check("PROTO-009a-fragmentation", fragOk and allShort, "type=" .. type(frags) .. " n=" .. tostring(type(frags) == "table" and #frags or nil) .. " err=" .. tostring(ferr))

  local decoded, fid, seqOk, idxOk, totalOk = {}, nil, true, true, true
  for i = 1, #frags do
    local p, e = decode(frags[i])
    decoded[i] = p
    if type(p) ~= "table" or p.name ~= "EVENT_FRAG" then
      idxOk = false
    else
      local fidv = p.body and p.body.fragId
      local idxv = p.body and p.body.idx
      if fid == nil then fid = fidv end
      if fidv ~= fid then fid = fid end
      if idxv ~= i - 1 then idxOk = false end
      if p.body.total ~= #frags then totalOk = false end
      if i > 1 and p.seq ~= (decoded[1] and decoded[1].seq or p.seq) + i - 1 then seqOk = false end
    end
  end
  local fragSameId = fid ~= nil
  for i = 1, #frags do
    local p = decoded[i]
    if type(p) ~= "table" or not p.body or p.body.fragId ~= fid then fragSameId = false end
  end
  H.check("PROTO-009b-fragment-packets", fragOk and idxOk and totalOk and seqOk and fragSameId,
    "idxOk=" .. tostring(idxOk) .. " totalOk=" .. tostring(totalOk) .. " seqOk=" .. tostring(seqOk) .. " sameId=" .. tostring(fragSameId) ..
    " first=" .. H.repr(decoded[1] and decoded[1].body))

  if fragOk and idxOk then
    local asmOk, asm = pcall(P.newAssembler)
    if not asmOk or type(asm) ~= "table" or type(asm.feed) ~= "function" then
      H.fail("PROTO-009c-reassembly", "newAssembler failed: " .. tostring(asm))
    else
      local final, fireErr, midNil, raiseErr
      local okA, aerr = pcall(function()
        for i = 1, #frags do
          local feedOk, res, fe = pcall(asm.feed, asm, decoded[i])
          if not feedOk then raiseErr = tostring(res); break end
          if i < #frags then
            if res ~= nil then midNil = "early at " .. i .. ": " .. H.repr(res) end
          else
            final, fireErr = res, fe
          end
        end
      end)
      if not okA then raiseErr = tostring(aerr) end
      local finalOk = type(final) == "table" and final.name == "EVENT" and final.body and final.body.id == 7
        and type(final.body.d) == "table" and final.body.d.text == bigText
      H.check("PROTO-009c-reassembly", finalOk and midNil == nil,
        "final=" .. tostring(final and final.name) .. " id=" .. tostring(final and final.body and final.body.id) ..
        " textLen=" .. tostring(final and final.body and final.body.d and #tostring(final.body.d.text)) ..
        " mid=" .. tostring(midNil) .. " raise=" .. tostring(raiseErr) .. " err=" .. tostring(fireErr))
    end
  else
    H.fail("PROTO-009c-reassembly", "fragment packets invalid")
  end

  -- Oversized event must be rejected, not silently truncated.
  local huge = { id = 8, k = "huge", src = 1, cid = 0, d = { text = string.rep("B", 40000) } }
  local okH, hres, herrs = pcall(P.encodeFragments, { type = P.T.EVENT, session = 7, seq = 50, body = huge })
  local okH2, hres2, herrs2 = pcall(P.encode, { type = P.T.EVENT, session = 7, seq = 51, body = huge })
  local hugeRejected = (not okH or hres == nil) and (not okH2 or hres2 == nil)
  H.check("PROTO-009d-oversized-rejected", hugeRejected,
    "frags=" .. tostring(okH and type(hres)) .. "/" .. tostring(herrs) .. " single=" .. tostring(okH2 and type(hres2)) .. "/" .. tostring(herrs2))
end

-- PROTO-010: BYE + EVENT_ACK bodies
local bw, be = P.encode({ type = P.T.BYE, session = 4, seq = 0, body = { reason = "leaving" } })
local bp = type(bw) == "string" and decode(bw)
H.check("PROTO-010a-bye", type(bp) == "table" and bp.name == "BYE" and bp.body and bp.body.reason == "leaving", tostring(be) .. " " .. H.repr(bp))
local aw, ae = P.encode({ type = P.T.EVENT_ACK, session = 4, seq = 0, ack = 12, ackBits = 3, flags = 0 })
local ap = type(aw) == "string" and decode(aw)
H.check("PROTO-010b-event-ack-empty-body", type(ap) == "table" and ap.name == "EVENT_ACK" and ap.ack == 12 and ap.ackBits == 3
  and ap.size == 24, tostring(ae) .. " " .. H.repr(ap))

-- PROTO-011: malformed packets rejected with the documented error codes (§4.2)
local badCases = {
  { "empty", "", "SHORT" },
  { "short23", string.rep("X", 23), "SHORT" },
  { "toolarge1201", string.rep("H", 1201), "TOO_LARGE" },
  { "bad_magic", header("HD", 1, 8, 0, 0, 0, 0, 0, 0, 0), "BAD_MAGIC" },
  { "bad_version", header("HC", 2, 8, 0, 0, 0, 0, 0, 0, 0), "BAD_VERSION" },
  { "bad_type0", header("HC", 1, 0, 0, 0, 0, 0, 0, 0, 0), "BAD_TYPE" },
  { "bad_type10", header("HC", 1, 10, 0, 0, 0, 0, 0, 0, 0), "BAD_TYPE" },
  { "bad_flags", header("HC", 1, 8, 0x02, 0, 0, 0, 0, 0, 0), "BAD_FLAGS" },
  { "bad_flags_hi", header("HC", 1, 8, 0x80, 0, 0, 0, 0, 0, 0), "BAD_FLAGS" },
  { "bad_reserved", header("HC", 1, 8, 0, 1, 0, 0, 0, 0, 0), "BAD_RESERVED" },
  { "bad_len_short", header("HC", 1, 8, 0, 0, 0, 0, 0, 0, 5) .. "abc", "BAD_LEN" },
  { "bad_len_extra", header("HC", 1, 8, 0, 0, 0, 0, 0, 0, 0) .. "x", "BAD_LEN" },
  { "bad_len_overmax", header("HC", 1, 8, 0, 0, 0, 0, 0, 0, 1077) .. string.rep(" ", 1077), "BAD_LEN" },
  { "bad_body_hello", header("HC", 1, 1, 0, 0, 0, 0, 0, 0, 4) .. "{bad", "BAD_BODY" },
  { "bad_body_state", header("HC", 1, 6, 0, 0, 0, 0, 0, 0, 3) .. "abc", "BAD_BODY" },
  { "bad_body_ping", header("HC", 1, 4, 0, 0, 0, 0, 0, 0, 4) .. "abcd", "BAD_BODY" },
}
local badFails = {}
for _, c in ipairs(badCases) do
  local v, e, raised = decode(c[2])
  if raised or v ~= nil or e ~= c[3] then
    badFails[#badFails + 1] = c[1] .. " expected=" .. c[3] .. " got=" .. tostring(v) .. "/" .. tostring(e) .. (raised and " RAISED" or "")
  end
end
H.check("PROTO-011a-malformed-codes", #badFails == 0, #badFails == 0 and ("n=" .. #badCases) or table.concat(badFails, "; "))

-- non-table bodies for JSON packet types must be rejected (any errCode string)
local nt, nte, ntraised = decode(header("HC", 1, 3, 0, 0, 0, 0, 0, 0, 5) .. "[1,2]")
local nt2, nte2, ntraised2 = decode(header("HC", 1, 1, 0, 0, 0, 0, 0, 0, 3) .. "[1]")
H.check("PROTO-011b-non-table-body-rejected", not ntraised and not ntraised2 and nt == nil and nt2 == nil
  and type(nte) == "string" and type(nte2) == "string" and #nte > 0 and #nte2 > 0,
  "got=" .. tostring(nt) .. "/" .. tostring(nte) .. " " .. tostring(nt2) .. "/" .. tostring(nte2))

-- non-string inputs must not raise
local okNil = pcall(P.decode, nil)
local okNum = pcall(P.decode, 123)
local okTbl = pcall(P.decode, {})
H.check("PROTO-011c-bad-input-types-safe", okNil and okNum and okTbl, "nil=" .. tostring(okNil) .. " num=" .. tostring(okNum) .. " tbl=" .. tostring(okTbl))

local badEnc = {}
local encInputs = {
  { "nil", function() return P.encode(nil) end },
  { "number", function() return P.encode(42) end },
  { "type99", function() return P.encode({ type = 99 }) end },
  { "unknown_name", function() return P.encode("NOPE", {}) end },
}
for _, c in ipairs(encInputs) do
  local ok, v, e = pcall(c[2])
  if not ok or v ~= nil or type(e) ~= "string" then badEnc[#badEnc + 1] = c[1] .. "->" .. tostring(ok and v) .. "/" .. tostring(e) end
end
H.check("PROTO-011d-bad-encode-inputs", #badEnc == 0, #badEnc == 0 and "ok" or table.concat(badEnc, "; "))

-- PROTO-012: deterministic fuzz + truncation + bit flips never raise
local seed = 2463534242
local function rnd(n) seed = (seed * 1103515245 + 12345) % 2147483648; return seed % n end
local fuzzRaised, fuzzAccepted, fuzzDecoded = 0, 0, 0
for i = 1, 200 do
  local len = rnd(140)
  local bytes = {}
  for j = 1, len do bytes[j] = string.char(rnd(256)) end
  local s = table.concat(bytes)
  if i % 3 == 0 then s = "HC" .. s end
  local ok, v, e = pcall(P.decode, s)
  if not ok then fuzzRaised = fuzzRaised + 1
  elseif v ~= nil then
    fuzzAccepted = fuzzAccepted + 1
    if type(v) ~= "table" or type(v.type) ~= "number" or v.type < 1 or v.type > 9 then fuzzDecoded = fuzzDecoded + 1 end
  end
end
H.check("PROTO-012a-fuzz-200-safe", fuzzRaised == 0 and fuzzDecoded == 0,
  "raised=" .. fuzzRaised .. " accepted=" .. fuzzAccepted .. " malformed_accepts=" .. fuzzDecoded)

local truncOk, truncBad = true, nil
local wires = { hwire, sw, aw,
  P.encode({ type = P.T.EVENT, session = 7, seq = 3, body = { id = 1, k = "k", src = 1, cid = 0, d = { a = 1 } } }) }
for wi, wire in ipairs(wires) do
  if type(wire) == "string" then
    for cut = 0, #wire - 1 do
      local ok, v, e = pcall(P.decode, wire:sub(1, cut))
      if not ok or v ~= nil then
        truncOk = false; truncBad = "wire" .. wi .. " cut=" .. cut .. " -> " .. tostring(v) .. (ok and "" or (" RAISED:" .. tostring(v)))
        break
      end
    end
  end
end
H.check("PROTO-012b-truncations-rejected", truncOk, tostring(truncBad))

local flipOk, flipBad = true, nil
for wi, wire in ipairs({ hwire, sw }) do
  if type(wire) == "string" and #wire > 0 then
    for pos = 1, math.min(#wire, 40) do
      for _, x in ipairs({ 0x00, 0xFF, 0x55 }) do
        local b = wire:byte(pos)
        local mutated = wire:sub(1, pos - 1) .. string.char(x) .. wire:sub(pos + 1)
        local ok, v, e = pcall(P.decode, mutated)
        if not ok then flipOk = false; flipBad = "wire" .. wi .. " pos=" .. pos .. " byte=" .. tostring(x) .. " RAISED:" .. tostring(v) end
      end
    end
  end
end
H.check("PROTO-012c-bitflip-no-raise", flipOk, tostring(flipBad))

H.finish()
