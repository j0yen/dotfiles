#!/usr/bin/env bash
# A1296: install.sh keeps an existing regular ~/.claude/settings.json (bytes, mode, type, no .bak) in full and link-only
# mode and still succeeds; fresh provisioning links settings registering none of the four retired Summa hooks; the
# protected-hooks gate still rejects a missing unrelated protected hook. Offline: a disposable minimal repo holding only
# install.sh, .claude/settings.json, .claude/hooks/protected-hooks-check.sh and .claude/protected-hooks.txt, under
# throwaway HOMEs. Every assertion is recorded independently; exit 1 if any failed.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1"; fail=1; }
check() { local l="$1"; shift; if "$@"; then ok "$l"; else bad "$l"; fi; }
is_regular() { [ -f "$1" ] && [ ! -L "$1" ]; }
no_backup()  { ! compgen -G "$1.bak.*" >/dev/null; }
sha() { sha256sum < "$1" 2>/dev/null | cut -d' ' -f1; }
command -v jq >/dev/null || { echo "FAIL jq missing"; exit 1; }

SUMMA=(summa-lookup-inject.sh summa-candidates-start.sh summa-vault-sync.sh summa-answer-candidate.sh)
# the six unrelated names protected at baseline e6667dd; each must stay protected (presence only, additions allowed)
KEEP=(recall-session-start.sh recall-user-prompt.sh recall-search-inject.sh agorabus-session-start.sh agorabus-session-end.sh agorabus-intent.sh)
UNRELATED=agorabus-intent.sh

repo="$tmp/repo"; mkdir -p "$repo/.claude/hooks"
cp -p "$here/install.sh" "$repo/install.sh"
cp -p "$here/.claude/settings.json" "$repo/.claude/settings.json"
cp -p "$here/.claude/protected-hooks.txt" "$repo/.claude/protected-hooks.txt"
cp -p "$here/.claude/hooks/protected-hooks-check.sh" "$repo/.claude/hooks/protected-hooks-check.sh"
C="$repo/.claude/hooks/protected-hooks-check.sh"; L="$repo/.claude/protected-hooks.txt"
: > "$tmp/approvals.log"

run_install() { # $1=HOME, rest=install args; sets out rc
  local h="$1"; shift
  out="$(cd "$tmp" && env HOME="$h" XDG_STATE_HOME="$h/.local/state" FLEET_SYNC_RETIRED="$tmp/no-retired.tsv" \
    APPROVALS_LOG="$tmp/approvals.log" bash "$repo/install.sh" "$@" 2>&1)"; rc=$?
}
none_of_summa() { # $1=settings: no hook command names any of the four
  local c n; c="$(jq -r '.hooks[]?[]?.hooks[]?.command // empty' "$1" 2>/dev/null)" || return 1
  for n in "${SUMMA[@]}"; do printf '%s\n' "$c" | grep -qF -- "$n" && return 1; done; return 0
}
listed() { sed 's/#.*//; s/[[:space:]]//g; /^$/d' "$L" | grep -qxF -- "$1"; }
mapfile -t RETAINED < <(sed 's/#.*//; s/[[:space:]]//g; /^$/d' "$L" | grep -vxF -f <(printf '%s\n' "${SUMMA[@]}"))
seed() { # $1=file $2=name to omit ('' = none): sentinel + every retained protected hook, odd bytes, mode 0640
  local hooks
  hooks="$(printf '%s\n' "${RETAINED[@]}" | grep -vxF -- "${2:-/none/}" \
    | jq -cRn '[inputs | {type:"command",command:("/seed/hooks/"+.),timeout:30}]')"
  printf '{\t"a1296_sentinel":"keep-%s",\n  "hooks":{"SessionStart":[{"matcher":"","hooks":%s}]}}\n\t\n' "$$$RANDOM" "$hooks" > "$1"
  chmod 0640 "$1"
}

# source settings and list
check "repo settings: four Summa hooks absent" none_of_summa "$repo/.claude/settings.json"
for n in "${SUMMA[@]}"; do check "protected list: $n not required" bash -c '! sed "s/#.*//; s/[[:space:]]//g" "$2" | grep -qxF -- "$1"' _ "$n" "$L"; done
for n in "${KEEP[@]}"; do check "protected list: $n still protected" listed "$n"; done
out="$(APPROVALS_LOG="$tmp/approvals.log" bash "$C" "$repo/.claude/settings.json" "$L" 2>&1)"; rc=$?
check "repo settings pass the protected-hooks check" [ "$rc" = 0 ]

# regular settings.json preserved by full and link-only installs
for m in full link-only; do
  h="$tmp/home-reg-$m"; s="$h/.claude/settings.json"; mkdir -p "$h/.claude"; seed "$s" ""
  sha0="$(sha "$s")"; mode0="$(stat -c %a "$s")"
  if [ "$m" = full ]; then run_install "$h"; else run_install "$h" --link-only; fi
  [ "$rc" = 0 ] && ok "$m regular: install succeeds" || { bad "$m regular: install rc=$rc"; printf '%s\n' "$out" | grep -v '^ok ' | tail -n 20; }
  check "$m regular: still a regular file" is_regular "$s"
  check "$m regular: bytes unchanged" [ "$(sha "$s")" = "$sha0" ]
  check "$m regular: mode unchanged ($mode0)" [ "$(stat -c %a "$s")" = "$mode0" ]
  check "$m regular: no backup" no_backup "$s"
  check "$m regular: protected-hooks gate ran" grep -qx -- "ok $UNRELATED" <<<"$out"
done

# fresh provisioning links repo settings with none of the four
for m in full link-only; do
  h="$tmp/home-fresh-$m"; s="$h/.claude/settings.json"; mkdir -p "$h"
  if [ "$m" = full ]; then run_install "$h"; else run_install "$h" --link-only; fi
  [ "$rc" = 0 ] && ok "$m fresh: install succeeds" || { bad "$m fresh: install rc=$rc"; printf '%s\n' "$out" | grep -v '^ok ' | tail -n 20; }
  check "$m fresh: settings linked to repo" [ -L "$s" -a "$(readlink -f "$s")" = "$(readlink -f "$repo/.claude/settings.json")" ]
  check "$m fresh: four Summa hooks not registered" none_of_summa "$s"
done

# unrelated protected guard still rejects a missing hook (direct, and through both installs on a preserved file)
seed "$tmp/miss.json" "$UNRELATED"
out="$(APPROVALS_LOG="$tmp/approvals.log" bash "$C" "$tmp/miss.json" "$L" 2>&1)"; rc=$?
check "checker rejects missing $UNRELATED" [ "$rc" = 1 ]
check "checker reports MISSING $UNRELATED" grep -qx -- "MISSING $UNRELATED" <<<"$out"
for m in full link-only; do
  h="$tmp/home-miss-$m"; s="$h/.claude/settings.json"; mkdir -p "$h/.claude"; seed "$s" "$UNRELATED"; sha0="$(sha "$s")"
  if [ "$m" = full ]; then run_install "$h"; else run_install "$h" --link-only; fi
  check "$m missing $UNRELATED: install fails" [ "$rc" != 0 ]
  check "$m missing $UNRELATED: MISSING reported" grep -qx -- "MISSING $UNRELATED" <<<"$out"
  check "$m missing $UNRELATED: file preserved" [ "$(sha "$s")" = "$sha0" ]
done

exit $fail
