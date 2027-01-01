#!/bin/bash
# Runs on a Mac: pulls the Breve server's backups over SSH with rsync, for Time Machine and
# Carbon Copy Cloner to keep. Run daily by launchd (com.ytfc.breve.pull-backups.plist), or by
# hand. Copies:
#   /srv/breve/backups/db/  → <destination>/db/     the nightly database dumps
#   /srv/breve/blobs/       → <destination>/blobs/  the attachments
#
# Nothing is ever deleted here, so a wiped or damaged server can't take the Mac's copies
# with it. The dumps are small; prune old ones by hand if they ever matter.
#
# Warns (with a notification) if the newest dump is more than two days old: the server's
# backup has stopped, or this hasn't been able to reach it.
set -euo pipefail

# An SSH host: a name from ~/.ssh/config works too. The account must be in the server's
# breve group (DEPLOY.md).
HOST="${BREVE_BACKUP_HOST:-breve.ytfc.com}"
DEST="${BREVE_BACKUP_DEST:-$HOME/Backups/Breve Server}"

warn() {
  echo "warning: $1" >&2
  osascript -e "display notification \"$1\" with title \"Breve server backup\"" || true
}

echo "== $(date +%FT%T) pulling from $HOST to $DEST"
mkdir -p "$DEST/db" "$DEST/blobs"
if ! rsync -a --exclude '*.partial' "$HOST:/srv/breve/backups/db/" "$DEST/db/" \
  || ! rsync -a "$HOST:/srv/breve/blobs/" "$DEST/blobs/"; then
  warn "Couldn’t copy the backups from $HOST."
  exit 1
fi

newest=$(find "$DEST/db" -name 'breve-*.dump' -mtime -2 | head -1)
if [[ -z "$newest" ]]; then
  warn "The newest database dump is more than two days old."
fi
echo "== done: $(find "$DEST/db" -name 'breve-*.dump' | wc -l | tr -d ' ') dumps, $(du -sh "$DEST/blobs" | cut -f1) of attachments"
