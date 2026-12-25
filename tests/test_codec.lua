-- tests/test_codec.lua - unit tests for mod/HadesConnect/scripts/Codec.lua.
-- Contract: docs/PROTOCOL.md §3 / §9.3.
--   { null=<sentinel>, MAX_DEPTH=8, encode(v)->string|nil,errCode, decode(s)->value|nil,errCode }
--   errors are returned (nil, code string) and never raised.

local H = dofile("tests/harness.lua")
local Codec, loadErr = H.loadModule("Codec.lua")
if not Codec then
  H.skip("CODEC-000", "mod/HadesConnect/scripts/Codec.lua not loadable: " .. tostring(loadErr))
  H.finish()
end

local function enc(v)
  local ok, a, b = pcall(Codec.encode, v)
  if not ok then return nil, "RAISED:" .. tostring(a), true end
  return a, b, false
end
local function dec(s)
  local ok, a, b = pcall(Codec.decode, s)
  if not ok then return nil, "RAISED:" .. tostring(a), true end
  return a, b, false
end
local function roundtrip(v)
  local s, e1 = enc(v)
  if not s then return nil, "encode:" .. tostring(e1) end
  local out, e2 = dec(s)
  if out == nil and e2 ~= nil then return nil, "decode:" .. tostring(e2) .. " wire=" .. tostring(s):sub(1, 80) end
  return out
end

-- CODEC-001: surface + null sentinel
H.check("CODEC-001a-exports", type(Codec.encode) == "function" and type(Codec.decode) == "function" and Codec.null ~= nil,
  "encode=" .. type(Codec.encode) .. " decode=" .. type(Codec.decode) .. " null=" .. type(Codec.null))
H.check("CODEC-001b-max-depth", Codec.MAX_DEPTH == 8, "MAX_DEPTH=" .. tostring(Codec.MAX_DEPTH))
local en, ee = enc(Codec.null)
local dn, de = dec("null")
H.check("CODEC-001c-null", en == "null" and dn == Codec.null and de == nil, "encode=" .. tostring(en) .. " decode_is_null=" .. tostring(dn == Codec.null))
local n1 = roundtrip({ a = Codec.null, b = 1 })
H.check("CODEC-001d-nested-null", type(n1) == "table" and n1.a == Codec.null and n1.b == 1, H.repr(n1))
local sNullArray, eNA = enc({ 1, Codec.null, 3 })
H.check("CODEC-001e-array-null", sNullArray == "[1,null,3]", tostring(sNullArray) .. " err=" .. tostring(eNA))

-- CODEC-002: strings / escaping
H.check("CODEC-002a-quote-backslash", enc('a"b\\c') == '"a\\"b\\\\c"' and dec('"a\\"b\\\\c"') == 'a"b\\c',
  "enc=" .. tostring(enc('a"b\\c')))
H.check("CODEC-002b-unicode-passthrough", enc("夜鹭") == '"夜鹭"' and dec('"夜鹭"') == "夜鹭" and enc("🦉") == '"🦉"', "enc=" .. tostring(enc("夜鹭")))
H.check("CODEC-002c-unicode-escapes", dec('"\\u591c\\u9e6d"') == "夜鹭" and dec('"\\ud83e\\udd89"') == "🦉",
  "bmp=" .. tostring(dec('"\\u591c\\u9e6d"')) .. " pair=" .. tostring(dec('"\\ud83e\\udd89"')))
H.check("CODEC-002d-short-escapes", dec('"\\b\\f\\n\\r\\t\\/\\""') == "\b\f\n\r\t/\"" , H.repr(dec('"\\b\\f\\n\\r\\t\\/\\""')))
local ctrl = dec('"\\u0001\\u001f"')
H.check("CODEC-002e-ctrl-escape-decode", ctrl == "\1\31", H.repr(ctrl))
local sCtrl, eCtrl = enc("\1\31\n\t")
H.check("CODEC-002f-ctrl-escape-encode", type(sCtrl) == "string" and sCtrl:find("\\u0001", 1, true) ~= nil and sCtrl:find("\n", 1, true) == nil
  and dec(sCtrl) == "\1\31\n\t", tostring(sCtrl))
local lone1, eL1 = dec('"\\ud800"')
local lone2, eL2 = dec('"\\udc00"')
local lone3, eL3 = dec('"\\ud800x"')
H.check("CODEC-002g-lone-surrogate-rejected", lone1 == nil and eL1 == "BAD_ESCAPE" and lone2 == nil and eL2 == "BAD_ESCAPE" and lone3 == nil,
  "codes=" .. tostring(eL1) .. "," .. tostring(eL2) .. "," .. tostring(eL3))
local rawNl, eNl = dec('"line1\nline2"')
local rawCtl, eCtl = dec("\"a\1b\"")
H.check("CODEC-002h-raw-control-rejected", rawNl == nil and eNl == "BAD_CTRL" and rawCtl == nil and eCtl == "BAD_CTRL",
  "codes=" .. tostring(eNl) .. "," .. tostring(eCtl))
local longStr = string.rep("a", 2048)
local longRt = roundtrip(longStr)
H.check("CODEC-002i-string-2048", longRt == longStr, "len=" .. tostring(type(longRt) == "string" and #longRt or longRt))

-- CODEC-004: numbers
H.check("CODEC-004-integers", enc(42) == "42" and enc(-7) == "-7" and enc(0) == "0" and enc(100.0) == "100"
  and dec("-42") == -42 and dec("0") == 0, "42=" .. tostring(enc(42)) .. " -7=" .. tostring(enc(-7)) .. " 100.0=" .. tostring(enc(100.0)))
H.check("CODEC-004-negzero", enc(-0.0) == "0", tostring(enc(-0.0)))
local maxInt = 9007199254740991 -- 2^53-1
local minInt = -9007199254740991
H.check("CODEC-004-int-2p53", roundtrip(maxInt) == maxInt and roundtrip(minInt) == minInt, "rt=" .. tostring(roundtrip(maxInt)))
H.check("CODEC-004-floats", enc(0.5) == "0.5" and dec("0.5") == 0.5 and dec("-0.5") == -0.5 and dec("1e3") == 1000
  and dec("1E-3") == 0.001, "0.5=" .. tostring(enc(0.5)) .. " 1e3=" .. tostring(dec("1e3")))
local third = roundtrip(1 / 3)
local bigf = roundtrip(1e300)
H.check("CODEC-004-float-precision", type(third) == "number" and math.abs(third - 1/3) <= 1e-13
  and type(bigf) == "number" and math.abs((bigf - 1e300) / 1e300) <= 1e-13, "third=" .. tostring(third) .. " big=" .. tostring(bigf))
local snan, enan = enc(0 / 0)
local sinf, einf = enc(math.huge)
local sninf, eninf = enc(-math.huge)
H.check("CODEC-004-nan-inf", snan == nil and enan == "NAN" and sinf == nil and einf == "NAN" and sninf == nil and eninf == "NAN",
  "codes=" .. tostring(enan) .. "," .. tostring(einf) .. "," .. tostring(eninf))

-- CODEC-005: bools
H.check("CODEC-005-bools", enc(true) == "true" and enc(false) == "false" and dec("true") == true and dec("false") == false, "ok")
local bf = roundtrip({ a = true, b = false })
H.check("CODEC-005-false-kept", type(bf) == "table" and bf.b == false and bf.a == true, H.repr(bf))

-- CODEC-006: arrays / objects
H.check("CODEC-006-array", enc({ 1, 2, 3 }) == "[1,2,3]", tostring(enc({ 1, 2, 3 })))
H.check("CODEC-006-string-array", enc({ "a", "b" }) == '["a","b"]', tostring(enc({ "a", "b" })))
H.check("CODEC-006-nested-arrays", enc({ { 1, 2 }, { 3 } }) == "[[1,2],[3]]", tostring(enc({ { 1, 2 }, { 3 } })))
H.check("CODEC-006-empty-table", enc({}) == "{}", tostring(enc({})))
local ea, eba = dec("[]")
local eo, ebo = dec("{}")
H.check("CODEC-006-decode-empty", type(ea) == "table" and next(ea) == nil and ebo == nil and type(eo) == "table" and next(eo) == nil,
  "arr_err=" .. tostring(eba) .. " obj_err=" .. tostring(ebo))
local oa = roundtrip({ list = { 1, 2, 3 }, tags = { "x", "y" } })
H.check("CODEC-006-object-of-arrays", type(oa) == "table" and H.deepeq(oa.list, { 1, 2, 3 }) and H.deepeq(oa.tags, { "x", "y" }), H.repr(oa))
local hole, ehole = enc({ [1] = "a", [3] = "c" })
local mixed, emixed = enc({ 1, 2, a = 3 })
H.check("CODEC-006-holes-mixed-rejected", hole == nil and ehole == "BAD_ARRAY" and mixed == nil and emixed == "BAD_ARRAY",
  "codes=" .. tostring(ehole) .. "," .. tostring(emixed))

-- CODEC-007: mixed roundtrip / idempotent
local mixedVal = { name = "夜鹭", alive = true, n = 12.5, items = { 1, "two", false, { deep = "ok" } }, nilField = Codec.null }
local once, eMix = enc(mixedVal)
local outMix = once and dec(once)
local twice = outMix and enc(outMix)
H.check("CODEC-007-mixed", type(once) == "string" and type(outMix) == "table" and outMix.name == "夜鹭"
  and outMix.items[4].deep == "ok" and outMix.nilField == Codec.null and once == twice,
  "err=" .. tostring(eMix) .. " wire=" .. tostring(once))
local weird, eWeird = enc({ ["a-b"] = 1 })
local toolong, eTooLong = enc({ [string.rep("k", 33)] = 1 })
H.check("CODEC-007-weird-keys-rejected", weird == nil and eWeird == "BAD_KEY" and toolong == nil and eTooLong == "BAD_KEY",
  "codes=" .. tostring(eWeird) .. "," .. tostring(eTooLong))

-- CODEC-008: sorted keys, no whitespace, whitespace tolerance
H.check("CODEC-008-sorted-keys", enc({ b = 1, a = 2 }) == '{"a":2,"b":1}', tostring(enc({ b = 1, a = 2 })))
H.check("CODEC-008-sorted-nested", enc({ z = { b = 1, a = 2 }, a = { 3, 1 } }) == '{"a":[3,1],"z":{"a":2,"b":1}}',
  tostring(enc({ z = { b = 1, a = 2 }, a = { 3, 1 } })))
local wsraw = enc({ a = 1, b = { 2, 3 } })
local wsstr = enc({ s = "x y" })
H.check("CODEC-008-no-whitespace", wsraw == '{"a":1,"b":[2,3]}' and wsstr == '{"s":"x y"}'
  and wsraw:find("[%s]") == nil, tostring(wsraw) .. " " .. tostring(wsstr))
local w = dec('  {"a": 1, "b":[2, 3]}  \r\n')
H.check("CODEC-008-decode-whitespace", type(w) == "table" and w.a == 1 and H.deepeq(w.b, { 2, 3 }), H.repr(w))

-- CODEC-009: malformed inputs must be rejected with nil,errCode (never throw)
local malformed = {
  "", "   ", "{", "[", "{\"a\":1", "[1,2", "\"abc", "tru", "fals", "nul", "undefined",
  "{a:1}", "{'a':1}", "{\"a\":1,}", "[1,]", "[,1]", "[1 2]", "{\"a\" 1}", "{\"a\":}", "{\"a\":1 \"b\":2}",
  "1 2", "true false", "[]]", "\"\\q\"", "\"\\u12\"", "\"\\uZZZZ\"", "\"\\x41\"",
  "01", "00", "1.", "+1", ".5", "-.5", "1e", "1e+", "NaN", "Infinity", "-Infinity", "0x10",
  string.rep("9", 33),
}
local accepted, details = {}, {}
for _, s in ipairs(malformed) do
  local v, e = dec(s)
  if v ~= nil then accepted[#accepted + 1] = s else details[#details + 1] = string.format("%q->%s", s:sub(1, 16), tostring(e)) end
end
H.check("CODEC-009-reject-malformed", #accepted == 0,
  #accepted == 0 and ("n=" .. #malformed .. " sample_codes=" .. table.concat(details, " ", 1, math.min(8, #details))) or ("accepted: " .. table.concat(accepted, " | ")))
local trail, eTrail = dec("{\"a\":1} x")
H.check("CODEC-009-trailing-rejected", trail == nil and eTrail == "TRAILING", tostring(eTrail))
local notstr, eNs = dec(123)
local nilin, eNi = dec(nil)
local hugein, eHi = dec(string.rep(" ", 16385))
H.check("CODEC-009-bad-input", notstr == nil and eNs == "BAD_INPUT" and nilin == nil and eNi == "BAD_INPUT" and hugein == nil and eHi == "BAD_INPUT",
  "codes=" .. tostring(eNs) .. "," .. tostring(eNi) .. "," .. tostring(eHi))

-- CODEC-010: depth limit (MAX_DEPTH=8)
local function nest(n, leaf) local t = leaf; for _ = 1, n do t = { t } end; return t end
local d8, e8 = enc(nest(8, 1))
local d8back = d8 and dec(d8)
H.check("CODEC-010-depth8-roundtrip", type(d8) == "string" and type(d8back) == "table" and d8back[1] ~= nil, tostring(e8))
local d9, e9 = enc(nest(9, 1))
H.check("CODEC-010-encode-depth9-rejected", d9 == nil and e9 == "TOO_DEEP", tostring(e9))
local open8 = string.rep("[", 8) .. "1" .. string.rep("]", 8)
local open9 = string.rep("[", 9) .. "1" .. string.rep("]", 9)
local ok8, e8d = dec(open8)
local ok9, e9d = dec(open9)
H.check("CODEC-010-decode-depth", type(ok8) == "table" and ok9 == nil and e9d == "TOO_DEEP", "d8err=" .. tostring(e8d) .. " d9err=" .. tostring(e9d))
local deep5000 = string.rep("[", 5000) .. "1" .. string.rep("]", 5000)
local dd, ed = dec(deep5000)
H.check("CODEC-010-depth5000-safe", dd == nil and (ed == "TOO_DEEP" or type(ed) == "string"), tostring(ed))
local cyc = {}; cyc.self = cyc
local cycOut, eCyc = enc(cyc)
H.check("CODEC-010-cycle-rejected", cycOut == nil and eCyc == "CYCLE", tostring(eCyc))
local fnOut, eFn = enc(function() end)
H.check("CODEC-010-bad-type-rejected", fnOut == nil and eFn == "BAD_TYPE", tostring(eFn))

-- CODEC-011: large containers within limits
local arr = {}
for i = 1, 400 do arr[i] = i end
local arrOut = roundtrip(arr)
H.check("CODEC-011-large-array", type(arrOut) == "table" and #arrOut == 400 and arrOut[400] == 400, "len=" .. tostring(type(arrOut) == "table" and #arrOut or arrOut))

-- CODEC-012: top-level scalars
local rtTrue = roundtrip(true)
local rtStr = roundtrip("hi")
H.check("CODEC-012-scalars", rtTrue == true and rtStr == "hi" and roundtrip(7) == 7, "true=" .. tostring(rtTrue) .. " str=" .. tostring(rtStr))

H.finish()
