#!/usr/bin/env bash
# Deletes the per-job output files of the cluster scripts once they are old: dv-worker-<jobid>.out (cluster-worker.sbatch) and
# dv-test-<jobid>.out (cluster-test.sh), which pile up in the folder the jobs were submitted from. It touches nothing else: not dv-check.log
# (see cluster-trim-log.sh), the token, the image, the scratch folder or the settings file.
#
#   cluster-clean-logs.sh [folder] [days]       folder: default DV_WORKER_DIR, else the folder of this script;  days: default 30
#   DRY_RUN=1 cluster-clean-logs.sh             only list what would be deleted
#
# Settings (environment variables): DV_WORKER_DIR (the folder), LOG_RETENTION_DAYS (the age in days; a file counts as old when it was last
# written more than that many days ago, so a job that is still running is never old: the longest one lasts 2 days).
# Exit codes: 0 fine (also when nothing is old), 1 the folder cannot be read or a delete failed, 2 wrong arguments.
set -uo pipefail

DIR="${1:-${DV_WORKER_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}}"
DAYS="${2:-${LOG_RETENTION_DAYS:-30}}"

log() { echo "[clean $(date -u +%FT%TZ)] $*"; }

[[ "$DAYS" =~ ^[0-9]+$ && "$DAYS" -ge 1 ]] || {
    log "days must be a whole number, 1 or more"
    exit 2
}
[ -d "$DIR" ] && [ -r "$DIR" ] || {
    log "Cannot read the folder $DIR"
    exit 1
}

# Only plain files directly in the folder whose names are exactly <prefix>-<digits>.out
old=$(find "$DIR" -maxdepth 1 -type f \( -name 'dv-worker-[0-9]*.out' -o -name 'dv-test-[0-9]*.out' \) -mtime +"$DAYS" -print)
if [ -z "$old" ]; then
    log "No job output files older than $DAYS days in $DIR"
    exit 0
fi
count=$(printf '%s\n' "$old" | wc -l)

if [ "${DRY_RUN:-0}" = 1 ]; then
    printf '%s\n' "$old"
    log "would delete $count file(s) older than $DAYS days in $DIR"
    exit 0
fi

status=0
while IFS= read -r f; do
    rm -f -- "$f" || status=1
done <<< "$old"
if [ "$status" -eq 0 ]; then
    log "deleted $count file(s) older than $DAYS days in $DIR"
else
    log "could not delete some of the $count file(s) older than $DAYS days in $DIR"
fi
exit "$status"
