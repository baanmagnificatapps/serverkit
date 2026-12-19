#!/usr/bin/env bash
set -euo pipefail
for producer in "$1" "$2"; do
    cookie="$("$producer")"
    [[ "$cookie" == __Host-serverkit_session=* ]]
    for consumer in "$1" "$2"; do
        "$consumer" "$cookie"
        if "$consumer" "${cookie}AA"; then
            echo 'Tampered cookie accepted' >&2
            exit 1
        fi
    done
done
