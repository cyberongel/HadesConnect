-- JoinReason.lua - shared readable join-failure reasons (pure Lua 5.2, no globals).
-- One source of truth for Main status/logs, Panel snapshots and Overlay status.
-- Legacy protocol/error codes stay unchanged; this module only adds stable
-- human-readable Chinese text derived from the same raw reason fields.

local JoinReason = { version = "1.0.6" }

local function normalize(raw)
  if raw == nil then return "" end
  local s = tostring(raw)
  s = s:gsub("^%s+", ""):gsub("%s+$", "")
  if s:sub(1, 9) == "rejected:" then s = s:sub(10) end
  return s
end

local function isSilent(s)
  return s == "" or s == "local_close" or s == "stop" or s == "running_false"
end

local function safeCodePart(s)
  s = tostring(s or "")
  s = s:gsub("[^%w_%.%-:]", "_")
  if #s > 28 then s = s:sub(1, 28) end
  return s
end

-- Choose the raw reason exactly like Panel.lua's legacy error choice, except
-- rate-limit exhaustion keeps its specific raw reason so the readable text
-- distinguishes "still retrying" from "auto-retry stopped".
function JoinReason.effectiveRaw(lastRejectCode, lastClosedReason)
  local cr = normalize(lastClosedReason)
  if cr == "rate_limit_exhausted" then return cr end
  local rc = normalize(lastRejectCode)
  if not isSilent(rc) then return rc end
  if not isSilent(cr) then return cr end
  return ""
end

-- Stable normalized code for structured status/panel fields.
function JoinReason.code(raw)
  local s = normalize(raw)
  if isSilent(s) then return "" end
  if s == "rate_limit_exhausted" then return "RATE_LIMITED" end
  if s:sub(1, 12) == "open_failed:" then return "OPEN_FAILED" end
  if s == "hello_timeout" then return "HELLO_TIMEOUT" end
  if s == "reconnect_timeout" then return "RECONNECT_TIMEOUT" end
  if s == "join_retry_exhausted" then return "JOIN_RETRY_EXHAUSTED" end
  if s == "join_open_retry_exhausted" then return "JOIN_RETRY_EXHAUSTED" end
  return s:upper()
end

local TEXT = {
  ["rate_limit_exhausted"] = "请求过于频繁，自动重试已停止",
  ["RATE_LIMITED"] = "请求过于频繁，已被房主限流",
  ["rate_limited"] = "请求过于频繁，已被房主限流",
  ["hello_timeout"] = "房主未回应（握手超时）",
  ["HELLO_TIMEOUT"] = "房主未回应（握手超时）",
  ["reconnect_timeout"] = "重连超时（房主长时间未响应）",
  ["RECONNECT_TIMEOUT"] = "重连超时（房主长时间未响应）",
  ["join_retry_exhausted"] = "加入失败，已达到自动重试上限",
  ["JOIN_RETRY_EXHAUSTED"] = "加入失败，已达到自动重试上限",
  ["join_open_retry_exhausted"] = "加入失败，已达到自动重试上限",
  ["LOBBY_FULL"] = "房间已满（最多 4 人）",
  ["VERSION_MISMATCH"] = "版本不一致，请与房主使用相同版本",
  ["BAD_HELLO"] = "握手请求无效",
  ["UNKNOWN"] = "加入失败（未知原因）",
  ["NOT_CONNECTED"] = "尚未连接到房主",
  ["OPEN_FAILED"] = "无法打开本地网络端口",
  ["NO_NET"] = "网络模块未就绪",
  ["NO_INTENT"] = "没有进行中的连接请求",
  ["STOPPED"] = "连接已停止",
  ["BAD_PORT"] = "端口无效",
  ["BAD_HOST"] = "房主地址无效",
  ["BAD_KIND"] = "连接类型无效",
}

-- Chinese readable reason for a raw close/reject/open-failure string.
function JoinReason.text(raw)
  local s = normalize(raw)
  if isSilent(s) then return "" end
  if s:sub(1, 12) == "open_failed:" then
    return TEXT.OPEN_FAILED
  end
  local direct = TEXT[s]
  if direct ~= nil then return direct end
  local up = s:upper()
  direct = TEXT[up]
  if direct ~= nil then return direct end
  return "加入失败（" .. safeCodePart(s) .. "）"
end

-- Text for the effective runtime rejection/close state.
function JoinReason.textFor(lastRejectCode, lastClosedReason)
  return JoinReason.text(JoinReason.effectiveRaw(lastRejectCode, lastClosedReason))
end

function JoinReason.codeFor(lastRejectCode, lastClosedReason)
  return JoinReason.code(JoinReason.effectiveRaw(lastRejectCode, lastClosedReason))
end

-- Single-line form used by logs and the overlay status line.
function JoinReason.line(raw)
  local s = normalize(raw)
  if isSilent(s) then return "" end
  local c = JoinReason.code(s)
  local t = JoinReason.text(s)
  if t == "" then return c end
  return c .. " (" .. t .. ")"
end

JoinReason.normalize = normalize
return JoinReason
