#!/usr/bin/env bash
# Move the clock across New Year without restarting the shell or re-sourcing lib.sh.
set -Eeuo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export GB_DIR="$tmp" GB_CONFIG="$repo/config.env.example"
unset LOG GB_LOGS GB_STATE GB_STAGING GB_CACHE
now='2026-12-31 23:59:59'
date() { command date -d "$now" "$@"; }
source "$repo/lib.sh"
trap 'echo "Rollover assertion failed at line $LINENO" >&2' ERR

dec="$GB_LOGS/backup-2026-12.log"
jan="$GB_LOGS/backup-2027-01.log"
log "before midnight"
[[ "$LOG" == "$dec" ]]
now='2027-01-01 00:00:00'
log "after midnight"
[[ "$LOG" == "$jan" ]]
[[ $(<"$dec") == '[2026-12-31 23:59:59 UTC] before midnight' ]]
[[ $(<"$jan") == '[2027-01-01 00:00:00 UTC] after midnight' ]]

now='2027-02-01 00:00:00'
_restic_call_log R snapshots
[[ "$LOG" == "$GB_LOGS/backup-2027-02.log" ]]
grep -q 'wrapper=R cmd=snapshots' "$LOG"

# Buffered stderr is appended after the command returns, possibly in a new month.
fake_restic() { now='2027-03-01 00:00:00'; echo "command diagnostic" >&2; }
restic_retry_unlock fake_restic snapshots
grep -qx 'command diagnostic' "$GB_LOGS/backup-2027-03.log"

LOG="$tmp/custom.log"
now='2027-04-01 00:00:00'
log "custom destination"
_restic_call_log RT check
[[ "$LOG" == "$tmp/custom.log" && $(log_path) == "$LOG" && ! -e "$GB_LOGS/backup-2027-04.log" ]]
grep -q 'custom destination' "$LOG"
grep -q 'wrapper=RT cmd=check' "$LOG"
echo 'Monthly log rollover and custom LOG passed'
