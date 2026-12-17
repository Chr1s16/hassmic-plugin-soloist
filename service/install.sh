#!/system/bin/sh
# Installs the Soloist service on the Echo (run as root from the folder its files were pushed to):
#   sh install.sh [--tarball FILE] [--reset-conf]     everything; FILE: a soloist_release_arm32.tar.gz already here
#   sh install.sh --hook-only                         only the line in hassmic's main.sh (after a hassmic update)
# Puts everything in /data/local/soloist (the API key file there, apikey, is left as it is), adds one marked line to
# hassmic's main.sh after the other hooks (a backup of main.sh goes to /data/local/soloist/backup first), the firewall
# rule for the zeroconf port, and starts the service.  Undo: sh /data/local/soloist/uninstall.sh
T=${SOLOIST_TEST_ROOT:-}       # empty on the Echo: tests/run.sh points it at a fake root
SH=$T/system/bin/sh
PM=${T:+$T/proc-mounts}; PM=${PM:-/proc/mounts}
export PATH=${T:+$T/stub:}/sbin/root-adb:/system/bin:/system/xbin:/sbin${T:+:$PATH}
STAGE=$(cd "${0%/*}" && pwd)
R=$T/data/local/soloist
MAIN=$T/data/local/hassmic/sys/main.sh
BB=$T/sbin/root-adb/busybox
MARK='# soloist-hook'
HOOK='[ -f /data/local/soloist/launch.sh ] && /system/bin/sh /data/local/soloist/launch.sh "$1" < /dev/null > /dev/null 2>&1   '"$MARK"' (Spotify Connect: /data/local/soloist, remove with its uninstall.sh)'
FREE_MIN_KB=34816
die() { echo "INSTALL FAILED: $*"; exit 1; }
say() { echo "[install] $*"; }
[ "$(id -u)" = 0 ] || [ -n "$T" ] || die "not root"
[ -f $MAIN ] || die "$MAIN not found (is hassmic installed?)"

hook() {
    if grep -qF "$MARK" $MAIN; then say "hook: already in $MAIN"; return 0; fi
    # after the last of the other hooks (wifisetup's, net-keeper's), else after roam.sh's line
    AFTER=
    for m in '# wifisetup-hook' '# netkeeper-fix-hook'; do
        [ -z "$AFTER" ] && [ "$(grep -cF -- "$m" $MAIN)" = 1 ] && AFTER=$m
    done
    mkdir -p $R/backup && chmod 700 $R/backup
    cp -p $MAIN $R/backup/main.sh.before-soloist || die "backup of main.sh"
    if [ -n "$AFTER" ]; then
        n=$(grep -nF -- "$AFTER" $MAIN | $BB cut -d: -f1)
    else
        grep -q '^\[ -f \$D/roam.sh \] && \. \$D/roam.sh$' $MAIN || die "no line to hook after in $MAIN (a newer hassmic?): nothing changed"
        n=$(grep -n '^\[ -f \$D/roam.sh \] && \. \$D/roam.sh$' $MAIN | $BB cut -d: -f1)
    fi
    $BB awk -v n="$n" -v h="$HOOK" '{ print } NR == n { print h }' $MAIN > $R/backup/main.sh.new || die "awk"
    [ "$(grep -cF "$MARK" $R/backup/main.sh.new)" = 1 ] || die "hook not placed exactly once: nothing changed"
    grep -qxF "$HOOK" $R/backup/main.sh.new || die "hook line not as meant: nothing changed"
    [ $(($(wc -l < $R/backup/main.sh.new) - $(wc -l < $MAIN))) = 1 ] || die "main.sh would change by more than a line: nothing changed"
    $SH -n $R/backup/main.sh.new || die "the hooked main.sh does not parse: nothing changed"
    cat $R/backup/main.sh.new > $MAIN || { cat $R/backup/main.sh.before-soloist > $MAIN; die "writing main.sh (restored)"; }
    rm -f $R/backup/main.sh.new
    chown 0:0 $MAIN; chmod 755 $MAIN
    say "hook: added to $MAIN after line $n (backup: $R/backup/main.sh.before-soloist)"
}
if [ "$1" = --hook-only ]; then hook; grep -nF "$MARK" $MAIN; exit 0; fi

TARBALL=; RESET=
while [ $# -gt 0 ]; do case "$1" in --tarball) TARBALL=$2; shift;; --reset-conf) RESET=1;; esac; shift; done
for f in soloist-service.sh launch.sh trace.awk soloist.conf install.sh uninstall.sh base.sqsh soloist-fetch SHA256SUMS; do
    [ -f "$STAGE/$f" ] || die "$f missing in $STAGE"
done
( cd "$STAGE" && $BB sha256sum -c SHA256SUMS > /dev/null 2>&1 ) || die "checksums do not match (SHA256SUMS): a file was damaged on the way"
[ -z "$TARBALL" ] || $BB tar tzf "$TARBALL" 2>/dev/null | $BB grep -qx soloist || die "$TARBALL is not a Soloist release archive"

# the probe (2026-12-10): stopped, and its image and script go
if [ -f $R/probe.sh ]; then say "stopping the probe"; $SH $R/probe.sh stop; rm -f $R/probe.sh; fi
[ -f $R/launch.sh ] && $SH $R/launch.sh stop
if [ -f $R/soloist.sqsh ] && [ ! -f $R/soloist.sqsh.version ]; then say "the probe's image goes (17 MB)"; rm -f $R/soloist.sqsh; fi
rmdir $R/rt 2>/dev/null; $BB grep -q " $R/rt " $PM && die "$R/rt is still mounted (the probe did not stop?)"

# room: the images take about 19 MB; FREE_MIN_KB must stay free after that
have=$($BB stat -f -c '%a %S' $T/data | $BB awk '{print int($1 * $2 / 1024)}')   # f_bavail: what hassmic sees, not df's Free
old=0; for f in base.sqsh soloist.sqsh; do [ -f $R/$f ] && old=$((old + $($BB stat -c %s $R/$f) / 1024)); done
need=$(( $($BB stat -c %s "$STAGE/base.sqsh") / 1024 + 11800 ))
[ $((have + old - need)) -ge $FREE_MIN_KB ] || die "not enough room on /data: $have kB free, $need kB needed, $FREE_MIN_KB kB to stay free"

mkdir -p $R/bin $R/data $R/backup || die mkdir
for f in soloist-service.sh launch.sh trace.awk install.sh uninstall.sh; do
    cp "$STAGE/$f" $R/$f.new && mv -f $R/$f.new $R/$f || die "copy $f"; chmod 755 $R/$f
done
chmod 644 $R/trace.awk
rm -f $R/bin/sqfstar   # in base.sqsh now (a bundle that still has one beside it: kept)
[ -f "$STAGE/sqfstar" ] && { cp "$STAGE/sqfstar" $R/bin/sqfstar.new && mv -f $R/bin/sqfstar.new $R/bin/sqfstar && chmod 755 $R/bin/sqfstar; }
for f in soloist-fetch; do cp "$STAGE/$f" $R/bin/$f.new && mv -f $R/bin/$f.new $R/bin/$f || die "copy $f"; chmod 755 $R/bin/$f; done
if [ ! -f $R/soloist.conf ] || [ -n "$RESET" ]; then cp "$STAGE/soloist.conf" $R/soloist.conf || die "copy conf"; fi
cp "$STAGE/base.sqsh" $R/base.sqsh.new && mv -f $R/base.sqsh.new $R/base.sqsh || die "copy base.sqsh"
chmod 644 $R/soloist.conf; chmod 600 $R/base.sqsh
chown -R 0:0 $R/bin $R/backup $R/*.sh $R/trace.awk $R/soloist.conf $R/base.sqsh
chown 0:0 $R $R/data; chmod 711 $R; chmod 755 $R/bin; chmod 700 $R/data $R/backup
[ -f $R/apikey ] && { chown 0:0 $R/apikey; chmod 600 $R/apikey; }

# Soloist itself: from the archive given, or downloaded (the service's update)
if [ ! -f $R/soloist.sqsh ]; then
    say "making soloist.sqsh (a few minutes on the Echo)"
    $SH $R/soloist-service.sh update $TARBALL || die "no Soloist image (download or build failed: $SH $R/soloist-service.sh status)"
fi

hook
grep -nF "$MARK" $MAIN
$SH $R/soloist-service.sh fw
say "starting"
$SH $R/launch.sh start
sleep 5
$SH $R/soloist-service.sh status
