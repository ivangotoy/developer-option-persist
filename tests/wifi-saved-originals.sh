#!/bin/sh
# tests/wifi-saved-originals.sh - run from the top folder of a copy.
# 0 all is right, 1 the fault is there, 2 could not run.
#
# Originals of wireless debugging as an older version saved them: any number
# it read. Whatever is in the file, Restore Original and uninstall put only 0
# or null back.
R=$PWD
[ -f "$R/service.sh" ] && [ -f "$R/uninstall.sh" ] && [ -f "$R/sh/common.sh" ] || { echo "not the top folder of a copy"; exit 2; }
W=$(mktemp -d "${TMPDIR:-/tmp}/dop-saved.XXXXXX") || exit 2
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
for way in restore uninstall; do
  for v in 2 01 10 +1 -1 1 0 null; do
    C=$W/$way$v S=$C/s DOP_DATA_DIR=$C/d DOP_EXPORT_DIR=$C/e DOP_SYSFS=$C/sys
    mkdir -p "$C/m/sh" "$S" "$DOP_DATA_DIR"
    cp "$R/service.sh" "$R/uninstall.sh" "$R/module.prop" "$C/m/" && cp "$R/sh/common.sh" "$C/m/sh/" || exit 2
    echo 0 >"$S/global.adb_enabled"
    now=0; case "$v" in 0 | null) now=1 ;; esac
    echo "$now" >"$S/global.adb_wifi_enabled"
    echo "adb_wifi_enabled=$now" >"$DOP_DATA_DIR/config"
    echo "adb_wifi_enabled=$v" >"$DOP_DATA_DIR/original"
    echo adb_wifi_enabled >"$DOP_DATA_DIR/managed"
    if [ "$way" = restore ]; then sh "$C/m/service.sh" --restore >/dev/null 2>&1
    else
      sed 's/-lt 900/-lt 6/; s/sleep 5$/sleep 0.1/; s/sleep 2$/sleep 0.2/' "$C/m/uninstall.sh" >"$C/m/u.sh"
      sh "$C/m/u.sh" >/dev/null 2>&1
      i=0
      while [ -d "$DOP_DATA_DIR" ] && [ "$i" -lt 20 ]; do sleep 0.2; i=$((i + 1)); done
    fi
    got=$(cat "$S/global.adb_wifi_enabled" 2>/dev/null || echo null)
    want=0; [ "$v" = null ] && want=null
    if [ "$got" = "$want" ]; then echo "ok    saved original $v: $way leaves $got"
    else echo "FAULT saved original $v: $way leaves $got, wanted $want"; bad=1; fi
  done
done
exit "$bad"
