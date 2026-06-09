#!/bin/bash

# отмонтирует диск pg1, если он смонтирован

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
MOUNTPOINT="${PG1_DOCKER_MOUNTPOINT:-/tmp/lab3-pg1-data}"

if mount | grep -F " on ${MOUNTPOINT} " >/dev/null 2>&1; then
    hdiutil detach "${MOUNTPOINT}" -quiet
    echo "Detached pg1 disk from ${MOUNTPOINT}"
else
    echo "pg1 disk is not mounted"
fi
