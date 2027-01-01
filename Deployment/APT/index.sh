#!/bin/bash
# Create an unsigned Noble repository in a staging directory.
set -euo pipefail
out=$(realpath "$1")
shift
(( $# > 0 ))
pool=pool/main/s/serverkit
mkdir -p "$out/apt/$pool" "$out/apt/dists/noble"
cd "$out/apt"
for arch in "$@"; do
    [[ "$arch" == amd64 || "$arch" == arm64 ]]
    for pkg in "$out"/../packages/serverkit*_"$arch".deb; do
        dest="$pool/${pkg##*/}"
        if [[ -e "$dest" ]]; then
            cmp "$pkg" "$dest" || { echo "Use a new package revision for $pkg" >&2; exit 1; }
        else
            cp "$pkg" "$dest"
        fi
    done
    for pkg in "$pool"/*_"$arch".deb; do
        [[ $(dpkg-deb -f "$pkg" Architecture) == "$arch" ]]
    done
    dest="dists/noble/main/binary-$arch"
    mkdir -p "$dest"
    dpkg-scanpackages --multiversion --arch "$arch" "$pool" /dev/null > "$dest/Packages"
    grep -qx 'Package: serverkit' "$dest/Packages"
    grep -qx 'Package: serverkit-runtime' "$dest/Packages"
    gzip -n -9c "$dest/Packages" > "$dest/Packages.gz"
done
cd dists/noble
# Never include the previous signed metadata in the new index.
rm -f Release Release.gpg InRelease
apt-ftparchive \
  -o APT::FTPArchive::Release::Origin=ServerKit \
  -o APT::FTPArchive::Release::Label=ServerKit \
  -o APT::FTPArchive::Release::Suite=noble \
  -o APT::FTPArchive::Release::Codename=noble \
  -o APT::FTPArchive::Release::Architectures="$*" \
  -o APT::FTPArchive::Release::Components=main \
  -o APT::FTPArchive::Release::Acquire-By-Hash=yes \
  release . > "$out/Release.new"
mv "$out/Release.new" Release
for f in main/binary-*/Packages{,.gz}; do
    for algorithm in SHA256 SHA512; do
        digest=$(openssl dgst "-${algorithm,,}" "$f" | awk '{print $NF}')
        mkdir -p "$(dirname "$f")/by-hash/$algorithm"
        cp "$f" "$(dirname "$f")/by-hash/$algorithm/$digest"
    done
done
