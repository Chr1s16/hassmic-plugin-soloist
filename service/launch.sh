#!/system/bin/sh
# Starts the Soloist service once per boot.  Called (as root) from a one-line hook in hassmic's main.sh, which runs
# at every hassmic start, so it is idempotent and quick.
#   launch.sh [firewall|satellite|start]   start it if it is not running
#   launch.sh restart                      stop and start it again
#   launch.sh stop                         stop it (Soloist, PulseAudio, the mounts)
T=${SOLOIST_TEST_ROOT:-}       # empty on the Echo: tests/run.sh points it at a fake root
SH=$T/system/bin/sh
PM=${T:+$T/proc-mounts}; PM=${PM:-/proc/mounts}
export PATH=${T:+$T/stub:}/sbin/root-adb:/system/bin:/system/xbin:/sbin${T:+:$PATH}
ARG=$1
R=$T/data/local/soloist
RUN=$T/dev/soloist
BB=$T/sbin/root-adb/busybox
[ -x $BB ] || BB=
log() { mkdir -p $RUN; echo "$(date '+%Y-%m-%d %H:%M:%S') launch: $*" >> $RUN/service.log; }
OWNER=0; [ -n "$T" ] && OWNER=$(id -u)
# root runs these: each must be root's, no link, and writable by nobody else
for f in $R $R/launch.sh $R/soloist-service.sh $R/trace.awk $R/soloist.conf $R/bin $R/bin/soloist-fetch; do
    if [ -L "$f" ] || [ ! -e "$f" ]; then log "$f missing or a link: not starting"; exit 0; fi
    set -- $(ls -ldn "$f") && [ "$3" = "$OWNER" ] || { log "$f is not root's: not starting"; exit 0; }
    case "$1" in ?????w????|????????w?) log "$f is writable by others: not starting"; exit 0;; esac
done
ENABLED=1; . $R/soloist.conf
running() { p=$(cat $RUN/daemon.pid 2>/dev/null) && [ -n "$p" ] && kill -0 "$p" 2>/dev/null &&
            [ "$(cat $RUN/daemon.boot 2>/dev/null)" = "$(cat /proc/sys/kernel/random/boot_id)" ] &&
            grep -q soloist-service.sh /proc/$p/cmdline 2>/dev/null; }
case "$ARG" in
stop|restart)
    if running; then kill "$p"; i=0; while kill -0 "$p" 2>/dev/null && [ $i -lt 40 ]; do sleep 1; i=$((i + 1)); done
        kill -0 "$p" 2>/dev/null && kill -9 "$p"; log "daemon $p stopped"; fi
    # whatever is left of a daemon that died (or was killed) without cleaning up
    [ "$ARG" = stop ] && { $SH $R/soloist-service.sh cleanup >/dev/null 2>&1; exit 0; };;
esac
[ "$ENABLED" = 1 ] || exit 0
running && exit 0
mkdir -p $RUN && chmod 755 $RUN
mkdir $RUN/launch.lock 2>/dev/null || { sleep 2; running && exit 0; rm -rf $RUN/launch.lock; mkdir $RUN/launch.lock 2>/dev/null || exit 0; }
$SH $R/soloist-service.sh cleanup >/dev/null 2>&1
log "starting the daemon (from ${ARG:-hand})"
# its own session: init's stop of the hassmic service that called us kills that service's process group only
if [ -n "$BB" ]; then $BB setsid $SH $R/soloist-service.sh daemon < /dev/null >> $RUN/service.log 2>&1 &
else setsid $SH $R/soloist-service.sh daemon < /dev/null >> $RUN/service.log 2>&1 & fi
sleep 1; rm -rf $RUN/launch.lock
exit 0
