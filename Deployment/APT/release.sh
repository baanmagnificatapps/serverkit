#!/usr/bin/env bash
# Called from release.sh in the maintainer checkout. Credentials stay on the signer.
set -euo pipefail
cd "$(dirname "$0")/../.."
here=$PWD/Deployment/APT
host=${APT_HOST:-$(git config --get serverkit.aptHost || true)}
port=$(git config --get serverkit.aptPort || true)
identity=$(git config --path --get serverkit.aptIdentityFile || true)
: "${host:?Set serverkit.aptHost in local git config, or set APT_HOST}"
[[ "$host" != -* ]]
ssh_opts=(-o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=15 -o ServerAliveInterval=15)
if [[ -n $port ]]; then ssh_opts+=(-p "$port"); fi
if [[ -n $identity ]]; then ssh_opts+=(-i "$identity" -o IdentitiesOnly=yes); fi
for tool in docker gpg gpgv curl python3 ssh shasum; do
    command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }
done
if [[ -z ${DOCKER_CONTEXT:-} && -z ${DOCKER_HOST:-} ]]; then
    context=$(git config --get serverkit.aptDockerContext || true)
    if [[ -n $context ]]; then export DOCKER_CONTEXT="$context"; fi
fi
docker info >/dev/null
if [[ $1 == --check ]]; then
    for arch in amd64 arm64; do
        test "$(docker run --rm --platform "linux/$arch" ubuntu:24.04 dpkg --print-architecture)" = "$arch"
    done
fi
key=C4357553CAD1C02343AE00DCCC7EC9FEAE05BDD0
gpg --homedir "${SERVERKIT_APT_GNUPGHOME:-$HOME/.local/share/serverkit-apt/gnupg}" \
    --batch --list-secret-keys "$key" >/dev/null
ssh "${ssh_opts[@]}" "$host" "mode=check; $(cat "$here/origin.sh")"
revision=${SERVERKIT_APT_REVISION:-1}
[[ $revision =~ ^[1-9][0-9]*$ ]] || { echo "Invalid Debian revision" >&2; exit 1; }
if [[ $1 == --check ]]; then exit 0; fi
version=$1
sha=$2
tag=v$version
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
target=$version-$revision
ref=refs/notes/serverkit-releases
echo "Waiting for GitHub's verified Linux and macOS release for $tag"
deadline=$((SECONDS + 3600))
while true; do
    if git fetch --quiet --no-tags origin "$ref:$ref" 2>/dev/null; then
        status=$(git notes --ref=serverkit-releases show "$sha" 2>/dev/null | awk -v tag="$tag" '$1 == tag {line=$0} END {print line}' || true)
        case "$status" in
            "$tag success (Linux success, macOS success)") break ;;
            "") ;;
            *) echo "$status. Check GitHub Actions before retrying APT." >&2; exit 1 ;;
        esac
    fi
    (( SECONDS < deadline )) || { echo "Timed out waiting for GitHub release verification" >&2; exit 1; }
    sleep 30
done
verify_tag() {
    git fetch --quiet --no-tags origin "refs/tags/$tag"
    [[ $(git rev-parse 'FETCH_HEAD^{commit}') == "$sha" ]] || { echo "$tag moved" >&2; exit 1; }
}
verify_tag
cache=$PWD/build/apt
mkdir -p "$cache"/{sources,packages}
work=$(mktemp -d "$cache/release.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{src,packages,public,sources}
# Use the tag for the SDK, and the signing checkout for the publisher. This
# also supports releases made before packaging scripts were in the repository.
git archive "$sha" -- . ':!Deployment/APT' | tar -xf - -C "$work/src"
grep -Fxq "project(ServerKit VERSION $version LANGUAGES C)" "$work/src/CMakeLists.txt"
mkdir -p "$work/src/Deployment/APT"
cp "$here"/*.sh "$here"/{index.html,sources.sha256,serverkit.asc,serverkit.svg,favicon.ico,favicon.png,apple-touch-icon.png} "$work/src/Deployment/APT/"
previous=$(python3 "$here/previous.py" "$work" "$cache/packages" "$target")
check_install() {
    local arch
    for arch in arm64 amd64; do
        echo "Checking $1 installation of $target on $arch"
        docker run --rm --platform "linux/$arch" -v "$work/src/Deployment/APT:/helpers:ro" -v "$work/public:/site:ro" \
            -v "serverkit-apt-$arch:/var/cache/apt/archives" -v "serverkit-lists-$arch:/var/lib/apt/lists" \
            ubuntu:24.04 bash /helpers/test-live.sh "$target" "$1"
    done
}
if [[ $previous == "$target" ]]; then
    echo "$target is already signed and published. Verifying live installations."
else
    while read -r hash file; do
        if [[ -f "$cache/sources/$file" ]]; then cp "$cache/sources/$file" "$work/sources/"; fi
    done < "$work/src/Deployment/APT/sources.sha256"
    (cd "$work/src" && bash Deployment/APT/build.sh "$revision" "$work" "$previous")
    check_install staged
    verify_tag
    bash "$here/publish.sh" "$work/public" "$host" "${ssh_opts[@]}"
    cp "$work"/sources/* "$cache/sources/"
    cp "$work"/packages/*.deb "$cache/packages/"
fi
check_install live
echo "Verified ServerKit $target from the signed Ubuntu repository on amd64 and arm64."
