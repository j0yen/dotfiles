#!/usr/bin/env bash
# tests/mcphost-explore-run-notes-guard.test.sh — A1296 Notes safety: the
# runner must refuse any target whose writes could reach the Notes vault,
# before ANY write effect. Every case builds a FRESH home + vault + PRD repo
# (no shared state between cases or between guarded and mutant runs); the
# mutant run deletes the guard block and must visibly write into that case's
# own vault (snapshot change or a recorded git call resolving into the vault).
#
# COVERED routes: env/symlink/".."/subdir PRD_DIR and CRATE; linked worktree of
# the vault; core.worktree redirect; GIT_WORK_TREE/GIT_DIR injection; GIT_TRACE
# into the vault (the guard's own probes must not write); git dir inside the
# vault and .git/objects symlinked into it; physical vault ~/repos/notes with
# ~/Notes absent; symlinked evidence / ledger / dream-log parents; a dangling
# week-marker symlink and a WORK/explore-run symlink; release-build worktree and
# cargo target dirs inside the vault; LOG naming a vault file; TMPDIR in the
# vault; nonexistent descendant of a symlink alias; pull/push destination
# naming the vault by url, pushurl, file:// (percent-encoded, spaces), relative
# path, branch.*.pushRemote, branch.*.remote path, insteadOf and pushInsteadOf;
# and no false refusal when a read-only remote that is not pulled/pushed names it.
# ORACLE: a mutant (guard deleted) must produce a vault snapshot change or a
# recorded WRITE git call (add/commit/push/pull/merge/checkout/fetch/worktree/
# reset...; read-only tag/rev-parse/remote listings never count) matching the
# case's own expected path/ref pattern.
# ACCEPTED LIMITS (not covered, by design of this bounded correction):
#   - bind mounts of a vault SUBTREE (needs privilege; a whole-vault bind is
#     caught by the ancestor device:inode walk);
#   - hardlinked output files (ledger/dream-log hardlinked to a vault file);
#   - check-versus-use races (a path swapped after the guard decided);
#   - SYN (the synthorg checkout is executed, not written by this script);
#   - GIT_CONFIG_GLOBAL/SYSTEM files, git hooks, pushInsteadOf on a raw
#     unregistered URL.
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
cat > "$bin/cargo" <<'STUB'
#!/usr/bin/env bash
mkdir -p "$CARGO_TARGET_DIR/release" && cp "$(dirname "$0")/mcphost" "$CARGO_TARGET_DIR/release/mcphost"
STUB
chmod +x "$bin/cargo"
G() { "$real_git" "$@"; }

# mutant: the guard block deleted
mut="$work/mutant"; mkdir -p "$mut/.local/bin"
ln -s "$REPO_ROOT/.local/lib" "$mut/.local/lib"
sed '/^# >>> A1296 Notes safety guard/,/^# <<< A1296 Notes safety guard/d' "$RUNNER" > "$mut/.local/bin/mcphost-explore-run.sh"
chmod +x "$mut/.local/bin/mcphost-explore-run.sh"
assert_eq "$(grep -c notes_guard_all "$mut/.local/bin/mcphost-explore-run.sh")" "0" "mutant has no guard"

# fresh: build an isolated case (sets cdir home vault prd crate up gl + env)
fresh() {
  unset GIT_WORK_TREE GIT_DIR GIT_TRACE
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
  export BUILD_TARGET_ROOT="$cdir/targets"; mkdir -p "$home/.cache"
  unset SUMMA_VAULT MEMORY_SYNC_REPO GIT_WORK_TREE GIT_DIR GIT_TRACE
}
snap() { # full vault state incl. .git
  ( unset GIT_TRACE GIT_DIR GIT_WORK_TREE; cd "$vault" && G rev-parse HEAD && G for-each-ref && G reflog && find . -printf '%p %s %T@\n' | sort ) 2>&1
}
write_calls_into_vault() { # WRITE git calls (not listings) resolving into the vault
  local d c rv; rv="$(realpath -m "$vault")"
  while IFS='|' read -r d c; do
    case "$d" in "$rv"|"$rv"/*) ;; *) continue ;; esac
    printf '%s\n' "$c" | grep -qE '(^| )(add|commit|push|pull|merge|checkout|fetch|reset|rebase|stash|clone|init|worktree (add|remove))( |$)' && printf '%s|%s\n' "$d" "$c"
  done < "$gl"
}
# runbad LABEL SETUP WANT-RC MODE PATTERN: guarded run, then mutant run, each on a fresh case
runbad() {
  local label="$1" setup="$2" want="${3:-64}" mode="${4:-}" pat="${5:-.}" before after ev rc
  fresh "g-$label"; "$setup"; [ "$mode" = nobin ] && unset EXPLOREFIRST_MCPHOST_BIN
  before="$(snap)"
  "$RUNNER" >"$cdir/out" 2>"$cdir/err" </dev/null; rc=$?
  after="$(snap)"
  assert_eq "$rc" "$want" "guarded: $label exit"
  assert_eq "$([ "$before" = "$after" ] && echo same)" "same" "guarded: $label vault snapshot unchanged"
  assert_eq "$(write_calls_into_vault | wc -l)" "0" "guarded: $label no git write call resolved into the vault"
  if [ "$want" = 64 ]; then
    assert_contains "$(cat "$cdir/err")" "resolves to the Notes vault" "guarded: $label refusal on stderr"
    assert_eq "$(cat "$cdir/journal.log" 2>/dev/null | grep -c 'Notes vault')" "0" "guarded: $label refusal not logged to a file"
  fi
  fresh "m-$label"; "$setup"; [ "$mode" = nobin ] && unset EXPLOREFIRST_MCPHOST_BIN
  before="$(snap)"
  "$mut/.local/bin/mcphost-explore-run.sh" >"$cdir/out" 2>"$cdir/err" </dev/null
  after="$(snap)"
  ev="$(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep '^[<>]'; write_calls_into_vault)"
  assert_eq "$([ -n "$ev" ] && printf '%s\n' "$ev" | grep -qE -- "$pat" && echo hit)" "hit" "mutant: $label wrote its own vault where expected ($pat)"
}
# runok LABEL SETUP [nobin] [check-file]: reachable success for a fixed route (non-vault target gets past the guard and lands its first guarded effect)
runok() {
  local label="$1" setup="$2" mode="${3:-}" h0 v0 rc
  fresh "ok-$label"; "$setup"; [ "$mode" = nobin ] && unset EXPLOREFIRST_MCPHOST_BIN
  h0="$(G -C "$prd" rev-parse HEAD)"; v0="$(snap)"
  "$RUNNER" >"$cdir/out" 2>"$cdir/err" </dev/null; rc=$?
  assert_eq "$rc" "0" "success: $label exit 0"
  assert_eq "$([ "$(G -C "$prd" rev-parse HEAD)" != "$h0" ] && echo yes)" "yes" "success: $label first guarded effect ran (pack commit landed)"
  assert_eq "$([ "$v0" = "$(snap)" ] && echo same)" "same" "success: $label vault untouched"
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
s_crate_env()   { G -C "$vault" tag v1.2.3; export EXPLOREFIRST_CRATE="$vault"; }
s_crate_alias() { G -C "$vault" tag v1.2.3; ln -s "$vault" "$cdir/alias"; export EXPLOREFIRST_CRATE="$cdir/alias"; }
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

s_trace_core()  { G -C "$prd" config core.worktree "$vault"; export GIT_TRACE="$vault/trace.log"; }
s_trace_legit() { export GIT_TRACE="$vault/trace.log"; }
s_marker_dangling() { local wk; wk="$(date -u -d "$EXPLOREFIRST_NOW" +%G-W%V)"; mkdir -p "$prd/evidence/mcp-host/exploration/.weeks"; ln -s "$vault/new-marker" "$prd/evidence/mcp-host/exploration/.weeks/$wk"; }
s_workrun_link() { mkdir -p "$vault/er" "$EXPLOREFIRST_WORK"; ln -s "$vault/er" "$EXPLOREFIRST_WORK/explore-run"; }
s_build_wt_link() { mkdir -p "$vault/vb"; ln -s "$vault/vb" "$home/.cache/vibeloop-build"; }
s_build_target_vault() { export BUILD_TARGET_ROOT="$vault/targets"; }
s_objects_link() { cp -a "$prd/.git/objects/." "$vault/.git/objects/"; rm -rf "$prd/.git/objects"; ln -s "$vault/.git/objects" "$prd/.git/objects"; }
s_branch_remote_path() { pushsetup; G -C "$prd" config branch.side.remote "$vault"; unset EXPLOREFIRST_NO_PUSH; }
s_insteadof()   { pushsetup; G -C "$prd" config "url.$vault.insteadOf" "vlt:"; G -C "$prd" remote set-url origin "vlt:"; unset EXPLOREFIRST_NO_PUSH; }
s_pushinsteadof() { pushsetup; G -C "$prd" config "url.$vault.pushInsteadOf" "vlt:"; G -C "$prd" remote set-url origin "vlt:"; unset EXPLOREFIRST_NO_PUSH; }
s_push_file_pct() { pushsetup; G -C "$prd" remote set-url origin "file://${vault// /%20}"; unset EXPLOREFIRST_NO_PUSH; }
s_ro_remote()   { pushsetup; G -C "$prd" remote add ro "$vault"; unset EXPLOREFIRST_NO_PUSH; }
# success-route setups (external destinations of the same shape)
o_trace()   { export GIT_TRACE="$cdir/trace.log"; }
o_ledger()  { mkdir -p "$cdir/extvl"; rm -rf "$prd/vibeloop"; ln -s "$cdir/extvl" "$prd/vibeloop"; }
o_marker()  { local wk; wk="$(date -u -d "$EXPLOREFIRST_NOW" +%G-W%V)"; mkdir -p "$prd/evidence/mcp-host/exploration/.weeks"; ln -s "$cdir/ext-marker" "$prd/evidence/mcp-host/exploration/.weeks/$wk"; }
o_workrun() { mkdir -p "$cdir/extrun" "$EXPLOREFIRST_WORK"; ln -s "$cdir/extrun" "$EXPLOREFIRST_WORK/explore-run"; }
o_build()   { :; }
o_objects() { cp -a "$prd/.git/objects" "$cdir/extobj"; rm -rf "$prd/.git/objects"; ln -s "$cdir/extobj" "$prd/.git/objects"; }
o_push()    { pushsetup; unset EXPLOREFIRST_NO_PUSH; }

runbad prd-env          s_prd_env 64 "" 'evidence/mcp-host'
runbad prd-alias        s_prd_alias 64 "" 'evidence/mcp-host'
runbad prd-dotdot       s_prd_dotdot 64 "" 'evidence/mcp-host'
runbad prd-subdir       s_prd_subdir 64 "" 'sub/evidence'
runbad prd-nonexist-alias s_prd_nonexist_alias 64 "" 'new/deeper'
runbad crate-env        s_crate_env 64 nobin 'worktree'
runbad crate-alias      s_crate_alias 64 nobin 'worktree'
runbad worktree         s_worktree 64 "" '\.git/'
runbad core-worktree    s_core_worktree 64 "" 'incoming.txt'
runbad gitdir-in-vault  s_gitdir_in_vault 64 "" 'modules/aux'
runbad physical-vault   s_physical_vault 64 "" 'evidence/mcp-host'
runbad summa-vault      s_summa_vault 64 "" 'evidence/mcp-host'
runbad evidence-link    s_evidence_link 64 "" 'ev/mcp-host'
runbad ledger-link      s_ledger_link 64 "" 'vl/exploration-ledger'
runbad dream-link       s_dream_link 64 "" 'nt/dream-log'
runbad tmpdir-vault     s_tmpdir_vault 64 "" 'mcphost-explore-(work|data)'
runbad log-vault        s_log_vault 64 "" 'existing.log'
runbad trace-core       s_trace_core 64 "" 'trace.log'
runbad marker-dangling  s_marker_dangling 64 "" 'new-marker'
runbad workrun-link     s_workrun_link 64 "" ' ./er/'
runbad build-wt-link    s_build_wt_link 64 nobin 'vb/mcphost'
runbad build-target-vault s_build_target_vault 64 nobin 'targets/vibeloop-build'
runbad objects-link     s_objects_link 64 "" '\.git/objects'
runbad push-url         s_push_url 64 "" 'refs/heads/side'
runbad push-pushurl     s_push_pushurl 64 "" 'refs/heads/side'
runbad push-file        s_push_file 64 "" 'refs/heads/side'
runbad push-relative    s_push_rel 64 "" 'refs/heads/side'
runbad push-remote-name s_push_remote 64 "" 'refs/heads/side'
runbad branch-remote-path s_branch_remote_path 64 "" 'refs/heads/side'
runbad insteadof        s_insteadof 64 "" 'refs/heads/side'
runbad pushinsteadof    s_pushinsteadof 64 "" 'refs/heads/side'
runbad "sp ace push-url"   s_push_url 64 "" 'refs/heads/side'
runbad "sp ace push-pushurl" s_push_pushurl 64 "" 'refs/heads/side'
runbad "sp ace file-pct"   s_push_file_pct 64 "" 'refs/heads/side'
# GIT_WORK_TREE / GIT_TRACE alone: neutralized, so the run is legitimate and the vault stays untouched; the mutant writes the vault
runbad git-work-tree    s_git_work_tree 0 "" 'incoming.txt'
runbad trace-legit      s_trace_legit 0 "" 'trace.log'

# reachable-success control for each fixed route (external destination of the same shape)
runok trace-outside o_trace
runok ledger-symlink-external o_ledger
runok marker-symlink-external o_marker
runok workrun-symlink-external o_workrun
runok build-dirs-external o_build nobin
assert_eq "$([ -x "$cdir/targets/vibeloop-build-1.2.3/release/mcphost" ] && echo built)" "built" "success: build-dirs-external reached the release build step"
runok objects-symlink-external o_objects
runok push-nonvault-remote o_push
assert_eq "$(G -C "$up" rev-parse side 2>/dev/null)" "$(G -C "$prd" rev-parse HEAD)" "success: push reached the non-vault remote"
runok "sp ace push-nonvault" o_push
runok ro-remote-names-vault s_ro_remote
assert_eq "$(G -C "$up" rev-parse side 2>/dev/null)" "$(G -C "$prd" rev-parse HEAD)" "success: ro-remote case still pushed to its real remote"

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
