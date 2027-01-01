#!/bin/bash
# Nightly database dump for the Breve server, run by cron as root (see breve.cron).
#
# Dumps the breve database (pg_dump, custom format) into /srv/breve/backups/db and keeps 14
# days there. The attachments need no dumping: they're plain files in /srv/breve/blobs,
# content-addressed and never changed. A Mac pulls both folders with rsync
# (pull-backups.sh), and Time Machine and Carbon Copy Cloner back them up from there.
#
# The dumps are readable by the host's breve group (GID 10001, the same as the server
# image's user), so the account the Mac logs in as can read them without being root.
#
# Restore: see DEPLOY.md.
set -euo pipefail

BREVE_DIR=/srv/breve
DUMPS="$BREVE_DIR/backups/db"
KEEP_DAYS=14

echo "== $(date -u +%FT%TZ) backup starting"
cd "$BREVE_DIR"   # for docker compose

stamp=$(date -u +%Y-%m-%dT%H%MZ)
dump="$DUMPS/breve-$stamp.dump"
# pg_dump runs inside the db container, where local connections need no password. Write to
# a temporary name first, so a failed dump never looks like a good one (or gets pulled).
docker compose exec -T db \
  pg_dump --username breve --format=custom breve > "$dump.partial"
chgrp breve "$dump.partial"
chmod 640 "$dump.partial"
mv "$dump.partial" "$dump"
echo "dumped $(du -h "$dump" | cut -f1) to $dump"

find "$DUMPS" -name 'breve-*.dump' -mtime +"$KEEP_DAYS" -print -delete
find "$DUMPS" -name '*.partial' -print -delete

echo "== $(date -u +%FT%TZ) backup done"
