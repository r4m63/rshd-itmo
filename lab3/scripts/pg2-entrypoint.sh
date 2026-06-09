#!/bin/bash
set -e

PGDATA=/var/lib/postgresql/data/pgdata
PGROOT=/var/lib/postgresql/data

mkdir -p "$PGROOT" "$PGDATA"
chown postgres:postgres "$PGROOT" "$PGDATA"
chmod 700 "$PGDATA"

echo "Waiting for pg1 to be ready..."
until pg_isready -h pg1 -p 5432 -U postgres 2>/dev/null; do
    echo "  pg1 not ready, retrying in 2s..."
    sleep 2
done

# Extra wait for pg1 to finish init scripts
sleep 3

# Скрипт получает system identifier у pg1.
# Это уникальный идентификатор PostgreSQL-кластера.
# Он нужен, чтобы понять:
# 	•	принадлежит ли локальный каталог данных той же самой базе,
# 	•	или это вообще другой кластер.
# То есть это способ проверить:
# “моя локальная реплика вообще от этого primary или от какого-то другого сервера?”
PRIMARY_SYSID=$(psql -h pg1 -p 5432 -U postgres -d testdb -Atqc \
    "SELECT system_identifier FROM pg_control_system();")
LOCAL_SYSID="" # системный идентификатор локального pg2
RECLONE_REASON="" # причина, по которой надо заново клонировать standby

if [ ! -s "$PGDATA/PG_VERSION" ]; then
    RECLONE_REASON="PGDATA is empty"
elif [ ! -f "$PGDATA/standby.signal" ]; then
    RECLONE_REASON="standby.signal is missing"
else
    LOCAL_SYSID=$(gosu postgres pg_controldata "$PGDATA" | awk -F': *' '/Database system identifier/ {print $2}')
    if [ -z "$LOCAL_SYSID" ]; then
        RECLONE_REASON="could not read local system identifier"
    elif [ "$LOCAL_SYSID" != "$PRIMARY_SYSID" ]; then
        RECLONE_REASON="system identifier mismatch (primary=$PRIMARY_SYSID local=$LOCAL_SYSID)"
    fi
fi

if [ -n "$RECLONE_REASON" ]; then
    echo "=== Reinitializing pg2 as standby from pg1 ==="
    echo "Reason: $RECLONE_REASON"

    rm -rf "${PGDATA:?}"/*
    chown postgres:postgres "$PGDATA"
    chmod 700 "$PGDATA"

    echo "Running pg_basebackup from pg1..."
    gosu postgres pg_basebackup \
        -h pg1 -p 5432 -U replicator \
        -D "$PGDATA" -Fp -Xs -P -R

    chown -R postgres:postgres "$PGDATA"
    chmod 700 "$PGDATA"

    echo "=== Standby initialized successfully ==="
fi

echo "=== Starting PostgreSQL (standby) ==="
exec gosu postgres postgres -D "$PGDATA" \
    -c config_file=/etc/postgresql/postgresql.conf \
    -c hba_file=/etc/postgresql/pg_hba.conf

# •	-Fp — plain format
# •	-Xs — stream WAL
# •	-P — показывать progress
# •	-R — автоматически настроить standby
# -R создает все нужное для standby:
# 	•	standby.signal
# 	•	запись primary_conninfo
