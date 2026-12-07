#!/usr/bin/env bash
# tests/nightly-chain-guard.test.sh: nightly-chain.sh refuses (exit 78) when
# SYNTHORG_CHAIN_LINK_MAX_USD_EXPLORE is unset, empty, a comment, zero or non-numeric,
# and passes the guard when it is a positive number. uv and wm-build are stubs; HOME is a
# throwaway. Run: bash tests/nightly-chain-guard.test.sh
set -u
here=$(cd "$(dirname "$0")" && pwd)
S="$here/../.local/bin/nightly-chain.sh"
BASE=$(mktemp -d "${TMPDIR:-/tmp}/nightly-chain-guard.XXXXXX") || exit 2
trap 'rm -rf -- "${BASE:?}"' EXIT
mkdir -p "$BASE/home/repos/synthorg" "$BASE/home/.local/bin"
cat > "$BASE/home/.local/bin/uv" <<'EOS'
#!/bin/bash
echo "uv $*" >> "$HOME/uv.calls"; exit 0
EOS
chmod +x "$BASE/home/.local/bin/uv"
# Hermetic env: the script's Saturday (America/Los_Angeles) branch needs NIGHTLY_DISCOVER_BRIEF (the unit's EnvironmentFile
# sets it), so a throwaway briefs dir is always set and the ok cases pass on every weekday; inherited NIGHTLY_*/SYNTHORG_*
# levers are cleared so no caller env can force a link, defer on a wait slug, or reach a real `wm-build live`.
mkdir -p "$BASE/briefs"
HENV=(-u NIGHTLY_FORCE_DISCOVER -u NIGHTLY_FORCE_MTPROOF -u NIGHTLY_WAIT_FOR_SLUGS -u NIGHTLY_LIVE_AFTER_TRUTH -u NIGHTLY_LIVE_AFTER_EXPLORE
      -u NIGHTLY_CI -u SYNTHORG_PROD_ENDPOINT -u SYNTHORG_QUOTA_RESET -u SYNTHORG_CHAIN_QUOTA_ENV_FILE NIGHTLY_DISCOVER_BRIEF="$BASE/briefs")
fail=0
export NIGHTLY_DISCOVER_BRIEF="$BASE/briefs"   # Saturday (PT) takes the discover branch, which requires it; keeps the test day-independent
run() { # name expected_rc value|UNSET
  local name=$1 want=$2 val=$3 rc
  : > "$BASE/home/uv.calls"
  if [ "$val" = UNSET ]; then
    env -u SYNTHORG_CHAIN_LINK_MAX_USD_EXPLORE "${HENV[@]}" HOME="$BASE/home" bash "$S" >/dev/null 2>&1; rc=$?
  else
    env "${HENV[@]}" SYNTHORG_CHAIN_LINK_MAX_USD_EXPLORE="$val" HOME="$BASE/home" bash "$S" >/dev/null 2>&1; rc=$?
  fi
  if [ "$rc" = "$want" ]; then echo "PASS: $name rc=$rc"; else echo "FAIL: $name rc=$rc want $want"; fail=$((fail+1)); fi
  if [ "$want" = 78 ] && [ -s "$BASE/home/uv.calls" ]; then echo "FAIL: $name ran a link"; fail=$((fail+1)); fi
}
run unset 78 UNSET
run empty 78 ""
run comment-value 78 "  # set me"
run zero 78 "0"
run word 78 "abc"
run negative 78 "-5"
run ok-int 0 "5"
run ok-decimal 0 "2.50"
run ok-trailing-comment 0 "5  # cap"
# Deterministic weekday (review F5): a `date` stub in the throwaway $HOME/.local/bin (the script resets PATH to it) answers `+%u` from $FAKE_DOW (the script asks `TZ=America/Los_Angeles date +%u`);
# every other date call goes to the real binary. Saturday takes the discover branch, any other weekday does not; assert the uv argv for both.
REALDATE=$(command -v date)
cat > "$BASE/home/.local/bin/date" <<EOS
#!/bin/bash
[ "\$*" = "+%u" ] && { echo "\$FAKE_DOW"; exit 0; }
exec $REALDATE "\$@"
EOS
chmod +x "$BASE/home/.local/bin/date"
dow() { # name dow expect_discover(1|0)
  local name=$1 d=$2 want=$3 calls
  : > "$BASE/home/uv.calls"
  FAKE_DOW=$d SYNTHORG_CHAIN_LINK_MAX_USD_EXPLORE=5 HOME="$BASE/home" bash "$S" >/dev/null 2>&1
  calls=$(grep 'chain run' "$BASE/home/uv.calls" | head -n 1)
  if [ "$want" = 1 ]; then
    case $calls in *"--discover --brief $BASE/briefs"*"--gold-drift"*"--competitor-watch"*) echo "PASS: $name chain run carries --discover/--gold-drift/--competitor-watch";; *) echo "FAIL: $name argv='$calls'"; fail=$((fail+1));; esac
  else
    case $calls in *--discover*|*--gold-drift*|*--competitor-watch*) echo "FAIL: $name weekday argv has discover flags: '$calls'"; fail=$((fail+1));; "") echo "FAIL: $name no chain run"; fail=$((fail+1));; *) echo "PASS: $name chain run has no discover flags";; esac
  fi
}
dow saturday 6 1
dow wednesday 3 0
[ "$fail" = 0 ] && echo "ALL PASS" || { echo "$fail FAILED"; exit 1; }
