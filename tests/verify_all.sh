#!/usr/bin/env bash
# tests/verify_all.sh - HadesConnect beta 1.0 verification runner.
# Usage: bash tests/verify_all.sh   (from anywhere; script cd's to project root)
#
# Layers:
#   L0  native binding checks          (tests/udp_roundtrip.lua, real UDP loopback)
#   L1  pure-Lua unit suites           (codec / protocol / config / interp)
#   L2  fake-transport Net layer       (tests/test_net.lua)
#   L3  real-UDP host<->client session (tests/net_udp_node.lua + garbage injector)
#
# Output: one PASS/FAIL/SKIP line per check id, then SUMMARY + VERDICT.
# Exit codes: 0 = every executed check passed and nothing skipped (COMPLETE PASS)
#             1 = at least one FAIL
#             2 = no FAIL but some SKIP / missing module -> INCOMPLETE (not a pass)
#             3 = harness/precondition failure (missing binary/script)

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 3

HOSTEXE="${HOSTEXE:-build/out/lua_host.exe}"
DLL="${DLL:-build/out/HadesConnect.dll}"
OUTDIR="tests/out"
mkdir -p "$OUTDIR"

PASS=0; FAIL=0; SKIP=0; WARN=0
FAILED_IDS=""; SKIPPED_IDS=""

pass() { PASS=$((PASS+1)); echo "PASS $1 ${2:-}"; }
fail() { FAIL=$((FAIL+1)); FAILED_IDS="$FAILED_IDS $1"; echo "FAIL $1 ${2:-}"; }
skip() { SKIP=$((SKIP+1)); SKIPPED_IDS="$SKIPPED_IDS $1"; echo "SKIP $1 ${2:-}"; }
warn() { WARN=$((WARN+1)); echo "WARN $1 ${2:-}"; }
info() { echo "INFO $1 ${2:-}"; }
section() { echo "## $1"; }

section "L0 preconditions"
if [ ! -f "$HOSTEXE" ]; then
  fail "PRE-001-lua-host-exe" "missing $HOSTEXE (run build/build.sh)"
  section "SUMMARY"
  echo "SUMMARY pass=$PASS fail=$FAIL skip=$SKIP warn=$WARN"
  echo "FAILED_IDS $FAILED_IDS"
  echo "VERDICT FAIL"
  exit 3
fi
pass "PRE-001-lua-host-exe" "$HOSTEXE"
if [ -f "$DLL" ]; then pass "PRE-002-native-dll" "$DLL $(wc -c < "$DLL") bytes"
else skip "PRE-002-native-dll" "missing $DLL (native build not present; Lua suites still run)"; fi

# ---------------------------------------------------------------- Lua suites
run_suite() {
  local name="$1" script="$2" log="$OUTDIR/$1.log"
  section "SUITE $name"
  if [ ! -f "$script" ]; then fail "SUITE-$name" "missing script $script"; return; fi
  "$HOSTEXE" "$script" > "$log" 2>&1
  local rc=$?
  cat "$log"
  local sp sf ss sw S
  S="$(grep -E '^SUMMARY ' "$log" | tail -1 | tr -d '\r')"
  num() { echo "$1" | grep -oE "$2=[0-9]+" | tail -1 | cut -d= -f2; }
  sp=$(num "$S" pass); sf=$(num "$S" fail); ss=$(num "$S" skip); sw=$(num "$S" warn)
  sp=${sp:-0}; sf=${sf:-0}; ss=${ss:-0}; sw=${sw:-0}
  if [ -z "$(grep -E '^SUMMARY ' "$log" | tail -1)" ]; then
    fail "SUITE-$name" "no SUMMARY line (rc=$rc), output tail: $(tail -c 300 "$log" | tr '\n' ' ')"
    return
  fi
  if [ "$rc" -ne 0 ] && [ "$sf" -eq 0 ]; then
    fail "SUITE-$name" "nondeterministic exit rc=$rc with fail=0 in SUMMARY"
    return
  fi
  PASS=$((PASS+sp)); FAIL=$((FAIL+sf)); SKIP=$((SKIP+ss)); WARN=$((WARN+sw))
  if [ "$sf" -gt 0 ]; then FAILED_IDS="$FAILED_IDS $(sed -n 's/^FAILED_IDS //p' "$log" | tail -1)"
  elif [ "$sp" -eq 0 ] && [ "$ss" -gt 0 ]; then SKIPPED_IDS="$SKIPPED_IDS $(sed -n 's/^SKIPPED_IDS //p' "$log" | tail -1)"
  fi
  echo "SUITE_RESULT $name pass=$sp fail=$sf skip=$ss warn=$sw rc=$rc"
}

section "L1-L2 Lua suites"
run_suite "udp_roundtrip" "tests/udp_roundtrip.lua"
run_suite "test_codec"     "tests/test_codec.lua"
run_suite "test_protocol"  "tests/test_protocol.lua"
run_suite "test_config"    "tests/test_config.lua"
run_suite "test_net"       "tests/test_net.lua"
run_suite "test_l2_sync"    "tests/test_l2_sync.lua"
run_suite "test_interp"    "tests/test_interp.lua"
run_suite "test_overlay"   "tests/test_overlay.lua"
section "MockHades infrastructure"
run_suite "test_mock_hades" "tests/test_mock_hades.lua"
run_suite "test_ui" "tests/test_ui.lua"
run_suite "test_save_fix" "tests/test_save_fix.lua"
run_suite "test_beta102" "tests/test_beta102.lua"
run_suite "test_beta105" "tests/test_beta105.lua"

# ------------------------------------------------------- L3 real-UDP session
section "L3 real-UDP integration"
if [ ! -f "mod/HadesConnect/scripts/Net.lua" ]; then
  for id in INT-001-handshake INT-002-heartbeat-rtt INT-003-bidirectional-state INT-004-reliable-events-ordered INT-005-garbage-tolerated INT-006-clean-exit; do
    skip "$id" "mod/HadesConnect/scripts/Net.lua not present yet"
  done
else
  PORT="$("$HOSTEXE" tests/pick_port.lua 2>/dev/null | tr -d '\r' | tail -1)"
  if [ -z "$PORT" ]; then
    fail "INT-000-free-port" "no free UDP port in 27900..27919"
  else
    info "INT-000-free-port" "port=$PORT"
    HLOG="$OUTDIR/net_host.log"; CLOG="$OUTDIR/net_client.log"; GLOG="$OUTDIR/net_garbage.log"
    : > "$HLOG"; : > "$CLOG"; : > "$GLOG"
    "$HOSTEXE" tests/net_udp_node.lua host "$PORT" 127.0.0.1 3500 > "$HLOG" 2>&1 &
    HPID=$!
    for _ in $(seq 1 40); do
      grep -q '^OBS role=host event=ready' "$HLOG" && break
      sleep 0.05
    done
    if grep -q '^NODE_SKIP' "$HLOG"; then
      cat "$HLOG"
      for id in INT-001-handshake INT-002-heartbeat-rtt INT-003-bidirectional-state INT-004-reliable-events-ordered INT-005-garbage-tolerated INT-006-clean-exit; do
        skip "$id" "node skipped: $(head -1 "$HLOG")"
      done
      wait "$HPID" 2>/dev/null
    else
      "$HOSTEXE" tests/net_udp_node.lua client "$PORT" 127.0.0.1 2800 > "$CLOG" 2>&1 &
      CPID=$!
      sleep 1.2
      "$HOSTEXE" tests/net_udp_node.lua garbage "$PORT" 127.0.0.1 300 > "$GLOG" 2>&1
      GRC=$?
      wait "$CPID"; CRC=$?
      wait "$HPID"; HRC=$?
      echo "--- host log ---"; cat "$HLOG"
      echo "--- client log ---"; cat "$CLOG"
      echo "--- garbage log ---"; cat "$GLOG"

      if grep -q '^OBS role=host event=peer_joined' "$HLOG" && grep -q 'connected=true' "$CLOG"; then
        pass "INT-001-handshake" "host saw peer_joined, client connected=true"
      else
        fail "INT-001-handshake" "host peer_joined=$(grep -c 'event=peer_joined' "$HLOG") client_connected=$(grep -c 'connected=true' "$CLOG")"
      fi
      if tr -d '\r' < "$HLOG" | grep -qE '^OBS role=host rtt_ms=[0-9]+(\.[0-9]+)?$' || tr -d '\r' < "$CLOG" | grep -qE '^OBS role=client rtt_ms=[0-9]+(\.[0-9]+)?$'; then
        pass "INT-002-heartbeat-rtt" "$(grep -hoE 'rtt_ms=[0-9.]+' "$HLOG" "$CLOG" | tail -1)"
      else
        fail "INT-002-heartbeat-rtt" "no numeric rtt_ms observed"
      fi
      HST=$(grep -c '^OBS role=host event=state ' "$HLOG")
      CST=$(grep -c '^OBS role=client event=state ' "$CLOG")
      if [ "$HST" -ge 1 ] && [ "$CST" -ge 1 ]; then
        pass "INT-003-bidirectional-state" "host_states_rx=$HST client_states_rx=$CST"
      else
        fail "INT-003-bidirectional-state" "host_states_rx=$HST client_states_rx=$CST"
      fi
      SEQ="$(grep -oE '^OBS role=client event=reliable kind=host_evt n=[0-9]+' "$CLOG" | sed 's/.* n=//' | tr '\n' ' ')"
      N1=$(grep -c 'event=reliable kind=host_evt n=1 id=' "$CLOG")
      N2=$(grep -c 'event=reliable kind=host_evt n=2 id=' "$CLOG")
      N3=$(grep -c 'event=reliable kind=host_evt n=3 id=' "$CLOG")
      if [ "$SEQ" = "1 2 3 " ] && [ "$N1" -eq 1 ] && [ "$N2" -eq 1 ] && [ "$N3" -eq 1 ]; then
        pass "INT-004-reliable-events-ordered" "seq=[$SEQ] each_once=1,1,1"
      else
        fail "INT-004-reliable-events-ordered" "seq=[$SEQ] counts=$N1,$N2,$N3"
      fi
      GSENT=$(grep -oE 'count=[0-9]+' "$GLOG" | tail -1 | cut -d= -f2)
      if [ "${GSENT:-0}" -ge 10 ] && grep -q '^OBS role=host event=done' "$HLOG" && ! grep -qi 'stack traceback' "$HLOG" && [ "$N3" -eq 1 ]; then
        pass "INT-005-garbage-tolerated" "garbage_pkts=$GSENT host_done=yes events_still_delivered=yes"
      else
        fail "INT-005-garbage-tolerated" "garbage_pkts=${GSENT:-0} host_done=$(grep -c 'event=done' "$HLOG") n3=$N3"
      fi
      if [ "$HRC" -eq 0 ] && [ "$CRC" -eq 0 ] && [ "$GRC" -eq 0 ] \
         && ! grep -q 'stack traceback' "$HLOG" && ! grep -q 'stack traceback' "$CLOG"; then
        pass "INT-006-clean-exit" "host_rc=$HRC client_rc=$CRC garbage_rc=$GRC"
      else
        fail "INT-006-clean-exit" "host_rc=$HRC client_rc=$CRC garbage_rc=$GRC"
      fi
      if grep -q 'cb_error' "$HLOG" "$CLOG"; then
        warn "INT-CB-errors" "$(grep -hoE 'cb_error name=[a-z_]+' "$HLOG" "$CLOG" | sort -u | tr '\n' ' ')"
      fi
    fi
  fi
fi

section "SUMMARY"
echo "SUMMARY pass=$PASS fail=$FAIL skip=$SKIP warn=$WARN"
echo "FAILED_IDS $FAILED_IDS"
echo "SKIPPED_IDS $SKIPPED_IDS"
if [ "$FAIL" -gt 0 ]; then
  echo "VERDICT FAIL"; exit 1
elif [ "$SKIP" -gt 0 ]; then
  echo "VERDICT INCOMPLETE"; exit 2
else
  echo "VERDICT PASS"; exit 0
fi
