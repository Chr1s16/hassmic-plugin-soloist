#!/system/bin/sh
# A second of a quiet 440 Hz tone through the shim to the plugin, then where hassmic's log says it played
sh /data/local/soloist/soloist-service.sh selftest
sleep 2
/sbin/root-adb/busybox grep -h "soloist" /data/local/hassmic/boot.log 2>/dev/null | /sbin/root-adb/busybox tail -n 4
