#!/usr/bin/env bash
# Exercise the SSH receiver in an isolated Ubuntu filesystem.
set -euo pipefail
cd "$(dirname "$0")/.."
docker run --rm --network none -v "$PWD/Deployment/APT/origin.sh:/origin.sh:ro" ubuntu:24.04 bash -ec '
    dest=/srv/www/serverkit
    pool=apt/pool/main/s/serverkit
    dist=apt/dists/noble
    mkdir -p "$dest/$pool" "$dest/$dist/main" "$dest/sources" /tmp/upload
    echo old > "$dest/$dist/InRelease"
    echo stable > "$dest/$pool/old.deb"
    chown -R ubuntu "$dest"
    cd /tmp/upload
    mkdir -p "$pool" "$dist/main" sources
    echo new > "$dist/InRelease"
    echo stable > "$pool/old.deb"
    echo fresh > "$pool/new.deb"
    touch "$dist/Release" "$dist/Release.gpg" "$dist/main/index" sources/README
    touch serverkit.asc serverkit.sources install.sh favicon.ico favicon.png favicon.svg apple-touch-icon.png index.html
    mode=check runuser -u ubuntu -- sh /origin.sh
    publish() {
        tar -czf - . | mode=publish expected="$1" runuser -u ubuntu -- sh /origin.sh
    }
    hash=$(sha256sum "$dest/$dist/InRelease" | cut -d" " -f1)
    if publish "$(printf %064d 0)" > /tmp/stale.log 2>&1; then exit 1; fi
    grep -q "InRelease: FAILED" /tmp/stale.log
    test ! -e "$dest/$pool/new.deb"
    echo changed > "$pool/old.deb"
    if publish "$hash" > /tmp/changed.log 2>&1; then exit 1; fi
    grep -q "old.deb differ" /tmp/changed.log
    grep -qx old "$dest/$dist/InRelease"
    grep -qx stable "$dest/$pool/old.deb"
    echo stable > "$pool/old.deb"
    publish "$hash"
    grep -qx new "$dest/$dist/InRelease"
    grep -qx fresh "$dest/$pool/new.deb"
    test -r "$dest/$dist/main/index"
    echo "APT publisher checks passed"
'
