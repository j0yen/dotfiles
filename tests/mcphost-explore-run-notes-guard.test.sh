#!/usr/bin/env bash
# tests/mcphost-explore-run-notes-guard.test.sh — A1296 Notes safety: the
# runner must refuse any target whose writes could reach the Notes vault,
# before ANY write effect. Every case builds a FRESH home + vault + PRD repo
# (no shared state between cases or between guarded and mutant runs); the
# mutant run deletes the guard block and must visibly write into that case's
# own vault (snapshot change or a recorded git call resolving into the vault).
#
# COVERED routes: env/symlink/".."/subdir PRD_DIR and CRATE; linked worktree of
# the vault; core.worktree redirect; GIT_WORK_TREE/GIT_DIR injection (unset,
# unrelated GIT_DIR must NOT falsely refuse); git dir kept inside the vault;
# physical vault ~/repos/notes with ~/Notes absent; symlinked evidence /
# ledger-parent / dream-log-parent; LOG naming a vault file; TMPDIR in the
# vault (default WORK mktemp); nonexistent descendant through a symlink alias;
# push destination (url, pushurl, file://, branch.*.pushRemote) naming the vault.
# ACCEPTED LIMITS (not covered, by design of this bounded correction):
#   - bind mounts of a vault SUBTREE (needs privilege to create; a bind of the
#     whole vault dir is caught by the ancestor device:inode walk);
#   - hardlinked output files (ledger/dream-log hardlinked to a vault file);
#   - check-versus-use races (a path swapped after the guard decided);
#   - SYN (the synthorg checkout is executed, not written by this script);
#   - GIT_CONFIG_GLOBAL/SYSTEM files and git hooks that redirect git.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=explorefirst_test_helpers.sh
. "$here/explorefirst_test_helpers.sh"

explorefirst_setup
real_git="$(command -v git)"
cases="$work/cases"; mkdir -p "$cases"
# recording git stub: logs the RESOLVED destination of each call (-C dir or cwd)
cat > "$bin/git" <<STUB
#!/usr/bin/env bash
d="\$PWD"; a=("\$@")
for ((i=0;i<\${#a[@]};i++)); do [ "\${a[i]}" = -C ] && d="\$(realpath -m -- "\${a[i+1]}")"; done
printf '%s|%s\n' "\$(realpath -m -- "\$d")" "\$*" >> "\${GITSTUB_LOG:-/dev/null}"
exec "$real_git" "\$@"
STUB
chmod +x "$bin/git"
G() { "$real_git" "$@"; }

# mutant: the guard block deleted
mut="$work/mutant"; mkdir -p "$mut/.local/bin"
ln -s "$REPO_ROOT/.local/lib" "$mut/.local/lib"
sed '/^# >>> A1296 Notes safety guard/,/^# <<< A1296 Notes safety guard/d' "$RUNNER" > "$mut/.local/bin/mcphost-explore-run.sh"
chmod +x "$mut/.local/bin/mcphost-explore-run.sh"
assert_eq "$(grep -c notes_guard_all "$mut/.local/bin/mcphost-explore-run.sh")" "0" "mutant has no guard"

# fresh: build an isolated case (sets cdir home vault prd crate up gl + env)
fresh() {
  unset GIT_WORK_TREE GIT_DIR
  cdir="$cases/$1"; rm -rf "$cdir"; mkdir -p "$cdir/home/repos"
  home="$cdir/home"; vault="$home/Notes"
  G init -q "$vault"; ( cd "$vault" && echo n > n.md && G add n.md && G commit -q -m init )
  up="$cdir/up.git"; G init -q --bare "$up"
  prd="$cdir/PRDs"; G clone -q "$up" "$prd" 2>/dev/null
  ( cd "$prd" && mkdir -p notes vibeloop && : > notes/dream-log.md && G add -A 2>/dev/null; G commit -q --allow-empty -m init && G push -q origin HEAD 2>/dev/null )
  crate="$cdir/crate"; mkdir -p "$crate"; ( cd "$crate" && G init -q && G commit -q --allow-empty -m i && G tag v1.2.3 )
  gl="$cdir/gitcalls"; : > "$gl"
  export HOME="$home" GITSTUB_LOG="$gl" TMPDIR="$cdir/tmp"; mkdir -p "$TMPDIR"
  export EXPLOREFIRST_PRD_DIR="$prd" EXPLOREFIRST_CRATE="$crate" EXPLOREFIRST_LOG="$cdir/journal.log" EXPLOREFIRST_WORK="$cdir/scratch" EXPLOREFIRST_NO_PUSH=1
  export EXPLOREFIRST_MCPHOST_BIN="$bin/mcphost"
  unset SUMMA_VAULT MEMORY_SYNC_REPO GIT_WORK_TREE GIT_DIR
}
snap() { # full vault state incl. .git
  ( cd "$vault" && G rev-parse HEAD && G for-each-ref && G reflog && find . -printf '%p %s %T@\n' | sort ) 2>&1
}
touch_vault_calls() { # git calls (other than the guard's read-only probes) resolving into the vault
  local n=0 d c
  while IFS='|' read -r d c; do
    case "$c" in *rev-parse*|*"remote"*|*"config --get"*|*"config remote"*) continue ;; esac
    case "$d" in "$(realpath "$vault")"|"$(realpath "$vault")"/*) n=$((n+1)) ;; esac
  done < "$gl"
  echo "$n"
}
# runcase LABEL SETUP-FN [crate]: guarded run then mutant run, each on a fresh case
runbad() { # $1=label $2=setup function (after fresh) $3=expected-guarded-rc (64) $4=var-to-unset-MCPHOST_BIN
  local label="$1" setup="$2" want="${3:-64}"
  fresh "g-$label"; "$setup"; [ "${4:-}" = crate ] && unset EXPLOREFIRST_MCPHOST_BIN
  local before after; before="$(snap)"
  "$RUNNER" >"$cdir/out" 2>"$cdir/err" </dev/null; local rc=$?
  after="$(snap)"
  assert_eq "$rc" "$want" "guarded: $label exit"
  assert_eq "$([ "$before" = "$after" ] && echo same)" "same" "guarded: $label vault snapshot unchanged"
  assert_eq "$(touch_vault_calls)" "0" "guarded: $label no git write call resolved into the vault"
  if [ "$want" = 64 ]; then
    assert_contains "$(cat "$cdir/err")" "resolves to the Notes vault" "guarded: $label refusal on stderr"
    assert_eq "$(cat "$cdir/journal.log" 2>/dev/null | grep -c 'Notes vault')" "0" "guarded: $label refusal not logged to a file"
  fi
  fresh "m-$label"; "$setup"; [ "${4:-}" = crate ] && unset EXPLOREFIRST_MCPHOST_BIN
  before="$(snap)"
  "$mut/.local/bin/mcphost-explore-run.sh" >"$cdir/out" 2>"$cdir/err" </dev/null
  after="$(snap)"
  local bad=0; { [ "$before" != "$after" ] || [ "$(touch_vault_calls)" != 0 ]; } && bad=1
  assert_eq "$bad" "1" "mutant: $label writes into its own vault without the guard"
}
add_incoming() { # an upstream change so `git pull` has something to check out
  local o="$cdir/other"; G clone -q "$up" "$o" 2>/dev/null
  ( cd "$o" && echo x > incoming.txt && G add incoming.txt && G commit -q -m inc && G push -q origin HEAD 2>/dev/null )
}

s_prd_env()     { export EXPLOREFIRST_PRD_DIR="$vault"; }
s_prd_alias()   { ln -s "$vault" "$cdir/alias"; export EXPLOREFIRST_PRD_DIR="$cdir/alias"; }
s_prd_dotdot()  { export EXPLOREFIRST_PRD_DIR="$cdir/tmp/../home/Notes/"; }
s_prd_subdir()  { mkdir -p "$vault/sub"; export EXPLOREFIRST_PRD_DIR="$vault/sub"; }
s_prd_nonexist_alias() { ln -s "$vault" "$cdir/alias"; export EXPLOREFIRST_PRD_DIR="$cdir/alias/new/deeper"; }
s_crate_env()   { export EXPLOREFIRST_CRATE="$vault"; }
s_crate_alias() { ln -s "$vault" "$cdir/alias"; export EXPLOREFIRST_CRATE="$cdir/alias"; }
s_worktree()    { G -C "$vault" worktree add -q --detach "$cdir/wt" >/dev/null 2>&1; export EXPLOREFIRST_PRD_DIR="$cdir/wt"; }
s_core_worktree() { add_incoming; G -C "$prd" config core.worktree "$vault"; }
s_git_work_tree() { add_incoming; export GIT_WORK_TREE="$vault"; }
s_gitdir_in_vault() { rm -rf "$cdir/ext"; mkdir -p "$vault/.git/modules"; G init -q --separate-git-dir "$vault/.git/modules/aux" "$cdir/ext" >/dev/null 2>&1; export EXPLOREFIRST_PRD_DIR="$cdir/ext"; }
s_physical_vault() { mv "$vault" "$home/repos/notes"; vault="$home/repos/notes"; export EXPLOREFIRST_PRD_DIR="$vault"; }
s_summa_vault() { mkdir -p "$cdir/sv"; G init -q "$cdir/sv"; ( cd "$cdir/sv" && G commit -q --allow-empty -m i ); vault="$cdir/sv"; export SUMMA_VAULT="$vault" EXPLOREFIRST_PRD_DIR="$vault"; }
s_evidence_link() { mkdir -p "$vault/ev"; ln -s "$vault/ev" "$prd/evidence"; }
s_ledger_link()   { mkdir -p "$vault/vl"; rm -rf "$prd/vibeloop"; ln -s "$vault/vl" "$prd/vibeloop"; }
s_dream_link()    { mkdir -p "$vault/nt"; rm -rf "$prd/notes"; ln -s "$vault/nt" "$prd/notes"; }
s_tmpdir_vault()  { export TMPDIR="$vault"; unset EXPLOREFIRST_WORK; }
s_log_vault()     { : > "$vault/existing.log"; G -C "$vault" add existing.log; G -C "$vault" commit -q -m log; export EXPLOREFIRST_LOG="$vault/existing.log"; }
pushsetup() { G -C "$prd" checkout -q -b side; G -C "$prd" config push.default current; }
s_push_url()    { pushsetup; G -C "$prd" remote set-url origin "$vault"; unset EXPLOREFIRST_NO_PUSH; }
s_push_pushurl(){ pushsetup; G -C "$prd" remote set-url --push origin "$vault/.git"; unset EXPLOREFIRST_NO_PUSH; }
s_push_file()   { pushsetup; G -C "$prd" remote set-url origin "file://$vault"; unset EXPLOREFIRST_NO_PUSH; }
s_push_rel()    { pushsetup; G -C "$prd" remote set-url origin "../home/Notes"; unset EXPLOREFIRST_NO_PUSH; }
s_push_remote() { pushsetup; G -C "$prd" remote add vlt "$vault"; G -C "$prd" config branch.side.pushRemote vlt; unset EXPLOREFIRST_NO_PUSH; }

runbad prd-env          s_prd_env
runbad prd-alias        s_prd_alias
runbad prd-dotdot       s_prd_dotdot
runbad prd-subdir       s_prd_subdir
runbad prd-nonexist-alias s_prd_nonexist_alias
runbad crate-env        s_crate_env 64 crate
runbad crate-alias      s_crate_alias 64 crate
runbad worktree         s_worktree
runbad core-worktree    s_core_worktree
runbad gitdir-in-vault  s_gitdir_in_vault
runbad physical-vault   s_physical_vault
runbad summa-vault      s_summa_vault
runbad evidence-link    s_evidence_link
runbad ledger-link      s_ledger_link
runbad dream-link       s_dream_link
runbad tmpdir-vault     s_tmpdir_vault
runbad log-vault        s_log_vault
runbad push-url         s_push_url
runbad push-pushurl     s_push_pushurl
runbad push-file        s_push_file
runbad push-relative    s_push_rel
runbad push-remote-name s_push_remote
# GIT_WORK_TREE injection: the env is neutralized, so the run is legitimate and the vault stays untouched; mutant writes the vault
runbad git-work-tree    s_git_work_tree 0

# unrelated absolute GIT_DIR must not falsely refuse a legitimate target
fresh gitdir-unrelated; G init -q "$cdir/other"; export GIT_DIR="$cdir/other/.git"
"$RUNNER" >"$cdir/out" 2>&1 </dev/null; assert_eq "$?" "0" "unrelated GIT_DIR does not falsely refuse"
unset GIT_DIR

# no vault on the host: guard passes; reachable success performs its first guarded effect
fresh success-novault; rm -rf "$vault"; vault="$cdir/none"
h0="$(G -C "$prd" rev-parse HEAD)"
"$RUNNER" >"$cdir/out" 2>&1 </dev/null; assert_eq "$?" "0" "success (no vault on host): exit 0"
assert_eq "$([ "$(G -C "$prd" rev-parse HEAD)" != "$h0" ] && echo yes)" "yes" "success (no vault): pack commit landed"
# vault present, legitimate scratch target incl. push to a non-vault bare remote
fresh success-vault; h0="$(G -C "$prd" rev-parse HEAD)"; v0="$(snap)"; unset EXPLOREFIRST_NO_PUSH
"$RUNNER" >"$cdir/out" 2>&1 </dev/null; assert_eq "$?" "0" "success (vault present): exit 0"
assert_eq "$([ "$(G -C "$prd" rev-parse HEAD)" != "$h0" ] && echo yes)" "yes" "success (vault present): pack commit landed"
assert_eq "$(G -C "$up" rev-parse HEAD 2>/dev/null)" "$(G -C "$prd" rev-parse HEAD)" "success: push reached the non-vault remote"
assert_contains "$(cat "$gl")" "commit -q -m mcphost-explore: pack" "success: stub log shows the guarded commit"
assert_eq "$([ "$v0" = "$(snap)" ] && echo same)" "same" "success: vault untouched"

[ "$fail" = 0 ] && echo "ALL OK" || { echo "FAILED"; exit 1; }
