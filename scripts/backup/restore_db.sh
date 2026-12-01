#!/usr/bin/env bash
# Restore a backup into a SCRATCH database (never straight onto production).
# Usage: BACKUP_PASSPHRASE=... ./restore_db.sh opstation-db-2026-12-02.dump.gpg "postgresql://...scratch..."
set -euo pipefail
FILE="${1:?encrypted backup file}"; TARGET="${2:?target database url}"
: "${BACKUP_PASSPHRASE:?BACKUP_PASSPHRASE missing}"
TMP="$(mktemp)"; trap 'rm -f "$TMP"' EXIT
printf %s "$BACKUP_PASSPHRASE" | gpg --batch --pinentry-mode loopback --passphrase-fd 0 -d "$FILE" > "$TMP"
pg_restore --no-owner --no-privileges -d "$TARGET" "$TMP" || echo "(pg_restore reported some messages above; an already-existing schema or extension is normal on a fresh database. Check the data below.)"
echo "Restored into scratch database. Check the numbers before using anything from it."
