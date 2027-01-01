#!/bin/bash
# Nightly backup of the Breve server, run by cron as root (see breve.cron):
#
# 1. Dumps the breve database (pg_dump, custom format) into /srv/breve/backups/db, keeping
#    14 days there.
# 2. Copies the new dumps and the attachment files to Linode Object Storage with rclone:
#    dumps under db/ (kept 30 days), attachments under blobs/. Attachments are
#    content-addressed and never change, so each night only uploads new ones.
#
# The database is dumped before the attachments are copied: the server only accepts an
# attachment record once its bytes are uploaded, so every attachment in the dump is already
# on disk when the copy runs.
#
# Restore: see DEPLOY.md.
set -euo pipefail

BREVE_DIR=/srv/breve
DUMPS="$BREVE_DIR/backups/db"
# rclone remote and bucket, set up with `rclone config` (see DEPLOY.md).
REMOTE="${BREVE_BACKUP_REMOTE:-linode:breve-backups}"
KEEP_LOCAL_DAYS=14
KEEP_REMOTE_DAYS=30

echo "== $(date -u +%FT%TZ) backup starting"
cd "$BREVE_DIR"   # for docker compose

mkdir -p "$DUMPS"
stamp=$(date -u +%Y-%m-%dT%H%MZ)
dump="$DUMPS/breve-$stamp.dump"
# pg_dump runs inside the db container, where local connections need no password. Write to
# a temporary name first, so a failed dump never looks like a good one.
docker compose exec -T db \
  pg_dump --username breve --format=custom breve > "$dump.partial"
mv "$dump.partial" "$dump"
chmod 600 "$dump"
echo "dumped $(du -h "$dump" | cut -f1) to $dump"

find "$DUMPS" -name 'breve-*.dump' -mtime +"$KEEP_LOCAL_DAYS" -print -delete
find "$DUMPS" -name '*.partial' -print -delete

rclone copy "$DUMPS" "$REMOTE/db" --include 'breve-*.dump'
rclone copy "$BREVE_DIR/blobs" "$REMOTE/blobs"
rclone delete "$REMOTE/db" --min-age "${KEEP_REMOTE_DAYS}d"

echo "== $(date -u +%FT%TZ) backup done"
