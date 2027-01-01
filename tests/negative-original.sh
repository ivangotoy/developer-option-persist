#!/bin/sh
# tests/negative-original.sh - run from the top folder of a copy.
# 0 all is right, 1 the fault is there, 2 could not run.
#
# A setting held a negative whole number before the module changed it (Android
# reads -1 as a number: stay awake for every charger, Developer Options on,
# adb off). The module corrects it like any other value, so Restore Original
# and uninstall must put a number back that Android reads the same way, and
# uninstall must finish (data folder gone), also when adb_enabled itself is
# a signed number.
R=$PWD
[ -f "$R/service.sh" ] && [ -f "$R/uninstall.sh" ] && [ -f "$R/sh/common.sh" ] || { echo "not the top folder of a copy"; exit 2; }
W=$(mktemp -d "${TMPDIR:-/tmp}/dop-neg.XXXXXX") || exit 2
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" || exit 2
cat >"$W/bin/settings" <<'EOS'
#!/bin/sh
f=$S/$2.$3
case "$1" in
  get) if [ -f "$f" ]; then cat "$f"; else echo null; fi ;;
  put) printf '%s\n' "$4" >"$f" ;;
  delete) rm -f "$f" ;;
esac
EOS
printf '#!/bin/sh\n[ "$1" = sys.boot_completed ] && echo 1\nexit 0\n' >"$W/bin/getprop"
for c in setprop appops pm cmd dumpsys; do printf '#!/bin/sh\nexit 0\n' >"$W/bin/$c"; done
chmod 755 "$W/bin"/*
PATH=$W/bin:$PATH DOP_REEXEC=1
export PATH DOP_REEXEC S DOP_DATA_DIR DOP_EXPORT_DIR DOP_SYSFS
bad=0
fresh() {
  C=$W/$1 S=$W/$1/s DOP_DATA_DIR=$W/$1/d DOP_EXPORT_DIR=$W/$1/e DOP_SYSFS=$W/$1/sys
  mkdir -p "$C/m/sh" "$S"
  cp "$R/service.sh" "$R/uninstall.sh" "$R/module.prop" "$C/m/" && cp "$R/sh/common.sh" "$C/m/sh/" || exit 2
}
back() {
  if [ "$1" = restore ]; then sh "$C/m/service.sh" --restore >/dev/null 2>&1; return; fi
  sed 's/-lt 900/-lt 6/; s/sleep 5$/sleep 0.1/; s/sleep 2$/sleep 0.2/' "$C/m/uninstall.sh" >"$C/m/u.sh"
  sh "$C/m/u.sh" >/dev/null 2>&1
  i=0
  while [ -d "$DOP_DATA_DIR" ] && [ "$i" -lt 20 ]; do sleep 0.2; i=$((i + 1)); done
}
say() { if [ "$1" = 0 ]; then echo "ok    $2"; else echo "FAULT $2"; bad=1; fi; }
for way in restore uninstall; do
  for k in stay_on_while_plugged_in adb_enabled; do
    fresh "$way-$k"
    echo -1 >"$S/global.$k"
    want=0; [ "$k" = adb_enabled ] && want=1
    sh "$C/m/service.sh" --config "$k" "$want" >/dev/null 2>&1
    if [ "$(cat "$S/global.$k")" = -1 ]; then say 1 "$k=-1: not corrected at all"; continue; fi
    back "$way"
    now=$(cat "$S/global.$k" 2>/dev/null)
    [ "$now" = -1 ]; say $? "$k was -1 before the module, $way puts it back (now ${now:-absent})"
    if [ "$way" = uninstall ]; then [ ! -d "$DOP_DATA_DIR" ]; say $? "$k: uninstall finished"; fi
  done
done
# adb_enabled not managed and signed: uninstall must not take it for "no answer".
for v in +1 -1; do
  fresh "ready$v"
  echo "$v" >"$S/global.adb_enabled"
  echo 1 >"$S/global.stay_on_while_plugged_in"
  sh "$C/m/service.sh" --config stay_on_while_plugged_in 0 >/dev/null 2>&1
  back uninstall
  [ ! -d "$DOP_DATA_DIR" ]; say $? "adb_enabled=$v, not managed: uninstall finished"
done
exit "$bad"
