#!/usr/bin/env bash
# Time-Machine-style snapshot of the backup roots to restic (default: Google Drive via rclone).
#   backup.sh                hourly snapshot, tag `auto` (+ brain export, SQLite copies, forget)
#   backup.sh --quick        quick snapshot, tag `quick` (same roots/excludes; unchanged files are
#                            only stat'ed). Never waits: skips if any other backup/check holds the lock.
#   backup.sh --rebaseline --reason "intentional cleanup" [--baseline ID] [--dry-run]
#        Hourly only. Bypass the guard once, defer retention and audit in state/rebaseline.log.
#        --baseline binds either override to the reviewed snapshot (at least 4 hex digits).
# Flags: --dry-run (no upload, no lock), --force "reason" [--baseline ID] (legacy override), --no-forget,
#        --wait SECONDS (hourly only: wait for a running quick snapshot to finish, default 0)
# Exit codes: 0 ok/skipped, 2 invalid arguments, 3 missing credentials, 4 stale guard or baseline mismatch,
# 6 incomplete snapshot (kept, alert raised, no baseline/last-success update, no forget),
# 7 repo unreachable, 8 disk preflight failed.

# Reject invalid overrides before lib.sh creates any state directories.
usage_error() { echo "backup.sh: $*" >&2; exit 2; }
DRY=0; FORCE=""; FORGET=1; MODE=auto; WAIT=0; WAIT_REQUESTED=0
REBASELINE=0; REASON=""; BASELINE=""
while [[ $# -gt 0 ]]; do case "$1" in
  --dry-run) DRY=1;; --no-forget) FORGET=0;; --rebaseline) REBASELINE=1;;
  --force|--reason)
    # A missing reason must not consume a safety flag such as --dry-run.
    case "${2:-}" in
      --dry-run|--no-forget|--rebaseline|--force|--reason|--baseline|--quick|--wait) usage_error "$1 requires a reason";;
    esac
    # Never let a reason insert control characters or extra lines in either log.
    reason=$(python3 - "${2:-}" <<'PY'
import sys
text = "".join(c if c.isprintable() else " " for c in sys.argv[1])
print(" ".join(text.split()))
PY
)
    [[ -n "$reason" ]] || usage_error "$1 requires a non-blank reason"
    if [[ $1 == --force ]]; then FORCE="$reason"; else REASON="$reason"; fi
    shift;;
  --baseline) [[ -n ${2:-} && ${2:-} != --* ]] || usage_error "--baseline requires a snapshot ID"
    BASELINE="$2"; shift;;
  --quick) MODE=quick;;
  --wait) [[ -n ${2:-} && ${2:-} != --* ]] || usage_error "--wait requires seconds"
    WAIT="$2"; WAIT_REQUESTED=1; shift;;
  *) usage_error "unknown arg $1";; esac; shift; done
if [[ $REBASELINE == 1 ]]; then
  [[ $MODE == auto ]] || usage_error "--rebaseline cannot be combined with --quick"
  [[ -n "$REASON" ]] || usage_error "--rebaseline requires --reason with a non-blank reason"
  [[ -z "$FORCE" ]] || usage_error "choose either --rebaseline or --force"
  FORCE="$REASON"; FORGET=0
elif [[ -n "$REASON" ]]; then usage_error "--reason requires --rebaseline"; fi
[[ -z "$BASELINE" || -n "$FORCE" ]] || usage_error "--baseline requires --rebaseline or --force"
[[ $MODE == quick ]] && WAIT=0
PREVIEW=0
if [[ $DRY == 1 && ( $REBASELINE == 1 || -n "$BASELINE" ) ]]; then PREVIEW=1; fi
GB_READ_ONLY=$PREVIEW source "$(dirname "$0")/lib.sh"

# Capture guard counts before manifest-last-good is replaced. Early aborts can have unknown counts.
OLD_ID=""; OLD_FILES=""; OLD_BYTES=""; F=""; B=""; SNAPSHOT=""
rebaseline_event() {
  local outcome="$1" old="${OLD_ID:0:8}" target=unchanged
  if [[ $outcome == preview ]]; then target="proposed hourly snapshot"
  else
    if [[ $outcome == complete ]]; then target="${SNAPSHOT:0:8}"
    elif [[ -n "$SNAPSHOT" ]]; then target="unchanged (snapshot ${SNAPSHOT:0:8})"; fi
    python3 - "$outcome" "$old" "$OLD_FILES" "$OLD_BYTES" "$F" "$B" "${SNAPSHOT:0:8}" \
      "$REASON" "$BASELINE" >> "$GB_STATE/rebaseline.log" <<'PY'
import datetime, json, sys
outcome, baseline, old_files, old_bytes, files, size, snapshot, reason, requested = sys.argv[1:]
def count(n):
    return int(n) if n else None
print(json.dumps(dict(timestamp=datetime.datetime.now().astimezone().isoformat(), outcome=outcome,
                      baseline=baseline or None, requested_prefix=requested or None,
                      old_files=count(old_files), old_bytes=count(old_bytes),
                      new_files=count(files), new_bytes=count(size),
                      snapshot=snapshot or None, reason=reason)))
PY
  fi
  log "rebaseline $outcome: baseline ${old:-unknown} -> $target, files ${OLD_FILES:-unknown} -> ${F:-unknown}," \
      "bytes ${OLD_BYTES:-unknown} -> ${B:-unknown}; retention deferred (no forget/prune); reason: $REASON"
}

if [[ $DRY == 1 ]]; then   # private temp files: a dry run never touches shared state
  if [[ $PREVIEW == 1 ]]; then trap - ERR; LOG=/dev/null; fi
  DRY_TMP=$(mktemp -d "${TMPDIR:-/tmp}/grokbox-dry.XXXXXX"); trap 'rm -rf "$DRY_TMP"' EXIT
  EXCL_FILE="$DRY_TMP/excludes.combined"
else
  if [[ $REBASELINE == 1 ]]; then trap 'rebaseline_event aborted' EXIT; fi
  exec 9>"$GB_STATE/backup.lock"
  if ! flock -w "$WAIT" 9; then
    problem=$(lock_problem); [[ -z "$problem" ]] || alert "$problem"
    if [[ $MODE == auto && $WAIT_REQUESTED == 1 ]]; then
      holder=unknown
      if lock_record; then holder="${LOCK_JOB:-unknown}"; fi
      printf 'time=%s\nmode=auto\nreason=lock-busy\nholder=%s\nwaited=%s\n' "$(date +%s)" "$holder" "$WAIT" > "$GB_STATE/backup-skipped"
      alert "hourly backup skipped: backup lock still busy after waiting ${WAIT}s (held by $holder); no hourly snapshot was taken this slot"
    fi
    log "$MODE: another backup/check is running; skip"; exit 0; fi
  rm -f "$GB_STATE"/snapshot-list.* "$GB_STATE"/promote-list.* "$GB_STATE"/promote-error.* "$GB_STATE"/promote-tag.*
  took_lock "$MODE"
  if [[ $MODE == auto ]]; then
    STARTED=$(date +%s); RESULT=failed; FILES=0; BYTES=0; ADDED=0; UNREADABLE=0
    write_backup_result() {
      printf 'result=%s\ntime=%s\nsnapshot=%s\nfiles=%s\nbytes=%s\nadded=%s\nduration_s=%s\nunreadable=%s\n' \
        "$RESULT" "$(date +%s)" "${SNAPSHOT:0:8}" "$FILES" "$BYTES" "$ADDED" "$(( $(date +%s) - STARTED ))" "$UNREADABLE" \
        > "$GB_STATE/last-backup.result.tmp"
      mv "$GB_STATE/last-backup.result.tmp" "$GB_STATE/last-backup.result"
    }
    # shellcheck disable=SC2329 # invoked by EXIT trap
    finish_hourly() {
      write_backup_result
      [[ $REBASELINE == 1 ]] || return 0
      if [[ $1 == 0 && $RESULT == complete ]]; then
        rebaseline_event complete
        rm -f "$GUARD_LATCH"   # only after promotion, result and audit all succeeded
      elif [[ $RESULT == incomplete ]]; then rebaseline_event incomplete
      else rebaseline_event aborted; fi
    }
    trap 'finish_hourly "$?"' EXIT
    write_backup_result  # a hard kill must not leave the previous complete result authorizing prune
  fi
  need_creds
fi
ROOTS=("${BACKUP_ROOTS[@]}"); [[ $MODE == quick ]] && ROOTS=("${QUICK_ROOTS[@]}")
mapfile -t PATHS < <(backup_paths "${ROOTS[@]}")

# --- guard 0: box just booted / still hydrating files from storage -> skip quietly
box_ready || exit 0
if ! problem=$(disk_preflight "$GB_STATE" "$GB_STAGING" "$RESTIC_CACHE_DIR"); then
  if [[ $DRY == 1 ]]; then log "dry-run ($MODE): $problem"
  else alert "backup ($MODE) aborted: $problem"; fi
  exit 8
fi

# --- guard 1: stale-computer guard (file set suddenly shrank or went back in time)
# Hourly and quick both run it; it compares with the latest HOURLY snapshot (tag auto), whose tags
# carry files/bytes/newest. A trip writes state/ALERT and uploads nothing.
cur="$GB_STATE/manifest-$MODE.json"; [[ $DRY == 1 ]] && cur="$DRY_TMP/manifest.json"
manifest "${PATHS[@]}" > "$cur"
read -r F B N < <(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d["files"],d["bytes"],d["newest_mtime"])' "$cur")
prev="$GB_STATE/manifest-last-good.json"
PARENT=()
if [[ $DRY == 0 || $PREVIEW == 1 ]]; then   # local state may itself be rolled back
  work="$GB_STATE"; list_args=()
  if [[ $PREVIEW == 1 ]]; then
    work="$DRY_TMP"; list_args=(--no-cache)
    R_TIMEOUT="$RESTIC_TIMEOUT_META"   # handle timeouts here without writing alerts
  fi
  remote_prev="$work/manifest-remote.json"
  list_err=$(mktemp "$work/snapshot-list.XXXXXX")
  if snapshot_list "$work/snapshots.json.tmp" "$list_err" --host "$BACKUP_HOST" --json "${list_args[@]}"; then
    rm -f "$list_err"
    mv "$work/snapshots.json.tmp" "$work/snapshots.json"
    rm -f "$remote_prev"
    python3 - "$work/snapshots.json" > "$remote_prev" <<'PY' || true
import json,sys
s=[x for x in json.load(open(sys.argv[1])) if "auto" in (x.get("tags") or []) and "incomplete" not in (x.get("tags") or [])]
s.sort(key=lambda x: x["time"])
if s:
  t={k:v for k,v in (x.split("=",1) for x in s[-1].get("tags",[]) if "=" in x)}
  if "files" in t:
    print(json.dumps({"files":int(t["files"]),"bytes":int(t["bytes"]),"newest_mtime":int(t["newest"]),
                      "snapshot":s[-1].get("id") or s[-1].get("short_id"),"time":s[-1]["time"]}))
PY
    [[ -s "$remote_prev" ]] && prev="$remote_prev"
    # Explicit parent = newest snapshot of this tag with the same paths, so hourly and quick chains
    # never force each other to re-read everything.
    pid=$(python3 - "$work/snapshots.json" "$MODE" "${PATHS[@]}" <<'PY'
import json,sys
mode=sys.argv[2]; roots=sorted(sys.argv[3:])
s=[x for x in json.load(open(sys.argv[1])) if mode in (x.get("tags") or []) and "incomplete" not in (x.get("tags") or []) and sorted(x.get("paths") or [])==roots]
s.sort(key=lambda x: x["time"])
print(s[-1]["id"] if s else "")
PY
)
    [[ -n "$pid" ]] && PARENT=(--parent "$pid")
  else
    rm -f "$work/snapshots.json.tmp"
    if [[ $PREVIEW == 1 ]]; then log "dry-run: cannot list snapshots to verify the guard baseline"
    elif restic_lock_error "$list_err"; then
      alert "$MODE: repository is locked (stale lock?) so snapshots could not be listed; backup NOT run"
    else alert "$MODE: cannot list snapshots on $RESTIC_REPOSITORY (Drive/auth problem?); backup NOT run"; fi
    rm -f "$list_err"; exit 7
  fi
fi
# Return baseline metadata and verdict from the same guard decision, even when it passes.
guard=$(python3 - "$cur" "$prev" "$GUARD_MAX_DROP_PCT" "$GUARD_MTIME_BACK_HOURS" <<'PY'
import json,sys,os,re
cur=json.load(open(sys.argv[1])); p=sys.argv[2]; drop=float(sys.argv[3]); back=float(sys.argv[4])*3600
prev=json.load(open(p)) if os.path.exists(p) and os.path.getsize(p) else {}
snapshot=prev.get("snapshot") or ""
if not isinstance(snapshot,str) or not re.fullmatch("[0-9a-fA-F]{4,64}",snapshot): snapshot=""
print(snapshot,prev.get("files",""),prev.get("bytes",""),sep=",")
if not prev: print("OK first-run"); sys.exit()
bad=[]
for k in ("files","bytes"):
  if prev.get(k) and cur[k] < prev[k]*(1-drop/100): bad.append(f"{k} dropped over {drop:g}%")
if prev.get("newest_mtime") and cur["newest_mtime"] < prev["newest_mtime"]-back:
  bad.append(f"newest file went back in time by {(prev['newest_mtime']-cur['newest_mtime'])/3600:.1f}h")
if not bad: print("OK"); sys.exit()

def size(n):
  value=n
  for unit in ("B","KiB","MiB","GiB","TiB","PiB"):
    if value < 1024: break
    if unit != "PiB": value /= 1024
  return f"{n} ({value:.1f} {unit})"

def change(key, fmt=str):
  old,new=prev.get(key,0),cur[key]
  pct=f"{abs(new-old)*100/old:.1f}%" if old else "n/a"
  direction="down" if new < old else "up"
  delta=f"{direction} {pct}" if new != old else "unchanged"
  return f"{key} {fmt(old)} -> {fmt(new)} ({delta})"

snap=snapshot[:8]
baseline=f"snapshot {snap}" if snap else "local manifest (snapshot unknown)"
if prev.get("time"): baseline+=f" at {prev['time']}"
print(f"STALE baseline {baseline}, {change('files')}, {change('bytes',size)}. "
      f"{', '.join(bad)}. Compare the live box with ./restore.sh ls {snap or 'latest'} and check ./status.sh. "
      'Only with owner approval for an intentional change, run ./backup.sh --rebaseline --reason "<reason>"'
      + (f" --baseline {snap}" if snap else "") + ' (legacy: ./backup.sh --force "<reason>" --no-forget)')
PY
)
IFS=, read -r OLD_ID OLD_FILES OLD_BYTES <<< "$guard"
verdict=${guard#*$'\n'}
if [[ -n "$BASELINE" && ( ! "$BASELINE" =~ ^[[:xdigit:]]{4,64}$ || ${OLD_ID,,} != "${BASELINE,,}"* ) ]]; then
  log "guard baseline mismatch: expected --baseline ${BASELINE@Q} (at least 4 hex digits), active snapshot ${OLD_ID:-unknown}; backup aborted"
  exit 4
fi
if [[ "$verdict" == STALE* ]]; then
  if [[ -n "$FORCE" ]]; then log "guard overridden ($verdict) reason: $FORCE"
  elif [[ $DRY == 1 ]]; then log "dry-run ($MODE): stale guard WOULD trip: ${verdict#STALE }"; exit 4
  else
    # Refresh diagnostics on every trip, retaining the first trip until a good hourly backup.
    first=""
    if [[ -s "$GUARD_LATCH" ]]; then read -r first _ < "$GUARD_LATCH" || true; fi
    first=$(epoch_ok "$first")
    echo "${first:-$(date +%s)} $MODE ${verdict#STALE }" > "$GUARD_LATCH"
    alert "STALE-COMPUTER GUARD tripped ($MODE), backup ABORTED: ${verdict#STALE }. Nothing was uploaded and no old snapshot was touched. Forget/prune are blocked until a successful hourly backup."
    exit 4
  fi
fi

if [[ $DRY == 1 ]]; then
  if [[ $REBASELINE == 1 ]]; then rebaseline_event preview; fi
  log "dry-run ($MODE): would back up files=$F bytes=$B (manifest estimate; guard verdict: $verdict)"; exit 0; fi

# --- consistent copies of live SQLite databases + brain export (at most hourly)
# The staged list is written atomically by the script at the end of each run and lists only databases
# whose fresh copy succeeded; removing it first means a timeout/crash falls back to the live files.
NO_FORGET_WHY=""
rm -f "$GB_STATE/sqlite-staged.txt"
timeout 900 python3 "$GB_DIR/sqlite-snapshot.py" "$GB_STAGING" "$GB_STATE/sqlite-staged.txt" "${SQLITE_GLOBS[@]}" 2>>"$(log_path)" \
  || { alert "sqlite snapshot failed or timed out (see $(log_path)); databases without a fresh copy are backed up live; forget skipped"; NO_FORGET_WHY="sqlite snapshot failed"; date +%s > "$SQLITE_LATCH"; }
BRAIN_ARGS=(); for d in "${BRAIN_AGENT_DIRS[@]}"; do BRAIN_ARGS+=(--agent-dir "$d"); done
for r in "${BACKUP_ROOTS[@]}"; do BRAIN_ARGS+=(--root "$r"); done
timeout 900 python3 "$GB_DIR/brain-export.py" "$GB_STAGING" --min-interval-min "$BRAIN_EXPORT_MIN_INTERVAL_MIN" \
  --stores-glob "$STORES_GLOB" --staged-list "$GB_STATE/sqlite-staged.txt" --max-file-mb "$BRAIN_MAX_FILE_MB" "${BRAIN_ARGS[@]}" 2>>"$(log_path)" \
  || alert "brain export failed (see $(log_path)); snapshot continues without a fresh export"
# tool inventory (installed CLIs, venv freezes) refreshed at most daily (hourly runs only)
inv="$GB_STATE/rebuild-kit/inventory.txt"
if [[ $MODE == auto ]] && [[ ! -f "$inv" || -n "$(find "$inv" -mmin +1440)" ]]; then
  timeout 900 bash "$GB_DIR/rebuild-kit/inventory.sh" >/dev/null 2>>"$(log_path)" || log "WARN inventory refresh failed"; fi

exclude_args
TAGS=(--tag incomplete --tag "profile=$BACKUP_PROFILE" --tag "files=$F" --tag "bytes=$B" --tag "newest=$N")
log "backup start mode=$MODE profile=$BACKUP_PROFILE files=$F bytes=$B parent=${PARENT[1]:-none}"
rc=0   # `|| rc=$?` keeps both errexit and the ERR trap quiet for restic's rc=3 (partial but valid snapshot)
events="$GB_LOGS/backup-$MODE.json.tmp"
for attempt in 1 2; do
  rc=0
  BACKUP_STARTED=$(date +%s)
  RESTIC_PROGRESS_FPS=0.01 R_TIMEOUT="$RESTIC_TIMEOUT_BACKUP" R backup --retry-lock "$LOCK_RETRY_WAIT" --json --host "$BACKUP_HOST" --one-file-system --compression auto "${PARENT[@]}" "${EXARGS[@]}" "${TAGS[@]}" \
    "${PATHS[@]}" >"$events" 2>&1 || rc=$?
  if [[ $attempt == 1 && $rc != 0 && $GB_UNLOCK_DONE == 0 ]] && restic_lock_error "$events"; then
    cat "$events" >>"$(log_path)"
    restic_unlock_once "backup ($MODE)"
  else break; fi
done
backup_locked=0; restic_lock_error "$events" && backup_locked=1
python3 - "$events" >> "$(log_path)" <<'PYLOG'
import json, sys
for line in open(sys.argv[1]):
    try:
        entry = json.loads(line)
    except ValueError:
        entry = {}
    if not isinstance(entry, dict) or entry.get('message_type') != 'status':
        sys.stdout.write(line)
PYLOG
mapfile -t summary < <(python3 "$GB_DIR/backup-result.py" "$events" "$GB_STATE/unreadable-$MODE.json")
SNAPSHOT="${summary[1]:-}"; FILES="${summary[2]:-0}"; BYTES="${summary[3]:-0}"; ADDED="${summary[4]:-0}"; UNREADABLE="${summary[5]:-0}"
rm -f "$events"
if [[ $rc == 124 || $rc == 137 ]]; then
  RESULT=timeout
  outcome="TIMED OUT"; ending="timed out and terminated"
  if [[ $rc == 137 ]]; then
    outcome="INTERRUPTED"
    budget=$(python3 - "$RESTIC_TIMEOUT_BACKUP" <<'PYTIME'
import re, sys
m = re.fullmatch(r'(\d+(?:\.\d+)?)([smhd]?)', sys.argv[1])
print(float(m[1]) * {'':1, 's':1, 'm':60, 'h':3600, 'd':86400}[m[2]] if m else 0)
PYTIME
)
    ending="killed after timeout elapsed (possibly termination grace or external SIGKILL)"
    if python3 - "$budget" "$(( $(date +%s) - BACKUP_STARTED ))" <<'PYTIME'
import sys
sys.exit(0 if float(sys.argv[1]) == 0 or float(sys.argv[2]) < float(sys.argv[1]) else 1)
PYTIME
    then ending="killed before the timeout elapsed (possible OOM or external SIGKILL)"; fi
  fi
  alert "restic backup ($MODE) $outcome (timeout limit $RESTIC_TIMEOUT_BACKUP): $ending (rc=$rc); interrupted uploads resume next run; prune waits for a complete hourly backup"
  exit "$rc"
fi
if [[ $rc != 0 && $rc != 3 ]]; then
  failure=""; [[ $backup_locked == 0 ]] || failure="; repository is locked"
  alert "restic backup ($MODE) failed rc=$rc$failure (see $(log_path))"; exit "$rc"
fi
if [[ $rc == 3 && "${summary[0]:-}" != warnings ]]; then
  RESULT=incomplete; date +%s > "$GB_STATE/last-partial"
  alert "restic backup ($MODE) created an INCOMPLETE snapshot; excluded from complete-snapshot retention (kept for 7 days); last-success unchanged. Unreadable paths (up to 20): ${summary[6]:-unknown; see log}"
  exit 6
fi
# A tag rewrite changes the ID; resolve against the backup ID and its original field each time.
backup_id="$SNAPSHOT"
promote_list=$(mktemp "$GB_STATE/promote-list.XXXXXX")
promote_err=$(mktemp "$GB_STATE/promote-error.XXXXXX")
tag_out=$(mktemp "$GB_STATE/promote-tag.XXXXXX")
resolve_promotion() {
  snapshot_list "$promote_list" "$promote_err" --host "$BACKUP_HOST" --json || return 1
  python3 - "$promote_list" "$backup_id" "$MODE" 2>>"$(log_path)" <<'PYPROMOTE'
import json,sys
snaps=json.load(open(sys.argv[1])); anchor=sys.argv[2]; mode=sys.argv[3]
def matches(value):
    return bool(value and anchor) and (value.startswith(anchor) or anchor.startswith(value))
selected=None; best=3
for snap in snaps:
    if matches(snap.get("id")) or matches(snap.get("original")):
        tags=snap.get("tags") or []
        rank=0 if mode in tags and "incomplete" not in tags else 1 if "incomplete" in tags else 2
        if rank < best:
            selected=snap; best=rank
if selected:
    print(("promoted", "incomplete", "unverified")[best], selected["id"], selected.get("short_id") or selected["id"][:8])
else:
    print("missing")
PYPROMOTE
}
# The backup's own restic process has exited, so a lock it left in the repository is stale (dead PID, same host) and
# would block the exclusive promotion lock for its whole wait. After a silent Drive retry (for example across a VM
# pause) a duplicate lock file can survive restic's own cleanup. Look first (read-only); only when a lock is there run
# the stale-only unlock, quietly. It spends the shared unlock budget but raises no alert: this is expected cleanup.
clear_own_stale_lock() {
  local ids rc=0 out removed
  ids=$(R_TIMEOUT="$RESTIC_TIMEOUT_META" R list locks --no-lock 2>>"$(log_path)") || rc=$?
  if (( rc != 0 )); then log "backup ($MODE): WARN could not list locks before promotion (rc=$rc); promotion tries anyway"; return 0; fi
  [[ -n "$ids" && $GB_UNLOCK_DONE == 0 ]] || return 0
  GB_UNLOCK_DONE=1
  out=$(mktemp "$GB_STATE/promote-unlock.XXXXXX")
  R unlock >"$out" 2>&1 || rc=$?
  cat "$out" >>"$(log_path)"
  removed=$(sed -n 's/^successfully removed \([0-9][0-9]*\) locks*.*/\1/p' "$out" | tail -1)
  rm -f "$out"
  if (( rc != 0 )); then log "backup ($MODE): WARN stale-lock cleanup before promotion failed rc=$rc; promotion tries anyway"
  elif [[ -n "$removed" && "$removed" != 0 ]]; then
    log "backup ($MODE): removed $removed stale lock(s) left behind by this backup's own restic process before promotion"
  fi
}
[[ -z "$SNAPSHOT" ]] || clear_own_stale_lock
promoted=0; promotion_failure="snapshot missing"; current_id="$SNAPSHOT"
if [[ -n "$SNAPSHOT" ]]; then
  for attempt in 1 2; do
    promoted_id=""; state=unknown
    if [[ $attempt != 1 ]] && resolved=$(resolve_promotion); then
      read -r state resolved_id promoted_id <<<"$resolved"
      [[ -z "$resolved_id" ]] || current_id="$resolved_id"
    fi
    : > "$tag_out"
    if [[ $state == promoted ]]; then
      promoted=1
    elif [[ $state != missing && $state != unverified ]]; then
      tag_rc=0
      R tag --retry-lock "$PROMOTE_LOCK_WAIT" --remove incomplete --add "$MODE" "$current_id" >"$tag_out" 2>&1 || tag_rc=$?
      cat "$tag_out" >>"$(log_path)"
      if [[ $tag_rc == 0 ]]; then
        promotion_failure="snapshot could not be verified as promoted (restic tag reported success but the snapshot is still tagged incomplete or missing)"
        if resolved=$(resolve_promotion); then
          read -r state resolved_id promoted_id <<<"$resolved"
          [[ -z "$resolved_id" ]] || current_id="$resolved_id"
          [[ $state != promoted ]] || promoted=1
        fi
      elif (( tag_rc == 124 || tag_rc == 137 )); then promotion_failure="restic tag timed out (rc=$tag_rc)"
      elif restic_lock_error "$tag_out"; then promotion_failure="repository is locked"
      else promotion_failure="restic tag failed rc=$tag_rc"; fi
    else promotion_failure="snapshot could not be verified as promoted (snapshot incomplete, missing or without $MODE tag)"; fi
    if [[ $promoted == 1 ]]; then
      if [[ -n "$promoted_id" ]]; then SNAPSHOT="$promoted_id"
      else log "backup ($MODE): promoted snapshot ID lookup failed; result retains pre-tag ID $SNAPSHOT"; fi
      break
    fi
    log "backup ($MODE): snapshot promotion attempt $attempt failed: $promotion_failure"
    if [[ $attempt == 1 ]]; then restic_unlock_once "backup ($MODE)" "promotion was blocked/failed"; fi
  done
fi
rm -f "$promote_list" "$promote_err" "$tag_out"
if [[ $promoted != 1 ]]; then
  RESULT=incomplete; date +%s > "$GB_STATE/last-partial"
  alert "backup ($MODE): could not promote snapshot to complete; retention skipped; $promotion_failure"; exit 6
fi
RESULT=complete
if [[ $rc == 3 ]]; then
  log "backup ($MODE) complete with warnings: persistently unreadable regular files omitted (up to 20): ${summary[6]}"
fi
date +%s > "$GB_STATE/last-success-$MODE"
if [[ $MODE == auto ]]; then
  cp "$cur" "$GB_STATE/manifest-last-good.json"; date +%s > "$GB_STATE/last-success"
  # backup.lock serializes writers; readers see only the complete, bounded history.
  { [[ ! -f "$GB_STATE/hourly-history" ]] || cat "$GB_STATE/hourly-history"; cat "$GB_STATE/last-success"; } | tail -n 400 > "$GB_STATE/hourly-history.tmp"
  mv "$GB_STATE/hourly-history.tmp" "$GB_STATE/hourly-history"
  rm -f "$GB_STATE/last-partial" "$GB_STATE/backup-skipped"
  if [[ $REBASELINE == 0 ]]; then rm -f "$GUARD_LATCH"; fi
  [[ -z "$NO_FORGET_WHY" ]] && rm -f "$SQLITE_LATCH"   # ...and the SQLite latch needs a fully clean hourly
fi
log "backup ok mode=$MODE rc=$rc"
if [[ $REBASELINE == 1 ]]; then log "forget skipped: retention deferred for re-baseline"
elif [[ -n "$NO_FORGET_WHY" ]]; then log "forget skipped: $NO_FORGET_WHY"
elif [[ -e "$GUARD_LATCH" ]]; then alert "forget skipped: stale guard latch ($GUARD_LATCH) is set"
elif [[ -e "$SQLITE_LATCH" ]]; then alert "forget skipped: SQLite staging failed earlier ($SQLITE_LATCH is set; clears after a fully successful hourly backup)"
elif [[ -e "$GB_STATE/CHECK_FAILED" ]]; then log "forget skipped: integrity check failure latch is set"
elif [[ $FORGET == 1 && $MODE == auto ]]; then   # forget only; the actual prune happens daily in check.sh
  if prepare_retention; then
    restic_retry_unlock RT forget --host "$BACKUP_HOST" --tag auto "${KEEP[@]}" >>"$(log_path)" 2>&1 || alert "forget (auto) failed"
    restic_retry_unlock RT forget --host "$BACKUP_HOST" --tag quick "${KEEP_QUICK[@]}" >>"$(log_path)" 2>&1 || alert "forget (quick) failed"
    restic_retry_unlock RT forget --host "$BACKUP_HOST" --tag incomplete --keep-within 7d >>"$(log_path)" 2>&1 || alert "forget (incomplete) failed"
  else alert "forget skipped: incomplete snapshot tags could not be repaired"; fi
fi
exit 0
