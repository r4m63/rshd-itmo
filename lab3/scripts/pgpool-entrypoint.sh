#!/bin/bash
set -e

echo "=== Pgpool-II entrypoint ==="

# Generate pcp.conf (username:md5_of_password)
PCP_PASS=$(pg_md5 postgres)
echo "postgres:${PCP_PASS}" > /etc/pgpool2/pcp.conf
echo "pcp.conf generated"

# Wait for both backends
echo "Waiting for pg1..."
until pg_isready -h pg1 -p 5432 -U postgres 2>/dev/null; do
    echo "  pg1 not ready..."
    sleep 2
done
echo "pg1 is ready"

echo "Waiting for pg2..."
until pg_isready -h pg2 -p 5432 -U postgres 2>/dev/null; do
    echo "  pg2 not ready..."
    sleep 2
done
echo "pg2 is ready"

echo "=== Starting pgpool-II ==="
exec pgpool -n -f /etc/pgpool2/pgpool.conf -F /etc/pgpool2/pcp.conf -a /etc/pgpool2/pool_hba.conf
