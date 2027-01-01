#!/usr/bin/env bash
# Exercise real pushes against a disposable local remote.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'python3 -c "import shutil, sys; shutil.rmtree(sys.argv[1])" "$tmp"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Tester GIT_AUTHOR_EMAIL=test@example.org
export GIT_COMMITTER_NAME=Tester GIT_COMMITTER_EMAIL=test@example.org
git init -q --bare -b main "$tmp/remote"
git init -q -b main "$tmp/client"
cp release.sh CMakeLists.txt README.md "$tmp/client"
mkdir -p "$tmp/client/docs" "$tmp/client/Deployment/APT"
export APT_CALLS="$tmp/apt-calls"
cat > "$tmp/client/Deployment/APT/release.sh" <<'APT'
set -eu
if [[ $1 == --check ]]; then
  [[ ${FAIL_CHECK:-0} == 0 ]]
else
  test "$2" = "$(git rev-parse "origin/main")"
  test "$(git ls-remote origin "refs/tags/v$1^{}" | cut -f1)" = "$2"
  printf '%s %s\n' "$1" "$2" >> "$APT_CALLS"
fi
APT
cp docs/releases.md "$tmp/client/docs"
cd "$tmp/client"
git remote add origin "$tmp/remote"
git add .
git commit -qm Initial
git push -q origin main
old=$(awk '/^project\(ServerKit VERSION/ {print $3}' CMakeLists.txt)
version="$((${old%%.*} + 1)).0.0"
git switch -qc feature
echo local >> README.md
git add README.md
echo unstaged >> CMakeLists.txt
before=$(git status --porcelain)
./release.sh --dry-run "$version" > "$tmp/diff"
grep -Fq "+project(ServerKit VERSION $version " "$tmp/diff"
test "$(git rev-parse origin/main)" = "$(git rev-parse HEAD)"
reject() {
  if ./release.sh "$1"; then echo "Unexpected release: $1" >&2; exit 1; fi
}
reject '1.02.3'
reject '1.0.0; exit 0'
reject 0.0.0
reject "$old"
FAIL_CHECK=1 reject "$version"
test "$(git --git-dir="$tmp/remote" rev-parse main)" = "$(git rev-parse HEAD)"
test ! -e "$APT_CALLS"
cat > "$tmp/remote/hooks/update" <<'HOOK'
#!/bin/sh
case "$1" in refs/tags/*) exit 1 ;; esac
HOOK
chmod +x "$tmp/remote/hooks/update"
reject "$version"
test "$(git --git-dir="$tmp/remote" rev-parse main)" = "$(git rev-parse HEAD)"
test ! -e "$APT_CALLS"
mv "$tmp/remote/hooks/update" "$tmp/disabled"
GITHUB_OUTPUT="$tmp/output" ./release.sh "$version"
reject "$version"
sha=$(git rev-parse origin/main)
test "$(cat "$APT_CALLS")" = "$version $sha"
./release.sh --apt-only "$version"
test "$(tail -1 "$APT_CALLS")" = "$version $sha"
test "$(wc -l < "$APT_CALLS" | tr -d ' ')" = 2
test "$before" = "$(git status --porcelain)"
test "$(git branch --show-current)" = feature
test "$(git worktree list | wc -l | tr -d ' ')" = 1
git clone -q "$tmp/remote" "$tmp/verify"
cd "$tmp/verify"
test "$(git rev-parse HEAD)" = "$(git rev-parse "v$version^{commit}")"
test "$(git cat-file -t "v$version")" = tag
grep -Fx "sha=$(git rev-parse HEAD)" "$tmp/output"
grep -Fx "tag=v$version" "$tmp/output"
git diff --exit-code HEAD^ HEAD -- ':!CMakeLists.txt' ':!README.md' ':!docs/releases.md'
git show HEAD^:README.md | sed -n '/^## [Bb]enchmarks$/,$p' > "$tmp/history"
test -s "$tmp/history"
sed -n '/^## [Bb]enchmarks$/,$p' README.md | cmp "$tmp/history" -
grep -Fq "project(ServerKit VERSION $version " CMakeLists.txt
for path in README.md docs/releases.md; do grep -Fq "/releases/tag/v$version" "$path"; done
# The GitHub-hosted prepare job must work without signing credentials.
FAIL_CHECK=1 ./release.sh --github-only "${version%.*}.1"
test "$(wc -l < "$APT_CALLS" | tr -d ' ')" = 2
echo "Release checks passed"
