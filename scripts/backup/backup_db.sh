#!/usr/bin/env bash
# Nightly database backup: dump -> check -> encrypt -> upload -> keep 30 dailies + monthlies.
# Needs env: DB_URL, BACKUP_PASSPHRASE, DEST (an rclone path, e.g. gdc:db). Optional: SCHEMAS.
set -euo pipefail
: "${DB_URL:?DB_URL missing}" "${BACKUP_PASSPHRASE:?BACKUP_PASSPHRASE missing}" "${DEST:?DEST missing}"
SCHEMAS="${SCHEMAS:-public auth storage}"
DAY="$(date -u +%Y-%m-%d)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
NAME="opstation-db-$DAY.dump"

args=(); for s in $SCHEMAS; do args+=(-n "$s"); done
echo "Dumping ($SCHEMAS)..."
pg_dump "$DB_URL" -Fc --no-owner --no-privileges "${args[@]}" -f "$WORK/$NAME"

# Refuse to ship an empty or broken dump.
SIZE=$(stat -c %s "$WORK/$NAME")
ITEMS=$(pg_restore --list "$WORK/$NAME" | grep -vc '^;' || true)
echo "Dump size: $SIZE bytes, $ITEMS objects"
if [ "$SIZE" -lt "${MIN_BYTES:-20000}" ] || [ "$ITEMS" -lt "${MIN_ITEMS:-20}" ]; then
  echo "::error::Dump looks too small ($SIZE bytes / $ITEMS objects). Not uploading." ; exit 1
fi

printf %s "$BACKUP_PASSPHRASE" | gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 \
  --symmetric --cipher-algo AES256 -o "$WORK/$NAME.gpg" "$WORK/$NAME"
# The encrypted copy must open with the passphrase before we trust it.
printf %s "$BACKUP_PASSPHRASE" | gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 -o "$WORK/check.dump" -d "$WORK/$NAME.gpg" 2>/dev/null
CHECK=$(pg_restore --list "$WORK/check.dump" | grep -vc '^;' || true)
[ "$CHECK" = "$ITEMS" ] || { echo "::error::Encrypted copy does not open cleanly ($CHECK vs $ITEMS objects)"; exit 1; }
rm -f "$WORK/$NAME" "$WORK/check.dump"

rclone copyto "$WORK/$NAME.gpg" "$DEST/daily/$NAME.gpg"
if [ "$(date -u +%d)" = "01" ]; then rclone copyto "$WORK/$NAME.gpg" "$DEST/monthly/$NAME.gpg"; fi

# Confirm it landed with the same size.
UP=$(rclone size --json "$DEST/daily/$NAME.gpg" | sed -n 's/.*"bytes":\([0-9]*\).*/\1/p')
LOCAL=$(stat -c %s "$WORK/$NAME.gpg")
[ "$UP" = "$LOCAL" ] || { echo "::error::Uploaded size $UP differs from $LOCAL"; exit 1; }

rclone delete "$DEST/daily" --min-age "${KEEP_DAYS:-30}d"
echo "Backup OK: $NAME.gpg ($LOCAL bytes)"
