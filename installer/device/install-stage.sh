#!/system/bin/sh
# runs install.sh from the staging folder, says its exit code, and removes the folder (it is in RAM)
sh /dev/soloist-inst/install.sh "$@" 2>&1
echo "INSTALL_RC=$?"
rm -rf /dev/soloist-inst
