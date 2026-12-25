#!/usr/bin/env node
// HadesConnect UDP relay (beta 1.0 兜底中继)
// 用法: node tools/udp_relay.mjs [port] [--rooms]
//   默认(透明两槽): 第一个来源= A, 第二个不同来源 = B; 数据报原样转发, 不加头。
//   --rooms: 要求数据报带 8 字节头 "HC" 0x01 0x01 roomId(4B BE) + payload; 按 roomId 两两配对, 转发时剥掉头。
// 环境变量: HC_RELAY_PORT(默认 27777) / HC_RELAY_IDLE_MS(默认 120000)
import dgram from 'node:dgram';

const args = process.argv.slice(2);
const ROOMS = args.includes('--rooms');
const PORT = Number(args.find((a) => /^\d+$/.test(a)) || process.env.HC_RELAY_PORT || 27777);
const IDLE_MS = Number(process.env.HC_RELAY_IDLE_MS || 120000);
const log = (...a) => console.log(new Date().toISOString(), ...a);
const sock = dgram.createSocket('udp4');
const rooms = new Map(); // roomKey -> [{ key, addr, port, seen }]

function join(roomKey, rinfo, now) {
  let slots = (rooms.get(roomKey) || []).filter((s) => now - s.seen < IDLE_MS);
  const key = rinfo.address + ':' + rinfo.port;
  let me = slots.find((s) => s.key === key);
  if (!me) {
    if (slots.length >= 2) { rooms.set(roomKey, slots); log('room', roomKey, 'full, drop', key); return null; }
    me = { key, addr: rinfo.address, port: rinfo.port, seen: now };
    slots.push(me);
    log('room', roomKey, 'joined', key, slots.length === 1 ? '(A)' : '(B)');
  }
  me.seen = now;
  rooms.set(roomKey, slots);
  return slots.find((s) => s.key !== key) || null;
}

sock.on('message', (msg, rinfo) => {
  let roomKey = 'default', payload = msg;
  if (ROOMS) {
    if (msg.length < 9 || msg[0] !== 0x48 || msg[1] !== 0x43 || msg[2] !== 0x01) return; // 'H','C',v1
    roomKey = msg.readUInt32BE(4);
    payload = msg.subarray(8);
  }
  const other = join(roomKey, rinfo, Date.now());
  if (other) sock.send(payload, other.port, other.addr);
});

sock.on('listening', () => log('UDP relay listening on 0.0.0.0:' + PORT + (ROOMS ? ' (rooms mode)' : ' (transparent 2-slot)')));
sock.on('error', (e) => { log('socket error', e.message); process.exit(1); });
sock.bind(PORT);
