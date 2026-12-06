#!/bin/bash
# Exercises `lidguard --net` with a fake networksetup, curl and router state.
# Nothing here touches the real Wi-Fi.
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
SSID="kwang’s18"
HOT="76:d5:e8:21:d9:64"
OTHER="aa:bb:cc:dd:ee:ff"

# Fake networksetup: joining $SSID puts us on the hotspot router and online,
# unless $TMP/join_fails exists. Every call is logged one per line.
cat >"$TMP/networksetup" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$TMP/ns.log"
case "\$1" in
  -listallhardwareports) printf 'Hardware Port: Wi-Fi\nDevice: en0\n' ;;
  -getairportpower) cat "$TMP/power" ;;
  -setairportpower) echo "Wi-Fi Power (en0): On" >"$TMP/power"
    if [ -e "$TMP/autojoin" ]; then echo "en0 $HOT" >"$TMP/sig"; echo 200 >"$TMP/http"; fi ;;
  -setairportnetwork)
    if [ -e "$TMP/join_fails" ]; then echo "Could not find network \$3."; exit 0; fi
    echo "en0 $HOT" >"$TMP/sig"; echo 200 >"$TMP/http" ;;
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
  LIDGUARD_FAKE_NET_SIG_FILE="$TMP/sig" LIDGUARD_NET_POLL=1 LIDGUARD_NET_JOIN_WAIT=2 LIDGUARD_NET_AUTOJOIN_WAIT=2 \
  LIDGUARD_NET_BACKOFF="${BACKOFF:-1,1,1}" LIDGUARD_NET_COOLDOWN="${COOLDOWN:-30}" \
  "$BIN" --net "$@"
}
reset() {
  rm -f "$TMP"/net.* "$TMP/net_known_routers" "$TMP/net_stop" "$TMP/join_fails" "$TMP/autojoin"
  : >"$TMP/ns.log"
  echo "Wi-Fi Power (en0): On" >"$TMP/power"
  echo "en0 $HOT" >"$TMP/sig"
  echo 200 >"$TMP/http"
}
joins() { grep -c -- '-setairportnetwork' "$TMP/ns.log" || true; }
only_hotspot_joined() {
  if grep -- '-setairportnetwork' "$TMP/ns.log" | grep -v -- "-setairportnetwork en0 $SSID\$"; then
    echo "fail: joined something other than $SSID" >&2; exit 1
  fi
}
fail() { echo "fail: $*" >&2; exit 1; }

# 1) healthy + unverified: status ok, connect does not rejoin
reset
net status | grep -q "online=yes network=unverified"
net connect | grep -q '^already'
[ "$(joins)" = 0 ] || fail "connect rejoined a healthy network"

# 2) learn, then healthy hotspot: connect still does nothing
net learn | grep -q "learned router=$HOT"
net status | grep -q "network=hotspot"
net connect | grep -q '^already'
[ "$(joins)" = 0 ] || fail "connect rejoined the hotspot"

# 3) other network (online): status non-zero, connect joins only the hotspot
echo "en0 $OTHER" >"$TMP/sig"
if net status >/dev/null; then fail "other network reported healthy"; fi
{ net status || true; } | grep -q "network=other-network"
net connect | grep -q '^connected .*network=hotspot'
[ "$(joins)" = 1 ]; only_hotspot_joined

# 4) offline: connect joins and records the router it lands on
reset
echo 000 >"$TMP/http"; echo "" >"$TMP/sig"
net connect | grep -q '^connected'
grep -qx "$HOT" "$TMP/net_known_routers"
only_hotspot_joined

# 5) Wi-Fi power off: connect turns it on and joins the hotspot
reset
echo "Wi-Fi Power (en0): Off" >"$TMP/power"; echo 000 >"$TMP/http"
net connect | grep -q '^connected'
grep -q -- '-setairportpower en0 on' "$TMP/ns.log"
only_hotspot_joined

# 5b) Wi-Fi power off, macOS auto-joins the hotspot on power on: no extra join
reset
net learn >/dev/null
echo "Wi-Fi Power (en0): Off" >"$TMP/power"; echo 000 >"$TMP/http"; echo "" >"$TMP/sig"; touch "$TMP/autojoin"
net connect | grep -q '^connected .*network=hotspot'
[ "$(joins)" = 0 ] || fail "joined while macOS auto-join already recovered"
grep -q "auto-join online after power on" "$TMP/net.log"

# 6) watch: a healthy network is never joined
reset
net learn >/dev/null
net watch & W=$!
sleep 3
[ "$(joins)" = 0 ] || fail "watch joined while healthy"
# 7) ...then an outage: two failed checks, then one join, then recovered
echo 000 >"$TMP/http"; echo "" >"$TMP/sig"
for _ in $(seq 1 20); do grep -qs "recovered\|joined online" "$TMP/net.log" && break; sleep 0.5; done
grep -q "join ssid=$SSID reason=offline attempt=1" "$TMP/net.log"
grep -q "joined online" "$TMP/net.log"
# 8) ...then a switch to another network while online: rejoin the hotspot
echo "en0 $OTHER" >"$TMP/sig"
for _ in $(seq 1 20); do grep -qs "reason=other-network" "$TMP/net.log" && break; sleep 0.5; done
grep -q "reason=other-network attempt=1" "$TMP/net.log"
only_hotspot_joined
# status sees the running watcher; stop ends it
net status | grep -q "watcher=running"
net stop | grep -q '^stopped'
wait "$W"
grep -q "watch stop" "$TMP/net.log"
net status | grep -q "watcher=stopped" || true

# 9) a second watcher refuses to run alongside the first
reset
net watch & W=$!
sleep 1
net watch | grep -q already-running
net stop >/dev/null; wait "$W"

# 10) join keeps failing: backoff, then cool down after the last try
reset
touch "$TMP/join_fails"; echo 000 >"$TMP/http"; echo "" >"$TMP/sig"
BACKOFF=1,1,1 COOLDOWN=60 net watch & W=$!
for _ in $(seq 1 30); do grep -qs "giving up" "$TMP/net.log" && break; sleep 0.5; done
grep -q "retry in 1s" "$TMP/net.log"
grep -q "giving up for 60s after 3 attempts" "$TMP/net.log"
n=$(joins); sleep 3
[ "$(joins)" = "$n" ] || fail "joined during cooldown"
only_hotspot_joined
net stop >/dev/null; wait "$W"

# 11) another working route (not Wi-Fi) is left alone
reset
echo "en5 11:22:33:44:55:66" >"$TMP/sig"
{ net learn || true; } | grep -q learn-failed || fail "learned a non-Wi-Fi route"
net connect | grep -q '^already .*network=not-on-wifi'
[ "$(joins)" = 0 ]

echo "net tests passed"
