# Opstation nightly backup — setup and restore

Every night at 02:00 (Pakistan time) GitHub runs two jobs:

1. **database** — dumps the Supabase database (public, auth, storage tables), checks the dump,
   encrypts it, uploads it to Google Drive `opstation-backups/db/daily/`.
   Keeps 30 daily copies; the copy made on the 1st of each month is also kept forever in `monthly/`.
2. **files** — copies new photos / PDFs from Supabase Storage to Google Drive
   `opstation-backups/files/`, with file names and contents encrypted.
   Files deleted in the app stay in the backup.

If a job fails, GitHub emails the person who owns the schedule.

## One-time setup

GitHub repo → Settings → Secrets and variables → Actions → New repository secret. Add:

| Secret | What to put |
|---|---|
| `SUPABASE_DB_URL` | Supabase project → **Connect** → **Session pooler** string (port 5432), with your real database password in place of `[YOUR-PASSWORD]`. Use the pooler, not the direct string: GitHub cannot reach the direct one. |
| `BACKUP_PASSPHRASE` | A long random phrase. Make one with `openssl rand -base64 32`. **Keep a copy in your password manager and a printed copy somewhere safe. Without it the backups cannot be opened.** |
| `GDRIVE_TOKEN` | On your Mac: `brew install rclone`, then `RCLONE_DRIVE_SCOPE=drive.file rclone authorize "drive"`. Sign in with the Google account that should hold the backups. Copy the `{"access_token": ... }` text it prints and paste it as the secret. |
| `SUPABASE_S3_KEY_ID`, `SUPABASE_S3_SECRET` | Supabase project → Storage → Settings → **S3 Connection** → New access key. |
| `SUPABASE_S3_ENDPOINT`, `SUPABASE_S3_REGION` | Shown on that same S3 Connection page. |

Then: GitHub → Actions → **Nightly backup** → **Run workflow**. When it is green, open Google Drive:
you should see `opstation-backups`.

## Restore test (do this once a month)

Never restore onto production. Make a scratch database (a free Supabase project works), then:

```
BACKUP_PASSPHRASE='your passphrase' ./scripts/backup/restore_db.sh opstation-db-2026-12-02.dump.gpg "postgresql://...scratch connection string..."
```

Download the `.gpg` file from Drive first. Then check a few totals (customer balances, last voucher number)
against the live app. "Schema already exists" messages are normal.

## Notes
- The database password is stored only as a GitHub secret. If you change the database password, update `SUPABASE_DB_URL`.
- If the Google token ever stops working, repeat the `rclone authorize` step and replace `GDRIVE_TOKEN`.
- Edge Function code and project settings are not part of the database dump; they live in your code and the Supabase dashboard.
- Scheduled runs pause on public repositories after 60 days without any commit. Keep the repository private.
