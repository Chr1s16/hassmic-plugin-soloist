#!/bin/sh
# builds libpulse.so.0 (the shim) for glibc armhf with zig: sh build.sh /path/to/zig /path/to/pulse/include
set -e
Z=${1:-zig}; INC=${2:-/usr/include}
cd "$(dirname "$0")"
echo 'void soloshim_stub(void){}' > stub.c
$Z cc -target arm-linux-gnueabihf.2.28 -shared -fPIC -o stub.so stub.c -Wl,-soname,/lib/libpulse.so.0
$Z cc -target arm-linux-gnueabihf.2.28 -mcpu=cortex_a7 -shared -fPIC -Os -s -Wall -Wextra -fno-unwind-tables -fno-asynchronous-unwind-tables \
   -I"$INC" -o libpulse.so.0 soloshim.c -Wl,-soname,libpulse.so.0 -Wl,--no-as-needed ./stub.so -ldl -lm -lpthread
rm -f stub.c stub.so
