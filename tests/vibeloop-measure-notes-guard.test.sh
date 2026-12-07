#!/usr/bin/env bash
# tests/vibeloop-measure-notes-guard.test.sh — A1296 Notes safety: vibeloop-measure.sh must
# refuse a PRD_DIR/CRATE that resolves to the Notes vault (env, limits file, symlink alias,
# `..`, inside the tree, SUMMA_VAULT) before any git or ledger effect; legitimate targets pass
# the guard and reach the first git effect. Also runs a MUTANT (guard stripped) to show the
# known-bad cases would otherwise reach the vault. No network; all state under mktemp.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/vm-notes-guard.XXXXXX")"; trap 'rm -rf "$T"' EXIT
pass=0; total=0
ok() { total=$((total+1)); if eval "$1"; then pass=$((pass+1)); echo "ok - $2"; else echo "NOT OK - $2"; fi; }

mkrepo() { mkdir -p "$1"; git -C "$1" init -q -b main; echo x > "$1/f"; git -C "$1" add f; git -C "$1" -c user.name=t -c user.email=t@t commit -q -m init; }
snap() { { git -C "$1" rev-parse HEAD; git -C "$1" reflog; (cd "$1" && find . -path ./.git -prune -o -print | sort); } 2>&1; }

# tree <name> <script-tree-root>: fresh HOME with stubs; sets H
setup_home() {
  H="$T/$1/home"; rm -rf "$T/$1"; mkdir -p "$H/.local/bin" "$H/brain/journal" "$H/.config/vibeloop"
  mkrepo "$H/Notes"; mkrepo "$H/Documents/PRDs"; mkrepo "$H/wintermute/mcphost"
  CALLS="$T/$1/git-calls"; : > "$CALLS"
  # recording git: log "<cwd-of--C> <args>" then run the real git
  cat > "$H/.local/bin/git" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$CALLS"; exec /usr/bin/git "\$@"
STUB
  for c in curl systemctl nats timeout; do printf '#!/usr/bin/env bash\nexit 1\n' > "$H/.local/bin/$c"; done
  chmod +x "$H/.local/bin/"*
}
# run <script> <extra env...>: returns rc
run() { local s="$1"; shift; env -i HOME="$H" PATH=/usr/bin:/bin TERM=dumb "$@" bash "$s" >"$T/out" 2>&1; }
writes() { grep -cE '(^| )(pull|fetch|add|commit|push)( |$)' "$CALLS"; }

REAL="$here/.local/bin/vibeloop-measure.sh"
# MUTANT: same tree with the guard block removed
M="$T/mutant"; mkdir -p "$M"; cp -r "$here/.local/bin" "$here/.local/lib" "$M/" 2>/dev/null
mkdir -p "$M/.local"; rm -rf "$M/.local"; mkdir -p "$M/bin" "$M/lib"; cp "$here"/.local/bin/vibeloop-measure.sh "$M/bin/"; cp "$here"/.local/lib/*.sh "$M/lib/"
sed -i '/^# A1296 Notes safety/,/^done$/d' "$M/bin/vibeloop-measure.sh"
ok "! grep -q 'A1296 Notes safety' '$M/bin/vibeloop-measure.sh' && bash -n '$M/bin/vibeloop-measure.sh'" "mutant built (guard removed, still parses)"
MUT="$M/bin/vibeloop-measure.sh"

# case <name> <setup-cmd run after setup_home> <env...> ; asserts refuse+untouched under REAL, touched under MUTANT
badcase() {
  local name="$1" prep="$2"; shift 2
  setup_home "$name"; eval "$prep"; local before after; before="$(snap "$H/Notes")"
  run "$REAL" "$@"; local rc=$?; after="$(snap "$H/Notes")"
  ok "[ $rc -ne 0 ]" "$name: guarded exit non-zero (rc=$rc)"
  ok "grep -q 'resolves to the Notes vault' '$H/brain/journal/vibeloop-measure.log'" "$name: refusal logged"
  ok "[ \"\$before\" = \"\$after\" ]" "$name: vault HEAD/reflog/files unchanged"
  ok "[ \$(writes) -eq 0 ]" "$name: no git write call recorded"
  # mutant against a fresh identical home
  setup_home "$name-mut"; eval "${prep//$name/$name-mut}"; before="$(snap "$H/Notes")"
  run "$MUT" "$@"; after="$(snap "$H/Notes")"
  ok "[ \"\$before\" != \"\$after\" ] || [ \$(writes) -gt 0 ]" "$name: MUTANT reaches the vault (git write or fs change)"
}
# env values are given relative to $H via placeholders resolved by the caller's HOME: use the fixed tree layout
for n in env symlink dotdot inside limits-prd limits-crate summa; do :; done
hh() { echo "$T/$1/home"; }

badcase env ':' DREAM_PRD_DIR="$(hh env)/Notes"
badcase symlink 'ln -s "$H/Notes" "$H/alias"' DREAM_PRD_DIR="$(hh symlink)/alias/"
badcase dotdot ':' DREAM_PRD_DIR="$(hh dotdot)/Documents/../Notes/."
badcase inside 'mkdir -p "$H/Notes/PRDs"' DREAM_PRD_DIR="$(hh inside)/Notes/PRDs"
badcase inside-new ':' DREAM_PRD_DIR="$(hh inside-new)/Notes/not/yet/there"
badcase limits-prd 'echo "PRD_DIR=\$HOME/Notes" > "$H/.config/vibeloop/limits"'
badcase limits-crate 'echo "CRATE=\$HOME/Notes" > "$H/.config/vibeloop/limits"'
badcase summa ':' SUMMA_VAULT="$(hh summa)/Documents/PRDs"
# SUMMA_VAULT case: target is the default PRDs repo, declared as a vault -> refused

# REACHABLE-SUCCESS: default non-vault targets pass the guard and reach the first git effect (PRD_DIR pull)
setup_home ok; run "$REAL"; rc=$?
ok "[ $rc -eq 0 ]" "legit: exit 0 (hub unreachable skip, unchanged behavior) rc=$rc"
ok "grep -q ' pull ' \"$CALLS\" || grep -q '^-C $H/Documents/PRDs pull' \"$CALLS\"" "legit: first guarded effect (git pull on PRD_DIR) ran"
ok "grep -q '^-C $H/wintermute/mcphost fetch' \"$CALLS\"" "legit: CRATE fetch ran"
ok "! grep -q 'resolves to the Notes vault' '$H/brain/journal/vibeloop-measure.log'" "legit: no refusal logged"
# scratch non-default repo and a not-yet-existing path also pass
setup_home ok2; mkrepo "$T/scratch"; run "$REAL" DREAM_PRD_DIR="$T/scratch"; 
ok "grep -q '^-C $T/scratch pull' \"$CALLS\"" "legit: other scratch repo target reaches its pull"
setup_home ok3; run "$REAL" DREAM_PRD_DIR="$T/nonexistent/PRDs"
ok "! grep -q 'resolves to the Notes vault' '$H/brain/journal/vibeloop-measure.log'" "legit: nonexistent non-vault target not refused"
# no vault on the host -> guard passes
setup_home ok4; rm -rf "$H/Notes"; run "$REAL"
ok "grep -q '^-C $H/Documents/PRDs pull' \"$CALLS\"" "no vault on host: guard passes, pull ran"

echo "$pass/$total"
[ "$pass" -eq "$total" ]
