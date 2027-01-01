#!/usr/bin/env bash
set -euo pipefail
# Pin the installer as well as the signed release it verifies.
installer=$(mktemp)
trap 'rm -f "$installer"' EXIT
curl -fsSL --retry 3 https://raw.githubusercontent.com/baanmagnificatapps/objcpm/1a871d8dc167677560b122ec977f3226bfe8366f/install.sh -o "$installer"
bash "$installer" --version 0.5.1
export PATH="$HOME/.local/bin:$PATH"
objcpm install --locked
