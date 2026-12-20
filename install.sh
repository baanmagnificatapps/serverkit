#!/usr/bin/env bash
# Keep execution at the end so a truncated download cannot start installation.
set -euo pipefail

fail() { printf 'ServerKit: %s\n' "$*" >&2; exit 1; }
fetch() { curl -q --proto '=https' --proto-redir '=https' -fsSL --retry 3 "$@"; }

configure_path() {
    local profile line
    line='export PATH="$HOME/.local/serverkit/current/serverkit/bin:$PATH"'
    local shell=${SHELL:-} file
    case ${shell##*/} in
        zsh) profile="${ZDOTDIR:-$HOME}/.zshrc" ;;
        bash)
            profile="$HOME/.bash_profile"
            for file in .bash_profile .bash_login .profile; do
                if [[ -f "$HOME/$file" ]]; then profile="$HOME/$file"; break; fi
            done ;;
        *) echo "Add $root/current/serverkit/bin to your shell's PATH."; return ;;
    esac
    if ! grep -Fqx "$line" "$profile" 2>/dev/null; then
        printf '\n# ServerKit\n%s\n' "$line" >> "$profile"
    fi
    printf 'Open a new terminal or run this in your current shell\n%s\n' "$line"
}

install_mac() {
    local os base tag archive root dest tmp actual expected backup
    case $(uname -m) in arm64|x86_64) ;; *) fail 'Expected Apple silicon or Intel.' ;; esac
    os=$(sw_vers -productVersion)
    (( ${os%%.*} >= 13 )) || fail 'macOS 13 or newer is required.'
    xcrun --find clang >/dev/null 2>&1 || fail 'Run xcode-select --install first.'
    cmake --version 2>/dev/null | awk -F '[ .]' 'NR==1 {ok=($3>3 || ($3==3 && $4>=25))} END {exit !ok}' ||
        fail 'Install CMake 3.25 or newer (brew install cmake).'
    base=https://github.com/baanmagnificatapps/serverkit/releases
    if [[ -z $version ]]; then
        tag=$(fetch -o /dev/null -w '%{url_effective}' "$base/latest")
        version=${tag##*/v}
        valid_version "$version"
    fi
    root="$HOME/.local/serverkit"
    dest="$root/$version"
    mkdir -p "$root"
    [[ ! -e "$root/current" || -L "$root/current" ]] || fail "$root/current is not a symlink."
    if [[ -e $dest || -L $dest ]]; then
        [[ ! -L $dest && -d $dest/serverkit ]] || fail "Move the existing $dest aside first."
    fi
    tmp=$(mktemp -d "$root/.install.XXXXXXXX")
    # Keep the temporary path available to the exit trap after this function returns.
    work=$tmp
    archive=serverkit-$version-macOS-XCFrameworks.zip
    echo "Downloading ServerKit $version for macOS..."
    fetch -o "$tmp/sdk.zip" "$base/download/v$version/$archive"
    fetch -o "$tmp/checksum" "$base/download/v$version/$archive.sha256"
    expected=$(awk 'NR==1 {print $1}' "$tmp/checksum")
    actual=$(shasum -a 256 "$tmp/sdk.zip")
    [[ ${actual%% *} == "$expected" ]] || fail 'SDK checksum mismatch.'
    echo 'SHA-256 verified.'
    ditto -x -k "$tmp/sdk.zip" "$tmp/sdk"
    [[ $("$tmp/sdk/serverkit/bin/serverkit" --version) == "ServerKit $version" ]] || fail 'Unexpected SDK version.'
    ln -s "$version" "$tmp/current"
    if [[ ! -d $dest ]]; then
        mv "$tmp/sdk" "$dest"
    elif [[ ! -x $dest/serverkit/bin/serverkit ]] || ! diff -qr --no-dereference "$tmp/sdk" "$dest" >/dev/null; then
        backup=$(mktemp -d "$root/backup-$version.XXXXXXXX")
        mv "$dest" "$backup/sdk"
        echo "Saved the previous installation in $backup/sdk"
        if ! mv "$tmp/sdk" "$dest"; then
            mv "$backup/sdk" "$dest"
            fail 'Could not replace SDK.'
        fi
    fi
    mv -fh "$tmp/current" "$root/current"
    "$root/current/serverkit/bin/serverkit" --version
    configure_path
}

as_root() {
    if (( EUID == 0 )); then "$@"; else sudo "$@"; fi
}

install_ubuntu() {
    local source_file package revision
    [[ -f /etc/os-release ]] || fail 'Ubuntu 24.04 is required.'
    . /etc/os-release
    [[ $ID == ubuntu && $VERSION_ID == 24.04 ]] || fail 'Ubuntu 24.04 is required.'
    case $(dpkg --print-architecture) in amd64|arm64) ;; *) fail 'Expected AMD64 or ARM64.' ;; esac
    work=$(mktemp -d)
    fetch -o "$work/serverkit.sources" https://serverkit.baanmagnificatapps.com/serverkit.sources
    (cd "$work" && echo 'b6a2386a87469a5da56110c321d82de0342d46ece87045a680cc0631fc366bbe  serverkit.sources' | sha256sum -c -)
    source_file=/etc/apt/sources.list.d/serverkit.sources
    if [[ -e $source_file ]]; then
        cmp -s "$work/serverkit.sources" "$source_file" || fail "Review the existing $source_file first."
    else
        as_root install -m 0644 "$work/serverkit.sources" "$source_file"
    fi
    as_root apt-get update -o APT::Update::Error-Mode=any
    package=serverkit
    if [[ -n $version ]]; then
        revision=$(apt-cache madison serverkit | awk -v v="$version" 'index($3,v"-")==1 && !found {print $3; found=1}')
        [[ -n $revision ]] || fail "Version $version is unavailable in APT."
        package="serverkit=$revision"
    fi
    as_root apt-get install -y --no-remove --no-install-recommends "$package"
    /usr/bin/serverkit --version
}

valid_version() {
    [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Expected a version like 0.5.1.'
}

main() {
    work=''
    trap 'if [[ -n $work ]]; then rm -rf "$work"; fi' EXIT
    version=''
    if (( $# )); then
        [[ $# == 2 && $1 == --version ]] || fail 'Usage: bash install.sh [--version X.Y.Z]'
        valid_version "$2"
        version=$2
    fi
    case $(uname -s) in
        Darwin) install_mac ;;
        Linux) install_ubuntu ;;
        *) fail 'Supported systems are macOS and Ubuntu 24.04.' ;;
    esac
    printf '\nCreate your first app with\n  cd "$HOME"\n  serverkit new myapp\n  cd myapp\n  serverkit run\n'
}

main "$@"
