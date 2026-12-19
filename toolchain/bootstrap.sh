#!/usr/bin/env bash
# Only run inside the dedicated build image.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
# Swift images install under different prefixes on Linux.
swift=$(swiftc -print-target-info | python3 -c 'import json, sys; print(json.load(sys.stdin)["paths"]["runtimeResourcePath"])')
test -f "$swift/dispatch/dispatch.h"
test -f "$swift/linux/libdispatch.so"
for header in dispatch os; do
    ln -sfn "$swift/$header" /usr/local/include/
done
for lib in dispatch BlocksRuntime; do
    ln -sfn "$swift/linux/lib$lib.so" /usr/local/lib/
done
printf '%s\n' /usr/local/lib "$swift/linux" >/etc/ld.so.conf.d/serverkit.conf
ldconfig
git clone --depth 1 --branch v2.2.1 https://github.com/gnustep/libobjc2.git
git clone --depth 1 --branch make-2_9_2 https://github.com/gnustep/tools-make.git
git clone --depth 1 --branch base-1_31_1 https://github.com/gnustep/libs-base.git
for repo in libobjc2 tools-make libs-base; do
    printf '%s %s\n' "$repo" "$(git -C "$repo" rev-parse HEAD)" >>/usr/local/share/serverkit-revisions
done
cmake -S libobjc2 -B runtime -G Ninja -DCMAKE_BUILD_TYPE=Release -DTESTS=OFF \
    -DGNUSTEP_INSTALL_TYPE=NONE -DCMAKE_INSTALL_PREFIX=/usr/local -DCMAKE_INSTALL_LIBDIR=lib
cmake --build runtime --parallel 3
cmake --install runtime
ldconfig
cd tools-make
./configure --prefix=/usr/local --with-layout=fhs --with-library-combo=ng-gnu-gnu \
    --with-runtime-abi=gnustep-2.2 --enable-objc-arc
make -j3
make install
cd ../libs-base
set +u
source "$(gnustep-config --variable=GNUSTEP_MAKEFILES)/GNUstep.sh"
set -u
./configure --prefix=/usr/local --enable-libdispatch --disable-zeroconf
make -j3
make install
ldconfig
gnustep-config --objc-flags
