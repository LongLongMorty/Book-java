#!/usr/bin/env bash
#
# backup-gauss.sh
# 以 omm 用户执行 openGauss 逻辑备份，保留 7 天。
# 部署位置示例：/opt/book-backup/backup.sh
# cron 示例：
#   0 2 * * * omm /opt/book-backup/backup.sh >>/opt/book-backup/backup.log 2>&1
#
set -Eeuo pipefail

[ "$(id -un)" = "omm" ] || { echo "请用 omm 用户执行"; exit 1; }

export GAUSSHOME=/opt/software/openGauss
export LD_LIBRARY_PATH="$GAUSSHOME/lib:${LD_LIBRARY_PATH:-}"
export PATH="$GAUSSHOME/bin:$PATH"

BACKUP_DIR=/opt/book-backup
mkdir -p "$BACKUP_DIR"

STAMP=$(date +%F_%H%M%S)
OUT="$BACKUP_DIR/digital_book_${STAMP}.dump"

gs_dump digital_book -p 5432 -F c -f "$OUT"
find "$BACKUP_DIR" -maxdepth 1 -name 'digital_book_*.dump' -mtime +7 -delete

echo "backup ok: $OUT"
