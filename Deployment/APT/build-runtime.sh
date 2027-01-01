#!/bin/bash
# Run only inside the disposable Swift 6.0.3 Ubuntu 24.04 build container.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
sources=$(cd "$1" && pwd)
(cd "$sources" && sha256sum -c "$here/sources.sha256")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
export CC=clang CXX=clang++ OBJC=clang OBJCXX=clang++
prefix=/opt/serverkit/runtime
export PATH="$prefix/bin:$PATH" LD_LIBRARY_PATH="$prefix/lib"
export CPPFLAGS="-I$prefix/include" LDFLAGS="-L$prefix/lib"
export CPATH="$prefix/include" LIBRARY_PATH="$prefix/lib"
swift=$(swiftc -print-target-info | python3 -c 'import json, sys; print(json.load(sys.stdin)["paths"]["runtimeResourcePath"])')
mkdir -p "$prefix"/{lib,include,share}
cp -LR "$swift"/{dispatch,os} "$prefix/include/"
cp -L "$swift"/linux/lib{dispatch,BlocksRuntime}.so "$prefix/lib/"
for name in libobjc2 tools-make libs-base; do
    mkdir "$name"
    tar xzf "$sources/$name"-*.tar.gz -C "$name" --strip-components=1
done
cmake -S libobjc2 -B runtime -G Ninja -DCMAKE_BUILD_TYPE=Release -DTESTS=OFF \
    -DGNUSTEP_INSTALL_TYPE=NONE -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib
cmake --build runtime --parallel 3
cmake --install runtime
cd tools-make
./configure --prefix="$prefix" --with-layout=fhs --with-library-combo=ng-gnu-gnu \
    --with-runtime-abi=gnustep-2.2 --enable-objc-arc
make -j3
make install
cd ../libs-base
set +u
source "$(gnustep-config --variable=GNUSTEP_MAKEFILES)/GNUstep.sh"
set -u
./configure --prefix="$prefix" --enable-libdispatch --disable-zeroconf
make -j3
make install
gnustep-config --objc-flags
