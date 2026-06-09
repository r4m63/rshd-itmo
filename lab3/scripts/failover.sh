#!/bin/bash
# Pgpool-II failover command
# Arguments from pgpool:
#   $1 = %d  failed node id
#   $2 = %h  failed node hostname
#   $3 = %p  failed node port
#   $4 = %D  failed node data directory
#   $5 = %m  new main node id
#   $6 = %H  new main node hostname
#   $7 = %M  old main node id
#   $8 = %P  old primary node id
#   $9 = %r  new main node port
#   $10 = %R new main node data directory
#   $11 = %N old primary node hostname
#   $12 = %S old primary node port

FAILED_NODE_ID="$1"
FAILED_NODE_HOST="$2"
NEW_MAIN_ID="$5"
NEW_MAIN_HOST="$6"
OLD_PRIMARY_ID="$8"

echo "============================================"
echo "FAILOVER triggered!"
echo "  Failed node:     $FAILED_NODE_ID ($FAILED_NODE_HOST)"
echo "  New main node:   $NEW_MAIN_ID ($NEW_MAIN_HOST)"
echo "  Old primary id:  $OLD_PRIMARY_ID"
echo "============================================"

# If the failed node was the primary — promote the new main to primary
if [ "$FAILED_NODE_ID" = "$OLD_PRIMARY_ID" ]; then
    echo "Primary node failed! Promoting $NEW_MAIN_HOST to primary..."
    PGPASSWORD=postgres psql \
        -h "$NEW_MAIN_HOST" -p 5432 -U postgres -d testdb \
        -v ON_ERROR_STOP=1 \
        -c "SELECT pg_promote(true, 60);" 2>&1
    if [ $? -eq 0 ]; then
        echo "Promotion of $NEW_MAIN_HOST successful!"
    else
        echo "ERROR: Promotion of $NEW_MAIN_HOST failed!"
        exit 1
    fi
else
    echo "Standby node failed — no promotion needed."
fi

echo "Failover script completed."
