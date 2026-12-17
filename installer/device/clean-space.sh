#!/system/bin/sh
# Free space on /data, for hassmic's plugin install check: a plugin file is refused unless
# free - 2 * (size of the file) >= 32 MiB.  Reports only, unless --clean is given.
#   sh clean-space.sh [--clean]
# --clean removes ONLY old FireOS junk:
#   /data/logd/*.zip  /data/logd/*.gz  /data/misc/logd/*.zip  /data/misc/logd/*.gz
#   /data/acedropbox/* (except *.tmp files and "seq")
#   and empties (truncates, does not delete) the files in /data/minerva/
# Never touched: /data/davs, wake-word models (*_mfa.was, *.wa), hassmic, the Soloist service, anything else.
BB=/sbin/root-adb/busybox
avail_kb() { a=$($BB stat -f -c '%a %S' /data 2>/dev/null | $BB awk 'NF==2{print int($1 * $2 / 1024)}')
             [ -n "$a" ] || a=$($BB df -k /data | $BB awk 'NR==2{print $4}'); echo "$a"; }
report() {
    f=$(avail_kb); echo "/data free: $f kB ($((f / 1024)) MB)"
    if [ "$f" -lt 34816 ]; then echo "SPACE_LOW: less than 34 MB free; a plugin install needs 32 MB free plus twice the file size"; else echo "SPACE_OK: 34 MB or more free"; fi
}
echo "== before"; report
if [ "$1" != --clean ]; then
    echo "junk that --clean would remove:"
    for f in /data/logd/*.zip /data/logd/*.gz /data/misc/logd/*.zip /data/misc/logd/*.gz /data/acedropbox/*; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        case "$f" in *.tmp|*/seq) continue;; esac
        echo "   $($BB stat -c %s "$f") bytes  $f"
    done
    for f in /data/minerva/*; do [ -f "$f" ] && [ ! -L "$f" ] && [ -s "$f" ] && echo "   $($BB stat -c %s "$f") bytes  $f (emptied, kept)"; done
    echo "(run with --clean to remove them)"; exit 0
fi
n=0
for f in /data/logd/*.zip /data/logd/*.gz /data/misc/logd/*.zip /data/misc/logd/*.gz /data/acedropbox/*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    case "$f" in *.tmp|*/seq) continue;; esac
    rm -f "$f" && { echo "   removed $f"; n=$((n + 1)); }
done
for f in /data/minerva/*; do
    [ -f "$f" ] && [ ! -L "$f" ] && [ -s "$f" ] || continue
    : > "$f" && { echo "   emptied $f"; n=$((n + 1)); }
done
echo "$n item(s) cleaned"
echo "== after"; report
