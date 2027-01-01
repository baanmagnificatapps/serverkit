#!/bin/sh
# Sent over SSH as the command. Standard input carries the tar stream.
set -eu
dest=/srv/www/serverkit
test -s "$dest/apt/dists/noble/InRelease"
for cmd in flock sha256sum tar stat; do command -v "$cmd" >/dev/null; done
# Lock the document root itself so concurrent publishers share the same lock.
# Stage outside Nginx on the same filesystem for atomic file replacements.
stage=$(mktemp -d "$HOME/.serverkit-publish.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
if [ "$(stat -c %d "$stage")" != "$(stat -c %d "$dest")" ]; then
    echo "Publisher home and $dest must share a filesystem" >&2
    exit 1
fi
blocked=$(find "$dest" -xdev -type d ! -writable -print -quit)
if [ -n "$blocked" ]; then
    echo "Publisher needs write access to $blocked. See Deployment/APT/README.md." >&2
    exit 1
fi
if [ "$mode" = check ]; then exit 0; fi
test "$mode" = publish
umask 022
cd "$stage"
tar --no-same-owner -xzf -
exec 9<"$dest"
flock -x 9
echo "$expected  $dest/apt/dists/noble/InRelease" | sha256sum -c -
for pkg in apt/pool/main/s/serverkit/*.deb; do
    if [ -e "$dest/$pkg" ]; then cmp "$pkg" "$dest/$pkg"; fi
done
# Keep old packages and by-hash indexes for clients mid-update.
find apt/pool apt/dists/noble/main sources -type f > files
while IFS= read -r path; do
    mkdir -p "$dest/$(dirname "$path")"
    if [ -e "$dest/$path" ] && [ "${path##*.}" = deb ]; then continue; fi
    mv -fT "$path" "$dest/$path"
done < files
for file in serverkit.asc serverkit.sources install.sh favicon.ico favicon.png favicon.svg apple-touch-icon.png index.html apt/dists/noble/Release apt/dists/noble/Release.gpg apt/dists/noble/InRelease; do
    mv -fT "$file" "$dest/$file"
done
