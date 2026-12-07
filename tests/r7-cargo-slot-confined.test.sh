#!/usr/bin/env bash
# r7-cargo-slot.sh --run-confined (A1542): the script parses, the mode refuses a missing `--` with exit 2, and the selftest (PASS/FAIL cases for exit code,
# read-only $HOME, --rw dir, nested userns) runs only where a systemd user manager is reachable, else SKIP.  Run: bash tests/r7-cargo-slot-confined.test.sh
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
s="$here/.local/bin/r7-cargo-slot.sh"
fail=0
bash -n "$s" && echo "PASS bash -n" || { echo "FAIL bash -n"; fail=1; }
"$s" --run-confined >/dev/null 2>&1; rc=$?
[ $rc = 2 ] && echo "PASS --run-confined without -- exits 2" || { echo "FAIL --run-confined without -- rc=$rc want 2"; fail=1; }
"$s" --run-confined -- /nonexistent/exe >/dev/null 2>&1; rc=$?
[ $rc = 2 ] && echo "PASS --run-confined with a missing exe exits 2" || { echo "FAIL --run-confined missing exe rc=$rc want 2"; fail=1; }
"$s" --rw /tmp -- cargo >/dev/null 2>&1; rc=$?
[ $rc = 2 ] && echo "PASS --rw without --run-confined exits 2" || { echo "FAIL --rw alone rc=$rc want 2"; fail=1; }
st=$(systemctl --user is-system-running 2>/dev/null || true)
case $st in
  running|degraded)
    out="$("$s" --selftest 2>&1)"; rc=$?; printf '%s\n' "$out" | grep -E 'confined|SELFTEST' 
    [ $rc = 0 ] && ! grep -q '^FAIL confined' <<<"$out" && echo "PASS --selftest" || { echo "FAIL --selftest rc=$rc"; fail=1; };;
  *) echo "SKIP --selftest: no user manager reachable (is-system-running=${st:-none})";;
esac
# argument-diagnostic parity (R3): the original parser runs before any host library is sourced. The script is copied with both libs replaced by an empty stub (so a host that lacks
# hand-sandbox.sh behaves like one that has it) and every invalid invocation must give exit 2 and the ORIGINAL first diagnostic line (table recorded from the pre-change script,
# 142b466, run the same way: stdout, stderr and rc were byte-identical old vs new for each row).
sd="$(mktemp -d "${TMPDIR:-/tmp}/r7slot-diag.XXXXXX")"; trap 'rm -rf "$sd"' EXIT
printf ':\n' > "$sd/stub.sh"
sed -e "s#^LIB=/home/jsy/.local/lib/hand-sandbox.sh;#LIB=$sd/stub.sh;#" -e "s#^PLACE=\$(dirname .*#PLACE=$sd/stub.sh#" -e "s#^LOGD=.*#LOGD=$sd/log; mkdir -p \"\$LOGD\"; LOG=\$LOGD/slot.log#" "$s" > "$sd/slot.sh"
grep -q "$sd/stub.sh" "$sd/slot.sh" || { echo "FAIL diag harness: lib stub not applied"; fail=1; }
diag() {  # diag <expected first stderr line> args...
  local want=$1 got rc; shift
  got="$(bash "$sd/slot.sh" "$@" 2>&1 >/dev/null </dev/null | head -n1)"; rc=${PIPESTATUS[0]}
  [ "$got" = "$want" ] && echo "PASS diag: $* -> 2 '$want'" || { echo "FAIL diag: $* -> got '$got' want '$want'"; fail=1; }
  bash "$sd/slot.sh" "$@" >/dev/null 2>&1 </dev/null; [ $? = 2 ] || { echo "FAIL diag rc: $* not 2"; fail=1; }
}
diag 'r7-cargo-slot: --rw needs a PATH' --rw /tmp --rw
diag 'r7-cargo-slot: --rw needs a PATH' --rw
diag 'r7-cargo-slot: --rw needs a PATH' --run-confined --rw
diag 'r7-cargo-slot: unknown flag --bogus' --rw /tmp --bogus
diag 'r7-cargo-slot: unknown flag --bogus' --bogus
diag 'r7-cargo-slot: unknown flag --bogus' --rw /tmp --run-confined --bogus
diag 'r7-cargo-slot: --rw is only valid with --run-confined' --rw /tmp -- cargo
diag 'r7-cargo-slot: --rw is only valid with --run-confined' --cap-gb 5 --rw /tmp -- cargo test
diag 'r7-cargo-slot: --run-confined needs -- <exe> [args...]' --run-confined
diag 'r7-cargo-slot: --run-confined needs -- <exe> [args...]' --run-confined --rw /tmp
diag 'r7-cargo-slot: --run-confined needs -- <exe> [args...]' --run-confined --
# forwarded arguments are never parsed by the script's own parser: the parser block stops at `--` and is skipped for the --__inner re-entry (the inner branch itself starts sccache, so it is not executed here)
awk '/^if \[ "\$\{1:-\}" != --__inner \]; then$/{f=1} f{print} f&&/^fi$/{exit}' "$s" | grep -q -- '--) DD=1; shift; break;;' && echo "PASS parser block is guarded by the --__inner test and stops at --" || { echo "FAIL parser block guard not found"; fail=1; }
[ $fail = 0 ] && { echo "PASS r7-cargo-slot-confined"; exit 0; }; echo "FAIL r7-cargo-slot-confined"; exit 1
