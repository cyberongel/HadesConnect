import dgram from "node:dgram";
import fs from "node:fs";
import fsp from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HOST = "127.0.0.1";
const PORT = 38471;
const MAX_DATAGRAM = 514;          // "R|" + <=512 byte line
const MAX_LINE_BYTES = 512;
const MAX_QUEUE = 4096;
const MAX_BATCH = 256;
const FLUSH_DELAY_MS = 20;
const RATE_WINDOW_MS = 1000;
const RATE_MAX_LINES = 2000;
const LEVELS = new Set(["INFO", "WARN", "ERROR"]);
const CTRL_RE = /[\u0000-\u001f\u007f]/g;
const NUM_RE = /^-?\d+(?:\.\d+)?$/;

function isDisabled(v) {
  if (v === undefined) return false;
  const s = String(v).trim().toLowerCase();
  return s === "false" || s === "0" || s === "off" || s === "no";
}

if (isDisabled(process.env.ENABLE_REMOTE_LOG)) process.exit(0);

function stamp(d) {
  const p = (n) => String(n).padStart(2, "0");
  return (
    `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}_` +
    `${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`
  );
}

const ts = stamp(new Date());
const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const logDir = path.join(scriptDir, "logs");
fs.mkdirSync(logDir, { recursive: true });

const FILES = {
  R: path.join(logDir, `client_remote_${ts}.log`),
  H: path.join(logDir, `host_aligned_${ts}.log`),
};

const queues = { R: [], H: [] };
const flushing = { R: false, H: false };
const rate = { t: Date.now(), n: 0 };
const stats = { dropped: 0, written: 0 };

function clean(s) {
  return String(s).replace(CTRL_RE, "");
}

function parsePacket(buf) {
  if (!buf || buf.length < 3 || buf.length > MAX_DATAGRAM) return null;
  let key;
  if (buf[0] === 0x52 && buf[1] === 0x7c) key = "R";        // "R|"
  else if (buf[0] === 0x48 && buf[1] === 0x7c) key = "H";   // "H|"
  else return null;

  const body = buf.subarray(2).toString("utf8");
  const parts = body.split("\t");
  if (parts.length !== 8) return null;                      // exactly 8 columns, no extra tab

  const clientTick = parts[0];
  const hostTick = parts[1];
  const timestamp = parts[2];
  if (!NUM_RE.test(clientTick) || !NUM_RE.test(hostTick) || !NUM_RE.test(timestamp)) return null;

  const level = parts[5].trim().toUpperCase();
  if (!LEVELS.has(level)) return null;

  const line = [
    clientTick,
    hostTick,
    timestamp,
    clean(parts[3]),
    clean(parts[4]),
    level,
    clean(parts[6]),
    clean(parts[7]),
  ].join("\t");

  if (Buffer.byteLength(line, "utf8") > MAX_LINE_BYTES) return null;
  return { key, line: line + "\n" };
}

function allowLine() {
  const now = Date.now();
  if (now - rate.t >= RATE_WINDOW_MS) {
    rate.t = now;
    rate.n = 0;
  }
  if (rate.n >= RATE_MAX_LINES) return false;
  rate.n += 1;
  return true;
}

function enqueue(key, line) {
  const q = queues[key];
  if (q.length >= MAX_QUEUE) {
    stats.dropped += 1;
    return;
  }
  if (!allowLine()) {
    stats.dropped += 1;
    return;
  }
  q.push(line);
  schedule(key);
}

function schedule(key) {
  if (flushing[key]) return;
  flushing[key] = true;
  setTimeout(() => { flush(key); }, FLUSH_DELAY_MS);
}

async function flush(key) {
  const q = queues[key];
  if (q.length === 0) {
    flushing[key] = false;
    return;
  }
  const n = Math.min(MAX_BATCH, q.length);
  const batch = q.splice(0, n).join("");
  try {
    await fsp.appendFile(FILES[key], batch, "utf8");
    stats.written += n;
  } catch {
    stats.dropped += n;                                     // errors: drop batch, no retry
  }
  if (queues[key].length > 0) {
    setImmediate(() => { flush(key); });                    // keep flushing flag = true (no reentry)
  } else {
    flushing[key] = false;
  }
}

const sock = dgram.createSocket("udp4");

sock.on("error", () => {
  try { sock.close(); } catch {}
  process.exit(1);
});

sock.on("message", (buf) => {
  try {
    const pkt = parsePacket(buf);
    if (!pkt) {
      stats.dropped += 1;
      return;
    }
    enqueue(pkt.key, pkt.line);
  } catch {
    stats.dropped += 1;
  }
});

sock.bind(PORT, HOST);

for (const sig of ["SIGINT", "SIGTERM"]) {
  process.on(sig, () => {
    try { sock.close(); } catch {}
    process.exit(0);
  });
}
