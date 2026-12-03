#!/usr/bin/env bash
# ledger-mirror-rb.test.sh (v2, A1766): fake rsync/ssh act on local dirs; no real host or ledger is touched (A1467).
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT=$HERE/.local/bin/ledger-mirror-rb.sh
W=$(mktemp -d "${TMPDIR:-/tmp}/lmrb-test.XXXXXX")
trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); echo "PASS $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; }
check() { if "${@:2}"; then ok "$1"; else bad "$1"; fi; }

RH=$W/remote-home; BIN=$W/bin; mkdir -p "$BIN" "$W/snapdir"
SD=$RH/.local/state/swarm-decide
cat > "$BIN/rsync" <<'S'
#!/usr/bin/env bash
src=${*: -2:1}; dst=${*: -1}
[ -n "${FAKE_RSYNC_FAIL:-}" ] && exit 1
p=${dst#*:}; p=${p/#\~/$FAKE_RH}
if [ -n "${FAKE_RSYNC_PAYLOAD:-}" ]; then cp "$FAKE_RSYNC_PAYLOAD" "$p"; else cp "$src" "$p"; fi
[ -n "${FAKE_RSYNC_TRUNC:-}" ] && truncate -s "$(( $(stat -c %s "$p") / 2 ))" "$p"
exit 0
S
cat > "$BIN/ssh" <<'S'
#!/usr/bin/env bash
# fake remote shell: drop -o opts and the host; one argument = a shell string; several = an argv (rsync --server), ~ expanded like a remote shell would
while [ "${1:-}" = -o ]; do shift 2; done
shift
if [ $# -eq 1 ]; then HOME=$FAKE_RH exec bash -c "$1"; fi
args=(); for a in "$@"; do args+=("${a/#\~/$FAKE_RH}"); done
HOME=$FAKE_RH exec "${args[@]}"
S
chmod +x "$BIN/rsync" "$BIN/ssh"

SRC=$W/src.sqlite
sqlite3 "$SRC" "create table t(a); with recursive c(x) as (select 1 union all select x+1 from c where x<20000) insert into t select randomblob(50) from c;"
cp "$SRC" "$W/corrupt.sqlite"; head -c 4096 /dev/zero | tr '\0' '\377' | dd of="$W/corrupt.sqlite" bs=1 seek=200000 conv=notrunc status=none
head -c 5000 /dev/urandom > "$W/notdb.bin"
[ "$(sqlite3 -readonly "$W/corrupt.sqlite" 'pragma quick_check' 2>&1)" != ok ] || { echo "FAIL fixture: corrupt.sqlite still passes quick_check"; exit 1; }
SNAP=$W/snapdir/snapshot.sqlite
run() { PATH=$BIN:$PATH FAKE_ARGS=${FAKE_ARGS:-/dev/null} FAKE_RH=$RH TMPDIR=$W LEDGER_MIRROR_SRC=$SRC LEDGER_MIRROR_SNAP=$SNAP LEDGER_MIRROR_HOST=fakehost bash "$SCRIPT" >"$W/out" 2>"$W/err"; }
nolitter() { compgen -G "$SD/*.tmp" >/dev/null && return 1; compgen -G "$SNAP*" >/dev/null && return 1; compgen -G "$W/ledger-mirror.??????" >/dev/null && return 1; return 0; }

for round in 1 2; do
  rm -rf "$RH"; mkdir -p "$SD"; echo old-mirror > "$SD/decisions-carbon.sqlite"

  run; rc=$?
  check "r$round a: happy exit 0" [ $rc -eq 0 ]
  check "r$round a: quick_check ok" [ "$(sqlite3 -readonly "$SD/decisions-carbon.sqlite" 'pragma quick_check')" = ok ]
  check "r$round a: row count equal" [ "$(sqlite3 "$SD/decisions-carbon.sqlite" 'select count(*) from t')" = "$(sqlite3 "$SRC" 'select count(*) from t')" ]
  check "r$round a: no tmp and no snapshot left" nolitter
  check "r$round a: echo line" grep -q '^ledger-mirror-rb: .* bytes snapshot (rsync delta) -> fakehost:' "$W/out"

  # incremental: a changed source is picked up through the persistent staging file
  sqlite3 "$SRC" "insert into t values (randomblob(50));"; run; rc=$?
  check "r$round a2: second run exit 0" [ $rc -eq 0 ]
  check "r$round a2: change delivered" [ "$(sqlite3 "$SD/decisions-carbon.sqlite" 'select count(*) from t')" = "$(sqlite3 "$SRC" 'select count(*) from t')" ]

  before=$(sha256sum "$SD/decisions-carbon.sqlite")
  FAKE_RSYNC_TRUNC=1 run; rc=$?
  check "r$round b: truncated stage nonzero" [ $rc -ne 0 ]
  check "r$round b: old mirror unchanged" [ "$(sha256sum "$SD/decisions-carbon.sqlite")" = "$before" ]
  check "r$round b: no tmp left" nolitter

  FAKE_RSYNC_FAIL=1 run; rc=$?
  check "r$round c: rsync failure nonzero" [ $rc -ne 0 ]
  check "r$round c: old mirror unchanged" [ "$(sha256sum "$SD/decisions-carbon.sqlite")" = "$before" ]
  check "r$round c: no tmp left" nolitter

  for kind in corrupt:"$W/corrupt.sqlite" notdb:"$W/notdb.bin"; do
    FAKE_RSYNC_PAYLOAD=${kind#*:} run; rc=$?
    check "r$round d-${kind%%:*}: bad stage nonzero" [ $rc -ne 0 ]
    check "r$round d-${kind%%:*}: far-side check message" grep -q 'far-side check failed' "$W/err"
    check "r$round d-${kind%%:*}: old mirror unchanged" [ "$(sha256sum "$SD/decisions-carbon.sqlite")" = "$before" ]
    check "r$round d-${kind%%:*}: no tmp left" nolitter
  done
done

# leak guard: stale snapshot from a SIGKILLed run is replaced; held lock skips; TERM mid-run leaves nothing; low space refuses.
rm -rf "$RH"; mkdir -p "$SD"
echo junk > "$SNAP"; echo junk > "$SNAP-journal"
run; rc=$?
check "leak a: stale snapshot cleaned, run ok" [ $rc -eq 0 ]
check "leak a: no litter" nolitter
( exec 9>"$W/snapdir/lock"; flock -n 9; run; echo $? > "$W/rc" )
check "leak b: held lock skips with exit 0" [ "$(cat "$W/rc")" = 0 ]
check "leak b: skip message" grep -q 'previous run still active' "$W/err"
cat > "$BIN/rsync" <<'S'
#!/usr/bin/env bash
sleep 30
S
PATH=$BIN:$PATH FAKE_RH=$RH TMPDIR=$W LEDGER_MIRROR_SRC=$SRC LEDGER_MIRROR_SNAP=$SNAP LEDGER_MIRROR_HOST=fakehost bash "$SCRIPT" >/dev/null 2>&1 &
pid=$!; sleep 2; kill -TERM $pid; wait $pid 2>/dev/null
check "leak c: TERM mid-run leaves no snapshot" nolitter
rc=0; PATH=$BIN:$PATH FAKE_RH=$RH TMPDIR=$W LEDGER_MIRROR_SRC=$SRC LEDGER_MIRROR_SNAP=$SNAP LEDGER_MIRROR_HOST=fakehost bash -c 'df(){ printf "Avail\n1000\n"; }; export -f df; bash "$0"' "$SCRIPT" >"$W/out" 2>"$W/err" || rc=$?
check "leak d: low space refuses with 75" [ $rc -eq 75 ]
# first run on a host where the snapshot/lock directory does not exist yet (independent review blocking finding)
rm -rf "$RH" "$W/fresh"; mkdir -p "$SD"; rm -f "$BIN/rsync"; cp /dev/null "$W/ign"
cat > "$BIN/rsync" <<'S'
#!/usr/bin/env bash
src=${*: -2:1}; dst=${*: -1}; p=${dst#*:}; p=${p/#\~/$FAKE_RH}; cp "$src" "$p"
S
chmod +x "$BIN/rsync"
PATH=$BIN:$PATH FAKE_RH=$RH TMPDIR=$W LEDGER_MIRROR_SRC=$SRC LEDGER_MIRROR_SNAP=$W/fresh/sub/snapshot.sqlite LEDGER_MIRROR_HOST=fakehost bash "$SCRIPT" >"$W/out" 2>"$W/err"; rc=$?
check "fresh host: missing snapshot dir is created, run ok" [ $rc -eq 0 ]
# real rsync end to end (independent review, A1766): delta delivery through the persistent stage, and rsync must be told -I
rm -rf "$RH"; mkdir -p "$SD"; rm -f "$BIN/rsync"
run; rc=$?
check "real rsync a: first run ok" [ $rc -eq 0 ]
sqlite3 "$SRC" "update t set a=randomblob(50) where rowid=1; insert into t values (randomblob(50));"
run; rc=$?
check "real rsync b: second run ok" [ $rc -eq 0 ]
check "real rsync b: row 1 content delivered" [ "$(sqlite3 "$SD/decisions-carbon.sqlite" "select hex(a) from t where rowid=1")" = "$(sqlite3 "$SRC" "select hex(a) from t where rowid=1")" ]
check "real rsync b: count delivered" [ "$(sqlite3 "$SD/decisions-carbon.sqlite" 'select count(*) from t')" = "$(sqlite3 "$SRC" 'select count(*) from t')" ]
cat > "$BIN/rsync" <<'S'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$FAKE_ARGS"
src=${*: -2:1}; dst=${*: -1}; p=${dst#*:}; p=${p/#\~/$FAKE_RH}; cp "$src" "$p"
S
chmod +x "$BIN/rsync"; FAKE_ARGS=$W/rsync.args run
check "rsync is invoked with -I (no size+mtime skip)" grep -qE '(^| )-[a-zA-Z]*I|--ignore-times' "$W/rsync.args"
echo "passed=$pass failed=$fail"
[ $fail -eq 0 ]
