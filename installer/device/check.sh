#!/system/bin/sh
# One line of where things stand, for install.ps1 to wait on:
#   plugin=none|off|on listening=0|1 community=on|off login=true|false|? daemon=0|1 soloist=0|1 mode=...
PS=/data/local/hassmic/state/plugins/soloist; RUN=/dev/soloist; BB=/sbin/root-adb/busybox
p=none; [ -f $PS/accepted ] && { p=off; [ -f $PS/enabled ] && p=on; }
port=$($BB awk '{print $1; exit}' $PS/ports 2>/dev/null)
l=0; [ -n "$port" ] && $BB netstat -lnu 2>/dev/null | $BB grep -q "0\.0\.0\.0:$port " && l=1
c=$($BB sed -n 's/^plugins_community=//p' /data/local/hassmic/state/config 2>/dev/null | $BB tail -n 1); [ -n "$c" ] || c=off
li=$($BB sed -n 's/^logged_in=//p' $RUN/sp.state 2>/dev/null); [ -n "$li" ] || li=?
dm=0; p2=$(cat $RUN/daemon.pid 2>/dev/null); [ -n "$p2" ] && kill -0 $p2 2>/dev/null && dm=1
so=0; p3=$(cat $RUN/soloist.pid 2>/dev/null); [ -n "$p3" ] && kill -0 $p3 2>/dev/null && so=1
st=$($BB sed -n 's/^line=//p' $PS/storage/status 2>/dev/null)
echo "plugin=$p listening=$l community=$c login=$li daemon=$dm soloist=$so status=$st"
