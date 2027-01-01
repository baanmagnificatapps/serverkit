#!/usr/bin/env bash
set -euo pipefail
# Pin the installer as well as the signed release it verifies.
installer=$(mktemp)
trap 'rm -f "$installer"' EXIT
curl -fsSL --retry 3 https://raw.githubusercontent.com/baanmagnificatapps/objcpm/1a871d8dc167677560b122ec977f3226bfe8366f/install.sh -o "$installer"
bash "$installer" --version 0.5.1
export PATH="$HOME/.local/bin:$PATH"
if [[ -n ${GITHUB_PATH:-} ]]; then echo "$HOME/.local/bin" >> "$GITHUB_PATH"; fi
# The toolchain image needs the tool but has no checkout.
if [[ ${1:-} != --tool-only ]]; then objcpm install --locked; fi
