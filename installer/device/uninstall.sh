#!/system/bin/sh
# install.ps1 -Uninstall: the service goes (sh /data/local/soloist/uninstall.sh [--all])
[ -f /data/local/soloist/uninstall.sh ] && sh /data/local/soloist/uninstall.sh $1 || echo "not installed"
