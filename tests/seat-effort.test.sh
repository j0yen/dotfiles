#!/usr/bin/env bash
# effort is a trial-tracked setting: see ~/.claude/state/trials.json (seat-effort-high-82); approvals #82 reverted trial #39 (medium)
# Joe 10-26 11:5x PM "yes, run the check and trial medium" (approvals #39); trial ends 2026-10-28 12:00 AM, keep if Fable correction rate flat
# Seats (ctl, rb, r7) run at medium effort via env CLAUDE_CODE_EFFORT_LEVEL in their --settings files (the user settings modelSettings say high; the env overrides it).
# Model stays claude-opus-5-5. The aide (settings.local.json), coders and coder-opus are untouched. Revert = delete the env key from both files and this test.
set -u
here="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
ok() { if [ "$2" = 0 ]; then echo "ok - $1"; else echo "NOT OK - $1"; fail=1; fi; }
for f in settings.json ctl-settings.json; do
  [ "$(jq -r '.env.CLAUDE_CODE_EFFORT_LEVEL' "$here/.config/claude-seat/$f")" = high ]; ok "$f (rb/r7 or ctl) effort high" $?
done
A="$HOME/.claude/settings.local.json"
if [ -f "$A" ]; then [ "$(jq -r '.env.CLAUDE_CODE_EFFORT_LEVEL // "unset"' "$A")" = unset ]; ok "aide settings.local.json effort untouched" $?; else echo "skip - no $A"; fi
# A1300 E1 (behavioral): the --effort that seat-tick.sh emits follows the hold file through seat_hold_effort. Extract the real argv line,
# source the real seat-lean.sh helper, and feed distinct hold values: each value must reach --effort; an absent row and a non-rb/r7 role emit none.
TICK="$here/.local/bin/seat-tick.sh"; LEAN="$here/.local/bin/seat-lean.sh"
line=$(grep -m1 '^EF_ARGV=()' "$TICK")
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
emit() { # $1 = hold json, $2 = role, $3 = line text -> prints the EF_ARGV words
  printf '%s' "$1" > "$T/hold.json"
  SEAT_MODEL_HOLD="$T/hold.json" bash -c '. "$1"; ROLE=$2; eval "$3"; echo "${EF_ARGV[*]:-}"' _ "$LEAN" "$2" "$3"; }
[ -n "$line" ]; ok "seat-tick.sh has the EF_ARGV line" $?
H='{"rb":{"effort":"xhigh"},"r7":{"effort":"medium"},"ctl":{"effort":"max"}}'
[ "$(emit "$H" rb "$line")" = "--effort xhigh" ]; ok "rb: hold value xhigh reaches --effort" $?
[ "$(emit "$H" r7 "$line")" = "--effort medium" ]; ok "r7: hold value medium reaches --effort" $?
[ "$(emit '{"rb":{"effort":"high"}}' rb "$line")" = "--effort high" ]; ok "rb: a different hold value (high) follows" $?
[ -z "$(emit '{"r7":{"effort":"medium"}}' rb "$line")" ]; ok "rb with no hold row emits no --effort" $?
[ -z "$(emit "$H" ctl "$line")" ]; ok "non-rb/r7 role emits no --effort" $?
mut=${line//_ef=\"\$(seat_hold_effort \"\$ROLE\")\"/_ef=max}
[ "$mut" != "$line" ]; ok "mutation applied (seat_hold_effort replaced by _ef=max)" $?
[ "$(emit "$H" rb "$mut")" != "--effort xhigh" ]; ok "mutation _ef=max is detected (rb no longer follows the hold value)" $?
exit $fail
