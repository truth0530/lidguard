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
HOTSPOT="Example’s Phone"

# Each SSID has its own router address in the fake world.
router_of() {
  case "$1" in
    "$HOTSPOT") echo 02:00:00:00:00:01 ;;
    "Cafe 5G") echo 02:00:00:00:00:02 ;;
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
  "$HOTSPOT") echo 02:00:00:00:00:01 ;; "Cafe 5G") echo 02:00:00:00:00:02 ;;
  Home) echo 11:11:11:11:11:11 ;; Office) echo 22:22:22:22:22:22 ;;
  KTX-Secure) echo 33:33:33:33:33:33 ;; KTX-Free) echo 44:44:44:44:44:44 ;; *) echo 99:99:99:99:99:99 ;; esac; }
case "\$1" in
  -listallhardwareports) printf 'Hardware Port: Wi-Fi\nDevice: en0\n' ;;
  -listpreferredwirelessnetworks)
    if [ -e "$TMP/link-on-scan" ]; then touch "$TMP/link"; fi
    printf 'Preferred networks on en0:\n\tCampus\n\t$HOTSPOT\n\tCafe 5G\n\tHome\n\tOffice\n\tKTX-WiFi-Free\n\tKTX-Secure\n\tKTX-Free\n' ;;
  -getairportpower) cat "$TMP/power" ;;
  -setairportpower) if [ "\$3" = off ]; then echo "Wi-Fi Power (en0): Off" >"$TMP/power"; echo "" >"$TMP/sig"; echo down >"$TMP/http"; exit 0; fi
    echo "Wi-Fi Power (en0): On" >"$TMP/power"
    if [ -e "$TMP/autojoin" ]; then echo "en0 \$(router_of 'Cafe 5G')" >"$TMP/sig"; echo ok >"$TMP/http"; fi ;;
  -setairportnetwork)
    if [ -s "$TMP/once" ] && [ "\$3" = "\$(cat "$TMP/once")" ]; then
      : >"$TMP/once"; echo "Failed to join network \$3."; echo "Error: -3900  The operation couldn’t be completed. tmpErr"; exit 0
    fi
    if [ -s "$TMP/once-missing" ] && [ "\$3" = "\$(cat "$TMP/once-missing")" ]; then
      : >"$TMP/once-missing"; echo "Could not find network \$3."; exit 0
    fi
    if [ -s "$TMP/always" ] && [ "\$3" = "\$(cat "$TMP/always")" ]; then
      echo "Failed to join network \$3."; echo "Error: -3900  The operation couldn’t be completed. tmpErr"; exit 0
    fi
    if [ -e "$TMP/transient" ] && [ "\$3" = "Cafe 5G" ]; then
      echo "Failed to join network \$3. Error: -3900 tmpErr"; exit 0
    fi
    if [ -e "$TMP/third" ] && [ "\$3" = "$HOTSPOT" ]; then
      echo "en0 \$(router_of Office)" >"$TMP/sig"; echo down >"$TMP/http"
      echo "Failed to join network \$3."; exit 0
    fi
    if [ -e "$TMP/stay" ]; then exit 0; fi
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
case "\$*" in *cp.cloudflare.com/generate_204*)
  echo fallback >>"$TMP/probes"
  cat "$TMP/secondary" 2>/dev/null || exit 7
  exit 0 ;;
esac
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
  LIDGUARD_NET_HOTSPOT_SETTLE="${HOTSETTLE:-0}" LIDGUARD_NET_HOTSPOT_GRACE="${GRACE:-0}" LIDGUARD_FAKE_LINK_FILE="$TMP/link" LIDGUARD_NET_CYCLE_EVERY="${CYCLE:-300}" \
  LIDGUARD_NET_TRANSIENT_RETRY=2 LIDGUARD_NET_INSTANT_WAIT="${INSTANT_WAIT:-2}" LIDGUARD_NET_JOIN_WAIT=2 LIDGUARD_NET_SETTLE_WAIT=2 LIDGUARD_NET_GONE_MIN_SEEN=1 \
  LIDGUARD_NET_MOBILE_RETURN="${MRET:-0}" LIDGUARD_NET_MOBILE_BACKOFF="${MBACK:-2,4,8}" LIDGUARD_NET_AUTOJOIN_WAIT=2 LIDGUARD_NET_SCAN_EVERY=1 \
  LIDGUARD_NET_JOIN_QUIET_MS="${QUIET_MS:-0}" \
  LIDGUARD_NET_MIN_DWELL="${DWELL:-0}" LIDGUARD_NET_UPGRADE_BACKOFF="${UPBACK:-60}" LIDGUARD_NET_UPGRADE_FAST_RETRY="${FASTRETRY:-2}" \
  LIDGUARD_NET_BACKOFF="${BACKOFF:-1,1,1}" LIDGUARD_NET_COOLDOWN="${COOLDOWN:-30}" \
  "$BIN" --net "$@"
}
on() { echo "en0 $(router_of "$1")" >"$TMP/sig"; echo ok >"$TMP/http"; }
air() { : >"$TMP/scan"; while [ $# -gt 0 ]; do printf '%s\t%s\n' "$1" "$2" >>"$TMP/scan"; shift 2; done; }
offline() { echo down >"$TMP/http"; echo "" >"$TMP/sig"; }
reset() {
  [ -n "$W" ] && { kill "$W" 2>/dev/null; wait "$W" 2>/dev/null || true; W=""; }
  rm -f "$TMP"/net.* "$TMP"/net_* "$TMP/autojoin" "$TMP/dead" "$TMP/instant" "$TMP/named" "$TMP/appears" "$TMP/flaky" "$TMP/lies" "$TMP/once" "$TMP/once-missing" "$TMP/always" "$TMP/speed" "$TMP/link" "$TMP/link-on-scan" "$TMP/secondary" "$TMP/probes"
  printf '%s\n' "$HOTSPOT" >"$TMP/net_hotspot_ssid"
  : >"$TMP/ns.log"
  echo "Wi-Fi Power (en0): On" >"$TMP/power"
  air "$HOTSPOT" -50 "Cafe 5G" -60 SomeoneElse -40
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

# Taking a Wi-Fi off the ranking also stops it being tried as a fallback,
# and putting it back allows it again.
rm -f "$TMP/net_no_fallback"
net rank set Home Office "$HOTSPOT" >/dev/null
net rank set Home "$HOTSPOT" >/dev/null
grep -qx Office "$TMP/net_no_fallback" || fail "removed Wi-Fi not excluded from fallback"
if grep -qx "$HOTSPOT" "$TMP/net_no_fallback"; then fail "hotspot excluded"; fi
net rank set Home Office "$HOTSPOT" >/dev/null
if grep -qx Office "$TMP/net_no_fallback" 2>/dev/null; then fail "re-added Wi-Fi still excluded"; fi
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
air "Cafe 5G" -60 SomeoneElse -40; offline
keeper
wait_for '[ "$(last_join)" = "Cafe 5G" ]' || fail "did not fall back to saved Wi-Fi"
wait_for 'net status | grep -q "ssid=Cafe 5G rank=-"' || fail "status after fallback"
air "Cafe 5G" -60 "$HOTSPOT" -55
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
air "$HOTSPOT" -50 Office -60 "Cafe 5G" -50
net wifi | grep -q '^connected .*ssid=Office'
net wifi "Cafe 5G" | grep -q '^connected .*ssid=Cafe 5G'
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
rm -f "$TMP/net_routers"; echo 02:00:00:00:00:01 >"$TMP/net_known_routers"
net status | grep -q "ssid=$HOTSPOT"

# 15b) Prefer an explicit local name. Infer a legacy name only if unique.
reset
rm "$TMP/net_hotspot_ssid"
[ -z "$(net rank)" ] || fail "ranking has a default name"
router_of "$HOTSPOT" >"$TMP/net_known_routers"
net rank | grep -qx "1. $HOTSPOT"
router_of Home >>"$TMP/net_known_routers"
printf '%s\tHome\n' "$(router_of Home)" >>"$TMP/net_routers"
[ -z "$(net rank)" ] || fail "ranking has a default name"
echo 'Custom Phone' >"$TMP/net_hotspot_ssid"
net rank | grep -qx '1. Custom Phone'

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
net rank set Home Office "Cafe 5G" "$HOTSPOT" >/dev/null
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

# 16g) an unranked Wi-Fi in use (lid open, real input) is kept although the hotspot is near
reset
air "$HOTSPOT" -50 Office -50; on Office; net learn Office >/dev/null
IDLE=1 keeper
wait_for 'grep -qs "keeping Office (in use)" "$TMP/net.log"' || fail "not kept"
sleep 3
[ "$(joins)" = 0 ] || fail "left a kept network: $(joined | tr '\n' '|')"
# ...and forgotten once it drops: the hotspot takes over
air "$HOTSPOT" -50; offline
wait_for '[ "$(last_join)" = "$HOTSPOT" ]' || fail "no hotspot after the kept network died"
grep -q "no longer keeping Office" "$TMP/net.log" || fail "keep not dropped"
stop_keeper

# 16h) joined in the bag (lid closed): not kept, the phone wins
reset
air "$HOTSPOT" -50 Office -50; on Office; net learn Office >/dev/null
LIDGUARD_FAKE_CLAMSHELL=Yes IDLE=1 keeper
wait_for '[ "$(last_join)" = "$HOTSPOT" ]' || fail "kept a network nobody used"
stop_keeper

# 16i) keep by command holds with the lid closed; a strong ranked Wi-Fi still wins
reset
net rank set Home "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -50; on Office; net learn Office >/dev/null
net keep Office | grep -qx "keep Office"
LIDGUARD_FAKE_CLAMSHELL=Yes keeper
sleep 4
[ "$(joins)" = 0 ] || fail "left a network kept by command"
air "$HOTSPOT" -50 Office -50 Home -50
wait_for '[ "$(last_join)" = Home ]' || fail "ranked Home did not win over keep"
stop_keeper

# 16j) asking for the hotspot forgets the kept network
reset
air "$HOTSPOT" -50 Office -50; on Office; net learn Office >/dev/null
net keep >/dev/null
net status | grep -q "keep=Office"
net hotspot >/dev/null
net status | grep -q "keep=" && fail "keep survived a hotspot request"

# 16k) by voice: a numbered list, connect by number, and the result
reset
air "$HOTSPOT" -50 Office -55 Elsewhere -60
printf 'CafeFree\t-65\topen\n' >>"$TMP/scan"
export LIDGUARD_NET_CONNECT_DELAY=0 LIDGUARD_NET_CONNECT_TIMEOUT=4
keeper; sleep 0.5
net list >"$TMP/list.out" || fail "list failed: $(cat "$TMP/list.out")"
grep -q "^2. Office · .*저장됨" "$TMP/list.out" || fail "list: $(cat "$TMP/list.out")"
grep -q "Elsewhere · .*암호 필요" "$TMP/list.out" || fail "no password mark"
grep -q "CafeFree · .*열림" "$TMP/list.out" || fail "no open mark"
net connect 2 | grep -q "Office" || fail "connect not accepted"
wait_for 'net result | grep -q "성공: Office"' || fail "result: $(net result)"
net status | grep -q "ssid=Office"
net status | grep -q "keep=Office" || fail "asked network not kept"

# 16l) a network without internet: back to the previous Wi-Fi
echo CafeFree >"$TMP/dead"
net connect CafeFree >/dev/null
wait_for 'net result | grep -q "실패: CafeFree.*Office(으)로 돌아왔습니다"' || fail "no return: $(net result)"
net status | grep -q "online=yes .*ssid=Office"
grep -q -- "-removepreferredwirelessnetwork en0 CafeFree" "$TMP/ns.log" || fail "open network not forgotten"

# 16m) previous one is gone too: the hotspot
echo CafeFree >"$TMP/dead"; air "$HOTSPOT" -50; printf 'CafeFree\t-65\topen\n' >>"$TMP/scan"
net connect CafeFree >/dev/null
wait_for 'net result | grep -q "실패: CafeFree.*$HOTSPOT(으)로 돌아왔습니다"' || fail "no hotspot: $(net result)"

# 16n) a protected network that is not saved is refused
air "$HOTSPOT" -50 Elsewhere -60
{ net connect Elsewhere || true; } | grep -q "connect-failed" || fail "joined a protected unsaved network"
no_unsaved
stop_keeper
unset LIDGUARD_NET_CONNECT_DELAY LIDGUARD_NET_CONNECT_TIMEOUT

# 16o) no app running: says so
reset
{ LIDGUARD_NET_REPLY_WAIT=2 net list || true; } | grep -q "list-failed" || fail "no timeout message"

# 17) offline: a weak higher-ranked Wi-Fi (-82) comes after the hotspot, which
#     is not in the general scan but answers by name (Instant Hotspot)
reset
net rank set Campus "$HOTSPOT" >/dev/null 2>&1 || true
printf '%s\n' "$HOTSPOT" >"$TMP/instant"
air "Cafe 5G" -82; offline
net rank set "Cafe 5G" "$HOTSPOT" >/dev/null
net auto | grep -q '^connected .*network=hotspot'
[ "$(joined | head -1)" = "$HOTSPOT" ] || fail "weak Wi-Fi tried before the hotspot: $(joined | tr '\n' '|')"
grep -q "found $HOTSPOT by name" "$TMP/net.log"

# 18) manual hotspot by name although no scan sees it
reset
air "Cafe 5G" -50; on "Cafe 5G"; printf '%s\n' "$HOTSPOT" >"$TMP/instant"
net hotspot | grep -q '^connected .*network=hotspot'

# 19) the user picks a network by hand (lid open, input just now): held, and an
#     unsteady connection on it is not taken away
reset
net rank set "Cafe 5G" "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 "Cafe 5G" -74; on "Cafe 5G"; net learn "Cafe 5G" >/dev/null; on "$HOTSPOT"
IDLE=5 keeper; sleep 2
on "Cafe 5G"; touch "$TMP/flaky"   # hand-picked, internet drops now and then
wait_for 'grep -qs "user switch to Cafe 5G (lid open, input 5s ago): holding it" "$TMP/net.log"' || fail "user switch not held"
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
net rank set "Cafe 5G" "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 "Cafe 5G" -80; on "Cafe 5G"; net learn "Cafe 5G" >/dev/null; on "$HOTSPOT"
keeper; sleep 3
[ "$(joins)" = 0 ] || fail "moved to a weak higher-ranked Wi-Fi"
on "Cafe 5G"; touch "$TMP/flaky"   # macOS auto-join, nobody at the Mac
wait_for 'grep -qs "macOS switched to Cafe 5G" "$TMP/net.log"' || fail "macOS switch not seen"
wait_for '[ "$(last_join)" = "$HOTSPOT" ]' || fail "not rescued to the hotspot"
grep -q "unstable on Cafe 5G (2 drops in 300s): trying \[$HOTSPOT\]" "$TMP/net.log"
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
net rank set "Cafe 5G" "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 "Cafe 5G" -50; on "Cafe 5G"; net learn "Cafe 5G" >/dev/null
echo "Cafe 5G" >"$TMP/lies"; offline
keeper
wait_for 'grep -qs "join of Cafe 5G reported an error but the Mac is on it" "$TMP/net.log"' || fail "offline error join not accepted"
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

# 33) The phone is asleep. Weak saved networks must not consume the recovery
#     loop, including a weak direct-only answer from a higher-ranked SSID.
reset
net rank set Office "$HOTSPOT" >/dev/null
air "Cafe 5G" -76 KTX-WiFi-Free -66; offline
printf 'Office\t-81\n' >"$TMP/named"
if net auto >/dev/null; then fail "accepted weak Wi-Fi"; fi
[ "$(joined)" = "$HOTSPOT" ] || fail "weak fallback: $(joined)"
net wifi "Cafe 5G" | grep -q '^connected' || fail "manual Wi-Fi blocked"

# 34) A weak but temporarily online auto-join. The phone is visible only
#     by name. Even with a 90 s dwell, move as soon as it appears.
reset
net rank set Office "$HOTSPOT" >/dev/null
air "Cafe 5G" -60; offline
DWELL=90 keeper
wait_for 'net status | grep -q "ssid=Cafe 5G rank=-"' || fail "strong fallback missing"
air "Cafe 5G" -80
printf '%s\t-47\n' "$HOTSPOT" >"$TMP/named"
echo "$HOTSPOT" >"$TMP/instant"
wait_for 'net status | grep -q "network=hotspot"' || fail "phone hidden by weak online fallback"
grep -q "hotspot found by name on unranked" "$TMP/net.log" || fail "no named check"
stop_keeper

# 35) Skip exclusions even if strong, and try at most one strong fallback.
reset
air Office -40 Home -56 "Cafe 5G" -65; offline
echo Office >"$TMP/net_no_fallback"; echo Home >"$TMP/dead"
if net auto >/dev/null; then fail "tried another fallback"; fi
[ "$(joined | tr '\n' '|')" = "$HOTSPOT|Home|" ] || fail "fallback order: $(joined)"

# 36) General scan unavailable: do not assume every saved SSID is present.
reset
net rank set Office Home "$HOTSPOT" >/dev/null
rm -f "$TMP/scan"; offline; echo "$HOTSPOT" >"$TMP/instant"
net auto | grep -q '^connected .*network=hotspot'
[ "$(joined)" = "$HOTSPOT" ] || fail "blind joins before phone"

# 37) Same hotspot and route, HTTP temporarily down. Let macOS finish
#     without a scan or a command that would tear down the association.
reset
echo down >"$TMP/http"
LIDGUARD_FAKE_CLAMSHELL=Yes GRACE=5 keeper
wait_for 'grep -qs "waiting 5s for macOS" "$TMP/net.log"' || fail "no hotspot grace"
echo ok >"$TMP/http"
wait_for 'grep -qs "state online=yes network=hotspot" "$TMP/net.log"' || fail "missed spontaneous recovery"
[ "$(joins)" = 0 ] || fail "interrupted hotspot"
if grep -q "offline attempt=" "$TMP/net.log"; then fail "scanned during grace"; fi
stop_keeper

# 38) Association starts during candidate discovery, before DHCP.
reset
offline; touch "$TMP/link-on-scan"
keeper
wait_for 'grep -qs "link or route changed" "$TMP/net.log"' || fail "new link ignored"
on "$HOTSPOT"
wait_for 'grep -qs "online before trying" "$TMP/net.log"' || fail "did not accept macOS join"
[ "$(joins)" = 0 ] || fail "rejoined after macOS"
stop_keeper

# 38b) The OS has already associated before Recovery is constructed, but
# DHCP hasn't completed. A directed join here used to tear down the link.
reset
net rank set Home "$HOTSPOT" >/dev/null
air Home -42; offline; touch "$TMP/link"
LIDGUARD_FAKE_CLAMSHELL=Yes keeper
wait_for 'grep -qs "link or route already present" "$TMP/net.log"' || fail "missed pre-existing link"
on Home
wait_for 'grep -qs "online before trying Home" "$TMP/net.log"' || fail "did not accept DHCP completion"
[ "$(joins)" = 0 ] || fail "duplicate join during DHCP"
stop_keeper

# 38c) A route is already there, but the first DNS/HTTPS probes fail.
reset
net rank set Home "$HOTSPOT" >/dev/null
air Home -42; on Home; net learn Home >/dev/null; echo down >"$TMP/http"
keeper
wait_for 'grep -qs "link or route already present" "$TMP/net.log"' || fail "missed pending internet"
echo ok >"$TMP/http"
wait_for 'grep -qs "online before trying" "$TMP/net.log"' || fail "did not accept internet recovery"
[ "$(joins)" = 0 ] || fail "duplicate join with route present"
stop_keeper

# 38d) Link publication lags the scan. Do not press Settings or try an SSID.
reset
offline; air "$HOTSPOT" -45; net instant on >/dev/null
QUIET_MS=1500 LIDGUARD_FAKE_AX=pressed keeper
wait_for 'grep -qs "checking for macOS auto-join" "$TMP/net.log"' || fail "no final link check"
touch "$TMP/link"
wait_for 'grep -qs "link or route changed" "$TMP/net.log"' || fail "late association missed"
on "$HOTSPOT"
wait_for 'grep -qs "online before trying" "$TMP/net.log"' || fail "late join ignored"
[ "$(joins)" = 0 ] || fail "SSID interrupted late join"
if grep -q 'result=pressed' "$TMP/net.log"; then fail "Settings interrupted late join"; fi
stop_keeper

# 38e) An indefinitely stalled association must not block recovery forever.
reset
offline; touch "$TMP/link"; air "$HOTSPOT" -45
keeper
wait_for 'grep -qs "joined .* online" "$TMP/net.log"' || fail "stalled link blocked recovery"
grep -q "auto-join wait expired" "$TMP/net.log" || fail "unbounded or missing deadline"
[ "$(joins)" = 1 ] || fail "unexpected joins after deadline"
stop_keeper

# 39) Scans work but the phone is absent. Retry the directed scan,
#     avoid repeated blind commands, and resume immediately when it appears.
reset
offline; air SomeoneElse -39
GRACE=1 keeper
wait_for 'grep -qs "wifi restart skipped: scan" "$TMP/net.log"' || fail "restart guard not reached"
[ "$(joins)" = 1 ] || fail "repeated blind join"
if grep -q -- "-setairportpower" "$TMP/ns.log"; then fail "cycled a working radio"; fi
echo "$HOTSPOT" >"$TMP/instant"
wait_for 'grep -qs "joined .* online" "$TMP/net.log"' || fail "missed returning phone"
[ "$(joins)" = 2 ] || fail "unexpected phone joins"
stop_keeper

# 40) No scan results, no route, but Wi-Fi is associated. Even after
#     repeated failures do not switch off the radio during DHCP.
reset
offline; air; touch "$TMP/link"
keeper
wait_for 'grep -qs "wifi restart skipped: online" "$TMP/net.log"' || fail "link not protected"
if grep -q -- "-setairportpower" "$TMP/ns.log"; then fail "cycled during DHCP"; fi
stop_keeper

# 41) Even with the time limit disabled, restart at most once per outage.
reset
offline; air
CYCLE=0 BACKOFF=1,1,1,1 keeper
wait_for 'grep -qs "nothing worked after 4" "$TMP/net.log"' || fail "no cooldown"
[ "$(grep -c -- "-setairportpower en0 off" "$TMP/ns.log")" = 1 ] || fail "repeated radio restart"
stop_keeper

# 42) Failed explicit hotspot request while a saved Wi-Fi still works.
#     Do not claim success or pin the wrong network.
reset
air "Cafe 5G" -78; on "Cafe 5G"; net learn "Cafe 5G" >/dev/null
if net hotspot >"$TMP/result"; then fail "wrong network accepted as hotspot"; fi
grep -q '^failed .*ssid=Cafe 5G' "$TMP/result" || fail "missing actual Wi-Fi"
[ ! -e "$TMP/net_pin" ] || fail "wrong network pinned"

# 43) Even without a visible SSID, a known router must not be relearned
#     under the requested name if the command exits successfully elsewhere.
reset
air "$HOTSPOT" -40 "Cafe 5G" -73; on "Cafe 5G"; net learn "Cafe 5G" >/dev/null
touch "$TMP/stay"
if net hotspot >/dev/null; then fail "wifi router relabelled as phone"; fi
net status | grep -q 'ssid=Cafe 5G' || fail "lost Wi-Fi mapping"
rm "$TMP/stay"

# 44) Apple DNS alone is broken, but the independent HTTPS check works.
reset
on "Cafe 5G"; net learn "Cafe 5G" >/dev/null
net status >/dev/null
[ ! -e "$TMP/probes" ] || fail "secondary requested during primary success"
echo down >"$TMP/http"; echo 204 >"$TMP/secondary"
net auto | grep -q '^already .*ssid=Cafe 5G' || fail "partial DNS outage misread"
[ "$(joins)" = 0 ] || fail "dropped working Wi-Fi after Apple DNS failure"
echo 200 >"$TMP/secondary"
if net status >/dev/null; then fail "login page accepted as internet"; fi
echo 302 >"$TMP/secondary"
if net status >/dev/null; then fail "redirect accepted as internet"; fi

# 45) A weak Wi-Fi recovered twice. An unseen phone cannot justify
#     breaking a working connection with a blind SSID command.
reset
net rank set Campus "$HOTSPOT" >/dev/null
air "Cafe 5G" -86; on "Cafe 5G"; net learn "Cafe 5G" >/dev/null
touch "$TMP/flaky"
keeper
wait_for 'grep -qs "no steadier network found" "$TMP/net.log"' || fail "no unstable check"
[ "$(joins)" = 0 ] || fail "unseen hotspot attempted on working Wi-Fi"
stop_keeper

# 46) Input that preceded the loss of the phone must not pin an automatic fallback.
reset
air "Cafe 5G" -80; on "Cafe 5G"; net learn "Cafe 5G" >/dev/null; on "$HOTSPOT"
IDLE=50 keeper
wait_for 'grep -qs "state online=yes network=hotspot" "$TMP/net.log"' || fail "phone not seen"
on "Cafe 5G"
wait_for 'grep -qs "macOS switched to Cafe 5G" "$TMP/net.log"' || fail "previous input pinned fallback"
[ ! -e "$TMP/net_pin" ] || fail "automatic fallback pinned"
stop_keeper

# 47) Wi-Fi settings finishes joining the phone while the keeper prepares an upgrade.
reset
air "Cafe 5G" -79 "$HOTSPOT" -45; on "Cafe 5G"; net learn "Cafe 5G" >/dev/null
HOTSETTLE=2 keeper
wait_for 'grep -qs "hits=.*:1/1" "$TMP/net.log"' || fail "phone candidate missing"
on "$HOTSPOT"
wait_for 'grep -qs "network changed during scan" "$TMP/net.log"' || fail "stale upgrade not cancelled"
[ "$(joins)" = 0 ] || fail "interfered with system hotspot join"
stop_keeper

# AX1) A known network is online, the phone is absent from RF scans.
# Only a confirmed hotspot route counts, never just a successful click.
reset
air "Cafe 5G" -55
on "Cafe 5G"; net learn "Cafe 5G" >/dev/null
net instant on >/dev/null
INSTANT_WAIT=6 LIDGUARD_FAKE_AX=pressed keeper
wait_for 'grep -qs "reason=unranked result=pressed" "$TMP/net.log"' || fail "no Settings request on saved fallback"
sleep 3  # Continuity activation can outlast the ordinary auto-join timeout.
on "$HOTSPOT"
wait_for 'grep -qs "instant hotspot verified" "$TMP/net.log"' || fail "did not verify phone"
[ "$(joins)" = 0 ] || fail "SSID join raced Settings"
stop_keeper

# AX2) A missing or ambiguous Settings row never drops working Wi-Fi.
reset
on "Cafe 5G"; net learn "Cafe 5G" >/dev/null; air "Cafe 5G" -82
net instant on >/dev/null
LIDGUARD_FAKE_AX=missing keeper
wait_for 'grep -qs "reason=unranked result=missing" "$TMP/net.log"' || fail "did not search for hidden phone"
sleep 3
[ "$(grep -c "reason=unranked result=" "$TMP/net.log")" = 1 ] || fail "reopened Settings during cooldown"
[ "$(joins)" = 0 ] || fail "blind join on working Wi-Fi"
stop_keeper

# AX2b) A strong phone SSID does not imply a usable Instant Hotspot row.
# Reproduce a real -27 dBm sighting on an unranked but working Wi-Fi.
reset
on "Cafe 5G"; net learn "Cafe 5G" >/dev/null
air "Cafe 5G" -45 "$HOTSPOT" -27
net instant on >/dev/null
LIDGUARD_FAKE_AX=missing keeper
wait_for 'grep -qs "reason=upgrade result=missing" "$TMP/net.log"' || fail "visible phone skipped Settings"
sleep 3
grep -q "discovery retry in 15s" "$TMP/net.log" || fail "missing discovery retry"
[ "$(joins)" = 0 ] || fail "repeated SSID join after missing Settings row"
if grep -q "not again for" "$TMP/net.log"; then fail "penalized missing Settings row"; fi
stop_keeper

# A revoked grant must not turn a settings-based upgrade into a blind join.
reset
on "Cafe 5G"; net learn "Cafe 5G" >/dev/null
air "Cafe 5G" -45 "$HOTSPOT" -27
net instant on >/dev/null
keeper
wait_for 'grep -qs "hits=.*:1/1" "$TMP/net.log"' || fail "no phone scan without permission"
sleep 2
[ "$(joins)" = 0 ] || fail "took fallback away without permission"
stop_keeper

# AX3) Explicit manual hold, a working higher ranking or a non-Wi-Fi route
# must not be taken over, including when only Settings sees the phone.
reset
on "Cafe 5G"; net learn "Cafe 5G" >/dev/null; air "Cafe 5G" -82
net wifi "Cafe 5G" >/dev/null
net instant on >/dev/null
LIDGUARD_FAKE_AX=pressed keeper; sleep 2
if grep -q "instant hotspot settings" "$TMP/net.log"; then fail "broke manual hold"; fi
stop_keeper
net rank set "Cafe 5G" "$HOTSPOT" >/dev/null
net auto >/dev/null
LIDGUARD_FAKE_AX=pressed keeper; sleep 2
echo 'en5 11:11:11:11:11:11' >"$TMP/sig"; sleep 2
if grep -q "instant hotspot settings" "$TMP/net.log"; then fail "took over better or wired connection"; fi
stop_keeper

# AX4) Offline: use the Personal Hotspot action even without any broadcast.
reset
air; offline
net instant on >/dev/null
LIDGUARD_FAKE_AX=pressed keeper
wait_for 'grep -qs "reason=offline attempt=1 result=pressed" "$TMP/net.log"' || fail "Settings skipped while offline"
on "$HOTSPOT"
wait_for 'grep -qs "instant hotspot verified" "$TMP/net.log"' || fail "hotspot not confirmed"
[ "$(joins)" = 0 ] || fail "issued SSID join after Settings"
stop_keeper

# AX5) A click with no corresponding route is not a successful manual switch.
reset
on "Cafe 5G"; net learn "Cafe 5G" >/dev/null; air "Cafe 5G" -68
net instant on >/dev/null
if LIDGUARD_FAKE_AX=pressed net hotspot >/dev/null; then fail "accepted unconfirmed transition"; fi
grep -q "instant hotspot unconfirmed" "$TMP/net.log"
[ "$(joins)" = 0 ] || fail "joined twice"
[ ! -e "$TMP/net_pin" ] || fail "pinned wrong Wi-Fi"
net instant off >/dev/null
LIDGUARD_FAKE_AX=pressed net instant status | grep -q "enabled=false"

# 48) During a failed phone upgrade macOS picks another Wi-Fi. Once DNS
#     recovers there, the old network must not be forced back on the Mac.
reset
on Office; net learn Office >/dev/null
on "Cafe 5G"; net learn "Cafe 5G" >/dev/null
air "Cafe 5G" -83 "$HOTSPOT" -45; touch "$TMP/third"
keeper
wait_for 'grep -qs "link or route changed" "$TMP/net.log"' || fail "no wait for third network"
echo ok >"$TMP/http"
wait_for 'grep -qs "online before trying Cafe 5G" "$TMP/net.log"' || fail "did not keep the new route"
[ "$(joined)" = "$HOTSPOT" ] || fail "rollback took away working Wi-Fi"
net status | grep -q "ssid=Office" || fail "new network lost"
stop_keeper
rm "$TMP/third"

# 49) A transient join error must not suppress the previously working,
# strong saved network for ten minutes while the phone is unavailable.
reset
on "Cafe 5G"; net learn "Cafe 5G" >/dev/null
air "Cafe 5G" -50
touch "$TMP/transient"
net instant on >/dev/null
keeper
wait_for 'grep -qs "state online=yes network=wifi ssid=Cafe 5G" "$TMP/net.log"' || fail "no fallback baseline"
offline
wait_for 'grep -qs "transient -3900 on previous working" "$TMP/net.log"' || fail "no early recovery"
rm "$TMP/transient"
wait_for 'grep -qs "joined Cafe 5G online" "$TMP/net.log"' || fail "previous Wi-Fi remained blocked"
grep -q "cause=accessibility-denied" "$TMP/net.log" || fail "missing activation failure reason"
grep -q "skipping duplicate CoreWLAN association" "$TMP/net.log" || fail "second association after -3900"
[ "$(joined | grep -c '^Cafe 5G$')" = 2 ] || fail "wrong retry count"
stop_keeper

# 50) Do not turn a persistent -3900 into a tight join loop.
reset
on "Cafe 5G"; net learn "Cafe 5G" >/dev/null
air "Cafe 5G" -50
touch "$TMP/transient"
BACKOFF=1,1,1,1,1,1 keeper
wait_for 'grep -qs "state online=yes network=wifi ssid=Cafe 5G" "$TMP/net.log"' || fail "no fallback baseline"
offline
wait_for 'grep -qs "offline attempt=4 lid=" "$TMP/net.log"' || fail "missing fourth pass"
[ "$(joined | grep -c '^Cafe 5G$')" = 2 ] || fail "unbounded transient retry"
[ "$(grep -c "transient -3900 on previous working" "$TMP/net.log")" = 1 ] || fail "retry was not consumed"
stop_keeper
rm "$TMP/transient"

# 51) a passing macOS error (-3900) on the strong top-ranked Wi-Fi: back on the
#     hotspot, then try again after the short pause, ignoring the minimum stay
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -45; echo Office >"$TMP/once"
DWELL=60 UPBACK=120 keeper
wait_for '[ "$(joins)" -ge 2 ] && [ "$(last_join)" = Office ]' || fail "no quick retry: $(joined | tr '\n' '|')"
[ "$(joined | head -1)" = Office ] || fail "first join was not Office"
grep -q "transient join error on Office: retry 1/2 in 2s" "$TMP/net.log" || fail "retry not logged"
grep -q "upgrade to Office failed" "$TMP/net.log" && fail "charged the long backoff for a passing error"
net status | grep -q "ssid=Office" || fail "not on Office"
stop_keeper

# 52) "Could not find network" (stale scan) is the same kind of passing error
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -45; echo Office >"$TMP/once-missing"
DWELL=60 UPBACK=120 keeper
wait_for '[ "$(joins)" -ge 2 ] && [ "$(last_join)" = Office ]' || fail "stale-scan error not retried quickly: $(joined | tr '\n' '|')"
net status | grep -q "ssid=Office" || fail "not on Office"
stop_keeper

# 53) it never turns into a loop: two quick retries, then the normal long backoff
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -45; echo Office >"$TMP/always"
UPBACK=60 keeper
wait_for 'grep -qs "upgrade to Office failed; not again for 60s" "$TMP/net.log"' || fail "never fell back to the long backoff"
[ "$(joined | grep -c '^Office$')" = 3 ] || fail "wrong number of tries: $(joined | tr '\n' '|')"
grep -q "retry 2/2" "$TMP/net.log" || fail "second quick retry missing"
n=$(joins); sleep 5
[ "$(joins)" = "$n" ] || fail "kept retrying during the long backoff"
stop_keeper

# 54) a fair (not strong) signal gets no quick retry
reset
net rank set Office "$HOTSPOT" >/dev/null
air "$HOTSPOT" -50 Office -70; echo Office >"$TMP/once"
UPBACK=60 keeper
wait_for 'grep -qs "upgrade to Office failed; not again for 60s" "$TMP/net.log"' || fail "fair signal: no normal backoff"
grep -q "transient join error" "$TMP/net.log" && fail "quick retry on a fair signal"
stop_keeper

echo "net tests passed"
