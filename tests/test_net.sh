#!/bin/bash
# Exercises `lidguard --net` (ranked networks, 1.9.2) with a fake networksetup,
# curl, scan and router state. Nothing here touches the real Wi-Fi.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d /tmp/lidguard-net-test.XXXXXX)"
W=""
trap '[ -n "$W" ] && kill "$W" 2>/dev/null; rm -rf "$TMP"' EXIT
trap 'rc=$?; echo "fail: line $LINENO (exit $rc)" >&2; echo "--- net.log" >&2; cat "$TMP/net.log" >&2 2>/dev/null; echo "--- joins" >&2; grep -- -setairportnetwork "$TMP/ns.log" >&2 2>/dev/null' ERR

if [ -z "${LIDGUARD_BIN:-}" ]; then
  bash "$ROOT/scripts/build.sh" >/dev/null 2>&1
  LIDGUARD_BIN="$ROOT/dist/잠자기방지.app/Contents/MacOS/lidguard"
fi
BIN="$LIDGUARD_BIN"
HOTSPOT="kwang’s18"

# Each SSID has its own router address in the fake world.
router_of() {
  case "$1" in
    "$HOTSPOT") echo 76:d5:e8:21:d9:64 ;;
    "dsms 5g") echo b0:38:6c:48:33:43 ;;
    Home) echo 11:11:11:11:11:11 ;;
    Office) echo 22:22:22:22:22:22 ;;
    KTX-Secure) echo 33:33:33:33:33:33 ;;
    KTX-Free) echo 44:44:44:44:44:44 ;;
    *) echo 99:99:99:99:99:99 ;;
  esac
}

# Fake networksetup.
#   $TMP/scan   on the air: "SSID<TAB>RSSI" per line
#   $TMP/dead   SSIDs that associate but have no internet
cat >"$TMP/networksetup" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$TMP/ns.log"
router_of() { case "\$1" in
  "$HOTSPOT") echo 76:d5:e8:21:d9:64 ;; "dsms 5g") echo b0:38:6c:48:33:43 ;;
  Home) echo 11:11:11:11:11:11 ;; Office) echo 22:22:22:22:22:22 ;;
  KTX-Secure) echo 33:33:33:33:33:33 ;; KTX-Free) echo 44:44:44:44:44:44 ;; *) echo 99:99:99:99:99:99 ;; esac; }
case "\$1" in
  -listallhardwareports) printf 'Hardware Port: Wi-Fi\nDevice: en0\n' ;;
  -listpreferredwirelessnetworks) printf 'Preferred networks on en0:\n\t$HOTSPOT\n\tdsms 5g\n\tHome\n\tOffice\n\tKTX-WiFi-Free\n\tKTX-Secure\n\tKTX-Free\n' ;;
  -getairportpower) cat "$TMP/power" ;;
  -setairportpower) if [ "\$3" = off ]; then echo "Wi-Fi Power (en0): Off" >"$TMP/power"; echo "" >"$TMP/sig"; echo down >"$TMP/http"; exit 0; fi
    echo "Wi-Fi Power (en0): On" >"$TMP/power"
    if [ -e "$TMP/autojoin" ]; then echo "en0 \$(router_of 'dsms 5g')" >"$TMP/sig"; echo ok >"$TMP/http"; fi ;;
  -setairportnetwork)
    if [ -e "$TMP/appears" ] && [ "\$3" != "$HOTSPOT" ]; then mv "$TMP/appears" "$TMP/instant"; fi
    if ! cut -f1 "$TMP/scan" | grep -qxF -- "\$3" && ! grep -qxF -- "\$3" "$TMP/instant" 2>/dev/null; then echo "Could not find network \$3."; exit 0; fi
    echo "en0 \$(router_of "\$3")" >"$TMP/sig"
    if grep -qxF -- "\$3" "$TMP/dead" 2>/dev/null; then echo down >"$TMP/http"; else echo ok >"$TMP/http"; fi
    # lands on the network but still reports an error (macOS auto-join racing)
    if grep -qxF -- "\$3" "$TMP/lies" 2>/dev/null; then echo "Failed to join network \$3."; echo "Error: -3900  The operation couldn’t be completed. tmpErr"; fi ;;
esac
EOF
cat >"$TMP/curl" <<EOF
#!/bin/bash
case "\$*" in *speed_download*) cat "$TMP/speed" 2>/dev/null || echo 2000000; exit 0 ;; esac
if [ -e "$TMP/flaky" ]; then
  n=\$(( \$(cat "$TMP/flaky" 2>/dev/null || echo 0) + 1 )); echo \$n >"$TMP/flaky"
  [ \$(( n % 2 )) = 1 ] && exit 7
fi
if [ "\$(cat "$TMP/http")" = ok ]; then echo '<HTML><HEAD><TITLE>Success</TITLE></HEAD></HTML>'; else exit 7; fi
EOF
chmod +x "$TMP/networksetup" "$TMP/curl"

net() {
  ${NETEXEC:-} env LIDGUARD_NET_DIR="$TMP" LIDGUARD_NETWORKSETUP="$TMP/networksetup" LIDGUARD_CURL="$TMP/curl" \
  LIDGUARD_FAKE_NET_SIG_FILE="$TMP/sig" LIDGUARD_FAKE_SCAN_FILE="$TMP/scan" LIDGUARD_FAKE_INSTANT_FILE="$TMP/instant" LIDGUARD_FAKE_NAMED_FILE="$TMP/named" \
  LIDGUARD_FAKE_CLAMSHELL="${LIDGUARD_FAKE_CLAMSHELL:-No}" LIDGUARD_FAKE_IDLE_SECONDS="${IDLE:-9999}" \
  LIDGUARD_NET_FLAP_LIMIT="${FLAP:-5}" LIDGUARD_NET_FLAP_WINDOW=60 LIDGUARD_NET_FLAP_FREEZE=60 \
  LIDGUARD_NET_POLL=1 LIDGUARD_NET_OFFLINE_POLL=1 LIDGUARD_NET_RECHECK=1 \
  LIDGUARD_NET_JOIN_WAIT=2 LIDGUARD_NET_SETTLE_WAIT=2 LIDGUARD_NET_GONE_MIN_SEEN=1 \
  LIDGUARD_NET_MOBILE_RETURN="${MRET:-0}" LIDGUARD_NET_MOBILE_BACKOFF="${MBACK:-2,4,8}" LIDGUARD_NET_AUTOJOIN_WAIT=2 LIDGUARD_NET_SCAN_EVERY=1 \
  LIDGUARD_NET_MIN_DWELL="${DWELL:-0}" LIDGUARD_NET_UPGRADE_BACKOFF="${UPBACK:-60}" \
  LIDGUARD_NET_BACKOFF="${BACKOFF:-1,1,1}" LIDGUARD_NET_COOLDOWN="${COOLDOWN:-30}" \
  "$BIN" --net "$@"
}
on() { echo "en0 $(router_of "$1")" >"$TMP/sig"; echo ok >"$TMP/http"; }
air() { : >"$TMP/scan"; while [ $# -gt 0 ]; do printf '%s\t%s\n' "$1" "$2" >>"$TMP/scan"; shift 2; done; }
offline() { echo down >"$TMP/http"; echo "" >"$TMP/sig"; }
reset() {
  [ -n "$W" ] && { kill "$W" 2>/dev/null; wait "$W" 2>/dev/null || true; W=""; }
  rm -f "$TMP"/net.* "$TMP"/net_* "$TMP/autojoin" "$TMP/dead" "$TMP/instant" "$TMP/named" "$TMP/appears" "$TMP/flaky" "$TMP/lies" "$TMP/speed"
  : >"$TMP/ns.log"
  echo "Wi-Fi Power (en0): On" >"$TMP/power"
  air "$HOTSPOT" -50 "dsms 5g" -60 SomeoneElse -40
  on "$HOTSPOT"
  net learn >/dev/null          # the hotspot's router is known
}
joins() { grep -c -- '-setairportnetwork' "$TMP/ns.log" || true; }
joined() { grep -- '-setairportnetwork' "$TMP/ns.log" | sed 's/^-setairportnetwork en0 //' || true; }
last_join() { joined | tail -1; }
no_unsaved() { if joined | grep -qx SomeoneElse; then echo "fail: joined an unsaved network" >&2; exit 1; fi; }
fail() { echo "fail: $*" >&2; tail -25 "$TMP/net.log" >&2 2>/dev/null; exit 1; }
wait_for() { for _ in $(seq 1 80); do eval "$1" && return 0; sleep 0.25; done; return 1; }
keeper() { NETEXEC=exec net watch >/dev/null & W=$!; }
stop_keeper() { kill "$W"; wait "$W" 2>/dev/null || true; W=""; }

# 1) on the hotspot, default ranking = hotspot only: nothing to do
reset
net status | grep -q "online=yes network=hotspot ssid=$HOTSPOT rank=1"
net auto | grep -q '^already'
net rank | grep -qx "1. $HOTSPOT"
[ "$(joins)" = 0 ]

# 2) ranking: saved networks only
net rank set Home Office "$HOTSPOT" | tr '\n' '|' | grep -q "1. Home|2. Office|3. $HOTSPOT|"
{ net rank set SomeoneElse || true; } | grep -q '^rank-failed'
net rank | head -1 | grep -qx "1. Home"

# 3) keeper on the hotspot (rank 3); Office (rank 2) on the air: moves up and lets the hotspot go
air "$HOTSPOT" -50 Office -60
keeper
wait_for '[ "$(last_join)" = Office ]' || fail "did not move up to Office"
grep -q "upgrade $HOTSPOT(rank 3) -> Office(rank 2)" "$TMP/net.log"
# ...Home (rank 1) appears: moves up again
air "$HOTSPOT" -50 Office -60 Home -55
wait_for '[ "$(last_join)" = Home ]' || fail "did not move up to Home"
# ...on the top: no further scans or joins
n=$(joins); sleep 2
[ "$(joins)" = "$n" ] || fail "switched away from rank 1"
stop_keeper

# 4) a better network seen only once (flicker) or weak: stay
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -85
keeper; sleep 3
[ "$(joins)" = 0 ] || fail "moved to a weak network"
stop_keeper

# 5) higher-ranked target has no internet: back to where we were, then wait
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -60; echo Office >"$TMP/dead"
UPBACK=60 keeper
wait_for 'grep -qs "upgrade to Office failed; not again for 60s" "$TMP/net.log"' || fail "no rollback"
[ "$(joined | tr '\n' '|')" = "Office|$HOTSPOT|" ] || fail "rollback order: $(joined | tr '\n' '|')"
net status | grep -q "network=hotspot"
n=$(joins); sleep 3
[ "$(joins)" = "$n" ] || fail "retried a failed upgrade too soon"
stop_keeper

# 6) launch is not a switch (move right after the scans), but after a move the
#    minimum stay holds even when a better network appears
reset
net rank set Home Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -60
DWELL=30 keeper
wait_for '[ "$(last_join)" = Office ]' || fail "launch blocked the first move"
air "$HOTSPOT" -50 Office -60 Home -50
n=$(joins); sleep 4
[ "$(joins)" = "$n" ] || fail "moved again inside the minimum stay"
grep -q "upgrade-scan .*higher=\[Home(" "$TMP/net.log" || fail "no upgrade-scan record"
grep -q "dwell-left=" "$TMP/net.log"
stop_keeper

# 7) offline: ranked networks on the air in rank order
reset
net rank set Home Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -70; offline
net auto | grep -q '^connected .*ssid=Office rank=2'
[ "$(joined)" = Office ]

# 8) offline, no ranked network on the air: an unranked saved Wi-Fi keeps us online,
#    then the hotspot (ranked) shows up and we move to it
reset
net rank set Office "$HOTSPOT" >/dev/null
air "dsms 5g" -60 SomeoneElse -40; offline
keeper
wait_for '[ "$(last_join)" = "dsms 5g" ]' || fail "did not fall back to saved Wi-Fi"
wait_for 'net status | grep -q "ssid=dsms 5g rank=-"' || fail "status after fallback"
air "dsms 5g" -60 "$HOTSPOT" -55
wait_for '[ "$(last_join)" = "$HOTSPOT" ]' || fail "did not return to the hotspot"
no_unsaved
stop_keeper

# 9) a held manual pick keeps a fair-signal higher network (-74) away, but a strong
#    steady one (-60) wins over the hold
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -74; on Office; net learn Office >/dev/null
net hotspot | grep -q '^connected .*network=hotspot'
net status | grep -q "pin=$HOTSPOT"
keeper; sleep 3
[ "$(last_join)" = "$HOTSPOT" ] || fail "left the hotspot for a fair-signal Office"
air "$HOTSPOT" -50 Office -60
wait_for '[ "$(last_join)" = Office ]' || fail "strong Office did not win over the hold"
stop_keeper

# 10) manual wifi: best ranked non-hotspot on the air; unsaved names refused
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -60 "dsms 5g" -50
net wifi | grep -q '^connected .*ssid=Office'
net wifi "dsms 5g" | grep -q '^connected .*ssid=dsms 5g'
{ net wifi SomeoneElse || true; } | grep -q '^failed'
no_unsaved

# 11) Wi-Fi power off: macOS auto-join that gets online is accepted
reset
echo "Wi-Fi Power (en0): Off" >"$TMP/power"; offline; touch "$TMP/autojoin"
net auto | grep -q '^connected'
[ "$(joins)" = 0 ]
grep -q "auto-join online after power on" "$TMP/net.log"

# 12) nothing on the air: backoff, then cool down
reset
offline; : >"$TMP/scan"
BACKOFF=1,1,1 COOLDOWN=60 keeper
for _ in $(seq 1 60); do grep -qs "nothing worked after 3 attempts; next try in 60s" "$TMP/net.log" && break; sleep 0.5; done
grep -q "nothing worked after 3 attempts; next try in 60s" "$TMP/net.log" || fail "no cooldown"
grep -q "wifi off/on reason=offline attempt=2" "$TMP/net.log" || fail "no Wi-Fi restart"
joined | grep -qxF "$HOTSPOT" || fail "unseen hotspot never tried"
n=$(joins); sleep 2
[ "$(joins)" = "$n" ] || fail "tried during cooldown"
stop_keeper

# 13) one keeper per Mac
reset
keeper; sleep 0.5
net watch | grep -q already-running
net status | grep -q "keeper=running"
stop_keeper

# 14) another working route (not Wi-Fi) is left alone
reset
echo "en5 33:33:33:33:33:33" >"$TMP/sig"
net auto | grep -q '^already .*network=not-on-wifi'
[ "$(joins)" = 0 ]

# 15) 1.9.0/1.9.1 hotspot router file is still understood
reset
rm -f "$TMP/net_routers"; echo 76:d5:e8:21:d9:64 >"$TMP/net_known_routers"
net status | grep -q "ssid=$HOTSPOT"

# 16) a higher-ranked network with only a fair signal (-76) never replaces a working one
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -76
keeper; sleep 4
[ "$(joins)" = 0 ] || fail "left a working hotspot for a fair-signal Office"
grep -q "upgrade-scan .*higher=\[Office(-76)\] need>=-72dBm hits=-/3" "$TMP/net.log" || fail "weak signal not recorded"
stop_keeper

# 16b) a fair signal (-68) that every other scan misses still gets there
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50
keeper
( for _ in $(seq 1 20); do air "$HOTSPOT" -50 Office -68; sleep 1.2; air "$HOTSPOT" -50; sleep 1.2; done ) & F=$!
wait_for '[ "$(last_join)" = Office ]' || { kill "$F"; fail "intermittent Office never reached"; }
kill "$F" 2>/dev/null; wait "$F" 2>/dev/null || true
grep -q "hits=Office:1/2" "$TMP/net.log" || fail "fair signal should need two sightings"
stop_keeper

# 16c) a strong signal needs one sighting
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -50
keeper
wait_for '[ "$(last_join)" = Office ]' || fail "strong Office not joined"
grep -q "hits=Office:1/1" "$TMP/net.log" || fail "strong signal should need one sighting"
stop_keeper

# 16d) on the hotspot, a network the general scan leaves out is found by name
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50; printf 'Office\t-40\n' >"$TMP/named"
keeper
wait_for '[ "$(last_join)" = Office ]' || fail "Office not found by name"
stop_keeper

# 16e) away from every registered Wi-Fi, three of them unseen: the hotspot is
#      still asked for by name and goes before a saved-only network
reset
net rank set Home Office "dsms 5g" "$HOTSPOT" >/dev/null
printf '%s\n' "$HOTSPOT" >"$TMP/instant"
air KTX-WiFi-Free -50; offline
net auto | grep -q '^connected .*network=hotspot'
[ "$(joined | head -1)" = "$HOTSPOT" ] || fail "hotspot not first: $(joined | tr '\n' '|')"
grep -q "found $HOTSPOT by name" "$TMP/net.log" || fail "hotspot not asked for by name"

# 16f) the hotspot appears while another network is being tried: taken at once
reset
net rank set "$HOTSPOT" >/dev/null
air KTX-WiFi-Free -50; offline; echo KTX-WiFi-Free >"$TMP/dead"
# (the fake adds it to the answers by name when the other network is joined)
echo "$HOTSPOT" >"$TMP/appears"
net auto | grep -q '^connected .*network=hotspot' || fail "did not take the hotspot"
[ "$(joined | tr '\n' '|')" = "$HOTSPOT|KTX-WiFi-Free|$HOTSPOT|" ] || fail "wrong order: $(joined | tr '\n' '|')"
grep -q "appeared after KTX-WiFi-Free" "$TMP/net.log" || fail "no appearance record"

# 17) offline: a weak higher-ranked Wi-Fi (-82) comes after the hotspot, which
#     is not in the general scan but answers by name (Instant Hotspot)
reset
net rank set DongShin "$HOTSPOT" >/dev/null 2>&1 || true
printf '%s\n' "$HOTSPOT" >"$TMP/instant"
air "dsms 5g" -82; offline
net rank set "dsms 5g" "$HOTSPOT" >/dev/null
net auto | grep -q '^connected .*network=hotspot'
[ "$(joined | head -1)" = "$HOTSPOT" ] || fail "weak Wi-Fi tried before the hotspot: $(joined | tr '\n' '|')"
grep -q "found $HOTSPOT by name" "$TMP/net.log"

# 18) manual hotspot by name although no scan sees it
reset
air "dsms 5g" -50; on "dsms 5g"; printf '%s\n' "$HOTSPOT" >"$TMP/instant"
net hotspot | grep -q '^connected .*network=hotspot'

# 19) the user picks a network by hand (lid open, input just now): held, and an
#     unsteady connection on it is not taken away
reset
net rank set "dsms 5g" "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 "dsms 5g" -74; on "dsms 5g"; net learn "dsms 5g" >/dev/null; on "$HOTSPOT"
IDLE=5 keeper; sleep 2
on "dsms 5g"; touch "$TMP/flaky"   # hand-picked, internet drops now and then
wait_for 'grep -qs "user switch to dsms 5g (lid open, input 5s ago): holding it" "$TMP/net.log"' || fail "user switch not held"
wait_for '[ "$(grep -c "unstable: probe failed" "$TMP/net.log")" -ge 2 ]' || fail "drops not noticed"
sleep 2
[ "$(joins)" = 0 ] || fail "took away a hand-picked network"
stop_keeper

# 20) flapping: too many network changes freeze ranking moves
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -50; on Office; net learn Office >/dev/null
FLAP=2 keeper; sleep 2
on "$HOTSPOT"; sleep 2; on Office; sleep 2
wait_for 'grep -qs "network changes in 60s: no ranking moves" "$TMP/net.log"' || fail "no flap freeze"
stop_keeper

# 21) the network that just lost the internet is tried last
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -50; on Office; net learn Office >/dev/null
keeper; sleep 2
echo down >"$TMP/http"             # Office stays associated but the internet is gone
wait_for '[ "$(last_join)" = "$HOTSPOT" ]' || fail "did not leave the dead network"
[ "$(joined | head -1)" = "$HOTSPOT" ] || fail "retried the dead network first"
stop_keeper

# 22) lid closed, nothing found: user-activity pulse, then a Wi-Fi restart
#     (macOS auto-joins the hotspot right after power on)
reset
offline; : >"$TMP/scan"; touch "$TMP/autojoin"
LIDGUARD_FAKE_CLAMSHELL=Yes BACKOFF=1,1,1,1 keeper
wait_for 'grep -qs "auto-join online after power on" "$TMP/net.log"' || fail "no recovery by Wi-Fi restart"
grep -q "user-activity pulse" "$TMP/net.log"
grep -q "offline attempt=1 lid=closed scan=0 hotspot=no" "$TMP/net.log"
grep -q "wifi off/on reason=offline attempt=2" "$TMP/net.log"
stop_keeper

# 23) macOS moves on its own (lid closed, nobody at the Mac): not held, and
#     ranking brings it back to the higher network once it is steady
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -50; on Office; net learn Office >/dev/null
LIDGUARD_FAKE_CLAMSHELL=Yes keeper; sleep 2
on "$HOTSPOT"                      # macOS auto-join
wait_for 'grep -qs "macOS switched to $HOTSPOT (lid closed, input 9999s ago): not held" "$TMP/net.log"' || fail "macOS switch misread"
net status | grep -vq "pin=" || fail "macOS switch was pinned"
wait_for '[ "$(last_join)" = Office ]' || fail "did not move back to Office"
stop_keeper

# 24) lid open but nobody touched the Mac: also macOS, not held
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -50; on Office; net learn Office >/dev/null
IDLE=600 keeper; sleep 2
on "$HOTSPOT"
wait_for 'grep -qs "macOS switched to $HOTSPOT (lid open, input 600s ago): not held" "$TMP/net.log"' || fail "idle switch held"
stop_keeper

# 25) macOS moves to a weak church Wi-Fi whose internet keeps dropping: back to the hotspot
reset
net rank set "dsms 5g" "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 "dsms 5g" -80; on "dsms 5g"; net learn "dsms 5g" >/dev/null; on "$HOTSPOT"
keeper; sleep 3
[ "$(joins)" = 0 ] || fail "moved to a weak higher-ranked Wi-Fi"
on "dsms 5g"; touch "$TMP/flaky"   # macOS auto-join, nobody at the Mac
wait_for 'grep -qs "macOS switched to dsms 5g" "$TMP/net.log"' || fail "macOS switch not seen"
wait_for '[ "$(last_join)" = "$HOTSPOT" ]' || fail "not rescued to the hotspot"
grep -q "unstable on dsms 5g (2 drops in 300s): trying \[$HOTSPOT\]" "$TMP/net.log"
stop_keeper

# 26) the upgrade join reports -3900 but lands on the higher network with internet:
#     success, no rollback, no second join that would cut it
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -45; on Office; net learn Office >/dev/null; on "$HOTSPOT"
echo Office >"$TMP/lies"
keeper
wait_for 'grep -qs "join of Office reported an error but the Mac is on it with internet" "$TMP/net.log"' || fail "error join not accepted"
sleep 3
[ "$(joins)" = 1 ] || fail "joined again after a join that landed: $(joined | tr '\n' ,)"
grep -q "upgrade-rollback" "$TMP/net.log" && fail "rolled back from a working network"
net status | grep -q "ssid=Office" || fail "not on Office"
stop_keeper

# 27) offline recovery: the first candidate reports an error but the Mac is online
#     on it: no further candidates are tried
reset
net rank set "dsms 5g" "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 "dsms 5g" -50; on "dsms 5g"; net learn "dsms 5g" >/dev/null
echo "dsms 5g" >"$TMP/lies"; offline
keeper
wait_for 'grep -qs "join of dsms 5g reported an error but the Mac is on it" "$TMP/net.log"' || fail "offline error join not accepted"
sleep 3
[ "$(joins)" = 1 ] || fail "kept joining after landing: $(joined | tr '\n' ,)"
stop_keeper

# Train Wi-Fi: KTX-Secure > hotspot > KTX-Free, both KTX networks marked as moving.
ktx() {
  reset
  net rank set KTX-Secure "$HOTSPOT" KTX-Free >/dev/null
  net mobile set KTX-Secure KTX-Free >/dev/null
  for n in KTX-Secure KTX-Free; do on "$n"; net learn "$n" >/dev/null; done
}

# 28) leave fast: one failed internet check on the train Wi-Fi -> hotspot at once
ktx
air KTX-Secure -55 "$HOTSPOT" -50; on KTX-Secure
keeper; sleep 2
echo down >"$TMP/http"            # the train switches access points
wait_for '[ "$(last_join)" = "$HOTSPOT" ]' || fail "did not leave KTX for the hotspot"
grep -q "join ssid=KTX-Secure" "$TMP/net.log" && fail "retried the failing train Wi-Fi first"
stop_keeper

# 29) return slowly: strong for the whole wait, then a speed check
ktx
air KTX-Secure -55 "$HOTSPOT" -50; on "$HOTSPOT"
MRET=4 keeper
wait_for 'grep -qs "KTX-Secure strong for" "$TMP/net.log"' || fail "no return wait"
[ "$(joins)" = 0 ] || fail "returned before the wait"
wait_for '[ "$(last_join)" = KTX-Secure ]' || fail "did not return after the wait"
wait_for 'grep -qs "speed on KTX-Secure: 16000 kbit/s" "$TMP/net.log"' || fail "no speed check"
stop_keeper

# 30) too slow after joining: straight back to the hotspot, then rest
ktx
air KTX-Secure -55 "$HOTSPOT" -50; on "$HOTSPOT"; echo 50000 >"$TMP/speed"
keeper
wait_for 'grep -qs "KTX-Secure failed (slow), 1 in a row: not tried for 2s" "$TMP/net.log"' || fail "slow not caught"
wait_for '[ "$(last_join)" = "$HOTSPOT" ]' || fail "not back on the hotspot"
stop_keeper

# 31) got off the train: gone from the scans -> not tried, even when seen weak;
#     tried again only once strong
ktx
air KTX-Secure -55 "$HOTSPOT" -50; on "$HOTSPOT"
MRET=600 keeper; sleep 2
air "$HOTSPOT" -50 Elsewhere -60
wait_for 'grep -qs "KTX-Secure not in 2 scans: left behind" "$TMP/net.log"' || fail "leaving not noticed"
air "$HOTSPOT" -50 KTX-Secure -80; echo KTX-Secure >"$TMP/instant"
offline
sleep 4
joined | grep -qx KTX-Secure && fail "tried a train Wi-Fi left behind"
air "$HOTSPOT" -50 KTX-Secure -50
wait_for 'grep -qs "KTX-Secure seen strong again" "$TMP/net.log"' || fail "not allowed again when strong"
stop_keeper

# 32) failures in a row: longer and longer rests
ktx
air KTX-Secure -55; echo KTX-Secure >"$TMP/dead"; on KTX-Secure
COOLDOWN=1 MBACK=1,3 keeper; sleep 1; offline
wait_for 'grep -qs "KTX-Secure failed (no internet), 2 in a row: not tried for 3s" "$TMP/net.log"' || fail "no growing rest"
stop_keeper

echo "net tests passed"
