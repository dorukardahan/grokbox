# REBUILD - what to do when the box moved, files are missing, or the box is brand new

What survives a box move: **files only** (`/workspace`, `/home/box`). Installed system packages, background
processes (the backup scheduler!) and anything under `/tmp` do NOT.

In a fresh Bash session, set `GB_DIR` to your **live install** (this box's path is shown). Use the
same path when rebuilding. Pin `GB_CONFIG` to avoid falling back to `config.env.example`.
```bash
GB_DIR=/workspace/backup-system
export GB_CONFIG="$GB_DIR/config.env"
```
On an empty box, go straight to section 3. For sections 1 and 2, run the following and **stop**
unless it prints your install directory. Replace `<...>` placeholders before running commands.
```bash
cd "$GB_DIR" && test -s "$GB_CONFIG" && pwd
```

## 1. After any box move (files still there)
1. Wait ~15 minutes after boot: the platform may still be copying files back (the hydration guard and the minimum-uptime guard skip backups meanwhile).
2. `./install.sh --schedule` - verifies the binaries (re-downloads if missing), restarts the scheduler (hourly + quick snapshots,
   daily check, watchdog). It is idempotent. The daily routines of GrokBox-Main and GrokBox-Assist (AGENTS.md step 10)
   run `./install.sh --schedule` every day, so this happens automatically within a day.
   If the `RESTIC_BACKUP_PASSWORD` box secret exists and `secrets/restic-pass` is missing, `install.sh` recreates the file.
3. `./status.sh` - check the last snapshot time and any `!!` ALERT banner (`./status.sh --ack` once handled).
4. If the stale-computer guard tripped, `state/GUARD_TRIPPED` blocks forget/prune. Review `./status.sh` and compare the live box
   with `./restore.sh ls <snapshot>` using the baseline ID in the alert (or `latest` if unknown). Only if the owner confirms
   the change was intentional, preview `./backup.sh --dry-run --rebaseline --reason "<reason>" --baseline <snapshot>`.
   Omit `--baseline <snapshot>` if the ID is unknown. Remove `--dry-run` to record a new hourly baseline and skip retention for this run.

## 2. Files missing, or the box rolled back to an old copy
1. Do **not** run `backup.sh --rebaseline` or `backup.sh --force` (either would record the damaged state as the newest snapshot).
2. If scheduled backups might run, `touch state/PAUSE` first. Run `./restore.sh list` and pick the last good snapshot.
3. `./restore.sh <id> --missing-only /path/you/lost` - restores into `/workspace/restore-<date>-<id>/`,
   then offers to copy back ONLY files that are missing live. Existing files are never overwritten. Or just copy by hand from the restore directory.
4. Once the files are verified, `rm state/PAUSE` if you paused backups.

## 3. Brand-new empty box (disaster)
You need three things that live **outside** the box: the **restic password**, the **OAuth client JSON** (if you
used your own client) and **access to your Google account**.
1. Clone into `$GB_DIR` using the repo URL from your recovery card.
   ```bash
   git clone https://github.com/dorukardahan/grokbox "$GB_DIR" &&
     cd "$GB_DIR" && cp config.env.example config.env
   ```
   Edit `config.env` to use the same `GB_REMOTE`, `GB_FOLDER` and `BACKUP_HOST` as before.
2. Put the password back: set the box secret `RESTIC_BACKUP_PASSWORD` and run `./install.sh` (creates `secrets/restic-pass`).
3. Put the client JSON at `secrets/gdrive-oauth-client.json` and run `./auth-gdrive.sh` (a different client cannot see the old folder:
   `drive.file` scope; with rclone's default client use `--rclone-default-client`). Check: `./auth-gdrive.sh --test`, then `./restore.sh list` (it stops with an error listing the hosts if `BACKUP_HOST` has no snapshots).
4. **Check free space before restoring.** Pick the last good snapshot ID from the list. To find
   the newest complete snapshot for `BACKUP_HOST`, run `./restore.sh ls latest >/dev/null`.
   `latest` selects a snapshot tagged `auto` or `quick` without `incomplete`. The command prints
   its ID, time and tags. Verify them before proceeding.

   Enter the **hexadecimal ID** at the prompt. Using the same ID for both commands keeps the
   size check and restore on the same snapshot even if `latest` changes.
   ```bash
   source ./lib.sh; set +e; trap - ERR
   read -r -p "Last good snapshot ID: " snapshot_id &&
     [[ "$snapshot_id" =~ ^[0-9a-f]{8,64}$ ]] &&
     R stats --no-lock --mode restore-size "$snapshot_id" &&
     df -h "$RESTORE_BASE" /workspace /home/box || {
       unset snapshot_id
       echo "STOP: enter a hexadecimal snapshot ID and resolve any errors above." >&2
     }
   ```
   Stop if either check fails. Compare the restore size with the `Avail` column for the scratch
   directory and each destination. `restore.sh` checks `MIN_FREE_DISK_MB` before writing, but
   that minimum may be too small for the restore.

   `--missing-only` restores the **whole selection** under `$RESTORE_BASE` (default `/workspace`),
   then asks before copying missing files back. The scratch copy stays on disk. On a shared filesystem
   allow **roughly twice the restored size** plus headroom. On separate filesystems allow the full
   restore size on scratch and space for each destination's files. If space is tight, stop and
   choose a larger `RESTORE_BASE` in `config.env` or append only the paths you need to the command below.
   Recheck space after any change.

   Run the restore **once** and keep the directory it prints.
   ```bash
   ./restore.sh "${snapshot_id:?snapshot ID required}" --missing-only
   ```
   Existing files are never overwritten. Compare only the files that already existed before copy-back
   with their restored copies. If a file needs replacing, move the current file aside
   (e.g. `mv <path> <path>.old`), and only then copy the restored one into place. Consistent SQLite copies are under
   `staging/sqlite/<original path>` (the live `*.db` files of staged databases are intentionally not in the snapshot); restore each
   one this way (SQLite recovery, per database: stop whatever writes the DB; move the current DB and its
   `-wal`/`-shm` files aside; copy the consistent copy into place; run `sqlite3 <path> 'PRAGMA integrity_check'` (or
   `python3 -c "import sqlite3,sys;print(sqlite3.connect(sys.argv[1]).execute('pragma integrity_check').fetchone()[0])" <path>`), expect `ok`; then restart the app). Brain-export copies of stores outside the roots are under `staging/brain/stores/`.
5. With `BACKUP_SECRETS=1` (default) credential files, `~/.config`, CLI logins and rclone config come back with the files. The repo's own
   `secrets/restic-pass` is the one thing that does not (restore step 2). Then `./install.sh --schedule`. The GrokBox-Main and GrokBox-Assist bots and their daily
   routines live on the platform, not on the box: check that both routines still exist, and if not, set them up again
   (AGENTS.md step 10).
6. Tool inventory: `state/rebuild-kit/inventory.txt` (refreshed daily; inside the snapshot) lists installed CLIs, apt manual packages,
   npm/uv tools; `state/rebuild-kit/venvs/*.txt` are pip freezes of every venv. Venvs and model caches are in the backup by default; the
   freezes are the fallback when a restored venv does not run on a new image.

## Recovery card for Doruk's GrokBox

Keep a copy of this public recovery card outside the box. **Never add secret values.**
On 1 Jan 2027, Doruk confirmed that he keeps both the OAuth client file and the restic password
off the box in his 1Password item "Grok Bot".

| Setting | Value or storage location | Where it is used |
|---|---|---|
| Google account that owns the Drive | Doruk's personal Google account | For `auth-gdrive.sh` consent, do not select his 0G work account. |
| rclone remote name (`GB_REMOTE`) | `gdrive2` | `config.env` |
| Drive folder of the repository (`GB_FOLDER`) | `GrokBot-Backup-v2/restic` | `config.env` |
| restic host name (`BACKUP_HOST`) | `grokbot-box` | `config.env`, `restore.sh --host` |
| time zone (`TZ`) | `Europe/Istanbul` | `config.env` |
| Google Drive OAuth client | Google Cloud project `grok-bot-512613`, Desktop app client `rclone-grokbot` | `docs/google-cloud-setup.md` |
| OAuth client JSON file (**secret**) | `gdrive-oauth-client.json` in Doruk's 1Password item "Grok Bot" | `secrets/gdrive-oauth-client.json` |
| restic password (**secret**) | Doruk's 1Password item "Grok Bot", field "restic yedek şifresi" | box secret `RESTIC_BACKUP_PASSWORD` |
| repo URL of Grok Box | `https://github.com/dorukardahan/grokbox` | step 3.1 |
| live install directory | `/workspace/backup-system` | run commands here on this box |

Lost the host name? `./restore.sh --any-host list` shows every host in the repository.
Check a restored login without changing anything: `./auth-gdrive.sh --test`.

## 4. Re-login checklist (not in any backup)
- The restic password (password manager / box secret) and the OAuth client JSON (your copy outside the box).
- Box secrets (env vars) managed by the Grok Bot app: re-add them in the app.
- Connector/plugin OAuth grants and everything else server-side (README "Limits").
- Tokens that expired or were revoked: `./auth-gdrive.sh --reauth`, and any tool logins (`gh auth login`, etc.).
