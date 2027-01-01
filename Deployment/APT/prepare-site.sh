#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(cd "$1" && pwd)
out="$work/public"
mkdir -p "$out/sources"
(cd "$work/sources" && shasum -a 256 -c "$here/sources.sha256")
bash -n "$here/../../install.sh"
cp "$here/../../install.sh" "$out/install.sh"
cp "$here"/{favicon.ico,favicon.png,apple-touch-icon.png} "$out/"
cp "$here/serverkit.svg" "$out/favicon.svg"
version=$2
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
sed "s/@SERVERKIT_VERSION@/$version/g" "$here/index.html" > "$out/index.html"
grep -Fq "/releases/tag/v$version" "$out/index.html"
cp "$here"/{build-runtime.sh,sources.sha256} "$out/sources/"
{
    echo '<!doctype html><html lang="en"><meta charset="utf-8"><title>ServerKit runtime sources</title>'
    echo '<h1>ServerKit runtime sources</h1><ul>'
    while read -r hash file; do
        cp "$work/sources/$file" "$out/sources/"
        printf '<li><a href="%s">%s</a></li>\n' "$file" "$file"
    done < "$here/sources.sha256"
    echo '<li><a href="sources.sha256">SHA-256 checksums</a></li>'
    echo '<li><a href="build-runtime.sh">Build script</a></li></ul></html>'
} > "$out/sources/index.html"
bash "$here/sign.sh" "$out"
