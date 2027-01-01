#!/bin/bash
# Supply the Hetzner SSH alias or user@host followed by any required SSH options.
set -euo pipefail
site=$(cd "$1" && pwd)
host=$2
shift 2
here=$(cd "$(dirname "$0")" && pwd)
cd "$site"
cmp serverkit.asc "$here/serverkit.asc"
echo 'b6a2386a87469a5da56110c321d82de0342d46ece87045a680cc0631fc366bbe  serverkit.sources' | shasum -a 256 -c -
# Reject a partial upload, a wrong signing key or altered packages.
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
chmod 700 "$temp"
gpg --homedir "$temp" --batch --import serverkit.asc
gpg --homedir "$temp" --batch --output "$temp/Release" --decrypt apt/dists/noble/InRelease
cmp "$temp/Release" apt/dists/noble/Release
gpg --homedir "$temp" --batch --verify apt/dists/noble/Release.gpg apt/dists/noble/Release
(cd apt/dists/noble && awk '/^SHA256:/{on=1;next} /^[^ ]/{on=0} on {print $1"  "$3}' Release | shasum -a 256 -c -)
(cd apt && awk '/^Filename:/ {file=$2} /^SHA256:/ {print $2"  "file}' dists/noble/main/binary-*/Packages | shasum -a 256 -c -)
(cd sources && shasum -a 256 -c sources.sha256)
# Install the package pool before its signed indexes. Keep old package and
# by-hash URLs available to clients that started an update before publication.
expected=$(shasum -a 256 ../InRelease | awk '{print $1}')
COPYFILE_DISABLE=1 tar --no-xattrs --exclude=.DS_Store -czf - apt sources serverkit.asc serverkit.sources install.sh favicon.ico favicon.png favicon.svg apple-touch-icon.png index.html |
ssh "$@" "$host" "mode=publish; expected=$expected; $(cat "$here/origin.sh")"
