#!/usr/bin/env bash
# rb-reprice-watch.test.sh - runs the watcher's own hermetic --selftest under a throwaway HOME (AC6), plus the host guard (E4)
# and the decide wrapper's timeout cap (E6). Every fixture lives under a mktemp -d root this test created; no ssh, no real host path.
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
bin=$here/../.local/bin
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/hermetic_sqlite3.sh"   # PATH sqlite3 that cannot create a db (ryzen7 ro wrapper) -> rw stand-in, else FAIL
fail=0
pass() { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; fail=1; }

R=$(mktemp -d "${TMPDIR:-/tmp}/rb-reprice-watch-test.XXXXXX") || exit 2
trap 'case "$R" in */rb-reprice-watch-test.*) rm -rf -- "$R";; esac' EXIT
mkdir -p "$R/home" "$R/bin"

# 1. --selftest: rc 0 and a SELFTEST PASS last line (HOME is throwaway; the lib is read from this checkout)
sqlite3 "$R/fx.db" "create table steps(id integer primary key, run_id integer, kind text, priced_peak_kb integer); insert into steps(run_id,kind,priced_peak_kb) values(1,'inner',7644528)" || exit 2   # the one fixture row target() needs (7.29 GiB -> 10.5)
out=$(RW_DB=$R/fx.db HOME=$R/home WP_LIB=$here/../.local/lib/watcher-premise.sh bash "$bin/rb-reprice-watch.sh" --selftest 2>"$R/selftest.err"); rc=$?
last=$(printf '%s\n' "$out" | tail -n 1)
if [ "$rc" = 0 ] && [[ $last == "SELFTEST PASS"* ]]; then pass "selftest rc=0: ${last:0:60}..."; else bad "selftest rc=$rc last='$last' err=$(tail -n 3 "$R/selftest.err" | tr '\n' '|')"; fi

# 1b. AC4 (RWH4): --selftest needs no env var, no state.db and no lib under HOME, and writes nothing under HOME
H=$(mktemp -d "$R/h.XXXXXX"); touch "$H/marker"; sleep 1
out=$(env -i PATH="$PATH" HOME=$H bash "$bin/rb-reprice-watch.sh" --selftest 2>"$R/bare.err"); rc=$?
last=$(printf '%s\n' "$out" | tail -n 1); left=$(find "$H" -newer "$H/marker" ! -path "$H/marker" | head -n 3 | tr '\n' ' ')
if [ "$rc" = 0 ] && [[ $last == "SELFTEST PASS"* ]] && [ -z "$left" ]; then pass "bare-HOME selftest rc=0, nothing created under HOME"; else bad "bare-HOME selftest rc=$rc last='${last:0:80}' left='$left' err=$(tail -n 3 "$R/bare.err" | tr '\n' '|')"; fi

# 2. E4 host guard: off RedBaron the watcher prints WRONG-HOST and exits 0 before it touches anything; --circuit-gate exits 2
printf '#!/bin/bash\necho carbon\n' > "$R/bin/hostname"; chmod +x "$R/bin/hostname"
out=$(PATH=$R/bin:$PATH HOME=$R/home bash "$bin/rb-reprice-watch.sh" 2>&1); rc=$?
if [ "$rc" = 0 ] && [[ $out == WRONG-HOST* ]] && [ ! -e "$R/home/.local" ]; then pass "off-host run -> WRONG-HOST rc=0, nothing written"; else bad "host guard rc=$rc out='$out'"; fi
out=$(PATH=$R/bin:$PATH HOME=$R/home bash "$bin/rb-reprice-watch.sh" --circuit-gate 2>&1); rc=$?
if [ "$rc" = 2 ] && [[ $out == WRONG-HOST* ]]; then pass "off-host --circuit-gate -> rc=2 (never an ok for wip-redrive)"; else bad "off-host circuit-gate rc=$rc out='$out'"; fi

# 3. E6 wrapper: a hung wm-decide is cut at the cap (1 s here, 10 s in production) and exits 124
printf '#!/bin/bash\nsleep 30\n' > "$R/bin/fake-decide"; chmod +x "$R/bin/fake-decide"
s=$(date +%s%N); RW_DECIDE_REAL=$R/bin/fake-decide RW_DECIDE_TIMEOUT=1 bash "$bin/rb-reprice-watch-decide.sh" record --x; rc=$?; ms=$(( ($(date +%s%N) - s) / 1000000 ))
if [ "$rc" = 124 ] && [ "$ms" -lt 5000 ]; then pass "decide wrapper cut a hung record at the cap (rc=124, ${ms} ms)"; else bad "decide wrapper rc=$rc ms=$ms"; fi
printf '#!/bin/bash\necho "$*" > "$FAKE_OUT"\n' > "$R/bin/ok-decide"; chmod +x "$R/bin/ok-decide"
FAKE_OUT=$R/argv RW_DECIDE_REAL=$R/bin/ok-decide bash "$bin/rb-reprice-watch-decide.sh" record --agent rb; rc=$?
if [ "$rc" = 0 ] && [ "$(cat "$R/argv")" = "record --agent rb" ]; then pass "decide wrapper passes argv through"; else bad "decide wrapper passthrough rc=$rc argv='$(cat "$R/argv" 2>/dev/null)'"; fi

# 3. Deterministic clock (review F2/F3): the selftest runs on an injected clock. Before EXPIRES it passes whatever the wall clock says;
# a clock past EXPIRES makes the armed-path cases fail (gate disarmed), so both armed and expired behavior are exercised.
exp=$(sed -n 's/^SLEEP=20;.*EXPIRES=\([0-9-]*\).*/\1/p' "$bin/rb-reprice-watch.sh" | head -n 1)
[[ $exp =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || bad "could not extract EXPIRES from the watcher"
sc() { RW_SELFTEST_CLOCK=$(date -d "$2" +%s) HOME=$R/home WP_LIB=$here/../.local/lib/watcher-premise.sh bash "$1" --selftest 2>&1 | tail -n 1; }
# clocks are derived from the extracted EXPIRES (exp-7d, exp+1d), never hard-coded; a copy of the script with a later EXPIRES (every EXPIRES literal bumped) must behave the same.
exp2=$(date -d "$exp + 30 days" +%F); mkdir -p "$R/later"; sed "s/$exp/$exp2/g" "$bin/rb-reprice-watch.sh" > "$R/later/rb-reprice-watch.sh"
for v in "$bin/rb-reprice-watch.sh:$exp" "$R/later/rb-reprice-watch.sh:$exp2"; do
  f=${v%%:*}; e=${v##*:}
  last=$(sc "$f" "$(date -d "$e - 7 days" +%F) 12:00"); [[ $last == "SELFTEST PASS"* ]] && pass "selftest passes on a clock EXPIRES-7d ($e)" || bad "pre-EXPIRES clock ($e): ${last:0:100}"
  last=$(sc "$f" "$(date -d "$e + 1 day" +%F) 12:00"); [[ $last == "SELFTEST FAIL"* ]] && pass "selftest fails on a clock EXPIRES+1d ($e; gate disarmed)" || bad "post-EXPIRES clock did not fail ($e): ${last:0:100}"
done
# the selftest makes no date call that bypasses the shadow: it is a function exported to children, and -d is honoured at any argv position
d1=$(RW_SELFTEST_CLOCK=1000000 bash -c 'source <(sed -n "/^  date(){ local a=()/p;/^  export -f date/p" "$1"); RW_SELFTEST_CLOCK=1000000; date -u -d "+1 hour" +%s; date -u +%s; bash -c "date +%s"' _ "$bin/rb-reprice-watch.sh" 2>&1 | tr '\n' ' ')
[ "$d1" = "1003600 1000000 1000000 " ] && pass "date shadow: -d after -u, no -d, and child bash all follow the injected clock" || bad "date shadow argv/export: '$d1'"

# 4. Production isolation (review F2): the test-only knobs are not read outside --selftest. Extract the production rw_arm, run it with
# ambient RW_ARM_EXPIRES / RW_SELFTEST_CLOCK set and no explicit expiry: wp_arm must receive "$EXPIRES 23:59:59".
fn=$(awk '/^rw_arm\(\)\{/{f=1} f{print} f&&/^}/{exit}' "$bin/rb-reprice-watch.sh")
[ -n "$exp" ] && [ -n "$fn" ] || bad "could not extract EXPIRES/rw_arm"
got=$(bash -c 'EXPIRES='"$exp"'; rw_premise_cmd(){ echo p; }; wp_arm(){ echo "$3"; }; '"$fn"'; rw_arm /x' 2>&1)
amb=$(RW_ARM_EXPIRES=2099-01-01 RW_SELFTEST_CLOCK=1 bash -c 'EXPIRES='"$exp"'; rw_premise_cmd(){ echo p; }; wp_arm(){ echo "$3"; }; '"$fn"'; rw_arm /x' 2>&1)
[ "$got" = "$exp 23:59:59" ] && [ "$amb" = "$got" ] && pass "production rw_arm ignores ambient RW_ARM_EXPIRES / RW_SELFTEST_CLOCK ($amb)" || bad "production rw_arm got='$got' ambient='$amb'"
n=$(grep -n 'RW_SELFTEST_CLOCK' "$bin/rb-reprice-watch.sh" | head -n 1 | cut -d: -f1); m=$(grep -n '^if \[ "${1:-}" = "--selftest" \]' "$bin/rb-reprice-watch.sh" | cut -d: -f1)
{ [ -n "$n" ] && [ -n "$m" ] && [ "$n" -gt "$m" ] && ! grep -q 'RW_ARM_EXPIRES' "$bin/rb-reprice-watch.sh"; } && pass "clock knob appears only inside the --selftest branch; no RW_ARM_EXPIRES" || bad "clock knob outside selftest (n=$n m=$m)"

[ "$fail" = 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit "$fail"
