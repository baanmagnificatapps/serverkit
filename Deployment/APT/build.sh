#!/bin/bash
# Run from the SDK checkout on the signing machine.
set -euo pipefail
if [[ -f objcpm.lock ]]; then objcpm install --locked; fi
revision=${1:-1}
[[ "$revision" =~ ^[1-9][0-9]*$ ]]
out=$2
previous=$3
version=$(awk '/^project\(ServerKit VERSION / {print $3}' CMakeLists.txt)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
mkdir -p "$out"/{sources,packages,public}
while read -r hash file; do
    if [[ ! -f "$out/sources/$file" ]]; then
        case "$file" in
            libdispatch-*) url="swiftlang/swift-corelibs-libdispatch/tar.gz/refs/tags/swift-6.0.3-RELEASE" ;;
            *) name=${file%.tar.gz}
               url="gnustep/${name%-*}/tar.gz/${name##*-}" ;;
        esac
        curl -fsSL --retry 3 "https://codeload.github.com/$url" -o "$out/sources/$file.part"
        echo "$hash  $out/sources/$file.part" | shasum -a 256 -c -
        mv "$out/sources/$file.part" "$out/sources/$file"
    fi
done < Deployment/APT/sources.sha256
(cd "$out/sources" && shasum -a 256 -c "$OLDPWD/Deployment/APT/sources.sha256")
mounts=(-v "$PWD:/src:ro" -v "$out/packages:/out/packages" -v "$out/sources:/out/sources:ro" -w /src)
for arch in arm64 amd64; do
    runtime="/out/packages/serverkit-runtime_${previous}_$arch.deb"
    cache=(-v "serverkit-apt-$arch:/var/cache/apt/archives" -v "serverkit-lists-$arch:/var/lib/apt/lists")
    container=(docker run --rm --platform "linux/$arch" "${mounts[@]}" "${cache[@]}")
    if "${container[@]}" ubuntu:24.04 bash -ec '
        dpkg-deb -x "$1" /tmp/old
        for f in build-runtime.sh sources.sha256; do
            cmp "Deployment/APT/$f" "/tmp/old/usr/share/doc/serverkit-runtime/$f"
        done
    ' check "$runtime"; then
        echo "Building $arch SDK with the verified $previous runtime"
        "${container[@]}" ubuntu:24.04 bash -ec '
            source Deployment/APT/ubuntu.sh
            apt-get install -y --no-install-recommends ca-certificates cmake clang build-essential libssl-dev libsqlite3-dev \
                libffi8 libgnutls30t64 libicu74 libxml2 libxslt1.1 libpq5 libcurl4t64 libgmp10 python3 ninja-build
            bash Deployment/APT/restore-runtime.sh "$1" /out/sources
            bash Deployment/APT/package.sh /out/packages /out/sources "$2" "$1"
        ' build "$runtime" "$revision"
    else
        echo "Rebuilding the $arch runtime from pinned sources"
        "${container[@]}" swift:6.0.3-noble bash -ec '
            source Deployment/APT/ubuntu.sh
            apt-get install -y --no-install-recommends build-essential cmake ninja-build git ca-certificates \
                pkg-config python3 libffi-dev robin-map-dev openssl libgnutls28-dev libicu-dev libxml2-dev \
                libxslt1-dev libssl-dev libsqlite3-dev curl libpq-dev zlib1g-dev patchelf
            bash Deployment/APT/build-runtime.sh /out/sources
            bash Deployment/APT/package.sh /out/packages /out/sources "$1"
        ' build "$revision"
    fi
    for name in serverkit serverkit-runtime; do
        test -s "$out/packages/${name}_$version-${revision}_$arch.deb"
    done
done
native=$(docker run --rm ubuntu:24.04 dpkg --print-architecture)
docker run --rm "${mounts[@]}" -v "$out/public:/out/public" -v "serverkit-apt-$native:/var/cache/apt/archives" \
    -v "serverkit-lists-$native:/var/lib/apt/lists" ubuntu:24.04 bash -ec '
    source Deployment/APT/ubuntu.sh
    apt-get install -y --no-install-recommends apt-utils dpkg-dev openssl
    bash Deployment/APT/index.sh /out/public amd64 arm64
'
bash Deployment/APT/prepare-site.sh "$out" "$version"
