#!/bin/bash
set -e

DATA_ROOT=/var/lib/postgresql/data
JUNK_FILE="${DATA_ROOT}/junk"

if [ -f "${JUNK_FILE}" ]; then
    echo "=== Found leftover junk file from ENOSPC simulation, removing ${JUNK_FILE} ==="
    rm -f "${JUNK_FILE}"
fi

exec /usr/local/bin/docker-entrypoint.sh "$@"
