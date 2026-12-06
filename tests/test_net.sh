#!/bin/bash
# Exercises `lidguard --net` with a fake networksetup, curl, scan and router
# state. Nothing here touches the real Wi-Fi.
# Rule: online first. A working connection is left alone; when it drops, the
# keeper joins a visible saved network that works, hotspot first.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d /tmp/lidguard-net-test.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
trap 'rc=$?; echo "fail: line $LINENO (exit $rc)" >&2; echo "--- net.log" >&2; cat "$TMP/net.log" >&2 2>/dev/null; echo "--- networksetup calls" >&2; cat "$TMP/ns.log" >&2 2>/dev/null' ERR

if [ -z "${LIDGUARD_BIN:-}" ]; then
  bash "$ROOT/scripts/build.sh" >/dev/null 2>&1
  LIDGUARD_BIN="$ROOT/dist/잠자기방지.app/Contents/MacOS/lidguard"
fi
BIN="$LIDGUARD_BIN"
HOTSPOT="kwang’s18"
HOT="76:d5:e8:21:d9:64"
WIFI_R="b0:38:6c:48:33:43"

# Fake networksetup.
#   $TMP/scan   SSIDs on the air (one per line)
#   $TMP/dead   SSIDs that associate but have no internet
# Joining a visible SSID moves the route to it; hotspot -> $HOT, else $WIFI_R.
cat >"$TMP/networksetup" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$TMP/ns.log"
case "\$1" in
  -listallhardwareports) printf 'Hardware Port: Wi-Fi\nDevice: en0\n' ;;
  -listpreferredwirelessnetworks) printf 'Preferred networks on en0:\n\t$HOTSPOT\n\tdsms 5g\n\tLeeHome\n\tKTX-WiFi-Free\n' ;;
  -getairportpower) cat "$TMP/power" ;;
  -setairportpower) echo "Wi-Fi Power (en0): On" >"$TMP/power"
    if [ -e "$TMP/autojoin" ]; then echo "en0 $WIFI_R" >"$TMP/sig"; echo 200 >"$TMP/http"; fi ;;
  -setairportnetwork)
    if ! grep -qxF -- "\$3" "$TMP/scan"; then echo "Could not find network \$3."; exit 0; fi
    if [ "\$3" = "$HOTSPOT" ]; then echo "en0 $HOT" >"$TMP/sig"; else echo "en0 $WIFI_R" >"$TMP/sig"; fi
    if grep -qxF -- "\$3" "$TMP/dead" 2>/dev/null; then echo 000 >"$TMP/http"; else echo 200 >"$TMP/http"; fi ;;
esac
EOF
cat >"$TMP/curl" <<EOF
#!/bin/bash
code=\$(cat "$TMP/http")
printf '%s' "\$code"
[ "\$code" = 200 ]
EOF
chmod +x "$TMP/networksetup" "$TMP/curl"

net() {
  LIDGUARD_NET_DIR="$TMP" LIDGUARD_NETWORKSETUP="$TMP/networksetup" LIDGUARD_CURL="$TMP/curl" \
  LIDGUARD_FAKE_NET_SIG_FILE="$TMP/sig" LIDGUARD_FAKE_SCAN_FILE="$TMP/scan" \
  LIDGUARD_NET_POLL=1 LIDGUARD_NET_RECHECK=1 LIDGUARD_NET_JOIN_WAIT=2 LIDGUARD_NET_AUTOJOIN_WAIT=2 \
  LIDGUARD_NET_BACKOFF="${BACKOFF:-1,1,1}" LIDGUARD_NET_COOLDOWN="${COOLDOWN:-30}" \
  "$BIN" --net "$@"
}
reset() {
  rm -f "$TMP"/net.* "$TMP/net_known_routers" "$TMP/net_stop" "$TMP/autojoin" "$TMP/dead"
  : >"$TMP/ns.log"
  echo "Wi-Fi Power (en0): On" >"$TMP/power"
  printf '%s\n' "$HOTSPOT" "dsms 5g" "SomeoneElse" >"$TMP/scan"
  echo "$HOT" >"$TMP/net_known_routers"
  echo "en0 $HOT" >"$TMP/sig"
  echo 200 >"$TMP/http"
}
joins() { grep -c -- '-setairportnetwork' "$TMP/ns.log" || true; }
joined() { grep -- '-setairportnetwork' "$TMP/ns.log" | sed 's/^-setairportnetwork en0 //' || true; }
not_unsaved() {
  if joined | grep -qx "SomeoneElse"; then echo "fail: joined an unsaved network" >&2; exit 1; fi
}
offline() { echo 000 >"$TMP/http"; echo "" >"$TMP/sig"; }
fail() { echo "fail: $*" >&2; exit 1; }
wait_log() { for _ in $(seq 1 30); do grep -qs "$1" "$TMP/net.log" && return 0; sleep 0.5; done; return 1; }

# 1) online on the hotspot: status hotspot, auto changes nothing
reset
net status | grep -q "online=yes network=hotspot"
net auto | grep -q '^already'
[ "$(joins)" = 0 ] || fail "auto rejoined a working hotspot"

# 2) online on saved Wi-Fi with the hotspot visible: auto keeps the Wi-Fi
echo "en0 $WIFI_R" >"$TMP/sig"
net status | grep -q "online=yes network=wifi"
net auto | grep -q '^already .*network=wifi'
[ "$(joins)" = 0 ] || fail "forced a working Wi-Fi over to the hotspot"

# 3) manual hotspot / wifi switches
net hotspot | grep -q '^connected .*network=hotspot'
[ "$(joined | tail -1)" = "$HOTSPOT" ]
net hotspot | grep -q '^already'
net wifi | grep -q '^connected .*network=wifi'
[ "$(joined | tail -1)" = "dsms 5g" ]
net wifi | grep -q '^already'
{ net wifi "LeeHome" || true; } | grep -q '^failed'       # saved but not on the air
{ net wifi "SomeoneElse" || true; } | grep -q '^failed'   # not saved: never joined
not_unsaved

# 4) offline, hotspot gone: auto falls to the visible saved Wi-Fi
reset
offline; printf '%s\n' "dsms 5g" "SomeoneElse" >"$TMP/scan"
net auto | grep -q '^connected .*network=wifi'
[ "$(joined)" = "dsms 5g" ]

# 5) offline, both visible: hotspot first
reset
offline
net auto | grep -q '^connected .*network=hotspot'
[ "$(joined)" = "$HOTSPOT" ]

# 6) offline, hotspot visible but dead: tries it, then the Wi-Fi
reset
offline; echo "$HOTSPOT" >"$TMP/dead"
net auto | grep -q '^connected .*network=wifi'
[ "$(joined | tr '\n' '|')" = "$HOTSPOT|dsms 5g|" ]

# 7) Wi-Fi power off, macOS auto-joins something that works: accepted as is
reset
echo "Wi-Fi Power (en0): Off" >"$TMP/power"; offline; touch "$TMP/autojoin"
net auto | grep -q '^connected .*network=wifi'
[ "$(joins)" = 0 ] || fail "joined although auto-join already got online"
grep -q "auto-join online after power on" "$TMP/net.log"

# 8) watch: working Wi-Fi with the hotspot visible is never switched
reset
echo "en0 $WIFI_R" >"$TMP/sig"
net watch & W=$!
sleep 3
[ "$(joins)" = 0 ] || fail "watch switched a working Wi-Fi"
# ...outage with the hotspot visible: hotspot first
offline
wait_log "joined $HOTSPOT online"
# ...hotspot drops off the air and goes offline: falls to dsms 5g
printf '%s\n' "dsms 5g" >"$TMP/scan"; offline
wait_log "joined dsms 5g online"
# ...hotspot comes back while Wi-Fi works: stays on Wi-Fi
printf '%s\n' "$HOTSPOT" "dsms 5g" >"$TMP/scan"
n=$(joins); sleep 3
[ "$(joins)" = "$n" ] || fail "watch moved a working Wi-Fi to the hotspot"
net status | grep -q "watcher=running"
net stop | grep -q '^stopped'
wait "$W"
grep -q "watch stop" "$TMP/net.log"
not_unsaved

# 9) a second watcher refuses to run alongside the first
reset
net watch & W=$!
sleep 1
net watch | grep -q already-running
net stop >/dev/null; wait "$W"

# 10) nothing works: backoff, then cool down
reset
offline; : >"$TMP/scan"
BACKOFF=1,1,1 COOLDOWN=60 net watch & W=$!
wait_log "giving up"
grep -q "no visible saved network" "$TMP/net.log"
grep -q "retry in 1s" "$TMP/net.log"
grep -q "giving up for 60s after 3 attempts" "$TMP/net.log"
sleep 3
[ "$(grep -c 'no visible saved network' "$TMP/net.log")" = 3 ] || fail "tried during cooldown"
net stop >/dev/null; wait "$W"

# 11) another working route (not Wi-Fi) is left alone
reset
echo "en5 11:22:33:44:55:66" >"$TMP/sig"
{ net learn || true; } | grep -q learn-failed || fail "learned a non-Wi-Fi route"
net auto | grep -q '^already .*network=not-on-wifi'
[ "$(joins)" = 0 ]

echo "net tests passed"
