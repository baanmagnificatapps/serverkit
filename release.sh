#!/usr/bin/env bash
# Prepare a release without switching branches or staging local changes.
set -euo pipefail
cd "$(dirname "$0")"
mode=all
case ${1:-} in
  --dry-run|--github-only|--apt-only) mode=$1; shift ;;
esac
if [[ $# != 1 || ! $1 =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
  echo "Usage: ./release.sh [--dry-run|--github-only|--apt-only] X.Y.Z" >&2
  exit 2
fi
version=$1
tag=v$version
checkout=$PWD
git fetch --no-tags origin refs/heads/main
base=$(git rev-parse FETCH_HEAD)
if [[ $mode == --apt-only ]]; then
  git fetch --no-tags origin "refs/tags/$tag"
  sha=$(git rev-parse 'FETCH_HEAD^{commit}')
  git merge-base --is-ancestor "$sha" "$base" || { echo "$tag is not on main" >&2; exit 1; }
  exec bash Deployment/APT/release.sh "$version" "$sha"
fi
existing=$(git ls-remote --refs origin "refs/tags/$tag")
if [[ -n $existing ]]; then
  echo "$tag already exists. Retry the workflow or use ./release.sh --apt-only $version." >&2
  exit 1
fi

tmp=$(mktemp -d)
cleanup() {
  git worktree remove --force "$tmp/main" 2>/dev/null || true
  rmdir "$tmp" 2>/dev/null || true
}
trap cleanup EXIT
git worktree add --quiet --detach "$tmp/main" "$base"
(
  cd "$tmp/main"
  python3 - "$version" <<'PY'
from pathlib import Path
import re
import sys

version = sys.argv[1]
cmake = Path("CMakeLists.txt")
text = cmake.read_text()
match = re.search(r"^project\(ServerKit VERSION (\d+\.\d+\.\d+) LANGUAGES C\)$", text, re.M)
if not match:
    sys.exit("Cannot identify the ServerKit project version")
old = match[1]
if tuple(map(int, version.split("."))) <= tuple(map(int, old.split("."))):
    sys.exit(f"Choose a version newer than {old}")
cmake.write_text(text[:match.start(1)] + version + text[match.end(1):])

# Limit updates to current installation instructions, preserving historical benchmarks.
for name, start, end in [
    ("README.md", "## Installation", "### Install on Ubuntu"),
    ("docs/releases.md", "## Use a release", "## Publish a release"),
]:
    path = Path(name)
    text = path.read_text()
    section = re.search(rf"^{re.escape(start)}$.*?^{re.escape(end)}$", text, re.I | re.M | re.S)
    if not section or f"/releases/tag/v{old}" not in section[0]:
        sys.exit(f"Check version references in {name}")
    path.write_text(text[:section.start()] + section[0].replace(old, version) + text[section.end():])
PY
  git add -- CMakeLists.txt README.md docs/releases.md
  git diff --cached --check
  if [[ $mode == --dry-run ]]; then
    git diff --cached
    exit 0
  fi
  if [[ $mode == all ]]; then
    bash "$checkout/Deployment/APT/release.sh" --check
  fi
  git commit -m "Release ServerKit $version"
  sha=$(git rev-parse HEAD)
  # Build the annotated tag without leaving a local tag if the push fails.
  object=$(printf 'object %s\ntype commit\ntag %s\ntagger %s\n\nServerKit %s\n' \
    "$sha" "$tag" "$(git var GIT_COMMITTER_IDENT)" "$version" | git mktag)
  git push --atomic --no-follow-tags origin "HEAD:refs/heads/main" "$object:refs/tags/$tag"
  if [[ -n ${GITHUB_OUTPUT:-} ]]; then
    printf 'sha=%s\ntag=%s\n' "$sha" "$tag" >> "$GITHUB_OUTPUT"
  fi
  echo "Pushed $tag at $sha. GitHub Actions will publish the SDKs."
  if [[ $mode == all ]]; then
    echo "To resume APT publication after an interruption, run ./release.sh --apt-only $version"
    cd "$checkout"
    bash Deployment/APT/release.sh "$version" "$sha"
  fi
)
