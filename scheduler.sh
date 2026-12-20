#!/usr/bin/env bash
# Tiny cron replacement (the box has no cron daemon, and background processes do not survive a box
# move). Started by install.sh --schedule (rerun after every box move). Times are in $TZ.
# Jobs are "due"-based, so a slot that passes while another job runs (or the box is off) is caught up:
#   hourly   from minute HOURLY_AT_MIN of each hour      backup.sh (tag auto; waits <= 20 min for a running quick)
#   quick    every QUICK_EVERY_MIN min (not within 10 min after an hourly)   backup.sh --quick (skips if busy)
#   once     after the first successful hourly           test-restore.sh (later monthly via check.sh)
#   daily    from DAILY_CHECK_AT, once per day           check.sh (forget both chains + prune + check)
#   weekly   TEST_RESTORE_WEEKDAY at TEST_RESTORE_AT    test-restore.sh --weekly (sample restore + sha256 compare)
# First start leaves the weekly slot due. The once run marks the current slot on success, so the next
# weekly run is at the next due weekday/time. Until any restore succeeds, failed first/weekly runs unmark
# the slot and retry at most once per day; exit 75 (lock busy) retries next minute. Missed slots catch up.
#   after hourly / check / test restore                  report.sh (latest-backup-report.txt -> Drive), expected-bots.sh
#   hourly   from minute WATCHDOG_AT_MIN                 watchdog: ALERT if the last HOURLY success (or, before the first one,
#                                                        the scheduler's first start) is >= ALERT_NO_SUCCESS_HOURS old
#                                                        plus one reminder each at 24h, 72h and 7d
# Jobs run one at a time in the foreground of this loop. `touch state/PAUSE` pauses new jobs.
# If scheduler.sh, lib.sh or the config file change (and still parse), the loop re-execs itself between jobs.
source "$(dirname "$0")/lib.sh"
set +e; trap - ERR   # the loop must never die on a stray non-zero status
# -w 75: a just-killed predecessor's `sleep` child may hold the lock for up to a minute
exec 8>>"$GB_STATE/scheduler.lock"; flock -w 75 8 || exit 0
echo $$ > "$GB_STATE/scheduler.pid"
sig(){ cat "$GB_DIR/scheduler.sh" "$GB_DIR/lib.sh" "$GB_CONFIG" | md5sum; }
SIG=$(sig)
CHECK_H=$((10#${DAILY_CHECK_AT%%:*})); CHECK_M=$((10#${DAILY_CHECK_AT##*:}))
# first start on a box: first daily check tomorrow (not right now, possibly during the first upload)
[[ -s "$GB_STATE/sched-check" ]] || date +%F > "$GB_STATE/sched-check"
mark_first_start
log "scheduler started pid $$ (quick every ${QUICK_EVERY_MIN}m)"
RC=0; run(){ RC=0; "$@" 8>&- || RC=$?; (( RC == 0 )) || log "scheduler: $(basename "$1") ${2:-} exited rc=$RC"; return 0; }
get(){ cat "$GB_STATE/$1" 2>/dev/null || echo 0; }
outage_reminder() {
  local ref="$1" age="$2" what="$3" state="$GB_STATE/sched-outage" sent=0 tier label
  if [[ -s "$state" ]]; then
    if [[ "$(kv_epoch "$state" ref)" == "$ref" ]]; then sent=$(kv_num "$state" tier)
    else rm -f "$state"; fi   # a successful hourly snapshot starts a new clock
  fi
  # Catch up only the highest due tier after downtime. The words distinguish
  # tiers under alert normalization, and the outage ID distinguishes recoveries.
  if (( age >= 168 )); then tier=168; label="one week (7d, 168h)"
  elif (( age >= 72 )); then tier=72; label="three days (72h)"
  elif (( age >= 24 )); then tier=24; label="one day (24h)"
  else return 0; fi
  (( tier > sent )) || return 0
  alert "HOURLY snapshot outage reminder: $label reached, ${age}h without a successful snapshot ($what, outage-$ref). Run ./status.sh"
  kv_write "$state" "ref=$ref" "tier=$tier"
}
while true; do
  date +%s > "$GB_STATE/scheduler.heartbeat"   # dead-man file: status.sh flags a loop that stopped ticking
  sleep $(( 60 - $(date +%-S) )) 8>&-
  if [[ "$(sig)" != "$SIG" ]]; then
    if bash -n "$GB_DIR/scheduler.sh" && bash -n "$GB_DIR/lib.sh" && bash -c 'source "$1"' _ "$GB_DIR/lib.sh" >/dev/null 2>&1; then
      log "scheduler: code/config changed -> re-exec"; exec 8>&-; exec "$GB_DIR/scheduler.sh"
    else alert "scheduler: new scheduler.sh/lib.sh/config does not parse; keeping the old code running"; SIG=$(sig); fi
  fi
  [[ -f "$GB_STATE/PAUSE" ]] && continue
  now=$(date +%s); m=$(date +%-M); h=$(date +%-H); hour=$(date +%F-%H); day=$(date +%F)
  if (( m >= HOURLY_AT_MIN )) && [[ "$(get sched-backup)" != "$hour" ]]; then
    echo "$hour" > "$GB_STATE/sched-backup"; echo "$now" > "$GB_STATE/sched-backup-at"
    run "$GB_DIR/backup.sh" --wait 1200
    run "$GB_DIR/report.sh"; run "$GB_DIR/expected-bots.sh" --alert   # Drive report + expected-bot roster (never block)
    run "$GB_DIR/export-freshness.sh" --alert
    if [[ -f "$GB_STATE/last-success" && ! -f "$GB_STATE/last-test-restore" && ! -f "$GB_STATE/test-restore-attempted" ]]; then
      date +%s > "$GB_STATE/test-restore-attempted"; test_restore_slot > "$GB_STATE/sched-test-restore"
      run "$GB_DIR/test-restore.sh"
      if (( RC != 0 )) && [[ ! -f "$GB_STATE/last-test-restore" ]]; then
        rm -f "$GB_STATE/sched-test-restore"
        (( RC == 75 )) || echo "$day" > "$GB_STATE/sched-test-restore-retry"
      fi
      run "$GB_DIR/report.sh"; fi
  elif (( QUICK_EVERY_MIN > 0 && now - $(get sched-quick-at) >= QUICK_EVERY_MIN * 60 - 30 \
          && now - $(get sched-backup-at) >= 600 )); then
    echo "$now" > "$GB_STATE/sched-quick-at"; run "$GB_DIR/backup.sh" --quick
  fi
  if (( h > CHECK_H || (h == CHECK_H && m >= CHECK_M) )) && [[ "$(get sched-check)" != "$day" ]]; then
    echo "$day" > "$GB_STATE/sched-check"; LOCK_WAIT=60 run "$GB_DIR/check.sh"
    (( RC == 75 )) && rm -f "$GB_STATE/sched-check"   # a backup held the lock: retry next minute
    (( RC == 75 )) || run "$GB_DIR/report.sh"
  fi
  if [[ -s "$GB_STATE/last-success" ]] && slot=$(test_restore_slot) && [[ -n "$slot" && "$(get sched-test-restore)" != "$slot" && "$(get sched-test-restore-retry)" != "$day" ]]; then
    echo "$slot" > "$GB_STATE/sched-test-restore"; LOCK_WAIT=60 run "$GB_DIR/test-restore.sh" --weekly
    (( RC == 75 )) && rm -f "$GB_STATE/sched-test-restore"   # lock busy: retry next minute
    if (( RC != 0 && RC != 75 )) && [[ ! -f "$GB_STATE/last-test-restore" ]]; then
      rm -f "$GB_STATE/sched-test-restore"; echo "$day" > "$GB_STATE/sched-test-restore-retry"
    fi
    (( RC == 75 )) || run "$GB_DIR/report.sh"
  fi
  if (( m >= WATCHDOG_AT_MIN )) && [[ -s "$GB_STATE/last-success" || -s "$GB_STATE/first-start" ]] && [[ "$(get sched-watchdog)" != "$hour" ]]; then
    echo "$hour" > "$GB_STATE/sched-watchdog"
    ref=$(epoch_file "$GB_STATE/last-success")
    if [[ -n "$ref" ]]; then what="last: $(date -d "@$ref" '+%F %H:%M')"
    else ref=$(epoch_file "$GB_STATE/first-start"); what="none since the scheduler first started"; fi
    [[ -n "$ref" ]] || continue
    age_h=$(( ( $(date +%s) - ref ) / 3600 ))
    if (( age_h >= ALERT_NO_SUCCESS_HOURS )); then
      if ! lock_busy; then
        alert "no successful HOURLY snapshot for ${age_h}h ($what); check $(log_path)"
      else
        problem=$(lock_problem)
        if [[ -n "$problem" ]]; then alert "$problem"
        else log "watchdog: last hourly success ${age_h}h ago but a backup is running now"; fi
      fi
    fi
    outage_reminder "$ref" "$age_h" "$what"
  fi
done
