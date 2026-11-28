#!/usr/bin/env bash
# fable-skill-spawn-gate.sh: a non-Fable Skill call to a `fable-spawn: true` skill is
# denied with the spawn recipe; Fable/unknown/other skills allowed and marked; wired.
set -u
unset SKILL_ROUTE_ROLE SKILL_ROUTE_SESSION SKILL_ROUTE_SCOPE_ID SKILL_ROUTE_TASK_ID SKILL_ROUTE_SKILL SKILL_ROUTE_ROUTE SKILL_ROUTE_EFFORT FABLE_LAUNCH_ACCOUNT FABLE_LAUNCH_MODEL   # A1300 FFDR F11 (PB-L4)
H="$(dirname "$0")/../.claude/hooks/fable-skill-spawn-gate.sh"
S="$(dirname "$0")/../.claude/settings.json"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export FABLE_SKILLS_DIR="$T/skills" SKILL_MARKER_DIR="$T/marks"
fm(){ mkdir -p "$T/skills/$1"; printf -- "---\nname: %s\nmodel: fable\n$2---\n# x\nfable-spawn: true\n" "$1" >"$T/skills/$1/SKILL.md"; }
fm dream 'effort: max\nfable-spawn: true\n'; fm 5whysandrhyme 'effort: xhigh\nfable-spawn: true\n'; fm wwhtbt 'effort: xhigh\nfable-spawn: true\n'; fm nopin 'fable-spawn: true\n'
fm write ''   # body mentions fable-spawn: true, frontmatter does not → not gated
fail=0
mk(){ printf '{"type":"assistant","message":{"model":"%s","content":[{"type":"tool_use","id":"tu1"}]}}\n' "$1" >"$T/t.jsonl"; }
chk(){ rm -rf "$T/marks"
       printf '{"tool_name":"Skill","tool_input":{"skill":"%s"},"transcript_path":"%s","tool_use_id":"tu1","session_id":"s1"}' "$2" "$T/t.jsonl" | "$H" 2>/dev/null; rc=$?
       [ "$rc" = "$3" ] && echo "ok $1" || { echo "FAIL $1 rc=$rc want $3"; fail=1; }
       n=${2##*:}
       if [ "$3" = 0 ]; then [ -e "$T/marks/$n.s1" ] || { echo "FAIL $1 no marker"; fail=1; }
       else [ ! -e "$T/marks/$n.s1" ] || { echo "FAIL $1 marker on deny"; fail=1; }; fi; }
mk claude-opus-5-5;   chk "opus dream denied" dream 2
mk claude-opus-5-5;   chk "opus plugin:dream denied" vibecode:dream 2
mk claude-opus-5-5;   chk "opus 5whysandrhyme denied" 5whysandrhyme 2
mk claude-sonnet-5-5; chk "sonnet wwhtbt denied" wwhtbt 2
mk claude-fable-5-1;  chk "fable 5whysandrhyme inline denied (governed: managed launcher only)" 5whysandrhyme 2
SKILL_ROUTE_TASK_ID=A1 SKILL_ROUTE_SKILL=5whysandrhyme chk "managed worker for 5whysandrhyme allowed" 5whysandrhyme 0
SKILL_ROUTE_TASK_ID=A1 SKILL_ROUTE_SKILL=wwhtbt chk "managed worker for another skill still denied" 5whysandrhyme 2
mk claude-opus-5-5;   chk "opus write allowed (body-only key)" write 0
mk claude-opus-5-5;   chk "opus unknown skill allowed" nosuch 0
rm -f "$T/t.jsonl";   chk "unknown model allowed (ungoverned pinned skill)" nopin 0
mk claude-opus-5-5
out=$(printf '{"tool_name":"Skill","tool_input":{"skill":"wwhtbt","args":"plan X"},"transcript_path":"%s","tool_use_id":"tu1"}' "$T/t.jsonl" | "$H" 2>&1 >/dev/null)
printf '%s' "$out" | grep -q 'skill: wwhtbt, args: plan X' && echo "ok recipe names skill+args" || { echo "FAIL recipe: $out"; fail=1; }
rec(){ mk claude-sonnet-5-5; printf '{"tool_name":"Skill","tool_input":{"skill":"%s"},"transcript_path":"%s","tool_use_id":"tu1"}' "$1" "$T/t.jsonl" | "$H" 2>&1 >/dev/null; }
rec 5whysandrhyme | grep -q -- '--route-request' && echo "ok governed 5whys recipe is the managed launcher" || { echo "FAIL 5whys recipe"; fail=1; }
rec wwhtbt | grep -q -- '--route-request' && echo "ok governed wwhtbt recipe is the managed launcher" || { echo "FAIL wwhtbt recipe"; fail=1; }
rec dream | grep -q -- "--route-request" && ! (rec dream | grep -q -- "--effort max") && echo "ok dream is governed: managed launcher recipe, no pinned max (A1301)" || { echo "FAIL dream governed recipe"; fail=1; }
rec nopin | grep -q -- '--effort high' && echo "ok unpinned skill defaults high" || { echo "FAIL unpinned default"; fail=1; }
mk claude-fable-5-1; chk "fable allowed with effort pin" nopin 0
jq -e '.hooks.PreToolUse[] | select(.matcher=="Skill") | .hooks[0] | select(.command|endswith("fable-skill-spawn-gate.sh"))' "$S" >/dev/null \
  && echo "ok wired first on Skill" || { echo "FAIL not wired first in settings.json"; fail=1; }
jq -e '[.. | .command? // empty | strings | select(endswith("dream-spawn-gate.sh"))] | length == 0' "$S" >/dev/null \
  && echo "ok old dream-spawn-gate unwired" || { echo "FAIL dream-spawn-gate.sh still wired"; fail=1; }
# No drift: every repo fable-spawn skill either pins model: fable + an effort (max|xhigh|high) in its frontmatter, or is GOVERNED by
# .config/skill-routing/policy.json (A1300), in which case the policy itself must carry a valid baseline and, for every route, a model
# known to the top-level `models` table with an effort that model allows and that is not forbidden (a route flagged `exception: true` may use a forbidden effort). Hermetic: reads the repo, never $HOME.
R="$(cd "$(dirname "$0")/.." && pwd)"
POL="$R/.config/skill-routing/policy.json"
gov_ok() { # $1 = policy file, $2 = skill -> 0 when the skill's routing policy is complete and valid
  jq -e --arg s "$2" '. as $p | ($p.skills[$s]) as $k | $k != null
    and ($k.baseline | type == "string") and ($k.routes[$k.baseline] != null)
    and ($k.routes | length > 0)
    and ([$k.routes[] | select(.deterministic != true)
          | (.exception == true) as $x | (.model as $m | .effort as $e | ($p.models[$m] != null) and (($p.models[$m].efforts | index($e)) != null) and (($x) or (($p.forbidden_efforts | index($e)) == null)))
          | select(. == false)] | length == 0)' "$1" >/dev/null 2>&1; }
for f in "$R"/.claude/skills/*/SKILL.md; do
  [ -r "$f" ] || continue
  fmx=$(awk 'NR==1&&$0!="---"{exit} NR==1{next} $0=="---"{exit} {print}' "$f")
  printf '%s\n' "$fmx" | grep -qE '^fable-spawn:[[:space:]]*true' || continue
  n=$(basename "$(dirname "$f")")
  if jq -e --arg s "$n" '.skills[$s] != null' "$POL" >/dev/null 2>&1; then
    gov_ok "$POL" "$n" && echo "ok governed $n: routing policy valid (baseline + every route model/effort)" || { echo "FAIL governed $n: policy.json routing invalid"; fail=1; }
  elif printf '%s\n' "$fmx" | grep -qE '^model:[[:space:]]*fable' && printf '%s\n' "$fmx" | grep -qE '^effort:[[:space:]]*(max|xhigh|high)'; then
    echo "ok pins $n"
  else echo "FAIL $f fable-spawn without model: fable + effort max|xhigh|high"; fail=1; fi
done
# Mutations: a governed skill that loses its route effort / model / baseline must fail the check (the guard is not a skip).
# Never vacuous: the policy must be readable, valid JSON and govern at least one skill; the unmutated policy must pass gov_ok; every mutated file
# must itself be valid JSON and differ from the policy before gov_ok is asked about it (a jq error or a no-op mutation would otherwise "refuse" for the wrong reason).
[ -d "${T:-}" ] || { echo "FAIL \$T scratch dir not defined"; exit 1; }   # $T = the mktemp -d at the top of this file
if [ ! -r "$POL" ] || ! jq -e . "$POL" >/dev/null 2>&1; then echo "FAIL policy.json missing/unreadable/invalid: $POL"; fail=1; GOV=""
else GOV=$(jq -r '.skills | keys[]' "$POL" 2>/dev/null); fi
[ -n "$GOV" ] || { echo "FAIL governed set is empty (mutation checks would pass vacuously)"; fail=1; }
mut_refused() { # $1 = label, $2 = mutated file, $3 = skill
  jq -e . "$2" >/dev/null 2>&1 || { echo "FAIL mutation $1: mutated file is not valid JSON"; fail=1; return; }
  cmp -s "$2" "$POL" && { echo "FAIL mutation $1: mutation is a no-op (file identical to policy)"; fail=1; return; }
  gov_ok "$2" "$3" && { echo "FAIL mutation: $1 still passes"; fail=1; } || echo "ok mutation: $1 refused"; }
for sk in $GOV; do
  gov_ok "$POL" "$sk" && echo "ok unmutated $sk passes gov_ok" || { echo "FAIL repo policy: $sk invalid"; fail=1; }
  jq -e --arg s "$sk" '.skills[$s].routes | to_entries | map(select(.value.deterministic != true)) | length > 0' "$POL" >/dev/null || continue
  jq --arg s "$sk" '.skills[$s].routes |= (to_entries | (map(select(.value.deterministic != true)) | .[0].key) as $k | map(if .key==$k then .value |= del(.effort) else . end) | from_entries)' "$POL" > "$T/mut-effort.json"
  mut_refused "$sk route without effort" "$T/mut-effort.json" "$sk"
  jq --arg s "$sk" '.skills[$s].routes |= (to_entries | (map(select(.value.deterministic != true)) | .[0].key) as $k | map(if .key==$k then .value.effort="max" else . end) | from_entries)' "$POL" > "$T/mut-max.json"
  mut_refused "$sk route with forbidden effort max" "$T/mut-max.json" "$sk"
  jq --arg s "$sk" '.skills[$s].baseline="nonexistent"' "$POL" > "$T/mut-base.json"
  mut_refused "$sk dangling baseline" "$T/mut-base.json" "$sk"
done
exit $fail
