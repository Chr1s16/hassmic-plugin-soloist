#!/system/bin/sh
# Before anything changes: does this Echo have what the service uses?  PREFLIGHT_RC=0 when it does.
S=/dev/soloist-inst; BB=/sbin/root-adb/busybox; HM=/data/local/hassmic/sys; bad=0
ok() { echo "ok   $*"; }; no() { echo "FAIL $*"; bad=1; }; note() { echo "note $*"; }
[ -x $BB ] || { no "no busybox at $BB"; echo PREFLIGHT_RC=1; exit 1; }
L=$($BB --list 2>/dev/null)
miss=; for a in losetup mount umount chroot netstat sed awk grep tar zcat sha256sum stat setsid cmp readlink tr cut head tail du ps uniq sort date ls; do
    echo "$L" | $BB grep -qx $a || miss="$miss $a"; done
[ -z "$miss" ] && ok "busybox has the applets the service uses" || no "busybox lacks:$miss"
for a in usleep ip ifconfig; do echo "$L" | $BB grep -qx $a || note "busybox has no $a (a fallback is used)"; done
[ -x $HM/runas ] && [ -x $HM/mixplay ] && ok "hassmic's runas and mixplay" || no "no $HM/runas or mixplay"
free=0; for n in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do [ -e /dev/block/loop$n ] && ! $BB losetup /dev/block/loop$n >/dev/null 2>&1 && free=$((free + 1)); done
[ $free -ge 2 ] && ok "$free free loop devices" || no "only $free free loop devices (2 needed)"
# adb push from Windows leaves no x bit
# sqfstar is inside base.sqsh (/opt/tools); a copy beside it is checked if the bundle has one
[ -f $S/sqfstar ] && { chmod 755 $S/sqfstar; v=$($S/sqfstar -version 2>&1 | $BB head -n 1); case "$v" in *"ermission denied"*|*"not found"*|*"t execute"*) no "sqfstar does not run: $v";; *) ok "sqfstar runs: $v";; esac; }
kb=$($BB awk '/MemAvailable/{print $2}' /proc/meminfo); [ $kb -ge 60000 ] && ok "RAM available: $kb kB" || note "RAM available only $kb kB"
# the download the Update button makes: TLS with the certificate checked (the CA bundle of base.sqsh)
mkdir -p $S/m; LP=
for n in 15 14 13 12 11 10 9 8 7; do [ -e /dev/block/loop$n ] && ! $BB losetup /dev/block/loop$n >/dev/null 2>&1 && { LP=/dev/block/loop$n; break; }; done
if [ -n "$LP" ] && $BB losetup $LP $S/base.sqsh && $BB mount -t squashfs -o ro $LP $S/m; then
    ok "base.sqsh mounts (squashfs, zstd)"
    $S/m/lib/ld-linux-armhf.so.3 --library-path $S/m/lib $S/m/bin/pulseaudio --version > $S/pa.v 2>&1 && ok "PulseAudio runs: $($BB head -n 1 $S/pa.v)" || no "PulseAudio does not run: $($BB head -n 2 $S/pa.v | $BB tr '\n' ' ')"
    if $HM/runas root 3990,inet $S/soloist-fetch https://soloist-builds.spotifycdn.com/soloist_release_arm32.tar.gz $S/fetch.test $S/m/etc/ssl/certs/ca-certificates.crt > $S/fetch.log 2>&1; then
        ok "the Echo downloads Soloist itself over HTTPS ($($BB stat -c %s $S/fetch.test) bytes; the Update button will work)"
    else note "the Echo's own download failed ($($BB tail -n 1 $S/fetch.log)): Update needs this script again (it downloads on the PC)"; fi
    rm -f $S/fetch.test
    $BB umount $S/m; $BB losetup -d $LP
else no "base.sqsh does not mount"; [ -n "$LP" ] && $BB losetup -d $LP 2>/dev/null; fi
rmdir $S/m 2>/dev/null
echo "PREFLIGHT_RC=$bad"
