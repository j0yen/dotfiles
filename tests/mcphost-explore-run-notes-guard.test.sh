#!/usr/bin/env bash
# tests/mcphost-explore-run-notes-guard.test.sh — A1296 Notes safety: the
# runner must refuse a PRD_DIR/CRATE that resolves to the Notes vault (env
# override, symlink alias, ".." path, subdirectory, sibling clone sharing the
# git dir) before any git or write effect. Known-bad cases, a reachable
# success case, and a mutant (guard calls removed) that must fail the
# known-bad cases. Scratch only: throwaway HOME, recording git stub.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=explorefirst_test_helpers.sh
. "$here/explorefirst_test_helpers.sh"

explorefirst_setup
real_git="$(command -v git)"
export HOME="$work/home"
vault="$HOME/Notes"
mkdir -p "$vault" "$HOME/.local/bin"
( cd "$vault" && git init -q && echo note > n.md && git add n.md && git commit -q -m init )
gitcalls="$work/git-calls"; : > "$gitcalls"
cat > "$bin/git" <<STUB
#!/usr/bin/env bash
printf '%s|%s\n' "\$PWD" "\$*" >> "$gitcalls"
exec "$real_git" "\$@"
STUB
chmod +x "$bin/git"

# mutant runner: same script with the guard invocations removed
mut="$work/mutant"; mkdir -p "$mut/.local/bin"
ln -s "$REPO_ROOT/.local/lib" "$mut/.local/lib"
grep -v '^notes_guard [A-Z_]* "' "$RUNNER" > "$mut/.local/bin/mcphost-explore-run.sh"
chmod +x "$mut/.local/bin/mcphost-explore-run.sh"
assert_eq "$(diff "$RUNNER" "$mut/.local/bin/mcphost-explore-run.sh" | grep -c '^<')" "2" "mutant removes exactly the two guard calls"

snap() { # vault state: HEAD, reflog, tree listing
  "$real_git" -C "$vault" rev-parse HEAD
  "$real_git" -C "$vault" reflog
  ( cd "$vault" && find . -path ./.git -prune -o -print | sort )
}
# run_case RUNNER VAR VALUE -> sets rc, vault_changed (0/1), vault_git_calls
run_case() {
  local runner="$1" var="$2" val="$3" before after
  : > "$gitcalls"; : > "$log_file"
  before="$(snap)"
  env "$var=$val" "$runner" >"$work/out" 2>&1 </dev/null
  rc=$?
  after="$(snap)"
  vault_changed=0; [ "$before" = "$after" ] || vault_changed=1
  # any git call other than the guard's own read-only identity probe
  vault_git_calls="$(grep -vc 'rev-parse --path-format=absolute --git-common-dir' "$gitcalls")"
}
ln -s "$vault" "$work/alias"
mkdir -p "$vault/sub" "$work/elsewhere"
"$real_git" -C "$vault" worktree list >/dev/null 2>&1
clone="$work/sharedgit"; mkdir -p "$clone"
# a work tree sharing the vault's git dir
"$real_git" -C "$vault" worktree add -q --detach "$clone/wt" >/dev/null 2>&1 || true
ln -s "$vault" "$work/vaultlink-for-summa"

declare -a cases=(
  "env PRD_DIR|EXPLOREFIRST_PRD_DIR|$vault"
  "symlink alias PRD_DIR|EXPLOREFIRST_PRD_DIR|$work/alias"
  "relative .. PRD_DIR|EXPLOREFIRST_PRD_DIR|$work/elsewhere/../home/Notes/"
  "subdir of vault PRD_DIR|EXPLOREFIRST_PRD_DIR|$vault/sub"
  "env CRATE|EXPLOREFIRST_CRATE|$vault"
  "symlink alias CRATE|EXPLOREFIRST_CRATE|$work/alias"
)
for c in "${cases[@]}"; do
  IFS='|' read -r label var val <<< "$c"
  save_bin="$EXPLOREFIRST_MCPHOST_BIN"
  [ "$var" = EXPLOREFIRST_CRATE ] && unset EXPLOREFIRST_MCPHOST_BIN   # force the CRATE tag-resolution git path
  run_case "$RUNNER" "$var" "$val"
  assert_eq "$rc" "64" "guarded: $label refused (exit 64)"
  assert_contains "$(cat "$log_file")" "resolves to the Notes vault" "guarded: $label logs the refusal"
  assert_eq "$vault_changed" "0" "guarded: $label leaves vault HEAD/reflog/files unchanged"
  assert_eq "$vault_git_calls" "0" "guarded: $label ran no git against the vault (stub call log)"
  # mutant: the unguarded script must do something bad (vault changed or git touched it)
  run_case "$mut/.local/bin/mcphost-explore-run.sh" "$var" "$val"
  bad=0; { [ "$vault_changed" = 1 ] || [ "$vault_git_calls" != 0 ]; } && bad=1
  assert_eq "$bad" "1" "mutant: $label reaches the vault without the guard"
  # restore anything the mutant may have created in the vault
  "$real_git" -C "$vault" reset -q --hard HEAD >/dev/null 2>&1; "$real_git" -C "$vault" clean -qfd -e .git >/dev/null 2>&1
  export EXPLOREFIRST_MCPHOST_BIN="$save_bin"
done

# shared git dir: an out-of-tree worktree of the vault repo
if [ -d "$clone/wt" ]; then
  run_case "$RUNNER" EXPLOREFIRST_PRD_DIR "$clone/wt"
  assert_eq "$rc" "64" "guarded: worktree sharing the vault git dir refused (exit 64)"
  assert_eq "$vault_changed" "0" "guarded: shared-git-dir case leaves vault unchanged"
else
  echo "NOT OK - could not create shared-git-dir worktree"; fail=1
fi

# SUMMA_VAULT as an additional vault identity
mkdir -p "$work/summa"; ( cd "$work/summa" && "$real_git" init -q && "$real_git" commit -q --allow-empty -m i )
run_case "$RUNNER" SUMMA_VAULT "$work/summa"   # vault elsewhere; default PRD_DIR is non-vault: must pass the guard
assert_eq "$rc" "0" "guarded: unrelated SUMMA_VAULT does not block a non-vault target"
SUMMA_VAULT="$work/summa" EXPLOREFIRST_PRD_DIR="$work/summa" "$RUNNER" >/dev/null 2>&1 </dev/null; assert_eq "$?" "64" "guarded: PRD_DIR == SUMMA_VAULT refused"
rm -rf "$work/scratch"

# reachable success: non-vault scratch target gets past the guard and performs its first guarded effect
rm -rf "$work/scratch"; : > "$log_file"; : > "$gitcalls"
export EXPLOREFIRST_NOW="2026-09-20T03:00:00Z"
before_head="$("$real_git" -C "$prd_dir" rev-parse HEAD)"
"$RUNNER" >"$work/out" 2>&1 </dev/null; rc=$?
assert_eq "$rc" "0" "success: non-vault target runs clean"
assert_eq "$([ "$("$real_git" -C "$prd_dir" rev-parse HEAD)" != "$before_head" ] && echo yes)" "yes" "success: first guarded effect ran (pack commit landed in the scratch PRD repo)"
assert_contains "$(cat "$gitcalls")" "commit -q -m mcphost-explore: pack" "success: stub log shows the guarded git commit"
assert_eq "$("$real_git" -C "$vault" rev-parse HEAD | wc -l)" "1" "success: vault still intact"

[ "$fail" = 0 ] && echo "ALL OK" || { echo "FAILED"; exit 1; }
