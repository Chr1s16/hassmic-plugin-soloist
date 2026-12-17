#!/system/bin/sh
# Installs the 1.0.0 shim beside the runtime image: /data/local/soloist/tap/libpulse.so.0 (root's, mode 755).
# The service binds it over the shim inside base.sqsh.  Checksum first, backup of an older shim, atomic replace,
# detached restart.  Input: /data/local/tmp/soloist-libpulse.so.0 and soloist-libpulse.so.0.sha256 (from install.ps1).
BB=/sbin/root-adb/busybox
R=/data/local/soloist; T=$R/tap; B=$R/backup
N=/data/local/tmp/soloist-libpulse.so.0; H=/data/local/tmp/soloist-libpulse.so.0.sha256
[ -f "$N" ] && [ -f "$H" ] || { echo "SHIM FAILED: $N missing"; exit 1; }
EXP=$($BB cut -d' ' -f1 "$H")
got=$($BB sha256sum "$N" | $BB cut -d' ' -f1)
[ -n "$EXP" ] && [ "$got" = "$EXP" ] || { echo "SHIM FAILED: checksum mismatch: $got"; rm -f "$N" "$H"; exit 1; }
if [ -f "$T/libpulse.so.0" ] && [ "$($BB sha256sum "$T/libpulse.so.0" | $BB cut -d' ' -f1)" = "$EXP" ]; then
    echo "shim 1.0.0 already installed"; rm -f "$N" "$H"; exit 0
fi
mkdir -p "$T" "$B" || { echo "SHIM FAILED: mkdir"; exit 1; }
[ -f "$T/libpulse.so.0" ] && [ ! -f "$B/libpulse.so.0.before-1.0.0" ] && cp "$T/libpulse.so.0" "$B/libpulse.so.0.before-1.0.0"
cat "$N" > "$T/libpulse.so.0.new" || { echo "SHIM FAILED: copy"; rm -f "$T/libpulse.so.0.new"; exit 1; }
chown 0:0 "$T" "$T/libpulse.so.0.new"; chmod 755 "$T" "$T/libpulse.so.0.new"
chk=$($BB sha256sum "$T/libpulse.so.0.new" | $BB cut -d' ' -f1)
[ "$chk" = "$EXP" ] || { echo "SHIM FAILED: verify after copy"; rm -f "$T/libpulse.so.0.new"; exit 1; }
mv -f "$T/libpulse.so.0.new" "$T/libpulse.so.0" || { echo "SHIM FAILED: mv"; exit 1; }
rm -f "$N" "$H"
echo "shim installed: $($BB sha256sum "$T/libpulse.so.0" | $BB cut -d' ' -f1)"
$BB setsid sh -c "sh $R/launch.sh restart" </dev/null >/dev/null 2>&1 &
echo "service restart started"
