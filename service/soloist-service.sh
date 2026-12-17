#!/system/bin/sh
# Spotify Connect (Soloist) on an Echo running hassmic: the service.  Root runs it, from launch.sh (the hook in
# hassmic's main.sh) at every boot.  One supervisor ("daemon") keeps three things going and up to date:
#   - PulseAudio (as puffin), outside the chroot, with a null sink: the clock Soloist plays against;
#   - Soloist (root, groups 3990,inet,audio: 3990 is the group the firewall lets out to the internet), in a chroot of
#     base.sqsh + soloist.sqsh, with the shim (libpulse.so.0 in /opt/tap) that copies what it plays to the hassmic
#     plugin over UDP on this Echo's own address, gives the zeroconf listener a fixed port, and reports the volume;
#   - `soloist ctl trace`, read into the status the plugin shows (state/plugins/soloist/storage/status).
# Without the plugin installed it plays through the Amazon mixer instead (mixer mode, as the probe did).
#   soloist-service.sh daemon | status | update [TARBALL] | restart | stop | fw | build-image TARBALL | selftest
# MIT licence, https://github.com/Chr1s16/hassmic-plugin-soloist
T=${SOLOIST_TEST_ROOT:-}       # empty on the Echo: tests/run.sh points it at a fake root
SH=$T/system/bin/sh
PM=${T:+$T/proc-mounts}; PM=${PM:-/proc/mounts}
R=$T/data/local/soloist
M=$R/rt
RUN=$T/dev/soloist
HM=$T/data/local/hassmic/sys
PS=$T/data/local/hassmic/state/plugins/soloist
BB=$T/sbin/root-adb/busybox
CONF=$R/soloist.conf
ZC_PORT=7870
WS=127.0.0.1:24880
NAME="Echo Spotify"
VOLUME=40
CACHE_MB=48
URL=https://soloist-builds.spotifycdn.com/soloist_release_arm32.tar.gz
MIN_MEM_KB=60000
FREE_KEEP_KB=34816
GROUPS_MIX=aipc,audio,system,inet,shell,dbus,ace_group,ace_kvstore,input,net_bt_stack,drmrpc,keystore,3991
[ -f $CONF ] && . $CONF
export PATH=${T:+$T/stub:}/sbin/root-adb:/system/bin:/system/xbin:/sbin${T:+:$PATH}
CA=$M/etc/ssl/certs/ca-certificates.crt
LDS="$M/lib/ld-linux-armhf.so.3 --library-path $M/lib"

now() { date '+%Y-%m-%d %H:%M:%S'; }
log() { echo "$(now) $*" >> $RUN/service.log; }
event() { echo "$(now) $*" >> $R/events.log; log "$*"
          [ "$($BB stat -c %s $R/events.log 2>/dev/null || echo 0)" -gt 65536 ] && { $BB tail -n 200 $R/events.log > $R/events.log.new; mv -f $R/events.log.new $R/events.log; }; }
alive() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
nap() { $BB usleep $1 2>/dev/null || sleep 1; }
memkb() { $BB awk '/MemAvailable/{print $2}' /proc/meminfo; }
freekb() { $BB stat -f -c '%a %S' $T/data 2>/dev/null | $BB awk 'NF==2{print int($1 * $2 / 1024)}'; }   # f_bavail, as hassmic counts it (df's Free includes ubifs's reserve)

# ---------------------------------------------------------------- the plugin's side (hassmic's files)
plugin_installed() { [ -f $PS/accepted ] && [ -d $PS/pkg ]; }
plugin_enabled() { plugin_installed && [ -f $PS/enabled ]; }
plugin_port() { $BB awk '{print $1; exit}' $PS/ports 2>/dev/null; }
plugin_listening() { p=$(plugin_port); [ -n "$p" ] && $BB netstat -lnu 2>/dev/null | $BB grep -q "0\.0\.0\.0:$p "; }
# a plugin setting (state/plugins/soloist/config: "<row>:<type>=<value>"); never for the key, which goes by stdin
cfg() { $BB sed -n "s/^$1:$2=//p" $PS/config 2>/dev/null | $BB head -n 1; }
store_get() { cat $PS/storage/$1 2>/dev/null; }
# the status the plugin reads every 2 s: written whole (a rename), as hassmic's files are (owner puffin, aipc)
status_put() {
    [ -d $PS/storage ] || return 0
    [ "$1" = "$(cat $RUN/status.last 2>/dev/null)" ] && return 0
    printf '%s\n' "$1" > $PS/storage/.status.tmp && $BB chown 5100:2901 $PS/storage/.status.tmp && chmod 600 $PS/storage/.status.tmp &&
        mv -f $PS/storage/.status.tmp $PS/storage/status && printf '%s\n' "$1" > $RUN/status.last
}

# ---------------------------------------------------------------- the firewall rule for the zeroconf port
# Three lines, one a private range, kept at exactly one each (hassmic's lockdown and net-keeper flush only their own),
# checked every 30 s
fw() {
    for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
        r="-s $net -i wlan0 -p tcp -m tcp --dport $ZC_PORT -j ACCEPT"
        n=$(iptables -w -S INPUT 2>/dev/null | $BB grep -c -x -F -- "-A INPUT $r")
        [ "$n" = 1 ] && continue
        was=$n
        while [ "$n" -gt 0 ]; do iptables -w -D INPUT $r 2>/dev/null || break; n=$((n - 1)); done
        # right after hassmic's own jumps (lockdown checks that those come first), before any rule that drops
        pos=$(iptables -w -S INPUT 2>/dev/null | $BB grep '^-A INPUT' | $BB awk '/-j hassmic_/ { n = NR } END { print n + 1 }')
        iptables -w -I INPUT ${pos:-1} $r && log "fw: INPUT $pos: $r (there were $was)"
    done
    # the probe's rule for its random port
    while iptables -w -D INPUT -s 192.168.0.0/16 -i wlan0 -p tcp -m tcp --dport 42133 -j ACCEPT 2>/dev/null; do log "fw: the probe's 42133 rule removed"; done
}
fw_off() {
    for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
        while iptables -w -D INPUT -s $net -i wlan0 -p tcp -m tcp --dport $ZC_PORT -j ACCEPT 2>/dev/null; do :; done
    done
}

# ---------------------------------------------------------------- the images
mounted() { $BB grep -q " $1 " $PM; }
# loop devices: Android's are /dev/block/loopN; the ones this service took are listed in $RUN/loops
loop_attach() {   # IMAGE -> prints the device
    for n in 6 7 8 9 10 11 12 13 14 15 5 4 3 2 1 0; do
        L=$T/dev/block/loop$n; [ -e $L ] || continue
        $BB losetup $L > /dev/null 2>&1 && continue          # in use
        $BB losetup $L "$1" 2>/dev/null || continue
        echo "$L $1" >> $RUN/loops; echo $L; return 0
    done
    return 1
}
loop_detach() {   # IMAGE: every loop of ours on it
    [ -f $RUN/loops ] || return 0
    $BB grep -F " $1" $RUN/loops | while read L f; do [ "$f" = "$1" ] && $BB losetup -d $L 2>/dev/null; done
    $BB grep -v -F " $1" $RUN/loops > $RUN/loops.new; mv -f $RUN/loops.new $RUN/loops
}
mount_img() {   # IMAGE DIR
    mounted $2 && return 0
    mkdir -p $2
    L=$(loop_attach "$1") || { log "no free loop device for $1"; return 1; }
    $BB mount -t squashfs -o ro $L $2 && return 0
    log "mount $1 failed"; loop_detach "$1"; return 1
}
shim_bind() {   # a newer shim beside the image ($R/tap/libpulse.so.0, root's, writable by nobody else) over the image's
    f=$R/tap/libpulse.so.0
    [ -f $f ] && [ ! -L $f ] || return 0
    mounted $M/opt/tap/libpulse.so.0 && return 0
    set -- $(ls -ln $f)
    [ "$3" = 0 ] || { log "$f is not root's: the image's shim"; return 0; }
    case "$1" in ?????w????|????????w?) log "$f is writable by others: the image's shim"; return 0;; esac
    $BB mount --bind $f $M/opt/tap/libpulse.so.0 && log "shim: $f" || log "shim: bind of $f failed, the image's"
}
mount_rt() {
    [ -f $R/base.sqsh ] && [ -f $R/soloist.sqsh ] || { log "no image"; return 1; }
    mkdir -p $M $RUN/tmp $RUN/ph
    mount_img $R/base.sqsh $M || return 1
    mount_img $R/soloist.sqsh $M/opt/soloist || return 1
    shim_bind
    mounted $M/dev || $BB mount --bind /dev $M/dev
    mounted $M/proc || $BB mount --bind /proc $M/proc
    mkdir -p $R/data && chmod 700 $R/data
    mounted $M/data || $BB mount --bind $R/data $M/data
    mkdir -p $R/data/crashpad
    mounted $M/data/crashpad || $BB mount -t tmpfs -o size=4m,mode=700 tmpfs $M/data/crashpad
    mounted $M/cache || $BB mount -t tmpfs -o size=${CACHE_MB}m,mode=700 tmpfs $M/cache
    mounted $M/tmp || $BB mount --bind $RUN/tmp $M/tmp
    mounted $M/run || $BB mount --bind $RUN $M/run
    resolv
    mounted $M/etc/resolv.conf || $BB mount --bind $RUN/resolv.conf $M/etc/resolv.conf
    return 0
}
umount_rt() {
    for d in etc/resolv.conf run tmp cache data/crashpad data proc dev opt/soloist opt/tap/libpulse.so.0; do mounted $M/$d && $BB umount $M/$d 2>/dev/null; done
    mounted $M && $BB umount $M 2>/dev/null
    for img in $R/soloist.sqsh $R/base.sqsh; do loop_detach $img; done
}
resolv() {
    GW=$($BB ip route 2>/dev/null | $BB awk '/default/{print $3; exit}')
    : > $RUN/resolv.conf.new
    for d in $(getprop net.dns1) $(getprop net.dns2) $(getprop dhcp.wlan0.dns1) $GW; do
        [ -n "$d" ] && ! $BB grep -q "^nameserver $d\$" $RUN/resolv.conf.new && echo "nameserver $d" >> $RUN/resolv.conf.new
    done
    if [ -s $RUN/resolv.conf.new ] && ! $BB cmp -s $RUN/resolv.conf.new $RUN/resolv.conf 2>/dev/null; then
        if [ -f $RUN/resolv.conf ]; then cat $RUN/resolv.conf.new > $RUN/resolv.conf; else mv $RUN/resolv.conf.new $RUN/resolv.conf; fi
    fi
    [ -f $RUN/resolv.conf ] || : > $RUN/resolv.conf
    rm -f $RUN/resolv.conf.new
}

# the image of a release tarball (soloist, CHANGELOG.md, THIRD_PARTY_LICENSES.txt), made here: Soloist builds are
# not to be redistributed, so the repository has none, and the Echo downloads its own
build_image() {   # TARBALL OUT
    rm -f "$2"
    # sqfstar lives in base.sqsh (/opt/tools: packed there it costs half of what a file on the flash does), run from
    # its mount; bin/sqfstar is used if one is there
    mount_img $R/base.sqsh $M || return 1
    SQ=$M/opt/tools/sqfstar; [ -x $SQ ] || SQ=$R/bin/sqfstar
    $BB zcat "$1" | $SQ -comp zstd -Xcompression-level 15 -b 256K -processors 1 -mem 32M -all-root -no-progress -quiet "$2" > $RUN/sqfstar.log 2>&1 \
        || { log "sqfstar failed: $($BB tail -n 2 $RUN/sqfstar.log)"; rm -f "$2"; return 1; }
    # it runs: --version through the base's loader, from a mount of the new image
    mkdir -p $RUN/check
    mount_img $R/base.sqsh $M || { rm -f "$2"; return 1; }
    mount_img "$2" $RUN/check || { rm -f "$2"; return 1; }
    v=$($LDS $RUN/check/soloist --version 2>&1 | $BB head -n 3 | $BB tr '\n' ' ')
    $BB umount $RUN/check; loop_detach "$2"
    case "$v" in *[0-9].[0-9]*) echo "$v" > "$2.version"; log "image $2: $v"; return 0;; esac
    log "the new build does not run: $v"; rm -f "$2"; return 1
}

# ---------------------------------------------------------------- the processes
pid_of() { cat $RUN/$1.pid 2>/dev/null; }
start_pulse() {   # MODE: tap (null sink) | mixer (pipe sink to mixplay)
    $BB chown 5100:5100 $RUN/ph; chmod 700 $RUN/ph
    if [ "$1" = mixer ]; then
        rm -f $RUN/amzn.fifo; $BB mkfifo $RUN/amzn.fifo; $BB chown 5100:5100 $RUN/amzn.fifo; chmod 600 $RUN/amzn.fifo
        # the reader goes first: pipe-sink must find the fifo already there with someone on the other end
        $HM/runas puffin $GROUPS_MIX $HM/mixplay -t Music -r 48000 -c 2 < $RUN/amzn.fifo > $RUN/mixplay.log 2>&1 &
        echo $! > $RUN/mixplay.pid
        SINK="module-pipe-sink sink_name=amzn file=$RUN/amzn.fifo format=s16le rate=48000 channels=2"
    else
        SINK="module-null-sink sink_name=tap rate=44100 channels=2"
    fi
    ( export HOME=$RUN/ph USER=puffin LD_LIBRARY_PATH=$M/lib PULSE_RUNTIME_PATH=$RUN/ph PULSE_STATE_PATH=$RUN/ph PULSE_CONFIG_PATH=$RUN/ph
      exec $HM/runas puffin audio $LDS $M/bin/pulseaudio --daemonize=no --use-pid-file=no --system=no -n --disable-shm=yes \
        --exit-idle-time=-1 --log-target=stderr --log-level=notice --dl-search-path=$M/lib/pulse/modules \
        -L "module-native-protocol-unix auth-anonymous=1 socket=$RUN/ph/pulse.sock" -L "$SINK" -L module-always-sink \
        < /dev/null > $RUN/pulse.log 2>&1 ) &
    echo $! > $RUN/pulse.pid
    i=0; while [ $i -lt 30 ] && [ ! -S $RUN/ph/pulse.sock ]; do sleep 1; i=$((i + 1)); done
    [ -S $RUN/ph/pulse.sock ] || { log "pulseaudio did not come up: $($BB tail -n 8 $RUN/pulse.log | $BB tr '\n' ' ')"; return 1; }
    chmod 666 $RUN/ph/pulse.sock
    return 0
}
own_ip() {
    a=$($BB ip -4 addr show wlan0 2>/dev/null | $BB awk '/inet /{sub("/.*", "", $2); print $2; exit}')
    [ -n "$a" ] || a=$($BB ifconfig wlan0 2>/dev/null | $BB sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | $BB head -n 1)
    echo "$a"
}
tapfile() {   # where the shim sends: this Echo's address, the plugin's UDP port, the volume map, the plugin's TCP port
    ip=$(own_ip)
    p=$(plugin_port); vm=$(cat $R/volmap 2>/dev/null); [ -n "$vm" ] || vm=linear
    tp=$($BB awk '{print $1; exit}' $PS/tcp_ports 2>/dev/null); [ -n "$tp" ] || tp=0   # 0.1.7: the plugin's TCP port (the shim's stream)
    if [ -n "$ip" ] && [ -n "$p" ] && [ "$MODE" = tap ]; then n="$ip $p $vm $tp"; else n="none 0 $vm 0"; fi
    [ "$n" = "$(cat $RUN/tap 2>/dev/null)" ] || { echo "$n" > $RUN/tap.new && mv -f $RUN/tap.new $RUN/tap; log "tap: $n"; }
}
start_soloist() {
    : > $RUN/soloist.exit
    rm -f $RUN/soloist.exit
    nm=$(cfg name 3); [ -n "$nm" ] || nm=$NAME
    vol=$(cfg volume 1); [ -n "$vol" ] || vol=$VOLUME
    mkdir -p $M/cache/sp $M/cache/spdata 2>/dev/null; [ -L $R/data/cache ] || { rm -rf $R/data/cache; ln -s /cache/spdata $R/data/cache; }   # Soloist's metadata cache: RAM, not the flash
    ( export HOME=/data XDG_RUNTIME_DIR=/run XDG_CACHE_HOME=/cache PULSE_SERVER=unix:/run/ph/pulse.sock \
             SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt SSL_CERT_DIR=/etc/ssl/certs LD_LIBRARY_PATH=/opt/tap:/lib \
             SOLOIST_ZC_PORT=$ZC_PORT SOLOIST_TAP_FILE=/run/tap SOLOSHIM_TLENGTH_MS=2000
      $HM/runas root 3990,inet,audio $BB chroot $M /lib/ld-linux-armhf.so.3 --preload /opt/tap/libpulse.so.0 /opt/soloist/soloist -n "$nm" -D /data -C /cache/sp -z 100 \
            -i "$vol" -w $WS < /dev/null >> $RUN/soloist.log 2>&1 &
      sp=$!; echo $sp > $RUN/soloist.pid
      wait $sp; echo $? > $RUN/soloist.exit ) &
    echo $! > $RUN/soloist.wrap
    sleep 1
    echo "$nm" > $RUN/name.running
    log "soloist started ($MODE, \"$nm\", volume $vol, pid $(pid_of soloist))"
}
start_trace() {
    ( exec $HM/runas root 3990,inet,audio $BB chroot $M /opt/soloist/soloist ctl -w $WS trace < /dev/null 2>> $RUN/trace.err ) \
        | $BB awk -v out=$RUN/sp.state -v raw=$RUN/trace.sample -f $R/trace.awk &
    nap 200000
    echo $(pidof_trace) > $RUN/trace.pid
}
pidof_trace() { for p in $(pidof soloist); do $BB tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | $BB grep -q " ctl -w $WS trace" && echo $p; done; }
ctl() { $HM/runas root 3990,inet,audio $BB chroot $M /opt/soloist/soloist ctl -w $WS "$@" < /dev/null >> $RUN/ctl.log 2>&1; }
killwait() {   # PID...: TERM, then KILL after 5 s
    for p in "$@"; do alive $p && kill $p 2>/dev/null; done
    i=0; while [ $i -lt 10 ]; do a=; for p in "$@"; do alive $p && a=1; done; [ -z "$a" ] && return 0; nap 500000; i=$((i + 1)); done
    for p in "$@"; do alive $p && kill -9 $p 2>/dev/null; done; return 0
}
stop_soloist() {
    killwait $(pidof_trace) $(pid_of soloist)
    w=$(cat $RUN/soloist.wrap 2>/dev/null)
    i=0; while alive "$w" && [ $i -lt 10 ]; do nap 300000; i=$((i + 1)); done
    rm -f $RUN/soloist.pid $RUN/soloist.wrap $RUN/soloist.exit $RUN/trace.pid $RUN/sp.state
}
stop_audio() {
    killwait $(pid_of mixplay) $(pid_of pulse)
    rm -f $RUN/mixplay.pid $RUN/pulse.pid $RUN/ph/pulse.sock $RUN/amzn.fifo
}
stop_all() { stop_soloist; stop_audio; }

# ---------------------------------------------------------------- the API key: from the plugin's setting, or the file
# Never on a command line, never in a log: stdin to `setup-api-key`, and only a hash of it is kept to see a change
key_apply() {
    h=
    if [ -n "$(cfg api_key 5)" ]; then
        h=$($BB sed -n 's/^api_key:5=//p' $PS/config | $BB head -n 1 | $BB tr -d '\r\n\t ' | $BB sha256sum | $BB cut -c1-16)
        [ "$h" = "$(cat $R/key.hash 2>/dev/null)" ] && return 0
        $BB sed -n 's/^api_key:5=//p' $PS/config | $BB head -n 1 | $BB tr -d '\r\n\t ' | \
            $HM/runas root 3990,inet,audio $BB chroot $M /opt/soloist/soloist setup-api-key --data-dir /data > $RUN/setupkey.log 2>&1
    elif [ ! -s $R/data/credentials/api_key ] && [ -s $R/apikey ]; then
        h=file
        $BB tr -d '\r\n\t ' < $R/apikey | $HM/runas root 3990,inet,audio $BB chroot $M /opt/soloist/soloist setup-api-key --data-dir /data > $RUN/setupkey.log 2>&1
    else
        return 0
    fi
    rc=$?
    if [ $rc = 0 ]; then echo "$h" > $R/key.hash; chmod 600 $R/key.hash; event "API key set (from the $([ "$h" = file ] && echo file || echo plugin setting))"
    else event "setup-api-key failed (exit $rc)"; fi
    chmod -R go-rwx $R/data 2>/dev/null
    return $rc
}
has_key() { [ -s $R/data/credentials/api_key ]; }

# ---------------------------------------------------------------- volume map: learnt from what Soloist says and the shim saw
learn_volmap() {
    P=$($BB sed -n 's/^volume=//p' $RUN/sp.state 2>/dev/null)
    RAW=$($BB grep -o "volume raw [0-9]*" $RUN/soloist.log 2>/dev/null | $BB tail -n 1 | $BB awk '{print $3}')
    [ -n "$P" ] && [ -n "$RAW" ] && [ "$P" -ge 10 ] && [ "$P" -le 90 ] || return 0
    [ "$P:$RAW" = "$(cat $RUN/volmap.seen 2>/dev/null)" ] && return 0
    echo "$P:$RAW" > $RUN/volmap.seen
    vm=$($BB awk -v p=$P -v r=$RAW 'BEGIN { x = r / 65536; l = x * 100 - p; c = x * x * x * 100 - p; if (l < 0) l = -l; if (c < 0) c = -c;
                                            if (l <= 3 && l <= c) print "linear"; else if (c <= 3) print "cubic" }')
    [ -n "$vm" ] && [ "$vm" != "$(cat $R/volmap 2>/dev/null)" ] && { echo $vm > $R/volmap; event "volume map: $vm (Soloist $P%, PulseAudio $RAW)"; }
}

# ---------------------------------------------------------------- what the plugin shows
# "client expires in 89 days" at Soloist's start: the date it expires on is kept, the days counted from it
expiry_learn() {
    n=$($BB grep -o "expires in [0-9]* day" $RUN/soloist.log 2>/dev/null | $BB tail -n 1 | $BB awk '{print $3}')
    [ -n "$n" ] && [ "$n" != "$(cat $RUN/expiry.seen 2>/dev/null)" ] || return 0
    echo "$n" > $RUN/expiry.seen; echo $(( $($BB date +%s) + n * 86400 )) > $R/expiry
}
days_left() { e=$(cat $R/expiry 2>/dev/null); [ -n "$e" ] && echo $(( (e - $($BB date +%s) + 43200) / 86400 )); }
# Amazon's crash reports pile up on /data (dropbox zips, tombstones, logd zips): gone every 10 minutes, so the plugin
# install keeps its 32 MB.  Only these; never .tmp files, seq, or anything in /data/davs
clean_dropbox() {
    for f in $T/data/acedropbox/*.zip $T/data/acedropbox/SYSTEM_TOMBSTONE* $T/data/logd/*.zip; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        case "$f" in *.tmp|*/seq) continue;; esac
        rm -f "$f"
    done
}
# FireOS lowmemorykiller kills hassmic plugins (oom_score_adj 900) whenever page cache drops below 64 MB,
# even with >100 MB RAM free. Move hassmic's plugin children to -100 (exempt from LMK, still OOM-killable)
# and lower the adj-900 LMK threshold from 64 MB to 32 MB so freshly spawned plugins survive until caught.
# PID KB: delete the oldest audio cache files (not open by PID, untouched for 180 s) until about KB are freed
prune_cache() {
    open=$(ls -l /proc/$1/fd 2>/dev/null | $BB awk '{print $NF}' | $BB grep /cache/ | $BB sed 's#^/cache/#'"$M"'/cache/#')
    now=$($BB date +%s)
    $BB nice -n 19 $BB find $M/cache/sp -type f -exec $BB stat -c '%Y %s %n' {} + 2>/dev/null | $BB sort -n | \
    while read mt sz f; do
        [ $((now - mt)) -ge 180 ] || break
        case "$open" in *"$f"*) continue;; esac
        rm -f "$f" 2>/dev/null; freed=$(( ${freed:-0} + sz / 1024 ))
        [ $freed -ge $2 ] && break
    done
}
# Soloist's threads at nice -10 (PulseAudio runs at -11), so decoding a new track never starves the audio
boost_soloist() {
    _bp=$(pid_of soloist); alive "$_bp" || return 0
    for _bt in /proc/$_bp/task/*; do $BB renice -10 -p ${_bt##*/} >/dev/null 2>&1; done
}
protect_plugins() {
    LMK=/sys/module/lowmemorykiller/parameters/minfree
    if [ -w "$LMK" ]; then
        case "$(cat "$LMK" 2>/dev/null)" in
        1536,2048,4096,8192,16384,16384) echo "1536,2048,4096,6144,8192,8192" > "$LMK" 2>/dev/null;;
        esac
    fi
    for f in /proc/[0-9]*/oom_score_adj; do
        { read a < "$f"; } 2>/dev/null || continue
        [ "$a" = "900" ] || continue
        p=${f%/oom_score_adj}
        { read c < "$p/comm"; } 2>/dev/null || continue
        [ "$c" = "4" ] && { echo -100 > "$f"; } 2>/dev/null
    done
}
rotate() {   # the logs in RAM: the last 1000 lines of any over 256 kB
    for f in soloist.log service.log ctl.log pulse.log trace.err mixplay.log; do
        [ "$($BB stat -c %s $RUN/$f 2>/dev/null || echo 0)" -gt 262144 ] || continue
        $BB tail -n 1000 $RUN/$f > $RUN/$f.new; cat $RUN/$f.new > $RUN/$f; rm -f $RUN/$f.new
    done
}
status_write() {
    st=$($BB sed -n 's/^status=//p' $RUN/sp.state 2>/dev/null)
    li=$($BB sed -n 's/^logged_in=//p' $RUN/sp.state 2>/dev/null)
    ac=$($BB sed -n 's/^is_active=//p' $RUN/sp.state 2>/dev/null)
    ti=$($BB sed -n 's/^title=//p' $RUN/sp.state 2>/dev/null)
    ar=$($BB sed -n 's/^artist=//p' $RUN/sp.state 2>/dev/null)
    expiry_learn; d=$(days_left)
    ver=$(cat $R/soloist.sqsh.version 2>/dev/null | $BB awk '{print $2}')
    nm=$(cat $RUN/name.running 2>/dev/null)
    case "$1" in
    "") if [ "$li" = true ]; then
            case "$st" in playing) line="playing";; paused) line="paused";; buffering) line="buffering";; *) line="ready";; esac
            [ "$ac" = true ] && line="$line (active device)" || line="$line (logged in, not the active device)"
        elif [ -n "$li" ]; then line="waiting for Spotify: pick \"$nm\" in the Spotify app once (same Wi-Fi)"
        else line="starting"; fi
        [ "$MODE" = mixer ] && line="$line [mixer mode]";;
    *) line=$1; ti=; ar=;;
    esac
    [ -n "$d" ] && [ "$d" -le 14 ] && line="$line; build expires in $d days: it renews itself when nothing plays"
    status_put "line=$line
title=$ti
artist=$ar
days=$d
version=$ver"
}

# ---------------------------------------------------------------- update: download, build, check, swap
update() {   # [TARBALL]: a release tarball already on the Echo (the PC's installer pushes one); else downloaded
    U=$RUN/upd; mkdir -p $U
    TB=$U/soloist.tar.gz
    if [ -n "$1" ]; then TB=$1
    else
        [ "$(memkb)" -ge 40000 ] || { log "update: not enough RAM free"; return 1; }
        log "update: downloading $URL"
        $HM/runas root 3990,inet $R/bin/soloist-fetch "$URL" $U/soloist.tar.gz $CA > $U/fetch.log 2>&1 \
            || { event "update: download failed: $($BB tail -n 1 $U/fetch.log)"; rm -rf $U; return 1; }
    fi
    $BB tar tzf $TB 2>/dev/null | $BB grep -qx soloist || { event "update: not a Soloist arm32 archive"; rm -rf $U; return 1; }
    # the new image: on the flash next to the old one if that leaves FREE_KEEP_KB free, else in RAM first
    need=$((11 * 1024 + 1024))
    if [ $(( $(freekb) - need )) -ge $FREE_KEEP_KB ]; then NEW=$R/soloist.sqsh.new; else NEW=$U/soloist.sqsh; fi
    build_image $TB $NEW || { event "update: the image could not be made"; rm -rf $U; rm -f $R/soloist.sqsh.new; return 1; }
    new_v=$(cat $NEW.version)
    if [ -f $R/soloist.sqsh.version ] && [ "$new_v" = "$(cat $R/soloist.sqsh.version)" ] && [ -f $R/soloist.sqsh ]; then
        event "update: already the newest build ($new_v)"; rm -rf $U; rm -f $R/soloist.sqsh.new $R/soloist.sqsh.new.version; return 0
    fi
    stop_soloist
    mounted $M/opt/soloist && $BB umount $M/opt/soloist
    loop_detach $R/soloist.sqsh
    if [ "$NEW" = $R/soloist.sqsh.new ]; then mv -f $NEW $R/soloist.sqsh
    else rm -f $R/soloist.sqsh; cp $NEW $R/soloist.sqsh.part && mv -f $R/soloist.sqsh.part $R/soloist.sqsh || { event "update: copy to the flash failed"; rm -f $R/soloist.sqsh.part; rm -rf $U; return 1; }; fi
    mv -f $NEW.version $R/soloist.sqsh.version
    chmod 600 $R/soloist.sqsh
    rm -rf $U; rm -f $R/expiry $R/expired
    event "update: installed $new_v"
    return 0
}

# (0.1.8) the build renews itself.  Spotify's Soloist builds expire (about 90 days, "client expires in N days"; exit 10
# after), so the newest one is fetched by itself: from 7 days before, only while nothing plays (an update stops
# Soloist), every 6 hours until the date moves; once expired, at once and then every hour.  "Already the newest
# build" stops nothing.  Update on the card still does it by hand.
auto_renew() {
    [ $t -ge $t_renew ] || return 0
    exp=; d=; [ -f $R/expired ] && exp=1
    if [ -z "$exp" ]; then
        d=$(days_left); [ -n "$d" ] && [ "$d" -le 7 ] || return 0
        case "$($BB sed -n 's/^status=//p' $RUN/sp.state 2>/dev/null)" in playing|buffering) return 0;; esac
        t_renew=$((t + 21600))
    else t_renew=$((t + 3600)); fi
    event "renewing the Soloist build by itself (days left: ${d:-0}${exp:+, expired})"
    status_write "renewing the Soloist build (downloading the newest)"
    if update; then
        rm -f $RUN/expiry.seen
        [ -n "$exp" ] && { rm -f $R/expired; MODE=; next_try=0; back=5; }
        status_write "the Soloist build is renewed"
    else status_write "the build could not be renewed yet: tried again later"; fi
}

# ---------------------------------------------------------------- the supervisor
daemon() {
    mkdir -p $RUN && chmod 755 $RUN
    echo $$ > $RUN/daemon.pid; cat /proc/sys/kernel/random/boot_id > $RUN/daemon.boot
    trap 'stop_all; umount_rt; rm -f $RUN/daemon.pid; log "daemon stopped"; exit 0' TERM INT
    log "daemon $$ starting"
    MODE=; want=; tick=0; back=5; next_try=0; t_fw=0; t_cache=0; t_trace=0; t_rot=0; t_drop=0; t_renew=$(( $($BB date +%s) + 120 )); cmd_last=$(store_get cmd); vol_last=$(store_get vol); cfg_last=
    while :; do
        t=$($BB date +%s)
        [ $t -ge $t_fw ] && { fw; resolv; t_fw=$((t + 30)); }
        [ $t -ge $t_rot ] && { rotate; expiry_learn; protect_plugins; boost_soloist; t_rot=$((t + 60)); }
        [ $t -ge $t_drop ] && { clean_dropbox; t_drop=$((t + 600)); }
        case "$MODE" in tap|mixer|expired) auto_renew;; esac
        # which mode: the plugin's (tap), the mixer's (no plugin), or none (the plugin switched off, or not running);
        # looked at every 5 s (netstat is not free), at once after a change of mode
        tick=$((tick + 1))
        if [ -z "$MODE" ] || [ $((tick % 5)) = 1 ]; then
            if plugin_enabled; then if plugin_listening; then want=tap; else want=wait; fi
            elif plugin_installed; then want=off
            else want=mixer; fi
            [ -f $R/expired ] && want=expired
            [ -f $R/disabled ] && want=off
        fi
        if [ "$want" != "$MODE" ]; then
            log "mode: ${MODE:-none} -> $want"
            stop_all; MODE=$want; next_try=0; back=5
            case $MODE in
            off) status_write "switched off";;
            wait) status_write "waiting for the plugin to run";;
            expired) status_write "the Soloist build expired: press Update";;
            esac
        fi
        if [ "$MODE" = tap ] || [ "$MODE" = mixer ]; then
            tapfile
            sp=$(pid_of soloist)
            if ! alive "$sp" && [ $t -ge $next_try ]; then
                if [ -f $RUN/soloist.exit ]; then
                    rc=$(cat $RUN/soloist.exit); rm -f $RUN/soloist.exit
                    if [ "$rc" = 10 ]; then
                        event "soloist exited 10: this build expired"; touch $R/expired; stop_all; MODE=expired
                        status_write "the Soloist build expired: press Update"; sleep 1; continue
                    fi
                    event "soloist exited $rc; again in ${back}s"; next_try=$((t + back)); back=$((back * 2)); [ $back -gt 300 ] && back=300
                    status_write "restarting after an exit ($rc)"
                    killwait $(pidof_trace)
                    sleep 1; continue
                fi
                if [ "$(memkb)" -lt $MIN_MEM_KB ]; then
                    [ -f $RUN/lowmem ] || event "only $(memkb) kB RAM available (needs $MIN_MEM_KB): waiting"; touch $RUN/lowmem
                    status_write "waiting for free memory"; next_try=$((t + 30))
                else
                    rm -f $RUN/lowmem
                    if mount_rt; then
                        alive "$(pid_of pulse)" || start_pulse $MODE || { stop_audio; next_try=$((t + back)); back=$((back * 2)); [ $back -gt 300 ] && back=300; sleep 1; continue; }
                        key_apply
                        if has_key; then start_soloist; started=$t
                        else status_write "no API key: type it on the plugin's settings"; next_try=$((t + 30)); fi
                    else status_write "the Soloist image is missing: press Update"; next_try=$((t + 60)); fi
                fi
            fi
            sp=$(pid_of soloist)
            if alive "$sp"; then
                [ -n "$started" ] && [ $((t - started)) -gt 120 ] && { back=5; started=; }
                [ -z "$(pidof_trace)" ] && [ $t -ge $t_trace ] && [ $((t - ${started:-0})) -ge 3 -o -z "$started" ] && { start_trace; t_trace=$((t + 10)); }
                [ $((tick % 2)) = 0 ] && { status_write; learn_volmap; }
                # the cache, a tmpfs: small gentle prunes (at 60%, about 6 MB at a time) of the oldest files Soloist
                # has not touched for 3 minutes and does not hold open, at low priority, so playback never stalls;
                # a restart only as a last resort at 95%
                if [ $t -ge $t_cache ]; then t_cache=$((t + 60))
                    use=$(df -k $M/cache 2>/dev/null | $BB awk 'NR==2{print int($3 * 100 / $2)}')
                    if [ -n "$use" ] && [ $use -ge 60 ]; then
                        prune_cache "$sp" 6144
                        use=$(df -k $M/cache 2>/dev/null | $BB awk 'NR==2{print int($3 * 100 / $2)}')
                        if [ -n "$use" ] && [ $use -ge 95 ]; then
                            event "cache ${use}% full after prune: restarting with it empty"; stop_soloist; rm -rf $M/cache/* 2>/dev/null; next_try=0
                        fi
                    fi
                fi
            fi
        fi
        # what the plugin asks: its buttons and the Echo's media keys (storage "cmd"), the Echo's volume (storage "vol")
        c=$(store_get cmd)
        if [ -n "$c" ] && [ "$c" != "$cmd_last" ]; then cmd_last=$c; a=${c#* }
            log "plugin asks: $a"
            case "$a" in
            pause) ctl pause;; play) ctl play;; next) ctl next;; prev) ctl prev;;
            restart) event "restart asked"; rm -f $R/expired; stop_soloist; next_try=0; back=5; [ "$MODE" = expired ] && MODE=;;
            update) status_write "downloading the newest Soloist build"
                    if update; then rm -f $R/expired; MODE=; status_write "updated: starting"; else status_write "update failed (see events.log)"; fi;;
            esac
        fi
        v=$(store_get vol)
        if [ -n "$v" ] && [ "$v" != "$vol_last" ]; then vol_last=$v; n=${v#* }
            case "$n" in ''|*[!0-9]*) ;; *) alive "$(pid_of soloist)" && ctl volume $n;; esac
        fi
        # settings: a new name or default volume restarts Soloist, a new key is set
        cm=$($BB stat -c %Y $PS/config 2>/dev/null)
        if [ "$cm" != "$cfg_last" ]; then
            if [ -n "$cfg_last" ]; then
                nm=$(cfg name 3); [ -n "$nm" ] || nm=$NAME
                h=$(cfg api_key 5 | $BB tr -d '\r\n\t ' | $BB sha256sum | $BB cut -c1-16)
                if [ "$nm" != "$(cat $RUN/name.running 2>/dev/null)" ] || { [ -n "$(cfg api_key 5)" ] && [ "$h" != "$(cat $R/key.hash 2>/dev/null)" ]; }; then
                    event "settings changed: restarting Soloist"; stop_soloist; rm -f $R/expired; next_try=0
                fi
            fi
            cfg_last=$cm
        fi
        sleep 1
    done
}

# whatever a daemon that died left: processes of the chroot or of /dev/soloist, the mounts, the loops
cleanup() {
    ps=
    for d in /proc/[0-9]*; do
        p=${d#/proc/}; [ "$p" = $$ ] && continue
        r=$($BB readlink $d/root 2>/dev/null); c=$($BB tr '\0' ' ' < $d/cmdline 2>/dev/null)
        case "$r" in $M) ps="$ps $p"; continue;; esac
        case "$c" in *soloist-service.sh*) ;; *"$M/"*|*"$RUN/"*) ps="$ps $p";; esac
    done
    q=$(pid_of mixplay); alive "$q" && ps="$ps $q"
    [ -n "$ps" ] && killwait $ps
    umount_rt
    rm -f $RUN/ph/pulse.sock $RUN/amzn.fifo $RUN/*.pid $RUN/soloist.wrap $RUN/soloist.exit $RUN/sp.state $RUN/loops $RUN/status.last
}

# ---------------------------------------------------------------- by hand
show() {
    echo "== Soloist service ($(now))"
    p=$(pid_of daemon); alive "$p" && echo "daemon: running (pid $p)" || echo "daemon: NOT running"
    for n in pulse mixplay soloist; do q=$(pid_of $n); alive "$q" && echo "$n: pid $q, $($BB awk '/VmRSS/{print $2" "$3}' /proc/$q/status)"; done
    echo "mode: $(plugin_enabled && echo plugin || { plugin_installed && echo 'plugin switched off' || echo 'mixer (no plugin)'; })"
    echo "status: $($BB sed -n 's/^line=//p' $PS/storage/status 2>/dev/null)"
    [ -f $R/expired ] && echo "EXPIRED: press Update on the plugin's card (or: $SH $R/soloist-service.sh update)"
    echo "build: $(cat $R/soloist.sqsh.version 2>/dev/null); days left: $(days_left)"
    echo "tap: $(cat $RUN/tap 2>/dev/null); volume map: $(cat $R/volmap 2>/dev/null || echo linear)"
    echo "zeroconf: $($BB netstat -lnt 2>/dev/null | $BB grep -c ":$ZC_PORT ") listener(s) on $ZC_PORT; rules: $(iptables -w -S INPUT | $BB grep -c -- "--dport $ZC_PORT -j ACCEPT")"
    echo "cache: $(df -k $M/cache 2>/dev/null | $BB awk 'NR==2{print $3" of "$2" kB"}')"
    echo "data: $($BB du -sk $R/data 2>/dev/null | $BB cut -f1) kB; /data free: $(freekb) kB; RAM available: $(memkb) kB"
    echo "-- events"; $BB tail -n 8 $R/events.log 2>/dev/null
    echo "-- soloist log"; $BB tail -n 12 $RUN/soloist.log 2>/dev/null | $BB cut -c1-200
}
case "$1" in
daemon) daemon;;
cleanup) cleanup;;
fw-off) fw_off;;
status) show;;
fw) fw;;
build-image) build_image "$2" "$3";;
update)   # by hand: the daemon stopped for it, started again after
    $SH $R/launch.sh stop; mkdir -p $RUN; update "$2"; rc=$?; $SH $R/launch.sh start; exit $rc;;
restart) $SH $R/launch.sh restart;;
stop) $SH $R/launch.sh stop;;
selftest)   # a second of a quiet tone through the shim to the plugin (plays on the Echo): the path without Spotify
    [ -S $RUN/ph/pulse.sock ] || { echo "pulseaudio is not running"; exit 1; }
    ( export LD_LIBRARY_PATH=/opt/tap:/lib SOLOIST_TAP_FILE=/run/tap SOLOSHIM_DEBUG=1
      $BB chroot $M /bin/pacat --server=unix:/run/ph/pulse.sock --rate=44100 --channels=2 --format=s16le --raw /tone.raw ) 2>&1 | $BB tail -n 4;;
*) echo "usage: $0 daemon|status|update [TARBALL]|restart|stop|fw|selftest"; exit 2;;
esac
