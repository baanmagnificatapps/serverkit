#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
bash "$root/scripts/package-cmake-sdk.sh" "${1:?build directory}" "$work"
version=$(sed -n 's/^CMAKE_PROJECT_VERSION:STATIC=//p' "$1/CMakeCache.txt")
[[ -n "$version" ]]
archive="serverkit-$version-$(uname -s)-$(uname -m).tar.gz"
tar -xzf "$work/$archive" -C "$work"
start="$PWD"
mv "$work/serverkit" "$work/moved sdk"
cli="$work/moved sdk/bin/serverkit"
[[ $("$cli" --version) == "ServerKit $version" ]]
if [[ "$(uname -s)" == Linux ]]; then
    env -u LD_LIBRARY_PATH "$cli" docs sql --json >/dev/null
fi
cd "$work"
python3 "$root/Tests/Portable/developer-tools.py" "$cli" "$version"
python3 "$root/Tests/Portable/modules.py" "$cli"
"$cli" new AllModules --modules postgres,sqlite,mcp,viewkit
(cd AllModules && "$cli" build && "$cli" test)
# Command dispatch must work without a database, an open listener or production configuration.
expect_usage() {
    local status=0
    "$@" || status=$?
    [[ $status == 64 ]]
}
expect_usage env -u SERVERKIT_DATABASE_URL -u SERVERKIT_SQLITE_PATH AllModules/build/app db:migrate
"$cli" new Example
if "$cli" new Example; then exit 1; fi
cd Example
grep -Fq 'initial optional module selection `none`' AGENTS.md
grep -Fq "find_package(ServerKit $version EXACT " CMakeLists.txt
sed "s/ServerKit $version EXACT/ServerKit 999.999.999 EXACT/" CMakeLists.txt > mismatch
mv CMakeLists.txt original
mv mismatch CMakeLists.txt
if "$cli" build > "$work/mismatch.log" 2>&1 || ! grep -q '999.999.999' "$work/mismatch.log"; then
    cat "$work/mismatch.log" >&2
    exit 1
fi
mv original CMakeLists.txt
SERVERKIT_PORT=invalid "$cli" routes > "$work/routes"
grep -Eq '^METHOD +PATH +HANDLER +BODY +MIDDLEWARE$' "$work/routes"
grep -Eq '^GET +/hello/:name +block +buffered +-$' "$work/routes"
grep -Eq '^POST +/echo +block +buffered +-$' "$work/routes"
"$cli" build
expect_usage ./build/app db:migrate
expect_usage env SERVERKIT_PORT=65536 ./build/app
expect_usage env -u SERVERKIT_ALLOWED_HOST SERVERKIT_ENV=production ./build/app
"$cli" test
# Worker inspection uses Linux procfs.
if [[ "$(uname -s)" == Linux ]]; then
    env -u SERVERKIT_HTTP_TRANSPORT python3 "$root/Tests/Portable/workers.py"
    SERVERKIT_HTTP_TRANSPORT=dispatch python3 "$root/Tests/Portable/workers.py"
fi
if SERVERKIT_ENV=production "$cli" test; then exit 1; fi
sed 's/statusCode, 200/statusCode, 503/' Tests/AppTests.m > Tests/failure.tmp
mv Tests/failure.tmp Tests/AppTests.m
# A fast edit can share the previous object's timestamp on Make generators.
# Always compile the deliberately broken fixture and show unexpected results.
cmake --build build --target clean
if "$cli" test > "$work/failure.log" 2>&1 || ! grep -q 'assertion failed' "$work/failure.log"; then
    cat "$work/failure.log" >&2
    exit 1
fi
cd "$start"
if [[ -n "${2:-}" ]]; then
    mkdir -p "$2"
    cp "$work/$archive" "$work/$archive.sha256" "$2/"
fi
