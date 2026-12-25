-- tests/harness.lua - tiny test harness shared by the HadesConnect Lua tests.
-- Output contract (one line per event, ASCII, machine-readable):
--   PASS <id> [k=v ...]
--   FAIL <id> <reason>
--   SKIP <id> <reason>
--   WARN <id> <detail>
--   INFO <key>=<value>
--   SUMMARY pass=<n> fail=<n> skip=<n> warn=<n>
-- Exit code: 0 = no FAIL, 1 = at least one FAIL.

local H = {}
local counts = { pass = 0, fail = 0, skip = 0, warn = 0 }
H.counts = counts
local failed, skipped = {}, {}

local function out(line) io.write(line .. "\n"); io.flush() end

function H.pass(id, detail)
  counts.pass = counts.pass + 1
  out("PASS " .. id .. (detail and (" " .. tostring(detail)) or ""))
end

function H.fail(id, detail)
  counts.fail = counts.fail + 1
  failed[#failed + 1] = id
  out("FAIL " .. id .. " " .. tostring(detail or "condition false"):gsub("%s+", " "))
end

function H.check(id, cond, detail)
  if cond then H.pass(id, detail) else H.fail(id, detail or "condition false") end
  return not not cond
end

function H.skip(id, why)
  counts.skip = counts.skip + 1
  skipped[#skipped + 1] = id
  out("SKIP " .. id .. " " .. tostring(why or ""):gsub("%s+", " "))
end

function H.warn(id, detail)
  counts.warn = counts.warn + 1
  out("WARN " .. id .. " " .. tostring(detail or ""):gsub("%s+", " "))
end

function H.info(key, value) out("INFO " .. key .. "=" .. tostring(value)) end
function H.section(name) out("## " .. name) end

-- Deep structural equality for JSON-like values (tables compared by keys/values).
function H.deepeq(a, b, seen)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  seen = seen or {}
  if seen[a] == b then return true end
  seen[a] = b
  for k, v in pairs(a) do
    if not H.deepeq(v, b[k], seen) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

-- Compact printable form of a value for failure messages.
function H.repr(v, depth)
  depth = depth or 0
  local t = type(v)
  if t == "string" then
    return string.format("%q", #v > 80 and (v:sub(1, 77) .. "...") or v)
  elseif t == "table" then
    if depth >= 3 then return "{...}" end
    local parts, n = {}, 0
    for k, val in pairs(v) do
      n = n + 1
      if n > 12 then parts[#parts + 1] = "..."; break end
      parts[#parts + 1] = tostring(k) .. "=" .. H.repr(val, depth + 1)
    end
    return "{" .. table.concat(parts, ", ") .. "}"
  end
  return tostring(v)
end

-- Project root: tests are run from the project root (cwd = hades connet).
function H.projectRoot()
  local f = io.open("tests/harness.lua", "r")
  if f then f:close(); return "." end
  return ".."
end

function H.scriptsDir() return H.projectRoot() .. "/mod/HadesConnect/scripts" end

-- Install a ModRequire shim that resolves names relative to the scripts dir and caches,
-- mirroring HadesModLoader's ModRequire(name) semantics (returns the script's value,
-- true when the script returns nothing). Returns the shim function.
function H.installModRequire(scriptsDir)
  scriptsDir = scriptsDir or H.scriptsDir()
  local cache = {}
  local function shim(name)
    name = tostring(name)
    if not name:match("%.lua$") then name = name .. ".lua" end
    local path = scriptsDir .. "/" .. name
    if cache[path] ~= nil then return cache[path] end
    local chunk, err = loadfile(path)
    if not chunk then error("ModRequire(" .. name .. "): " .. tostring(err), 2) end
    local ret = chunk()
    if ret == nil then ret = true end
    cache[path] = ret
    return ret
  end
  _G.ModRequire = shim
  return shim
end

-- Load a module from the scripts dir by file name (fresh copy, no cache).
function H.loadModule(file, scriptsDir)
  scriptsDir = scriptsDir or H.scriptsDir()
  local path = scriptsDir .. "/" .. file
  local chunk, err = loadfile(path)
  if not chunk then return nil, err end
  local ok, ret = pcall(chunk)
  if not ok then return nil, ret end
  if ret == nil then ret = true end
  return ret
end

-- Load a test-local helper script relative to the tests dir.
function H.loadTest(file)
  local chunk, err = loadfile(H.projectRoot() .. "/tests/" .. file)
  if not chunk then error(err) end
  return chunk()
end

function H.finish()
  out(string.format("SUMMARY pass=%d fail=%d skip=%d warn=%d", counts.pass, counts.fail, counts.skip, counts.warn))
  if #failed > 0 then out("FAILED_IDS " .. table.concat(failed, ",")) end
  if #skipped > 0 then out("SKIPPED_IDS " .. table.concat(skipped, ",")) end
  os.exit(counts.fail == 0 and 0 or 1)
end

-- Guarded decode helper: Codec/Protocol decoders may signal errors either by (nil, err)
-- or by raising. Both are acceptable rejections; this normalizes them to (value|nil, err).
function H.safeCall(fn, ...)
  local r = table.pack(pcall(fn, ...))
  if not r[1] then return nil, "raised: " .. tostring(r[2]) end
  return r[2], r[3]
end

return H
