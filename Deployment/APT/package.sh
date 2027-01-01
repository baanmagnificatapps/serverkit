#!/bin/bash
# Run in the same Ubuntu 24.04 container as build-runtime.sh.
set -euo pipefail
out=$1
sources=$2
revision=${3:-1}
[[ "$revision" =~ ^[1-9][0-9]*$ ]]
arch=$(dpkg --print-architecture)
[[ "$arch" == amd64 || "$arch" == arm64 ]]
prefix=/opt/serverkit/runtime
export PATH="$prefix/bin:$PATH" LD_LIBRARY_PATH="$prefix/lib"
export CC=clang OBJC=clang
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sdk="$work/serverkit"
rt="$work/serverkit-runtime"
mkdir -p "$out" "$sdk"/{DEBIAN,usr/bin} "$rt/DEBIAN" "$rt$prefix/lib" "$rt/usr/share/doc/serverkit-runtime"
cmake -S . -B "$work/build" -G Ninja -DBUILD_TESTING=OFF -DCMAKE_BUILD_TYPE=Release
cmake --build "$work/build" --parallel 3
cmake --install "$work/build" --prefix "$sdk/opt/serverkit/sdk"
version=$("$sdk/opt/serverkit/sdk/bin/serverkit" --version)
version="${version#ServerKit }-$revision"
targets="$sdk/opt/serverkit/sdk/lib/cmake/ServerKit/ServerKitTargets.cmake"
sed -i 's@;-I/root/GNUstep/Library/Headers@@g' "$targets"
grep -Fq 'INTERFACE_LINK_DIRECTORIES "/opt/serverkit/runtime/lib"' "$targets"
if grep -E '/root/|/usr/local/|/tmp/' "$targets"; then exit 1; fi
# Carry the private library path into apps, including direct launches outside the CLI.
cat >> "$sdk/opt/serverkit/sdk/lib/cmake/ServerKit/ServerKitConfig.cmake" <<'EOF'
set_property(TARGET ServerKit::SKRuntime APPEND PROPERTY INTERFACE_LINK_OPTIONS
    "LINKER:-rpath,/opt/serverkit/runtime/lib")
EOF
# The SDK launcher resolves paths relative to itself. Do not symlink it.
printf '#!/bin/sh\nexec /opt/serverkit/sdk/bin/serverkit "$@"\n' > "$sdk/usr/bin/serverkit"
chmod 755 "$sdk/usr/bin/serverkit"
doc="$rt/usr/share/doc/serverkit-runtime"
if [[ -n ${4:-} ]]; then
    # Preserve the verified runtime libraries and license files byte-for-byte.
    dpkg-deb -x "$4" "$rt"
else
    cp -a "$prefix"/{etc,include} "$rt$prefix/"
    cp -a "$prefix"/lib/lib*.so* "$rt$prefix/lib/"
    mkdir -p "$rt$prefix/lib/GNUstep"
    cp -a "$prefix/lib/GNUstep/Libraries" "$rt$prefix/lib/GNUstep/"
    for so in "$rt$prefix"/lib/lib*.so*; do
        if [[ ! -L "$so" ]]; then
            strip --strip-debug "$so"
            patchelf --set-rpath '$ORIGIN' "$so"
        fi
    done
    cp /usr/share/swift/LICENSE.txt "$doc/swift-license"
    tar -xOf "$sources"/libdispatch-*.tar.gz --wildcards '*/LICENSE' > "$doc/libdispatch-license"
    tar -xOf "$sources"/libobjc2-*.tar.gz --wildcards '*/COPYING' > "$doc/libobjc2-license"
    tar -xOf "$sources"/libs-base-*.tar.gz --wildcards '*/COPYING.LIB' > "$doc/gnustep-base-license"
fi
cp Deployment/APT/{sources.sha256,build-runtime.sh,package.sh} "$doc/"
echo 'Runtime sources: https://serverkit.baanmagnificatapps.com/sources/' > "$doc/README"
package() {
    local root=$1 depends=$2 description=$3 name=${1##*/}
    cat > "$root/DEBIAN/control" <<EOF
Package: $name
Version: $version
Section: devel
Priority: optional
Architecture: $arch
Maintainer: Baan Magnificat Apps <apt@serverkit.baanmagnificatapps.com>
Homepage: https://serverkit.baanmagnificatapps.com
Installed-Size: $(du -sk "$root" | cut -f1)
Depends: $depends
Description: $description
EOF
    dpkg-deb --root-owner-group -Zxz -z5 --build "$root" "$out/${name}_${version}_${arch}.deb"
}
package "$rt" 'libc6 (>= 2.39), libstdc++6, libgcc-s1, libffi8, libgnutls30t64, libgmp10, libicu74, libxml2, libxslt1.1, zlib1g, libcurl4t64, libpq5, ca-certificates' 'Private Objective-C and GNUstep runtime for ServerKit'
package "$sdk" "serverkit-runtime (= $version), clang, build-essential, cmake (>= 3.25), libssl-dev, libsqlite3-dev" 'ServerKit Objective-C web SDK and command-line tools'
