# A1296 baseline repairs 2 (stacked on a1296-baseline-repairs-20261206)

Base: 731dd8466ae5093fa967f8540a8b99738a89bff6 (PR #458 head). No change to repo-suite.sh, suite list, labels, caps, stubs, hook budget, or any guard default. No waiver.

## ledgerday_ac9_emit_nonoverlap_deadline + ledgerday_ac8_selftest_suite_green (repaired)
Files: .local/bin/token-ledger (gather loop, ~l.414), tests/ledgerday_ac9_emit_nonoverlap_deadline.test.sh (new case 2d).
- Fix: in EMIT mode the gather `cat` has stderr dropped (the emit's single line is EMIT_NOTE); non-emit mode keeps plain `cat` with errors visible.
- Test 2d: emit with SIGPIPE inherited IGNORED (python3 signal.signal SIG_IGN then exec; /proc/self/status SigIgn bit 12 checked inside), stdout reader gone; asserts rc 74, "stdout closed", exactly one stderr line. The existing 2c assertions are untouched.
- Before: ac9 rc=1 under ignored SIGPIPE ((2d) got 2 lines, with the fix reverted); ac8 runs ac9 and failed with it (probe FAMILY14: RC1).
- After: ac9 rc=0 x3 ignored-SIGPIPE + 1 plain; ac8 rc=0 x3 ignored + 1 plain (runner bwrap line, timeout 300 nice -n19 ionice -c3).
- Remaining risk: none known for this cause; a different inherited disposition (e.g. blocked-only) was covered by the probe, same lines.

## agorabus-session-start-unit (repaired, test-side)
File: tests/agorabus-session-start-unit.test.sh.
- Design: one persistent python3 binder is started and confirmed ready before any timed case; the fakes (systemctl start, delayed start, agorabus daemon) bind sockets by writing a path to a FIFO (a bash write), so no python3 start falls inside the hook's timed region. 5000 ms budget, 6000 ms assertions, no retries/skips unchanged.
- Before (probe, in suite): passed=34 failed=3 (f, r late socket, r sub_attach); alone passed=37.
- After: ignored-SIGPIPE x3 passed=37 failed=0 (wall e=4799-4803 r=4888-4913 ms); plain passed=37 (e=4810 r=4918); under 16 nice-10 busy loops (load avg 14, 60 s bound) passed=37 (e=4945 r=5014 of 6000).
- Remaining risk: the in-suite overhead itself was not reproduced here (no full suite run, by instruction); the fakes no longer start python, but the hook's own subprocesses and the e/r cases (which wait the full 5000 ms hook budget by design) still leave ~1 s margin under heavy load.
