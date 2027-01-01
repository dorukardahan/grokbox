# Operational Runbooks

Step-by-step procedures for recovering from repository check errors, undoing a bad prune from the Google Drive trash, and fixing `BACKUP_HOST` mismatches. For box moves, missing local files, or full disaster recovery on a new box, see [REBUILD.md](../REBUILD.md).

## Safety rules for all runbooks
- **Never print secrets** (`secrets/restic-pass`, `secrets/rclone.conf`, `$RESTIC_BACKUP_PASSWORD`). Use `R` (restic), `RT` (restic with Drive trash enabled), and `RCL` (rclone).
- **Pause scheduled jobs and hold `backup.lock` during repairs.** Manual and bot-started jobs ignore `PAUSE`. Coordinate with other operators and release the lock with `exec 9>&-` before running `./backup.sh`, `./test-restore.sh` or a restore with `./restore.sh`. Each takes the same lock.
- **Never run `prune` while the repository is failing `check`.** Pruning against a damaged index can delete pack files that snapshots still need.
- **Ask the human first** before running any command that removes or rewrites snapshots (`repair snapshots`, `repair packs`, `rewrite --forget`, `forget`).

### Before starting any runbook
Use one fresh Bash session and paste one block at a time. Set `GB_DIR` to the **live install** on your box (this box's path is shown). Pin `GB_CONFIG` so a clone without `config.env` cannot silently use `config.env.example`.
```bash
GB_DIR=/workspace/backup-system
export GB_CONFIG="$GB_DIR/config.env"
cd "$GB_DIR" && test -s "$GB_CONFIG" && ./status.sh --local
```
**Stop** if no status appears or the `Repo:` line shows the wrong remote or folder. Otherwise, load the helpers and define the lock command once in this shell.
```bash
source ./lib.sh; set +e; trap - ERR
gb_lock() {
  if exec 9>>"$GB_STATE/backup.lock" && flock -n 9; then
    echo "backup.lock acquired"
  else
    exec 9>&-
    echo "STOP: backup.lock busy or unavailable. Check ./status.sh --local and retry." >&2
    false
  fi
}
```
At each lock step, **continue only if you see `backup.lock acquired`**. If the lock is busy, leave `PAUSE` in place and retry that step after the running job finishes. If you stop mid-repair, close descriptor 9 with `exec 9>&-` and keep backups paused.

---

## 1. Repository repair (`restic check` failed)

Use this runbook when `check.sh` exits with code `5` (`ALERT: restic check FAILED`) or the `state/CHECK_FAILED` latch is set. `check.sh` writes `state/CHECK_FAILED` when `restic check` fails; while it exists, `check.sh` blocks `prune` (and `forget`) so no pack files or snapshots are deleted before repair finishes, and clears it on the next passing `check`.

### Step 1: Pause backups and wait for the current job
```bash
touch "$GB_STATE/PAUSE" && ./status.sh --local
```
Wait until the status shows `PAUSED` and no `Running now:` line.

### Step 2: Hold `backup.lock` and clear stale repository locks
```bash
gb_lock && R unlock
```

### Step 3: Run a full structure check and read the error type
```bash
R_TIMEOUT=8h R check | tee "$GB_LOGS/repair-check.log"
```
Check what `restic check` reports:
- **Only index errors** (e.g. `pack <id> not referenced in any index`, `index <id> cannot be loaded`, duplicate index entries after an interrupted `prune`): proceed to **Step 4** (`repair index`).
- **Missing pack files** (e.g. `pack <id> does not exist`): if a `prune` or manual deletion ran recently and `PRUNE_USE_TRASH=1` (the default), **keep the lock and continue at Step 2 of [Runbook 2](#2-undo-a-bad-prune-from-the-drive-trash)** in this shell. Restoring missing packs from the Drive trash recovers the data without losing files from any snapshot. Otherwise (if `PRUNE_USE_TRASH=0` was set or the Drive trash was already emptied), continue with **Step 4** (`repair index`), then **Step 6** (`repair snapshots --forget`).

### Step 4: Rebuild the index (`repair index`)
Rebuilding the index is non-destructive: it reads all existing pack headers in the repository and writes a fresh index. (Does **not** require human approval.)
```bash
R_TIMEOUT=8h R repair index
R_TIMEOUT=8h R check
```
*(Note: on older restic versions `repair index` was named `rebuild-index`; both are aliases in restic 0.19+.)*

If `R check` now exits `0` with no errors, jump to **Step 7**.

### Step 5: Salvage damaged pack files (`repair packs`) — **[HUMAN APPROVAL REQUIRED]**
If `R check` (or `R_TIMEOUT=8h R check --read-data-subset 10%`) reports specific corrupted pack IDs that cannot be restored from the Drive trash:
1. Report the damaged pack IDs to the human and ask permission to salvage them.
2. Once the human approves:
   ```bash
   read -r -a pack_ids -p "Approved pack IDs (space-separated): " &&
     (( ${#pack_ids[@]} )) && R_TIMEOUT=8h RT repair packs "${pack_ids[@]}"
   ```
   This extracts intact blobs from the damaged packs into new packs, updates the index, and deletes the damaged pack files from the repository (using `RT` sends them to the Drive trash when `PRUNE_USE_TRASH=1`). Because any unreadable blobs in those packs are still missing, `repair packs` is normally followed by **Step 6** (`repair snapshots --forget`).

### Step 6: Repair snapshots with permanently missing blobs (`repair snapshots`) — **[HUMAN APPROVAL REQUIRED]**
If `R check` still reports `tree <id> not found` or missing data blobs that are not in the Drive trash:
1. **Ask the human first.** Explain that `restic repair snapshots --forget` modifies the affected snapshots to drop references to unreadable/missing files or directories (so the rest of the snapshot remains restorable) and removes the broken original snapshot objects (sent to the Drive trash via `RT` when `PRUNE_USE_TRASH=1`).
2. Only after explicit human approval:
   ```bash
   R_TIMEOUT=8h RT repair snapshots --forget
   R_TIMEOUT=8h R check
   ```
3. Immediately run a fresh backup in Step 7 so any files that still exist on the live box are uploaded again.

### Step 7: Verify, clear latches, release the lock, and resume
```bash
R_TIMEOUT=8h R check --read-data-subset "$CHECK_SUBSET"
```
Only when `R check` succeeds (exit `0`):
```bash
date +%s > "$GB_STATE/last-check"
rm -f "$GB_STATE/CHECK_FAILED"
exec 9>&-
./backup.sh && rm -f "$GB_STATE/PAUSE"
./status.sh
```
If the backup failed, leave backups paused and investigate. Run `./status.sh --ack` only once all alerts are handled.

---

## 2. Undo a bad prune from the Drive trash

With `PRUNE_USE_TRASH=1` (the default in `config.env.example`), `lib.sh` runs `forget` and `prune` through `RT`, which passes `--drive-use-trash=true` to `rclone`. Files deleted by `forget` (`snapshots/<id>`) and `prune` (`data/xx/<id>`, `index/<id>`) go to the Google Drive trash instead of being permanently erased, and remain recoverable for ~30 days until Google empties the trash.

*(If `PRUNE_USE_TRASH=0` was set when `prune` ran, deleted files bypassed the Drive trash and cannot be recovered from Drive.)*

### Step 1: Pause backups and hold `backup.lock`
```bash
touch "$GB_STATE/PAUSE" && gb_lock
```

### Step 2: Inspect what is in the Drive trash for the repository
Use `RCLONE_TIMEOUT=3h` (or `0` for no limit) so `RCL` does not time out after 300 s on a large repository:
```bash
RCLONE_TIMEOUT=3h RCL lsf -R --drive-trashed-only "$GB_REMOTE:$GB_FOLDER"
```
Preview what `rclone backend untrash` would restore:
```bash
RCLONE_TIMEOUT=3h RCL backend --dry-run untrash "$GB_REMOTE:$GB_FOLDER"
```

### Step 3: Restore the trashed repository files — **[HUMAN APPROVAL REQUIRED]**
> **Important:** `rclone backend untrash "$GB_REMOTE:$GB_FOLDER"` restores **everything** under the repository folder that was trashed in the last ~30 days — including packs from earlier legitimate prunes, every snapshot forgotten in that window, and stale `locks/` files. Repository size and Drive quota usage will jump until the next healthy `forget`/`prune` cycle runs (and `R unlock` in Step 4 removes restored lock files). If you only want files from the bad prune's date, use Option B (Drive web UI).

Ask the human before untrashing repository files. Then use either option:

- **Option A — `rclone backend untrash` from the box (restores all trashed repo files):**
  Restores all trashed files and subdirectories under `$GB_REMOTE:$GB_FOLDER` (`data/`, `snapshots/`, `index/`) back to their original paths:
  ```bash
  RCLONE_TIMEOUT=3h RCL backend untrash "$GB_REMOTE:$GB_FOLDER"
  ```
- **Option B — Google Drive Web UI (by the human; allows selecting by date):**
  Open Google Drive -> **Trash**, pick only the files from the bad prune's date belonging to the backup folder (default `GrokBox/restic`), and click **Restore**.

### Step 4: Rebuild the restic index and verify
Because `prune` replaced the repository index files when it deleted the packs, restic will not recognize the untrashed `data/` packs until the index is rebuilt (`repair index` / `rebuild-index`):
```bash
R unlock &&
  R_TIMEOUT=8h R repair index &&
  R_TIMEOUT=8h R check --read-data-subset "$CHECK_SUBSET" &&
  R snapshots --no-lock --host "$BACKUP_HOST"
```
**Stop if any command fails.** Leave `CHECK_FAILED` and `PAUSE` in place. Only a passing check (exit `0`) should lead to the snapshot list.

### Step 5: Release the lock and protect recovered snapshots
After Step 4 succeeds, release `backup.lock` **while keeping the scheduler paused**.
```bash
exec 9>&-
```
`restore.sh` needs the same lock and exits with code `8` if it times out. If the next scheduled `forget` would remove a recovered snapshot, adjust `KEEP` or `KEEP_QUICK` in `config.env`, or restore the files into a scratch directory now. Before a full restore, check free space as in [REBUILD.md, section 3, step 4](../REBUILD.md#3-brand-new-empty-box-disaster).
```bash
read -r -p "Recovered snapshot ID: " snapshot_id &&
  ./restore.sh "${snapshot_id:?snapshot ID required}"
```

### Step 6: Resume
Only after Step 4 passed and you have verified any restored files or retention changes, clear the latches and check status. If a restore fails, keep backups paused.
```bash
rm -f "$GB_STATE/CHECK_FAILED" "$GB_STATE/PAUSE"
./status.sh
```

---

## 3. Wrong host (`BACKUP_HOST` mismatch or box moved)

Restic groups snapshot chains and retention by hostname (`BACKUP_HOST` in `config.env`, default `grokbox`). A host mismatch happens if `config.env` was lost or edited to use a different `BACKUP_HOST`.

Symptoms:
- `./restore.sh list` exits with code `4`:
  `ERROR: no snapshots for host '<name>' in this repository. Hosts in this repository (snapshot count): ...`
- Or `backup.sh` started a new snapshot chain under a new host name (ignoring the previous host's parent snapshot and guard baseline).

### Step 1: See which host names exist in the repository
Run `restore.sh` with `--any-host`:
```bash
./restore.sh --any-host list
```
Or print snapshot counts per host:
```bash
R snapshots --no-lock --json | python3 -c '
import collections, json, sys
c = collections.Counter(s.get("hostname", "?") for s in json.load(sys.stdin))
for h, n in sorted(c.items()): print(f"{h}: {n} snapshots")
'
```

### Step 2: If you only need to browse or restore right now (`restore.sh` host fallback)
You do not need to rewrite snapshots just to restore files from another host name. Choose the host from Step 1.
```bash
read -r -p "Host to browse: " old_host &&
  ./restore.sh --host "${old_host:?host required}" list &&
  ./restore.sh --host "$old_host" ls latest /workspace
```
To restore a project, substitute its path in `./restore.sh --host "$old_host" latest /workspace/project`. To select the newest complete snapshot across all hosts, replace `--host "$old_host"` with `--any-host`.

### Step 3: Fix `BACKUP_HOST` in `config.env`
Edit `config.env` to set the canonical host name (default `BACKUP_HOST=grokbox`), then verify the setting.
```bash
grep '^BACKUP_HOST=' config.env
```
If no snapshots were created under the wrong host name yet, you are done — run `./restore.sh list` and `./status.sh` to confirm.

### Step 4: Rewrite snapshots recorded under the wrong host — **[HUMAN APPROVAL REQUIRED]**
If snapshots were already written under `<wrong-host>` and you want them merged into the `<correct-host>` chain (so parent lookups, the stale-computer guard tags `auto`/`quick`/`files=`/`bytes=`/`newest=`, and retention `KEEP` apply to one host):

1. **Reload the edited config, pause backups and hold `backup.lock`:**
   ```bash
   source ./lib.sh; set +e; trap - ERR
   touch "$GB_STATE/PAUSE" && gb_lock
   ```
2. **Confirm `BACKUP_HOST` in `config.env` is set to `<correct-host>`.**
3. **Ask the human before rewriting snapshots.** Then rewrite the `<wrong-host>` snapshots to `$BACKUP_HOST`:
   ```bash
   read -r -p "Wrong host to rewrite: " wrong_host &&
     [[ -n "$wrong_host" && "$wrong_host" != "$BACKUP_HOST" ]] &&
     R unlock &&
     R_TIMEOUT=3h RT rewrite --host "$wrong_host" --new-host "$BACKUP_HOST" --forget
   ```
   **How `restic rewrite` handles tags:**
   - `rewrite --new-host` preserves every existing tag on each snapshot (`auto`, `quick`, `profile=...`, `files=...`, `bytes=...`, `newest=...`, `incomplete`), so `backup.sh` and `check.sh` continue to recognize them.
   - Passing `--forget` removes the old `<wrong-host>` snapshot objects immediately and does **not** add the extra `rewrite` tag. (Using `RT` ensures the removed snapshot metadata files go to the Drive trash when `PRUNE_USE_TRASH=1`.)
   - If you omit `--forget` to inspect the new snapshots first, restic adds the tag `rewrite` to the new snapshots. Only in that case, remove the extra tag and clean up the old host snapshots once verified (with human approval):
     ```bash
     read -r -a old_ids -p "Approved old snapshot IDs (space-separated): " &&
       (( ${#old_ids[@]} )) && R tag --remove rewrite --host "$BACKUP_HOST" &&
       RT forget --host "$wrong_host" "${old_ids[@]}"
     ```
4. **Verify, release `backup.lock`, and resume:**
   ```bash
   R snapshots --no-lock --host "$BACKUP_HOST"
   ```
   Confirm the snapshots are present under the correct host before releasing the lock.
   ```bash
   exec 9>&-
   ./backup.sh && rm -f "$GB_STATE/PAUSE"
   ./status.sh
   ```
   Running `./backup.sh` refreshes `state/snapshots.json` and `state/manifest-remote.json` from the unified `$BACKUP_HOST` chain.
