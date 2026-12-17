#!/system/bin/sh
# Removes the Soloist service: stops it, takes its line out of hassmic's main.sh and its firewall rules, and deletes
# /data/local/soloist except the API key file (apikey) and Soloist's data (the Spotify login), unless --all.
# The plugin is removed on hassmic's Plugins page (Remove).
#   sh /data/local/soloist/uninstall.sh [--all]
T=${SOLOIST_TEST_ROOT:-}       # empty on the Echo: tests/run.sh points it at a fake root
SH=$T/system/bin/sh
PM=${T:+$T/proc-mounts}; PM=${PM:-/proc/mounts}
export PATH=${T:+$T/stub:}/sbin/root-adb:/system/bin:/system/xbin:/sbin${T:+:$PATH}
R=$T/data/local/soloist
MAIN=$T/data/local/hassmic/sys/main.sh
BB=$T/sbin/root-adb/busybox
MARK='# soloist-hook'
[ "$(id -u)" = 0 ] || [ -n "$T" ] || { echo "not root"; exit 1; }
[ -f $R/launch.sh ] && $SH $R/launch.sh stop
[ -f $R/soloist-service.sh ] && { $SH $R/soloist-service.sh cleanup; $SH $R/soloist-service.sh fw-off; }
if grep -qF "$MARK" $MAIN; then
    mkdir -p $R/backup
    grep -vF "$MARK" $MAIN > $R/backup/main.sh.unhooked
    if [ $(($(wc -l < $MAIN) - $(wc -l < $R/backup/main.sh.unhooked))) = 1 ] && $SH -n $R/backup/main.sh.unhooked; then
        cat $R/backup/main.sh.unhooked > $MAIN && echo "hook removed from $MAIN"
    else echo "WARNING: main.sh not changed (remove the line with '$MARK' by hand)"; fi
    rm -f $R/backup/main.sh.unhooked
fi
rm -f $T/data/local/hassmic/state/plugins/soloist/storage/status    # the plugin then says "service not running"
cd $R || exit 0
if [ "$1" = --all ]; then cd /; rm -rf $R; echo "removed $R"
else
    for f in *; do case "$f" in apikey|data) ;; *) rm -rf "$f";; esac; done
    echo "removed; kept: $(ls $R | $BB tr '\n' ' ')(sh uninstall.sh --all would remove them too)"
fi
rm -rf $T/dev/soloist
$BB stat -f -c "free for hassmic: %a blocks of %S" /data
