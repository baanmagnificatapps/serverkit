#!/bin/bash
# Build against the last signed runtime when its source pins and build recipe match.
set -euo pipefail
archive=$1
sources=$2
export CC=clang CXX=clang++ OBJC=clang OBJCXX=clang++
prefix=/opt/serverkit/runtime
export PATH="$prefix/bin:$PATH" LD_LIBRARY_PATH="$prefix/lib"
export CPPFLAGS="-I$prefix/include" LDFLAGS="-L$prefix/lib"
export CPATH="$prefix/include" LIBRARY_PATH="$prefix/lib"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
dpkg-deb -x "$archive" "$work"
for file in sources.sha256 build-runtime.sh; do
    cmp "Deployment/APT/$file" "$work/usr/share/doc/serverkit-runtime/$file"
done
cp -a "$work/opt/serverkit" /opt/
# Recreate the build-only gnustep-config using the same layout and ABI.
mkdir "$work/tools"
tar xzf "$sources"/tools-make-*.tar.gz -C "$work/tools" --strip-components=1
(
    cd "$work/tools"
    ./configure --prefix="$prefix" --with-layout=fhs --with-library-combo=ng-gnu-gnu \
        --with-runtime-abi=gnustep-2.2 --enable-objc-arc
    make -j3
    make install
)
