#!/bin/sh
# Puts together the release bundle (soloist-1.0.0.zip) install.ps1 runs from:
#   sh tools/make-bundle.sh OUTDIR BASE_SQSH SHIM PLUGIN_HMP SOLOIST_FETCH
#   BASE_SQSH  tools/build-base.sh's output    SHIM  shim/libpulse.so.0 from shim/build.sh    PLUGIN_HMP  plugcheck.py pack's output
#   SOLOIST_FETCH tools/soloist-fetch.c, built with the NDK   PLUGIN_HMP  plugcheck.py pack's output
set -e
OUT=$1; BASE=$2; SHIM=$3; HMP=$4; FETCH=$5
[ -f "$SHIM" ] && [ -f "$HMP" ] && [ -f "$FETCH" ] || { echo "usage: make-bundle.sh OUTDIR BASE_SQSH SHIM PLUGIN_HMP SOLOIST_FETCH"; exit 2; }
HERE=$(cd "$(dirname "$0")/.." && pwd)
rm -rf "$OUT"; mkdir -p "$OUT/stage"
cp "$HERE"/service/soloist-service.sh "$HERE"/service/launch.sh "$HERE"/service/trace.awk "$HERE"/service/soloist.conf \
   "$HERE"/service/install.sh "$HERE"/service/uninstall.sh "$OUT/stage/"
cp "$BASE" "$OUT/stage/base.sqsh"; cp "$FETCH" "$OUT/stage/soloist-fetch"
cp "$SHIM" "$OUT/stage/libpulse.so.0"; ( cd "$OUT/stage" && sha256sum libpulse.so.0 > libpulse.so.0.sha256 )
( cd "$OUT/stage" && sha256sum soloist-service.sh launch.sh trace.awk soloist.conf install.sh uninstall.sh base.sqsh soloist-fetch > SHA256SUMS )
cp "$HERE"/installer/install.ps1 "$OUT/"
mkdir -p "$OUT/device"; cp "$HERE"/installer/device/*.sh "$OUT/device/"
cp "$HERE"/README.md "$HERE"/LICENSE "$OUT/"
cp "$HMP" "$OUT/soloist-1.0.0.hmp"
# Windows line ends would break the Echo's shell: none in what goes there
for f in "$OUT"/stage/*.sh "$OUT"/stage/*.awk "$OUT"/stage/*.conf "$OUT"/device/*.sh; do ! grep -q "$(printf '\r')" "$f" || { echo "CR in $f"; exit 1; }; done
ls -l "$OUT" "$OUT/stage"
