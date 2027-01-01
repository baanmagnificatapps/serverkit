#!/bin/bash
# Run on the signing Mac. Only the public output directory goes to the VM.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=$(cd "$1" && pwd)
export GNUPGHOME="${SERVERKIT_APT_GNUPGHOME:-$HOME/.local/share/serverkit-apt/gnupg}"
fingerprint=$(gpg --show-keys --with-colons "$here/serverkit.asc" | awk -F: '$1=="fpr"{print $10;exit}')
test -n "$fingerprint"
cp "$here/serverkit.asc" "$out/"
{
    echo 'Types: deb'
    echo 'URIs: https://serverkit.baanmagnificatapps.com/apt'
    echo 'Suites: noble'
    echo 'Components: main'
    echo 'Signed-By:'
    sed -e 's/^$/./' -e 's/^/ /' "$here/serverkit.asc"
} > "$out/serverkit.sources"
cd "$out/apt/dists/noble"
gpg --batch --yes -u "$fingerprint" --digest-algo SHA256 --clearsign -o InRelease Release
gpg --batch --yes -u "$fingerprint" --digest-algo SHA256 --armor --detach-sign -o Release.gpg Release
gpg --verify InRelease
gpg --verify Release.gpg Release
