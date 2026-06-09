#!/bin/bash

# полностью сбрасывает диск pg1:
#	1.	отмонтирует его
#	2.	удалит mountpoint
#	3.	удалит сам файл образа
#	4.	создаст новый заново


set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
PG1_DIR="${ROOT_DIR}/pg1"
SPARSEIMAGE="${PG1_DIR}/pgdata.sparseimage"
MOUNTPOINT="${PG1_DOCKER_MOUNTPOINT:-/tmp/lab3-pg1-data}"

if mount | grep -F " on ${MOUNTPOINT} " >/dev/null 2>&1; then
    hdiutil detach "${MOUNTPOINT}" -quiet || hdiutil detach "${MOUNTPOINT}" -force -quiet
fi

rm -rf "${MOUNTPOINT}"
rm -f "${SPARSEIMAGE}"

echo "Reset pg1 sparse image"
bash "${ROOT_DIR}/scripts/storage/ensure-pg1-disk.sh"
