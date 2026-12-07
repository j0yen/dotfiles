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
# early own-option scan (R3): extracted and run in isolation (no host lib, never the real slot), so forwarded cargo/exe arguments are provably not read
scan="$(sed -n '/^if \[ "\${1:-}" != --__inner \]; then$/,/^fi$/p' "$s")"
[ -n "$scan" ] || { echo "FAIL early scan block not found"; fail=1; }
runscan() { bash -c 'usage() { echo "usage"; }; set -u; f() { '"$scan"'; echo SCAN-PASSED; }; f "$@"' _ "$@" 2>&1; }
out="$(runscan --rw /tmp -- cargo)"; rc=$?
[ $rc = 2 ] && [[ "$out" == *"--rw is only valid with --run-confined"* ]] && echo "PASS known-bad: --rw alone exits 2 with the diagnostic" || { echo "FAIL --rw alone: rc=$rc out=$out"; fail=1; }
out="$(runscan --rw)"; [[ "$out" == *SCAN-PASSED* ]] && echo "PASS bare --rw is left to the real parser (diagnostic parity)" || { echo "FAIL bare --rw intercepted: $out"; fail=1; }
out="$(runscan --run-confined --rw /tmp -- /bin/true)"; [[ "$out" == *SCAN-PASSED* ]] && echo "PASS --run-confined --rw PATH passes the scan" || { echo "FAIL confined --rw: $out"; fail=1; }
out="$(runscan --cap-gb 5 -- cargo custom --rw /work)"; [[ "$out" == *SCAN-PASSED* ]] && echo "PASS forwarded --rw after -- is not read" || { echo "FAIL forwarded --rw after --: $out"; fail=1; }
out="$(runscan --__inner cargo custom --rw /work)"; [[ "$out" == *SCAN-PASSED* ]] && echo "PASS --__inner re-entry forwards --rw untouched" || { echo "FAIL --__inner forwarded --rw: $out"; fail=1; }
out="$(runscan -- cargo --rw /work)"; [[ "$out" == *SCAN-PASSED* ]] && echo "PASS -- cargo --rw unchanged" || { echo "FAIL -- cargo --rw: $out"; fail=1; }
[ $fail = 0 ] && { echo "PASS r7-cargo-slot-confined"; exit 0; }; echo "FAIL r7-cargo-slot-confined"; exit 1
