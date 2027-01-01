#!/bin/bash
# Run in a disposable Ubuntu 24.04 container, starting as root.
set -euo pipefail
source /helpers/ubuntu.sh
apt-get install -y --no-install-recommends curl ca-certificates
if [[ ${2:-} == staged ]]; then
    cp /site/serverkit.sources /tmp/serverkit.sources
else
    curl --retry 3 -fsSLo /tmp/serverkit.sources https://serverkit.baanmagnificatapps.com/serverkit.sources
fi
echo "b6a2386a87469a5da56110c321d82de0342d46ece87045a680cc0631fc366bbe  /tmp/serverkit.sources" | sha256sum -c -
if [[ ${2:-} == staged ]]; then
    sed -i 's@^URIs: .*@URIs: file:/site/apt@' /tmp/serverkit.sources
fi
install -m 0644 /tmp/serverkit.sources /etc/apt/sources.list.d/serverkit.sources
apt update -o APT::Update::Error-Mode=any
apt-cache policy serverkit
apt install -y --no-install-recommends serverkit
for name in serverkit serverkit-runtime; do
    test "$(dpkg-query -W -f='${Version}' "$name")" = "$1"
done
serverkit --version
test "$(serverkit --version)" = "ServerKit ${1%-*}"
cd /tmp
mkdir -p skdev; chown ubuntu:ubuntu skdev
cd skdev
runuser -u ubuntu -- bash -es <<'APP'
if dpkg --compare-versions "$(dpkg-query -W -f='${Version}' serverkit)" ge 0.7.3-1; then
    serverkit new myApp --modules sqlite
    cd myApp
    echo 'CREATE TABLE tasks (id INTEGER PRIMARY KEY, title TEXT NOT NULL);' > Database/Migrations/001_tasks.sql
    serverkit db:migrate
    serverkit db:migrate
    serverkit db:schema --json > /tmp/sqlite-schema.json
    grep -q '"tasks"' /tmp/sqlite-schema.json
    test -s Database/app.sqlite3
    echo 'SQLite migration and schema checks passed'
else
    serverkit new myApp
    cd myApp
fi
serverkit run >/tmp/sktest-start.log 2>&1 &
pid=$!
trap 'kill "$pid" || true' EXIT
for i in $(seq 1 90); do if curl -fsS http://127.0.0.1:3000/hello/sam >/tmp/sktest.json 2>/dev/null; then break; fi; sleep 1; done
cat /tmp/sktest.json
grep -q '"sam"' /tmp/sktest.json
kill "$pid"
wait "$pid" || true
trap - EXIT
serverkit test
serverkit routes
ldd build/app|grep -E 'objc|dispatch|gnustep'
APP
echo SUCCESS
