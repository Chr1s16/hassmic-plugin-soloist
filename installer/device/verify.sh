#!/system/bin/sh
# After the reboot: what install.ps1 reports.  A line each, PASS / FAIL / INFO.   verify.sh [EXPECT_LOGIN]
EXPECT_LOGIN=$1
R=/data/local/soloist; RUN=/dev/soloist; PS=/data/local/hassmic/state/plugins/soloist; BB=/sbin/root-adb/busybox
MAIN=/data/local/hassmic/sys/main.sh; ZC=7870
pass() { echo "PASS $*"; }; fail() { echo "FAIL $*"; }; info() { echo "INFO $*"; }
alive() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
up=$($BB awk '{print int($1)}' /proc/uptime)
info "uptime ${up}s, $(date '+%Y-%m-%d %H:%M:%S %Z')"
[ "$($BB grep -cF '# soloist-hook' $MAIN)" = 1 ] && pass "the hook is in main.sh once (line $($BB grep -nF '# soloist-hook' $MAIN | $BB cut -d: -f1))" || fail "hook lines in main.sh: $($BB grep -cF '# soloist-hook' $MAIN)"
d=$(cat $RUN/daemon.pid 2>/dev/null)
if alive "$d" && [ "$(cat $RUN/daemon.boot 2>/dev/null)" = "$(cat /proc/sys/kernel/random/boot_id)" ]; then
    how=$($BB grep -o 'starting the daemon (from [a-z]*)' $RUN/service.log 2>/dev/null | $BB head -n 1)
    pass "the service started by itself at boot (pid $d; $how)"
else fail "the service is not running"; fi
s=$(cat $RUN/soloist.pid 2>/dev/null)
alive "$s" && pass "Soloist runs (pid $s, $($BB awk '/VmRSS/{print $2" kB"}' /proc/$s/status))" || fail "Soloist is not running"
li=$($BB sed -n 's/^logged_in=//p' $RUN/sp.state 2>/dev/null)
if [ "$li" = true ]; then pass "the Spotify login was kept (logged in after the reboot, nobody picked the device)"
elif [ "$EXPECT_LOGIN" = 1 ]; then fail "not logged in after the reboot (logged_in=${li:-unknown})"
else info "not logged in to Spotify yet (logged_in=${li:-unknown}): pick the device once in the Spotify app"; fi
[ -s $R/data/credentials/api_key ] && pass "the API key is set (in Soloist's data dir, root only)" || fail "no API key in Soloist's data dir"
n=$($BB netstat -lnt 2>/dev/null | $BB grep -c "0\.0\.0\.0:$ZC ")
[ "$n" -ge 1 ] && pass "zeroconf listens on TCP $ZC" || fail "nothing listens on TCP $ZC"
bad=
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
    c=$(iptables -w -S INPUT | $BB grep -c -x -F -- "-A INPUT -s $net -i wlan0 -p tcp -m tcp --dport $ZC -j ACCEPT")
    [ "$c" = 1 ] || bad="$bad $net:$c"
done
[ -z "$bad" ] && pass "the 7870 rules: one per private range" || fail "7870 rules not one each:$bad"
iptables -w -S INPUT | $BB grep -q -- "--dport 42133" && fail "the probe's 42133 rule is back" || pass "the probe's 42133 rule is gone"
dup=$(iptables -w -S INPUT | $BB sort | $BB uniq -d | $BB grep -v '^-P' | $BB head -n 5)
[ -z "$dup" ] && pass "no duplicate INPUT rules" || fail "duplicate INPUT rules: $dup"
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
    c=$(iptables -w -S INPUT | $BB grep -c -x -F -- "-A INPUT -s $net -i wlan0 -p tcp -m tcp --dport 5555 -j ACCEPT")
    [ "$c" = 1 ] || bad="$bad 5555:$net:$c"
done
[ -z "$bad" ] && pass "adb's 5555 rules: one per private range (net-keeper's)" || fail "5555 rules:$bad"
nk=$($BB ps | $BB awk '/\/data\/local\/netkeeper-fix\/net-keeper\.sh/ && !/awk/ { print $1 }' | $BB tr '\n' ' ')
[ -n "$nk" ] && pass "net-keeper (the fixed one) runs: $nk" || fail "the fixed net-keeper is not running"
hp=$(pidof hassmic); [ -n "$hp" ] && pass "hassmic runs ($hp)" || fail "hassmic is not running"
ha=$($BB netstat -tn 2>/dev/null | $BB awk '$6 == "ESTABLISHED" && $4 ~ /:26053$/ { print $5 }' | $BB head -n 1)
[ -n "$ha" ] && pass "Home Assistant is connected (ESPHome API, from $ha)" || fail "no Home Assistant connection on 26053"
ma=$($BB netstat -tn 2>/dev/null | $BB awk '$6 == "ESTABLISHED" && $4 ~ /:28928$/ { print $5 }' | $BB head -n 1)
[ -n "$ma" ] && pass "Music Assistant is connected (Sendspin, from $ma)" || fail "no Music Assistant (Sendspin) connection on 28928"
[ -f $PS/accepted ] && [ -f $PS/enabled ] && pass "the plugin is installed and on" || fail "the plugin is not installed or is off"
port=$($BB awk '{print $1; exit}' $PS/ports 2>/dev/null)
$BB netstat -lnu 2>/dev/null | $BB grep -q "0\.0\.0\.0:$port " && pass "the plugin runs (UDP $port)" || fail "the plugin's UDP port $port is not open"
[ "$(cut -d' ' -f2 $RUN/tap 2>/dev/null)" = "$port" ] && pass "Soloist's sound goes to the plugin ($(cat $RUN/tap))" || fail "tap: $(cat $RUN/tap 2>/dev/null)"
info "plugin status: $($BB sed -n 's/^line=//p' $PS/storage/status 2>/dev/null) | days=$($BB sed -n 's/^days=//p' $PS/storage/status) version=$($BB sed -n 's/^version=//p' $PS/storage/status)"
fr=$($BB stat -f -c '%a %S' /data | $BB awk '{print int($1 * $2 / 1024)}')
[ "$fr" -ge 32768 ] && pass "/data has $((fr / 1024)) MB free (32 MB needed for plugin installs)" || fail "/data has only $fr kB free"
info "RAM available $($BB awk '/MemAvailable/{print $2}' /proc/meminfo) kB, swap free $($BB awk '/SwapFree/{print $2}' /proc/meminfo) kB"
info "events: $($BB tail -n 5 $R/events.log 2>/dev/null | $BB tr '\n' '|')"
