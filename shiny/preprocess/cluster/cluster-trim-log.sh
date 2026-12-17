#!/usr/bin/env bash
# Keeps a log file from growing forever: cuts it down to its last MAX_LINES lines (default 10000), in place. Meant for dv-check.log, the file
# the scheduled check job appends to (scrontab.example), but it works on any text log.
#
#   cluster-trim-log.sh <log file> [max lines]
#   DRY_RUN=1 cluster-trim-log.sh <log file>      only say what would be cut
#
# Why in place: Slurm opens the output file when a job starts and keeps it open, so replacing the file (mv) would send that job's output to a
# file nobody can see. Rewriting the same file (cat > file) keeps it, and because the job appends, its next write goes to the new end.
# The cut moves forward to the next Slurm "###############" header line, so the file never starts in the middle of a job summary.
# Run it away from the schedule of the job that writes the file (a few seconds of overlap could lose a line): the check job runs on the
# quarter hours, so scrontab.example runs this one at 03:07.
# Exit codes: 0 fine (also when there is nothing to cut), 1 cannot read or rewrite the file, 2 wrong arguments.
set -uo pipefail

FILE="${1:-}"
MAX="${2:-${MAX_LINES:-10000}}"

log() { echo "[trim $(date -u +%FT%TZ)] $*"; }

[ -n "$FILE" ] || {
    echo "Usage: $0 <log file> [max lines]" >&2
    exit 2
}
[[ "$MAX" =~ ^[0-9]+$ && "$MAX" -ge 1 ]] || {
    log "max lines must be a positive number"
    exit 2
}
# A missing file is normal (nothing has been logged yet): nothing to do
[ -e "$FILE" ] || {
    log "$FILE does not exist, nothing to trim"
    exit 0
}
[ -f "$FILE" ] && [ -r "$FILE" ] && [ -w "$FILE" ] || {
    log "Cannot read and write $FILE"
    exit 1
}

total=$(wc -l < "$FILE")
if [ "$total" -le "$MAX" ]; then
    log "$FILE has $total lines (limit $MAX), nothing to trim"
    exit 0
fi

TMP="$FILE.trim.$$"
trap 'rm -f "$TMP"' EXIT

# The last MAX lines, starting at the first Slurm header among them; if there is none, the plain last MAX lines
tail -n "$MAX" "$FILE" | awk 'found || /^###############/ { found = 1; print }' > "$TMP" || {
    log "Cannot write $TMP"
    exit 1
}
[ -s "$TMP" ] || tail -n "$MAX" "$FILE" > "$TMP"
kept=$(wc -l < "$TMP")

if [ "${DRY_RUN:-0}" = 1 ]; then
    log "would cut $FILE from $total to $kept lines"
    exit 0
fi

cat "$TMP" > "$FILE" || {
    log "Cannot rewrite $FILE"
    exit 1
}
log "cut $FILE from $total to $kept lines"
