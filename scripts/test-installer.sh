#!/usr/bin/env bash
# Offline tests. All profile edits, downloads and SDKs stay under a temporary HOME.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" SHELL=/bin/zsh
unset ZDOTDIR
mkdir -p "$HOME" "$tmp/bin" "$tmp/sdk/serverkit/bin"
printf '#!/bin/sh\necho "ServerKit 1.2.3"\n' > "$tmp/sdk/serverkit/bin/serverkit"
chmod +x "$tmp/sdk/serverkit/bin/serverkit"
(cd "$tmp/sdk" && zip -qr "$HOME/sdk.zip" serverkit)
shasum -a 256 "$HOME/sdk.zip" > "$HOME/checksum"
cat > "$tmp/bin/curl" <<'MOCK'
#!/bin/bash
while [[ $1 != -o ]]; do shift; done
case $3 in
    *.zip) cp "$HOME/sdk.zip" "$2" ;;
    *.sha256) cp "$HOME/checksum" "$2" ;;
    -w) echo https://github.com/baanmagnificatapps/serverkit/releases/tag/v1.2.3 ;;
    *) exit 1 ;;
esac
MOCK
printf '#!/bin/sh\ncase "$1" in -s) echo Darwin;; -m) echo arm64;; esac\n' > "$tmp/bin/uname"
printf '#!/bin/sh\necho 13.4\n' > "$tmp/bin/sw_vers"
printf '#!/bin/sh\necho "cmake version 3.25.0"\n' > "$tmp/bin/cmake"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/xcrun"
printf '#!/bin/sh\nunzip -q "$3" -d "$4"\n' > "$tmp/bin/ditto"
if [[ $(uname -s) == Linux ]]; then
    printf '#!/bin/sh\nif [ "$1" = -fh ]; then shift; exec /bin/mv -fT "$@"; fi\nexec /bin/mv "$@"\n' > "$tmp/bin/mv"
fi
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"
bash < install.sh
bash install.sh --version 1.2.3
[[ $(grep -c 'export PATH=' "$HOME/.zshrc") == 1 ]]
source "$HOME/.zshrc"
[[ $(serverkit --version) == 'ServerKit 1.2.3' ]]
root="$HOME/.local/serverkit"
echo preserve > "$root/1.2.3/extra"
bash install.sh
grep -q preserve "$root"/backup-*/sdk/extra
[[ ! -e $root/1.2.3/extra ]]
if bash install.sh --version ../bad; then exit 1; fi
echo bad > "$HOME/checksum"
if bash install.sh --version 1.2.4 > "$tmp/log" 2>&1; then exit 1; fi
grep -q 'checksum mismatch' "$tmp/log"
[[ ! -e $HOME/.local/serverkit/1.2.4 ]]
[[ $(readlink "$HOME/.local/serverkit/current") == 1.2.3 ]]
echo 'Installer tests passed.'
