#!/bin/sh
# tests/wifi-late-second-try.sh - run from the top folder of a copy.
# 0 all is right, 1 the fault is there, 2 could not run.
#
# Wireless debugging chosen, an allowed network that Android shows only at the
# third (last) look after the connect. The write holds, and Android turns it
# off 5 s later, while it is still connecting. The second try must still be
# made, also when the first write used the last look, and there are never more
# than two writes; after the second off the log says so.
# The daemon's own check_keys, wifi_watch and process_dirty run against a clock
# this script moves.
R=$PWD
[ -f "$R/service.sh" ] && [ -f "$R/sh/common.sh" ] || { echo "not the top folder of a copy"; exit 2; }
W=$(mktemp -d "${TMPDIR:-/tmp}/dop-late.XXXXXX") || exit 2
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/m/sh" "$W/d" "$W/sys/net/wlan0" || exit 2
cp "$R/service.sh" "$R/module.prop" "$W/m/" && cp "$R/sh/common.sh" "$W/m/sh/" || exit 2
echo up >"$W/sys/net/wlan0/operstate"
echo 2 >"$W/sys/net/wlan0/carrier_changes"
echo '<wifiAP bssid="aa:bb:cc:00:11:22" />' >"$W/keys"
printf 'adb_wifi_enabled=1\n' >"$W/d/config"
cat >"$W/drive" <<'EOS'
OFFS=$1
set -- --status
. "$0" >/dev/null 2>&1
CLOCK=1000 VAL=0 WRITES=0 LOOKS=0 OFF_AT=0
echo 0 >"$W/val"; echo 0 >"$W/looks"
now_up() { NOW=$CLOCK; }
getprop() { [ "$1" = sys.boot_completed ] && echo 1; return 0; }
settings() {
  case "$1:$3" in
    get:adb_wifi_enabled) cat "$W/val" ;;
    get:*) echo null ;;
    put:adb_wifi_enabled)
      echo "$4" >"$W/val"
      WRITES=$((WRITES + 1))
      [ "$WRITES" -le "$OFFS" ] && OFF_AT=$((CLOCK + 5)) ;;
  esac
  return 0
}
cmd() {
  read -r l <"$W/looks"
  l=$((l + 1))
  echo "$l" >"$W/looks"
  echo 'Wifi is enabled'
  if [ "$l" -lt 3 ]; then echo 'Wifi is not connected'; return 0; fi
  echo 'Wifi is connected to "Home"'
  echo 'WifiInfo: SSID: "Home", BSSID: aa:bb:cc:00:11:22, IP: /192.0.2.23'
}
load_config
apply_profile
DG=0 DS=0 DP=0 DA=0 DUE_G=0 DUE_S=0 DUE_P=0 DUE_A=0 NEXT_FULL=0
process_dirty
while [ "$CLOCK" -lt 1400 ]; do
  CLOCK=$((CLOCK + 1))
  if [ "$CLOCK" = "$OFF_AT" ]; then echo 0 >"$W/val"; fi
  wifi_watch
  process_dirty
done
read -r VAL <"$W/val"
echo "end=$VAL writes=$WRITES"
EOS
run() { W=$W DOP_DATA_DIR=$W/d DOP_EXPORT_DIR=$W/e DOP_SYSFS=$W/sys DOP_ADB_KEYSTORE=$W/keys DOP_REEXEC=1 \
  sh -c 'f=$1; shift; . "$f"' "$W/m/service.sh" "$W/drive" "$1" 2>&1 | tail -n 1; }
bad=0
o=$(run 1)
case "$o" in end=*) ;; *) echo "could not run: $o"; exit 2 ;; esac
case "$o" in
  *writes=0) echo "could not run: the first write was never made ($o)"; exit 2 ;;
  "end=1 writes=2") echo "ok    off once after the write: second try made ($o)" ;;
  *) echo "FAULT off once after the write: no second try ($o)"; bad=1 ;;
esac
rm -rf "$W/d"; mkdir -p "$W/d"; printf 'adb_wifi_enabled=1\n' >"$W/d/config"
o=$(run 9)
case "$o" in
  "end=0 writes=2") echo "ok    off after each write: two writes, left off ($o)" ;;
  *) echo "FAULT off after each write: $o"; bad=1 ;;
esac
if grep -q "Android turned it off again" "$W/d/logs/service.log"; then echo "ok    off after each write: logged"
else echo "FAULT off after each write: not logged"; bad=1; fi
exit "$bad"
