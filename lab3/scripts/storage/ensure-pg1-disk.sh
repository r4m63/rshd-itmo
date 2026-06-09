#!/bin/bash

# гарантирует, что для pg1 существует и смонтирован отдельный маленький образ-диск

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
PG1_DIR="${ROOT_DIR}/pg1"
SPARSEIMAGE="${PG1_DIR}/pgdata.sparseimage"
MOUNTPOINT="${PG1_DOCKER_MOUNTPOINT:-/tmp/lab3-pg1-data}"
SIZE="${PG1_DISK_SIZE:-200m}"
VOLNAME="${PG1_DISK_NAME:-pg1-data}"
FILESYSTEM="${PG1_DISK_FS:-HFS+J}"

mkdir -p "${PG1_DIR}"

if mount | grep -F " on ${MOUNTPOINT} " >/dev/null 2>&1; then
    echo "pg1 disk already mounted at ${MOUNTPOINT}"
    exit 0
fi

mkdir -p "${MOUNTPOINT}"

if [ ! -f "${SPARSEIMAGE}" ]; then
    echo "Creating ${SIZE} sparse image (${FILESYSTEM}) for pg1 at ${SPARSEIMAGE}"
    hdiutil create -quiet -size "${SIZE}" -fs "${FILESYSTEM}" -type SPARSE -volname "${VOLNAME}" "${SPARSEIMAGE}"
fi

echo "Attaching sparse image to ${MOUNTPOINT}"
hdiutil attach "${SPARSEIMAGE}" -mountpoint "${MOUNTPOINT}" -nobrowse -quiet
echo "pg1 disk mounted at ${MOUNTPOINT}"
