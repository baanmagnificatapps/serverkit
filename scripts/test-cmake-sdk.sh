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
sdk="$work/moved sdk"
# MCPKit belongs to the app. The SDK keeps only the adapter and the license.
if find "$sdk/lib" "$sdk/include" -iname '*MCPKit*' | grep .; then exit 1; fi
if grep -r 'ServerKit::MCPKit' "$sdk/lib/cmake"; then exit 1; fi
test -s "$sdk/LICENSES/MCPKit.txt"
"$cli" new AllModules --modules postgres,sqlite,mcp,viewkit
(
    cd AllModules
    grep -Fq '"tag": "v0.5.1"' objcpm.json
    grep -Fxq '.objcpm/' .gitignore
    {
        echo '#import <MCPKit/MCPKit.h>'
        echo '#import <ServerKitMCP/ServerKitMCP.h>'
        sed 's/return \[app run\];/[app registerRoutesFromBuilder:[[SKMCPHTTPAdapter alloc] initWithServer:[[MCPServer alloc] initWithName:@"test" version:@"1"]]]; &/' main.m
    } > main.new
    mv main.new main.m
    "$cli" build
    "$cli" test
    "$cli" routes | grep -Eq '^POST +/mcp '
    # A fresh checkout restores the locked package. Without the lock the error says what to run.
    rm -rf .objcpm build
    "$cli" build
    rm -rf .objcpm build objcpm.json objcpm.lock
    if "$cli" build > "$work/mcpkit.log" 2>&1 || ! grep -q 'serverkit add mcp' "$work/mcpkit.log"; then
        cat "$work/mcpkit.log" >&2
        exit 1
    fi
    "$cli" add mcp
    "$cli" build
)
# The other modules must work on a machine without objcpm.
if env PATH=/usr/bin:/bin bash -c '! command -v objcpm' >/dev/null; then
    if env PATH=/usr/bin:/bin "$cli" new NoTool --modules mcp 2> "$work/tool.log"; then exit 1; fi
    grep -q objcpm "$work/tool.log"
    test ! -e NoTool
fi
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
