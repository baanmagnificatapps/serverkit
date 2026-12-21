#!/usr/bin/env bash
# Async connections require loopback TCP. Give each run a private cluster and password.
set -euo pipefail
: "${1:?path to SKTests}"
bindir=${PG_BINDIR:-$(pg_config --bindir)}
umask 077
work=$(mktemp -d /tmp/sk-pg.XXXXXXXX)
cleanup() {
    if [[ -e "$work/data/postmaster.pid" ]]; then
        "$bindir/pg_ctl" -D "$work/data" -m immediate -w stop || return 1
    fi
    rm -rf "$work"
}
trap cleanup EXIT
unset PGHOST PGHOSTADDR PGPORT PGDATABASE PGUSER PGSERVICE PGSERVICEFILE PGPASSWORD PGOPTIONS
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
password=$(python3 -c 'import secrets; print(secrets.token_hex(24))')
printf '%s\n' "$password" >"$work/password"
"$bindir/initdb" --pwfile="$work/password" -D "$work/data" --auth-local=trust --auth-host=scram-sha-256 --no-locale -E UTF8 -U sktest >/dev/null
cat >>"$work/data/postgresql.conf" <<CONF
listen_addresses = '127.0.0.1'
port = $port
unix_socket_directories = '$work'
unix_socket_permissions = 0700
shared_buffers = '16MB'
max_connections = 24
CONF
"$bindir/pg_ctl" -D "$work/data" -l "$work/postgres.log" -w start
export SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL="postgresql://sktest:$password@127.0.0.1:$port/postgres"
export SK_REQUIRE_POSTGRES=1
for suite in PGKConnection PGKTransaction DBKSQLMigrator SKPostgresJobStore; do
    "$1" "${suite}PostgresIntegrationTests"
done
