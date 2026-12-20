#!/usr/bin/env bash
# Controlled guard recovery against an isolated local restic repository.
set -Eeuo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/grokbox-rebaseline.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'echo "rebaseline assertion failed at line $LINENO" >&2' ERR
unset RESTIC_PASSWORD RESTIC_PASSWORD_COMMAND RESTIC_BACKUP_PASSWORD GB_DIR LOG
export GB_CONFIG="$tmp/config.env" RESTIC_REPOSITORY="$tmp/repo" RESTIC_CACHE_DIR="$tmp/cache"
export RESTIC_PASSWORD_FILE="$tmp/secrets/restic-pass"
state="$tmp/state"; latch="$state/GUARD_TRIPPED"; audit="$state/rebaseline.log"
mkdir -p "$tmp"/{src,secrets,cache,bin}
printf 'fixture-%s-%s' "$$" "$RANDOM" > "$RESTIC_PASSWORD_FILE"
cat > "$GB_CONFIG" <<CFG
GB_BIN="$repo/bin"; GB_SECRETS="$tmp/secrets"; GB_STATE="$state"
GB_LOGS="$tmp/logs"; GB_STAGING="$tmp/staging"; GB_CACHE="$tmp/cache"
source "$repo/config.env.example"
export RESTIC_REPOSITORY="$tmp/repo" AGENTS_DIR="$tmp/agents"
BACKUP_ROOTS=("$tmp/src"); QUICK_ROOTS=("$tmp/src")
RESTORE_BASE="$tmp/restore"; KEEP=(--keep-last 1)
SQLITE_GLOBS=(); BRAIN_AGENT_DIRS=(); STORES_GLOB="$tmp/no-stores/*"
GUARD_MIN_UPTIME_MIN=0; HYDRATION_LOG=""; MIN_FREE_DISK_MB=0
if [[ -n \${SIMULATE_BACKUP_RC:-} ]]; then GB_BIN="$tmp/bin"; fi
CFG

run_backup() {
  local expected="$1" rc=0; shift
  "$repo/backup.sh" "$@" > "$tmp/output" 2>&1 || rc=$?
  if [[ $rc != "$expected" ]]; then
    echo "Expected exit $expected, got $rc for $*" >&2
    tail -10 "$tmp/output" >&2
    return 1
  fi
}
invalid() {
  run_backup 2 "$@"
  grep -Eq 'reason|--quick|--baseline' "$tmp/output"
  [[ ! -e $state && ! -e $tmp/logs ]]
}
snapshot_ids() { find "$tmp/repo/snapshots" -type f -printf '%f\n' | sort; }
state_digest() { find "$state" -printf '%P %m %s %T@ %C@\n' | sort | sha256sum; }
latest() {
  "$repo/bin/restic" snapshots --no-lock --json --tag "$1" |
    python3 -c 'import json,sys;print(max(json.load(sys.stdin),key=lambda s:s["time"])["short_id"])'
}
check_event() {
  python3 - "$audit" "$state" "$@" <<'PY'
import datetime, json, sys
from pathlib import Path
path, state, outcome, baseline, snapshot, reason = sys.argv[1:]
event = json.loads(Path(path).read_text().splitlines()[-1])
assert datetime.datetime.fromisoformat(event["timestamp"]).tzinfo
assert event["outcome"] == outcome and event["reason"] == reason
assert event["baseline"] == (baseline or None) and event["snapshot"] == (snapshot or None)
for prefix, name in [("old", "remote"), ("new", "auto")]:
    data = json.loads((Path(state) / f"manifest-{name}.json").read_text() or "{}")
    for key in ("files", "bytes"):
        assert event[f"{prefix}_{key}"] == data.get(key)
PY
}

"$repo/bin/restic" init >/dev/null
invalid --rebaseline
invalid --rebaseline --reason
invalid --rebaseline --reason --quick
invalid --rebaseline --reason ""
invalid --rebaseline --reason $' \t\r\n'
invalid --force ""
invalid --force "   "
invalid --force --dry-run
invalid --rebaseline --quick --reason test
invalid --dry-run --rebaseline --reason " "
invalid --dry-run --quick --rebaseline --reason test
invalid --baseline deadbeef
invalid --rebaseline --reason cleanup --baseline
[[ -z $(snapshot_ids) ]]
echo 'Invalid requests leave the state directory and repository untouched'

mkdir -p "$state/rebuild-kit"
touch "$state/rebuild-kit/inventory.txt"
for i in {1..40}; do truncate -s 16384 "$tmp/src/$i"; done
run_backup 4 --rebaseline --reason unreviewed --baseline deadbeef
grep -q 'active snapshot unknown' "$tmp/output"
check_event aborted "" "" unreviewed
[[ -z $(snapshot_ids) ]]

run_backup 0 --no-forget
old=$(latest auto)
rm "$tmp/src/"{11..40}
run_backup 4
grep -qF -- "--rebaseline --reason \"<reason>\" --baseline $old" "$latch"
cp "$latch" "$tmp/trip"
before=$(snapshot_ids)
wrong=deadbeef; [[ $wrong != "$old" ]] || wrong=feedface
run_backup 4 --rebaseline --reason cleanup --baseline "$wrong"
grep -q 'baseline mismatch' "$tmp/output"
check_event aborted "$old" "" cleanup
run_backup 4 --force cleanup --baseline "$wrong"
cmp "$latch" "$tmp/trip"
[[ $(snapshot_ids) == "$before" ]]
echo 'Both overrides reject an unreviewed baseline and preserve the latch'

digest=$(state_digest)
run_backup 0 --dry-run --rebaseline --reason cleanup --baseline "${old^^}"
grep -qF "rebaseline preview: baseline $old ->" "$tmp/output"
grep -q 'retention deferred' "$tmp/output"
run_backup 4 --dry-run --rebaseline --reason cleanup --baseline "$wrong"
run_backup 4 --dry-run --rebaseline --reason cleanup --baseline "${old:0:3}"
run_backup 4 --dry-run --force cleanup --baseline 'abc*'
[[ $(state_digest) == "$digest" && $(snapshot_ids) == "$before" ]]
echo 'Preview checks the active ID without writing state or uploading'

cp "$state/manifest-last-good.json" "$tmp/good"
run_backup 0 --quick --force cleanup --baseline "${old:0:4}"
cmp "$latch" "$tmp/trip"
cmp "$tmp/good" "$state/manifest-last-good.json"
# Fail before upload or return a partial exit after a real backup, even when CI runs as root.
# For a successful recovery, require the latch to still be present at promotion.
cat > "$tmp/bin/restic" <<WRAPPER
#!/usr/bin/env bash
set -e
if [[ \$1 == backup && \$SIMULATE_BACKUP_RC == 1 ]]; then exit 1; fi
if [[ \$1 == tag && ! -s "$latch" ]]; then exit 1; fi
"$repo/bin/restic" "\$@"
if [[ \$1 == backup ]]; then exit "\$SIMULATE_BACKUP_RC"; fi
WRAPPER
chmod +x "$tmp/bin/restic"
SIMULATE_BACKUP_RC=1 run_backup 1 --rebaseline --reason failed --baseline "$old"
check_event aborted "$old" "" failed
cmp "$latch" "$tmp/trip"
cmp "$tmp/good" "$state/manifest-last-good.json"
SIMULATE_BACKUP_RC=3 run_backup 6 --rebaseline --reason partial --baseline "$old"
check_event incomplete "$old" "$(latest incomplete)" partial
cmp "$latch" "$tmp/trip"
cmp "$tmp/good" "$state/manifest-last-good.json"
echo 'Quick, failed and incomplete runs keep the latch and the good hourly baseline'

SIMULATE_BACKUP_RC=0 run_backup 0 --rebaseline --reason "intentional cleanup" --baseline "${old^^}"
new=$(latest auto)
[[ $old != "$new" && ! -e $latch ]]
grep -qx "snapshot=$new" "$state/last-backup.result"
check_event complete "$old" "$new" "intentional cleanup"
grep -qE "rebaseline complete: baseline $old -> $new.*retention deferred" "$tmp"/logs/backup-*.log

rm "$tmp/src/"{4..10}
run_backup 4
[[ -s $latch ]]
run_backup 0 --rebaseline --reason $'second\r\ncleanup\t"approved"'
last=$(latest auto)
[[ $last != "$new" && ! -e $latch ]]
check_event complete "$new" "$last" 'second cleanup "approved"'
[[ $(wc -l < "$audit") == 6 ]]
grep -qF 'reason: second cleanup "approved"' "$tmp"/logs/backup-*.log
if grep -Eq 'cmd=(forget|prune) ' "$tmp"/logs/backup-*.log; then
  echo 'Unexpected retention call' >&2; exit 1
fi
[[ $(snapshot_ids | wc -l) == 5 ]]
echo 'Both controlled recoveries audit the promoted IDs, clear the latch and defer retention'

rm "$tmp/src/"{2..3}
run_backup 4
run_backup 0 --force "legacy cleanup" --no-forget
[[ ! -e $latch && $(latest auto) != "$last" && $(wc -l < "$audit") == 6 ]]
echo 'Legacy hourly --force still overrides the guard with --no-forget'
