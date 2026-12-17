#!/bin/sh
# Runs the service's scripts against a fake Echo on a Linux PC: no root, nothing mounted, no firewall touched.
# Stubs stand in for busybox's losetup/mount/umount/chroot/netstat/ip/chown, iptables, getprop, df, pidof, hassmic's
# runas and mixplay, PulseAudio, sqfstar, soloist-fetch and Soloist itself (tests/fake-soloist.sh).
#   sh tests/run.sh MAIN_SH        MAIN_SH: a copy of hassmic's scripts/system/main.sh
# Needs mksh (Android's /system/bin/sh), busybox and python3.
set -u
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(dirname "$HERE")
MAIN_SRC=${1:?usage: run.sh MAIN_SH}
T=$(mktemp -d /tmp/soloist-test.XXXXXX); export SOLOIST_TEST_ROOT=$T
FAILS=0
ok() { echo "ok   $*"; }
no() { echo "FAIL $*"; FAILS=$((FAILS + 1)); }
check() { if eval "$1"; then ok "$2"; else no "$2"; fi; }
until_() { n=0; while [ $n -lt ${2:-20} ]; do eval "$1" && return 0; sleep 1; n=$((n + 1)); done; return 1; }
R=$T/data/local/soloist; RUN=$T/dev/soloist; PS=$T/data/local/hassmic/state/plugins/soloist; MAIN=$T/data/local/hassmic/sys/main.sh
F=$T/fake

mkdir -p $T/system/bin $T/sbin/root-adb $T/stub $F $T/data/local/hassmic/sys $PS/pkg $PS/storage $R $T/dev $T/stage
ln -s "$(command -v mksh)" $T/system/bin/sh
: > $T/proc-mounts
mkdir -p $T/dev/block; for n in 0 1 2 3 4 5 6 7; do : > $T/dev/block/loop$n; done
# hassmic's main.sh, with the two hooks the Echo has (net-keeper's, wifisetup's) after roam.sh's line
awk '{ print } /^\[ -f \$D\/roam.sh \] && \. \$D\/roam.sh$/ {
  print "[ -f /data/local/netkeeper-fix/launch.sh ] && /system/bin/sh /data/local/netkeeper-fix/launch.sh \"$1\" < /dev/null > /dev/null 2>&1   # netkeeper-fix-hook (x)"
  print "[ -f /data/local/wifisetup/launch.sh ] && /system/bin/sh /data/local/wifisetup/launch.sh \"$1\" < /dev/null > /dev/null 2>&1   # wifisetup-hook (x)" }' "$MAIN_SRC" > $MAIN
cp $MAIN $T/main.sh.orig

# ---- the busybox wrapper: the applets that act on the system are faked, the rest is busybox's
cat > $T/sbin/root-adb/busybox <<'EOF'
#!/bin/sh
T=$SOLOIST_TEST_ROOT; PM=$T/proc-mounts
a=$1; shift
case "$a" in
losetup)
    if [ "$1" = -d ]; then grep -v "^$2 " $T/loops > $T/loops.n 2>/dev/null; mv $T/loops.n $T/loops; exit 0; fi
    if [ $# = 1 ]; then grep -q "^$1 " $T/loops 2>/dev/null; exit $?; fi
    [ -f "$2" ] || exit 1; echo "$1 $2" >> $T/loops; exit 0;;
mount)
    if [ "$1" = --bind ]; then src=$2; dst=$3
        [ -e "$dst" ] || { echo "mount: $dst: no such file" >&2; exit 1; }
        echo "$src $dst bind rw 0 0" >> $PM
        if [ -d "$dst" ] && [ -d "$src" ]; then rmdir "$dst" 2>/dev/null && ln -s "$src" "$dst"; fi
        exit 0; fi
    ty=; while [ $# -gt 2 ]; do case "$1" in -t) ty=$2; shift 2;; -o) shift 2;; *) shift;; esac; done
    src=$1; dst=$2; [ -d "$dst" ] || { echo "mount: $dst: not a dir" >&2; exit 1; }
    if [ "$ty" = squashfs ]; then
        img=$(grep "^$src " $T/loops | cut -d' ' -f2); [ -n "$img" ] || exit 1
        case "$(head -c 4 "$img")" in
        BASE) mkdir -p $dst/bin $dst/lib $dst/etc/ssl/certs $dst/opt/tap $dst/opt/soloist $dst/data $dst/run $dst/tmp $dst/dev $dst/proc $dst/cache
              : > $dst/etc/resolv.conf; echo ca > $dst/etc/ssl/certs/ca-certificates.crt
              printf '#!/bin/sh\nshift 2; exec "$@"\n' > $dst/lib/ld-linux-armhf.so.3; chmod 755 $dst/lib/ld-linux-armhf.so.3
              cp $T/fake/pulseaudio $dst/bin/pulseaudio; echo "$img" > $dst/.img;;
        SOLO) cp $T/fake/soloist $dst/soloist; tail -n +2 "$img" | head -n 1 > $dst/.version; echo "$img" > $dst/.img;;
        *) exit 1;;
        esac
    fi
    echo "$src $dst ${ty:-x} ro 0 0" >> $PM; exit 0;;
umount)
    dst=$1; grep -q " $dst " $PM || { echo "umount: $dst: not mounted" >&2; exit 1; }
    grep -n " $dst " $PM | tail -n 1 | cut -d: -f1 > $T/um.n; n=$(cat $T/um.n); sed -i "${n}d" $PM
    if [ -L "$dst" ]; then rm "$dst"; mkdir "$dst"; fi
    case " $(sed -n "\$p" /dev/null) " in *) ;; esac
    exit 0;;
chroot)
    root=$1; cmd=$2; shift 2; export FAKE_ROOT=$root; exec "$root$cmd" "$@";;
netstat)
    [ -f $T/fake/plugin_up ] && echo "udp        0      0 0.0.0.0:28940           0.0.0.0:*"
    for p in $(cat $T/dev/soloist/soloist.pid 2>/dev/null); do kill -0 $p 2>/dev/null && echo "tcp        0      0 0.0.0.0:7870            0.0.0.0:*               LISTEN"; done
    exit 0;;
ip) case "$*" in *addr*) echo "    inet 192.168.1.19/24 brd 192.168.1.255 scope global wlan0";; *route*) echo "default via 192.168.1.1 dev wlan0";; esac; exit 0;;
chown) exit 0;;
esac
exec busybox "$a" "$@"
EOF
chmod 755 $T/sbin/root-adb/busybox
# ---- iptables: the rules of INPUT in a file
cat > $T/stub/iptables <<'EOF'
#!/bin/sh
F=$SOLOIST_TEST_ROOT/iptables.rules; touch $F
[ "$1" = -w ] && shift
op=$1; ch=$2; shift 2; rule="$*"
case "$op" in
-S) echo "-P INPUT DROP"; cat $F;;
-A) echo "-A $ch $rule" >> $F;;
-I) pos=$1; shift; rule="$*"; n=$(wc -l < $F); if [ $pos -gt $n ]; then echo "-A $ch $rule" >> $F; else sed -i "${pos}i -A $ch $rule" $F; fi;;
-D) n=$(grep -n -x -F -- "-A $ch $rule" $F | head -n 1 | cut -d: -f1); [ -n "$n" ] || exit 1; sed -i "${n}d" $F;;
esac
EOF
cat > $T/stub/getprop <<'EOF'
#!/bin/sh
case "$1" in net.dns1) echo 192.168.1.1;; esac
EOF
cat > $T/stub/df <<'EOF'
#!/bin/sh
echo "Filesystem 1K-blocks Used Available Use% Mounted on"
case "$*" in *cache*) echo "tmpfs 49152 $(cat $SOLOIST_TEST_ROOT/fake/cache_used 2>/dev/null || echo 100) 49000 1% /c";;
*) echo "/dev/ubi1_3 145044 100000 $(cat $SOLOIST_TEST_ROOT/fake/free 2>/dev/null || echo 41000) 70% /data";; esac
EOF
cat > $T/stub/pidof <<'EOF'
#!/bin/sh
for d in /proc/[0-9]*; do
    a0=$(tr '\0' '\n' < $d/cmdline 2>/dev/null | head -n 2 | tr '\n' ' ')
    for w in $a0; do [ "${w##*/}" = "$1" ] && { printf '%s ' ${d#/proc/}; break; }; done
done; echo
EOF
cat > $T/stub/chown <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 $T/stub/*
# ---- hassmic's runas and mixplay
cat > $T/data/local/hassmic/sys/runas <<'EOF'
#!/bin/sh
while case "$1" in -r|-Z|-c|-C) true;; *) false;; esac; do shift 2; done
echo "$1 $2" >> $SOLOIST_TEST_ROOT/fake/runas.calls
shift 2; exec "$@"
EOF
cat > $T/data/local/hassmic/sys/mixplay <<'EOF'
#!/bin/sh
echo "mixplay $*" >> $SOLOIST_TEST_ROOT/fake/mixplay.calls; exec cat > /dev/null
EOF
chmod 755 $T/data/local/hassmic/sys/runas $T/data/local/hassmic/sys/mixplay
# ---- PulseAudio: a unix socket at socket=, a fifo at file=
cat > $F/pulseaudio <<'EOF'
#!/bin/sh
sock=; fifo=
for a in "$@"; do for w in $a; do case "$w" in socket=*) sock=${w#socket=};; file=*) fifo=${w#file=};; esac; done; done
[ -n "$fifo" ] && mkfifo "$fifo"
exec python3 -c 'import socket,sys,time,os
s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(1)
fifo=sys.argv[2]
if fifo: f=open(fifo,"wb")
while True: time.sleep(1)' "$sock" "$fifo"
EOF
cp "$HERE/fake-soloist.sh" $F/soloist
chmod 755 $F/pulseaudio $F/soloist
# ---- the staging folder the PC pushes
cp $REPO/service/soloist-service.sh $REPO/service/launch.sh $REPO/service/trace.awk $REPO/service/soloist.conf \
   $REPO/service/install.sh $REPO/service/uninstall.sh $T/stage/
printf 'BASE\n' > $T/stage/base.sqsh
cat > $T/stage/sqfstar <<'EOF'
#!/bin/sh
# fake: the image is SOLO and the version line of the tarball's soloist
out=; for a in "$@"; do case "$a" in -*) ;; [0-9]*|*M) ;; *) out=$a;; esac; done
d=$(mktemp -d); tar xf - -C $d; printf 'SOLO\n%s\n' "$(sed -n 's/^#VERSION //p' $d/soloist)" > "$out"; rm -rf $d
EOF
cat > $T/stage/soloist-fetch <<'EOF'
#!/bin/sh
[ -f $SOLOIST_TEST_ROOT/fake/download.tar.gz ] || { echo "download failed: Could not resolve host (HTTP 0)" >&2; exit 1; }
cp $SOLOIST_TEST_ROOT/fake/download.tar.gz "$2"; echo "downloaded (HTTP 200)" >&2
EOF
chmod 755 $T/stage/sqfstar $T/stage/soloist-fetch
( cd $T/stage && sha256sum soloist-service.sh launch.sh trace.awk soloist.conf install.sh uninstall.sh base.sqsh sqfstar soloist-fetch > SHA256SUMS )
mk_tarball() {   # VERSION OUT
    d=$(mktemp -d); printf '#!/bin/sh\n#VERSION soloist %s build 1 (20261210)\n' "$1" > $d/soloist; echo c > $d/CHANGELOG.md; echo l > $d/THIRD_PARTY_LICENSES.txt
    tar czf "$2" -C $d soloist CHANGELOG.md THIRD_PARTY_LICENSES.txt; rm -rf $d
}
mk_tarball 2.0.0.19 $T/dev/soloist_release_arm32.tar.gz
# ---- the probe as it is on the Echo, the API key file, the plugin installed and running
printf '#!/bin/sh\necho "[probe] stopped"; touch %s/fake/probe.stopped\n' $T > $R/probe.sh
printf 'PROBEIMG' > $R/soloist.sqsh
printf 'TESTKEY-not-a-real-one\n' > $R/apikey; chmod 600 $R/apikey
printf -- '-A INPUT -i wlan0 -p udp -m udp --sport 28940:28999 -j hassmic_self\n-A INPUT -i wlan0 -p udp -m udp --dport 28940:28999 -j hassmic_in\n' > $T/iptables.rules
echo "-A INPUT -s 192.168.0.0/16 -i wlan0 -p tcp -m tcp --dport 42133 -j ACCEPT" >> $T/iptables.rules
echo "-A INPUT -s 192.168.0.0/16 -i wlan0 -p tcp -m tcp --dport 5555 -j ACCEPT" >> $T/iptables.rules
echo x > $PS/accepted; echo 1 > $PS/enabled; echo "28940" > $PS/ports; touch $F/plugin_up
printf 'name:3=Living Room\nvolume:1=35\nvolume_sync:0=1\n' > $PS/config
: > $F/runas.calls; echo 58000 > $F/free
echo '0 {"type":"auth_state","logged_in":false,"is_active":false,"device_name":"Living Room"}' > $F/trace.feed

SVC="mksh $R/soloist-service.sh"
echo "== 1 install (from the staging folder, with the archive the PC pushed)"
mksh $T/stage/install.sh --tarball $T/dev/soloist_release_arm32.tar.gz > $T/install.log 2>&1; rc=$?
check '[ $rc = 0 ]' "install.sh exits 0 ($rc; $(tail -n 3 $T/install.log | tr '\n' ' '))"
[ $rc = 0 ] || { cat $T/install.log; exit 1; }
check '[ -f $F/probe.stopped ] && [ ! -f $R/probe.sh ]' "the probe is stopped and its script gone"
check '[ "$(head -c 4 $R/soloist.sqsh)" = SOLO ] && grep -q 2.0.0.19 $R/soloist.sqsh.version' "soloist.sqsh made from the archive, its version kept ($(cat $R/soloist.sqsh.version 2>/dev/null))"
check '[ "$(grep -c "# soloist-hook" $MAIN)" = 1 ]' "one hook line in main.sh"
n_w=$(grep -n "# wifisetup-hook" $MAIN | cut -d: -f1); n_s=$(grep -n "# soloist-hook" $MAIN | cut -d: -f1)
check '[ "$n_s" = $((n_w + 1)) ]' "the hook right after wifisetup's (lines $n_w, $n_s)"
check 'mksh -n $MAIN' "the hooked main.sh parses"
check '[ $(($(wc -l < $MAIN) - $(wc -l < $T/main.sh.orig))) = 1 ]' "main.sh grew by one line"
check '[ "$(grep -c -- "--dport 7870 -j ACCEPT" $T/iptables.rules)" = 3 ] && ! grep -q 42133 $T/iptables.rules && grep -q 5555 $T/iptables.rules' "three 7870 rules, the probe's 42133 gone, others kept"
check '[ "$(sed -n 3,5p $T/iptables.rules | grep -c 7870)" = 3 ] && sed -n 2p $T/iptables.rules | grep -q hassmic_in' "the 7870 rules right after hassmic's jumps ($(grep -n 7870 $T/iptables.rules | cut -d: -f1 | tr '\n' ' '))"
check 'until_ "[ -s $PS/storage/status ]" 15' "a status for the plugin"
check 'until_ "grep -q \"waiting for Spotify\" $PS/storage/status" 15' "status: waiting for Spotify ($(sed -n 1p $PS/storage/status 2>/dev/null))"
check 'grep -q "Living Room" $PS/storage/status' "the device name of the plugin's setting"
check '[ "$(cat $R/data/credentials/api_key 2>/dev/null)" = TESTKEY-not-a-real-one ]' "the API key set from the file, by stdin"
check '! grep -rq TESTKEY $RUN $R/events.log $T/install.log $F/runas.calls 2>/dev/null' "the key in no log"
check '[ "$(cat $RUN/tap)" = "192.168.1.19 28940 linear 0" ]' "tap file: own address, plugin port ($(cat $RUN/tap 2>/dev/null))"
check 'grep -q "^days=89" $PS/storage/status && grep -q "^version=2.0.0.19" $PS/storage/status' "days left and version in the status"
check 'grep -q -- "-i 35 -w 127.0.0.1:24880" $F/soloist.args' "started with the plugin's volume and the WS API ($(cat $F/soloist.args 2>/dev/null))"
check 'grep -q "SOLOIST_ZC_PORT=7870" $F/soloist.env && grep -q "LD_LIBRARY_PATH=/opt/tap:/lib" $F/soloist.env' "the shim and its fixed port in Soloist's environment"
check 'grep -q "^root 3990,inet,audio" $F/runas.calls && grep -q "^puffin audio" $F/runas.calls' "Soloist as root:3990, PulseAudio as puffin"

echo "== 2 the trace: logged in, playing, the volume map learnt"
echo '1 {"type":"auth_state","logged_in":true,"is_active":true,"device_name":"Living Room"}' >> $F/trace.feed
echo '2 {"type":"playback_state","status":"playing","item":{"uri":"spotify:track:x","entity_type":"track","decorations":{"identity":{"name":"Song A"},"creators":[{"decorations":{"identity":{"name":"Band B"}}}]}},"volume":42,"is_active":true}' >> $F/trace.feed
echo "soloshim: volume raw 27525 -> 42%" >> $RUN/soloist.log
check 'until_ "grep -q \"^line=playing (active device)\" $PS/storage/status" 10' "status: playing (active device)"
check 'grep -q "^title=Song A" $PS/storage/status && grep -q "^artist=Band B" $PS/storage/status' "title and artist"
check 'until_ "[ \"\$(cat $R/volmap 2>/dev/null)\" = linear ]" 5' "volume map learnt: linear"

echo "== 3 what the plugin asks: pause, the Echo's volume"
echo "7 pause" > $PS/storage/cmd; echo "8 55" > $PS/storage/vol
check 'until_ "grep -q \"^ctl -w 127.0.0.1:24880 pause\" $F/ctl.calls" 5' "pause reaches Soloist"
check 'until_ "grep -q \"^ctl -w 127.0.0.1:24880 volume 55\" $F/ctl.calls" 5' "the Echo's volume 55 reaches Soloist"
echo "8 55" > $PS/storage/vol; sleep 2
check '[ "$(grep -c "volume 55" $F/ctl.calls)" = 1 ]' "the same vol file again: no second call"

echo "== 4 the firewall: rules flushed by someone else, and duplicated"
grep -v 7870 $T/iptables.rules > $T/r.n; mv $T/r.n $T/iptables.rules
echo "-A INPUT -s 10.0.0.0/8 -i wlan0 -p tcp -m tcp --dport 7870 -j ACCEPT" >> $T/iptables.rules
echo "-A INPUT -s 10.0.0.0/8 -i wlan0 -p tcp -m tcp --dport 7870 -j ACCEPT" >> $T/iptables.rules
check 'until_ "[ \"\$(grep -c -- \"--dport 7870 -j ACCEPT\" $T/iptables.rules)\" = 3 ] && [ \"\$(grep -c 10.0.0.0/8.*7870 $T/iptables.rules)\" = 1 ]" 40' "back to exactly three ($(grep -c 7870 $T/iptables.rules))"

echo "== 5 a crash: restarted after 5 s"
p1=$(cat $RUN/soloist.pid); echo 3 > $F/exit_now
check 'until_ "[ -n \"\$(cat $RUN/soloist.pid 2>/dev/null)\" ] && [ \"\$(cat $RUN/soloist.pid 2>/dev/null)\" != $p1 ] && kill -0 \$(cat $RUN/soloist.pid) 2>/dev/null" 20' "a new Soloist after the crash"
check 'grep -q "soloist exited 3" $R/events.log' "the crash in events.log"

echo "== 6 the build expires (exit 10): no restart loop, then Update"
echo 10 > $F/exit_now
check 'until_ "[ -f $R/expired ]" 15' "expired marked"
sleep 8
check '! kill -0 $(cat $RUN/soloist.pid 2>/dev/null) 2>/dev/null && [ "$(grep -c "exited 10" $R/events.log)" = 1 ]' "not restarted"
check 'grep -q "expired: press Update" $PS/storage/status' "status says to press Update"
mk_tarball 2.0.0.21 $F/download.tar.gz
echo "9 update" > $PS/storage/cmd
check 'until_ "grep -q 2.0.0.21 $R/soloist.sqsh.version" 20' "Update downloads and installs 2.0.0.21"
check 'until_ "[ ! -f $R/expired ] && grep -q \"^version=2.0.0.21\" $PS/storage/status" 20' "running again, the status shows the new version"
check '[ ! -f $R/soloist.sqsh.new ] && [ ! -d $RUN/upd ]' "no leftovers of the update"

echo "== 7 the name changed on the plugin's settings: restarted with it"
sed -i 's/^name:3=.*/name:3=Kitchen/' $PS/config; touch -d '+2 seconds' $PS/config
check 'until_ "grep -q \"Kitchen\" $F/soloist.args" 15' "Soloist started as Kitchen"

echo "== 8 the plugin switched off, then removed (mixer mode), then back"
rm $PS/enabled
check 'until_ "! kill -0 \$(cat $RUN/soloist.pid 2>/dev/null) 2>/dev/null && grep -q \"switched off\" $PS/storage/status" 15' "off: Soloist stopped"
rm $PS/accepted
check 'until_ "grep -q \"mixplay -t Music\" $F/mixplay.calls 2>/dev/null && kill -0 \$(cat $RUN/soloist.pid 2>/dev/null) 2>/dev/null" 20' "no plugin: mixer mode, mixplay and Soloist run"
check 'until_ "grep -q \"^none 0\" $RUN/tap" 5' "mixer mode: the tap off"
echo x > $PS/accepted; echo 1 > $PS/enabled
check 'until_ "grep -q \"^192.168.1.19 28940\" $RUN/tap && ! kill -0 \$(cat $RUN/mixplay.pid 2>/dev/null) 2>/dev/null" 20' "plugin back: tap mode, mixplay gone"

echo "== 9 install again: nothing doubled"
mksh $T/stage/install.sh > $T/install2.log 2>&1
check '[ "$(grep -c "# soloist-hook" $MAIN)" = 1 ] && [ "$(grep -c -- "--dport 7870" $T/iptables.rules)" = 3 ]' "one hook, three rules"
check 'until_ "kill -0 \$(cat $RUN/daemon.pid) 2>/dev/null && kill -0 \$(cat $RUN/soloist.pid 2>/dev/null) 2>/dev/null" 20' "running again after the reinstall"
check '[ "$(cat $R/data/credentials/api_key)" = TESTKEY-not-a-real-one ]' "the login data kept"

echo "== 10 stop: nothing left"
mksh $R/launch.sh stop
check '[ ! -s $T/proc-mounts ]' "no mounts left ($(wc -l < $T/proc-mounts))"
check '[ ! -s $T/loops ]' "no loops left"
left=$(for d in /proc/[0-9]*; do tr '\0' ' ' < $d/cmdline 2>/dev/null | grep -q "$T" && echo ${d#/proc/}; done)
check '[ -z "$left" ]' "no process of the test root left ($left)"

echo "== 11 uninstall"
mksh $R/uninstall.sh > $T/uninstall.log 2>&1
check 'cmp -s $MAIN $T/main.sh.orig' "main.sh as it was"
check '! grep -q 7870 $T/iptables.rules && grep -q 5555 $T/iptables.rules' "the 7870 rules gone, others kept"
check '[ "$(ls $R | tr "\n" " ")" = "apikey data " ]' "kept: apikey and data only ($(ls $R | tr '\n' ' '))"
echo
[ $FAILS = 0 ] && { echo "ALL OK"; rm -rf $T; exit 0; }
echo "$FAILS FAILED (test root kept: $T)"; exit 1
