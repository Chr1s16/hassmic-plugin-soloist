#!/bin/sh
# Builds base.sqsh: the runtime Soloist needs on the Echo, without Soloist itself (that one is downloaded on the Echo
# and packed there into soloist.sqsh, mounted at /opt/soloist).
#   sh build-base.sh ROOTFS SHIM OUT SQFSTAR   (SQFSTAR: squashfs-tools 4.6.1, static armhf, zstd; goes to /opt/tools)
# ROOTFS: a Debian armhf tree with glibc, PulseAudio 17 (daemon, libpulse, modules null-sink, pipe-sink,
#         native-protocol-unix, always-sink), /etc/ssl/certs/ca-certificates.crt, passwd, group, hosts, nsswitch.conf
#         (tools/debian-packages.txt lists the packages it was made of).
# SHIM:   shim/libpulse.so.0 built by shim/build.sh
set -e
ROOTFS=$1; SHIM=$2; OUT=$3; SQ=$4
[ -d "$ROOTFS/lib" ] && [ -f "$SHIM" ] && [ -n "$OUT" ] && [ -f "$SQ" ] || { echo "usage: build-base.sh ROOTFS SHIM OUT SQFSTAR"; exit 2; }
T=$(mktemp -d); chmod 755 "$T"   # the root of the image: PulseAudio runs as a user and must pass through it
trap 'rm -rf "$T"' EXIT
cp -a "$ROOTFS/lib" "$ROOTFS/etc" "$T/"
mkdir -p "$T/bin" "$T/opt/tap" "$T/opt/soloist" "$T/opt/tools" "$T/data" "$T/run" "$T/tmp" "$T/dev" "$T/proc" "$T/cache"
cp -a "$ROOTFS/bin/pulseaudio" "$ROOTFS/bin/pacat" "$T/bin/"
cp "$SHIM" "$T/opt/tap/libpulse.so.0"
: > "$T/etc/resolv.conf"
# a second of a quiet 440 Hz tone (s16le, 44.1 kHz, stereo) for `soloist-service.sh selftest`
python3 -c 'import math,struct,sys; sys.stdout.buffer.write(b"".join(struct.pack("<hh", v, v) for v in (int(2000 * math.sin(2 * math.pi * 440 * i / 44100)) for i in range(44100))))' > "$T/tone.raw"
cp "$SQ" "$T/opt/tools/sqfstar"; chmod 755 "$T/opt/tap/libpulse.so.0" "$T/opt/tools/sqfstar"
rm -f "$OUT"
mksquashfs "$T" "$OUT" -comp zstd -Xcompression-level 22 -b 1M -all-root -noappend -no-progress -quiet
ls -l "$OUT"; sha256sum "$OUT"
