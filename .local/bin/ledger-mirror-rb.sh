#!/usr/bin/env bash
# ledger-mirror-rb.sh: mirror carbon's wm-decide ledger to redbaron every 10 min (ctl d-20261101-231026-controller-4bed, option a; #180 small shell).
# v2 (A1766, 2026-12-03): the ledger is 5.8 GB and carbon's uplink ~0.9 MB/s, so shipping a full compressed copy every run never fit the unit
# timeout; each killed run leaked temp copies and filled carbon's root. Now: one consistent `sqlite3 .backup` snapshot at ONE fixed path (bounded,
# overwritten each run), `rsync --inplace` delta into a persistent staging file on the far side (only changed pages travel), far-side
# quick_check on the staged copy, then an atomic publish (cp to .tmp, mv -f). A failed check leaves the old mirror and exits nonzero.
# Single writer: flock. rb-fable-gate.py still reads the published mirror with a 30-min staleness refusal. (A1467)
set -euo pipefail
SRC=${LEDGER_MIRROR_SRC:-$HOME/.local/state/swarm-decide/decisions.sqlite}
HOST=${LEDGER_MIRROR_HOST:-redbaron}
DST_DIR=${LEDGER_MIRROR_DST_DIR:-'~/.local/state/swarm-decide'}
DST=decisions-carbon.sqlite
SNAP=${LEDGER_MIRROR_SNAP:-$HOME/.cache/ledger-mirror/snapshot.sqlite}
LOCK=${LEDGER_MIRROR_LOCK:-$(dirname "$SNAP")/lock}   # fixed path next to the snapshot: every invocation (timer or manual) shares it
mkdir -p "$(dirname "$SNAP")" "$(dirname "$LOCK")"
exec 9>"$LOCK"
flock -n 9 || { echo "ledger-mirror-rb: previous run still active; skipping" >&2; exit 0; }
# Leak guard: the snapshot has one fixed name, so a killed run can leave at most one file, removed here under the lock.
clean_snap() { rm -f -- "$SNAP" "$SNAP-journal" "$SNAP-wal" "$SNAP-shm"; }
clean_snap
# Legacy mktemp work files of v1 (own name pattern, under the lock): remove directories only; v1 file leftovers are archived by the operator.
find "${TMPDIR:-/tmp}" -maxdepth 1 -type d -name 'ledger-mirror.??????' -exec rm -rf -- {} + 2>/dev/null || true
trap clean_snap EXIT
trap 'exit 143' TERM
trap 'exit 130' INT HUP
# Refuse to start when the snapshot could not fit instead of filling the disk.
need=$(( $(stat -c %s "$SRC") * 11 / 10 ))
avail=$(df -B1 --output=avail "$(dirname "$SNAP")" | tail -1)
[ "$avail" -gt "$need" ] || { echo "ledger-mirror-rb: need $need bytes free for the snapshot, have $avail; not starting" >&2; exit 75; }
sqlite3 "$SRC" ".backup '$SNAP'"
[ "$(sqlite3 -readonly "$SNAP" "pragma quick_check")" = ok ] || { echo "ledger-mirror-rb: near-side snapshot failed quick_check" >&2; exit 1; }
# -I: never trust size+mtime to skip (a same-size, same-mtime stale stage must not be published as fresh)
rsync -I -z --inplace --no-whole-file --partial -e "ssh -o BatchMode=yes -o ConnectTimeout=15" "$SNAP" "$HOST:$DST_DIR/$DST.stage"
printf -v dir_q '%q' "$DST_DIR"
printf -v dst_q '%q' "$DST"
# shellcheck disable=SC2016 # expanded on the far side
remote='d=%s; n=%s; d="${d/#\~/$HOME}"; cd "$d" || exit 1
exec 8>"$n.lock"; flock -n 8 || { echo "ledger-mirror-rb: far-side publish busy" >&2; exit 1; }
ok=$(sqlite3 -readonly "$n.stage" "pragma quick_check" 2>/dev/null || true); rm -f "$n.stage-shm" "$n.stage-wal"
if [ "$ok" = ok ] && cp -f "$n.stage" "$n.tmp"; then
  mv -f "$n.tmp" "$n"
else
  rm -f "$n.tmp"; echo "ledger-mirror-rb: far-side check failed" >&2; exit 1
fi'
# shellcheck disable=SC2059 # remote is the format string by design
printf -v remote_cmd "$remote" "$dir_q" "$dst_q"
ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST" "$remote_cmd"
echo "ledger-mirror-rb: $(date -Is) $(stat -c %s "$SNAP") bytes snapshot (rsync delta) -> $HOST:$DST_DIR/$DST"
