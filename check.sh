#!/usr/bin/env bash
# Daily: forget per retention policy (hourly `auto` chain + `quick` chain separately), verify, prune
# repo structure + a random subset of data. Monthly (day 1) or --test-restore: real test restore.
source "$(dirname "$0")/lib.sh"; need_creds
# Nightly housekeeping runs BEFORE the backup lock so it also runs on nights when a backup holds it,
# but at most once a day: while the lock is busy the scheduler retries check.sh about every minute
# (exit 75), and every retry must not re-query Drive (rclone about) or re-raise the quota alert.
if [[ "$(cat "$GB_STATE/housekeeping-day" 2>/dev/null || true)" != "$(date +%F)" ]]; then
  date +%F > "$GB_STATE/housekeeping-day"
  "$GB_DIR/log-retention.sh" || true   # optional LOG_RETENTION_DAYS cleanup (default: logs kept forever)
  "$GB_DIR/quota-check.sh"   || true   # disk + Drive usage -> state/quota.status, alert at QUOTA_ALERT_PCT
fi
exec 9>"$GB_STATE/backup.lock"
flock -w "${LOCK_WAIT:-3600}" 9 || { log "check: backup lock busy; not run now (scheduler retries)"; exit 75; }
took_lock check
CHECK_RESULT=failed; PRUNED=0; PRUNE_SKIP=check-failed
write_check_result() {
  if [[ $PRUNED == 1 ]]; then
    PRUNE_SKIP=""; rm -f "$GB_STATE/prune-skipped-since"
  elif [[ -z "$(epoch_file "$GB_STATE/prune-skipped-since")" ]]; then
    date +%s > "$GB_STATE/prune-skipped-since"
  fi
  printf 'result=%s\ntime=%s\npruned=%s\nprune_skip=%s\n' "$CHECK_RESULT" "$(date +%s)" "$PRUNED" "$PRUNE_SKIP" > "$GB_STATE/last-check.result.tmp"
  mv "$GB_STATE/last-check.result.tmp" "$GB_STATE/last-check.result"
}
trap write_check_result EXIT
log "check start"
GB_UNLOCK_DONE=1
R unlock >>"$(log_path)" 2>&1 || log "WARN restic unlock failed"   # removes only stale locks (e.g. left by a killed run)
if [[ -e "$GUARD_LATCH" ]]; then
  alert "check: forget/prune SKIPPED, stale guard latch ($GUARD_LATCH) is set; it clears after a successful hourly backup"
elif [[ -e "$SQLITE_LATCH" ]]; then
  alert "check: forget/prune SKIPPED, SQLite staging failed earlier ($SQLITE_LATCH is set; it clears after a fully successful hourly backup)"
elif [[ -e "$GB_STATE/CHECK_FAILED" ]]; then
  log "check: forget skipped; integrity check failure latch is set"
elif prepare_retention; then
  restic_retry_unlock RT forget --host "$BACKUP_HOST" --tag auto "${KEEP[@]}" >>"$(log_path)" 2>&1 || alert "forget (auto) failed"
  restic_retry_unlock RT forget --host "$BACKUP_HOST" --tag quick "${KEEP_QUICK[@]}" >>"$(log_path)" 2>&1 || alert "forget (quick) failed"
  restic_retry_unlock RT forget --host "$BACKUP_HOST" --tag incomplete --keep-within 7d >>"$(log_path)" 2>&1 || alert "forget (incomplete) failed"
else
  alert "check: retention skipped; incomplete snapshot tags could not be repaired"
fi
# Never prune a repository until this run's integrity check passes.
if R_TIMEOUT="$RESTIC_TIMEOUT_CHECK" R check --read-data-subset "$CHECK_SUBSET" >>"$(log_path)" 2>&1; then
  CHECK_RESULT=ok; log "check ok"; date +%s > "$GB_STATE/last-check"; rm -f "$GB_STATE/CHECK_FAILED"
else
  date +%s > "$GB_STATE/CHECK_FAILED"
  alert "restic check FAILED; prune blocked until a passing check (see $(log_path))"; exit 5
fi
last_result=$(backup_result_status)
if [[ -e "$GUARD_LATCH" || -e "$SQLITE_LATCH" || -e "$GB_STATE/CHECK_FAILED" ]]; then
  PRUNE_SKIP=latch
  log "prune skipped: safety latch set"
elif [[ "$last_result" != complete ]]; then
  PRUNE_SKIP=last-backup-not-complete
  log "prune skipped: last hourly backup incomplete, interrupted, failed or unknown; uploaded packs retained until a complete backup"
  alert "check: prune skipped ($PRUNE_SKIP); repository keeps growing until a complete hourly backup"
else
  PRUNE_SKIP=""
  if R_TIMEOUT="$RESTIC_TIMEOUT_CHECK" RT prune >>"$(log_path)" 2>&1; then PRUNED=1
  else alert "prune failed or timed out (see $(log_path))"; fi
fi
if [[ "$(date +%d)" == 01 || "${1:-}" == --test-restore ]]; then
  GB_LOCK_HELD=1 "$GB_DIR/test-restore.sh" || true   # alerts on its own
fi
