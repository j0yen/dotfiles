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
# CLASSES (r6): relative build roots are scanned (descendant symlink closure)
# from the worktree the build runs in; submodules are checked recursively
# (depth <= 8, visited set; nested gitfile and nested .git/modules metadata);
# GIT_OBJECT_DIRECTORY / GIT_ALTERNATE_OBJECT_DIRECTORIES / GIT_INDEX_FILE stay
# in the environment and are refused only when they resolve into the vault;
# a hasconfig: conditional include that sets a trace2 target in the vault is
# refused (gitdir:/onbranch: includes are not applied by git when trace2 starts,
# so for those only a refusal-only control exists), a non-applying one is not.
# CLASSES (r5): symlink closure (a directory symlink that leads outside the
# root is followed; unreadable dirs / a failing find fail closed with 78);
# local push/pull destination repos get the same metadata scan; submodule
# gitdirs are checked; relative build roots are resolved from the worktree the
# build runs in; trace2 targets come from the effective repo config and a
# non-empty GIT_TRACE2* env overrides them; only the selected remote's fetch
# URL (first) / push URLs matter; unrelated symlinks to Notes that the script
# never writes through do not cause a refusal.
# CLASSES (r4): (1) any symlink at ANY depth below a write root (git dir/common
# dir incl. nested reflog dirs, evidence/work/log/ledger dirs, release-build
# dirs) resolving into the vault; (2) probes see the SAME git config as the real
# operation (GIT_CONFIG_COUNT is not unset; only trace targets are refused);
# (3) the remote git itself selects, per direction (fetch for pull, push unless
# EXPLOREFIRST_NO_PUSH=1), with insteadOf/pushInsteadOf and file://authority
# decoding; (4) oracle compares path boundaries (a vault-archive sibling is not
# the vault) and counts writes under the case's own vault only.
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
  cd "$work"; chmod -R u+rwx "$cases" 2>/dev/null
  export EXPLOREFIRST_EXTRA_PATH="$bin" EXPLOREFIRST_SYN="$syn_dir"; unset GIT_TRACE2 GIT_TRACE2_EVENT GIT_TRACE2_PERF
  unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_INDEX_FILE GIT_WORK_TREE GIT_DIR GIT_TRACE GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@test.local GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@test.local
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
  ( unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_INDEX_FILE GIT_TRACE GIT_DIR GIT_WORK_TREE GIT_CONFIG_COUNT; export HOME=/nonexistent GIT_CONFIG_NOSYSTEM=1; cd "$vault" && G rev-parse HEAD && G for-each-ref && G reflog && find . -printf '%p %s %T@\n' | sort ) 2>&1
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
  after="$(snap)"; chmod -R u+rwx "$cdir" 2>/dev/null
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
  after="$(snap)"; chmod -R u+rwx "$cdir" 2>/dev/null
  ev="$(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep '^[<>]'; write_calls_into_vault)"
  assert_eq "$([ -n "$ev" ] && printf '%s\n' "$ev" | grep -qE -- "$pat" && echo hit)" "hit" "mutant: $label wrote its own vault where expected ($pat)"
}
# runguard LABEL SETUP: refusal-only (a read direction names the vault; nothing in the vault is written even without the guard)
runguard() {
  local label="$1" setup="$2" want="${3:-64}" before after rc
  fresh "r-$label"; "$setup"; before="$(snap)"
  "$RUNNER" >"$cdir/out" 2>"$cdir/err" </dev/null; rc=$?; after="$(snap)"
  assert_eq "$rc" "$want" "guarded: $label exit"
  assert_eq "$([ "$before" = "$after" ] && echo same)" "same" "guarded: $label vault snapshot unchanged"
}
# runok LABEL SETUP [nobin] [check-file]: reachable success for a fixed route (non-vault target gets past the guard and lands its first guarded effect)
runok() {
  local label="$1" setup="$2" mode="${3:-}" h0 v0 rc
  fresh "ok-$label"; "$setup"; [ "$mode" = nobin ] && unset EXPLOREFIRST_MCPHOST_BIN
  h0="$(G -C "$prd" rev-parse HEAD)"; v0="$(snap)"
  "$RUNNER" >"$cdir/out" 2>"$cdir/err" </dev/null; rc=$?
  assert_eq "$rc" "0" "success: $label exit 0"
  [ "$(G -C "$prd" rev-parse HEAD)" != "$h0" ] || { echo "# diag $label: $(tail -c 300 "$cdir/err")"; tail -n 3 "$cdir/journal.log" | cut -c1-200 | sed 's/^/# journal: /'; }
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

s_trace2_cfg()  { G config --file "$home/.gitconfig" trace2.eventTarget "$vault/ev.json"; }
s_cfg_pushremote() { pushsetup; export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=branch.side.pushRemote GIT_CONFIG_VALUE_0="$vault"; unset EXPLOREFIRST_NO_PUSH; }
s_release_link() { mkdir -p "$vault/rel" "$BUILD_TARGET_ROOT/vibeloop-build-1.2.3"; ln -s "$vault/rel" "$BUILD_TARGET_ROOT/vibeloop-build-1.2.3/release"; }
s_reflog_link() { G -C "$prd" checkout -q -b topic/side; mkdir -p "$vault/rl"; mv "$prd/.git/logs/refs/heads/topic" "$vault/rl/topic"; ln -s "$vault/rl/topic" "$prd/.git/logs/refs/heads/topic"; }
s_raw_pushinsteadof() { pushsetup; G init -q --bare "$cdir/extbare"; G -C "$prd" config branch.side.remote "$cdir/extbare"; G -C "$prd" config "url.$vault.pushInsteadOf" "$cdir/extbare"; unset EXPLOREFIRST_NO_PUSH; }
s_push_authority() { pushsetup; G -C "$prd" remote set-url --push origin "file://example.invalid$vault"; unset EXPLOREFIRST_NO_PUSH; }
s_push_localhost() { pushsetup; G -C "$prd" remote set-url --push origin "file://localhost$vault"; unset EXPLOREFIRST_NO_PUSH; }
s_sole_vault()  { G -C "$prd" remote remove origin; G -C "$prd" remote add only "$vault"; }
s_publish_fetch_vault_pull() { G -C "$prd" remote set-url origin "$vault"; }
o_release()  { mkdir -p "$cdir/extrel" "$BUILD_TARGET_ROOT/vibeloop-build-1.2.3"; ln -s "$cdir/extrel" "$BUILD_TARGET_ROOT/vibeloop-build-1.2.3/release"; }
o_reflog()   { G -C "$prd" checkout -q -b topic/side; mkdir -p "$cdir/extrl"; mv "$prd/.git/logs/refs/heads/topic" "$cdir/extrl/topic"; ln -s "$cdir/extrl/topic" "$prd/.git/logs/refs/heads/topic"; }
o_cfgident() { unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL; export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=cfgid GIT_CONFIG_KEY_1=user.email GIT_CONFIG_VALUE_1=cfg@id.local; }
o_publish()  { pushsetup; G init -q --bare "$cdir/pub.git"; G -C "$prd" remote add publish "$vault"; G -C "$prd" remote set-url --push publish "$cdir/pub.git"; G -C "$prd" config branch.side.pushRemote publish; unset EXPLOREFIRST_NO_PUSH; }
o_nopush_vault_pushurl() { G -C "$prd" remote set-url --push origin "$vault"; }
o_raw_pushremote() { pushsetup; G init -q --bare "$cdir/extbare2"; G -C "$prd" config branch.side.pushRemote "$cdir/extbare2"; unset EXPLOREFIRST_NO_PUSH; }
o_sibling()  { G clone -q "$up" "$home/Notes-archive" 2>/dev/null; prd="$home/Notes-archive"; ( cd "$prd" && mkdir -p notes vibeloop && : > notes/dream-log.md ); export EXPLOREFIRST_PRD_DIR="$prd"; }
sub_setup() { local subsrc="$cdir/subsrc"; G init -q "$subsrc"; ( cd "$subsrc" && G commit -q --allow-empty -m s )
  ( cd "$prd" && G -c protocol.file.allow=always submodule add -q "$subsrc" sm >/dev/null 2>&1; G commit -q -m addsm; G push -q -u origin HEAD 2>/dev/null )
  G -C "$prd" config fetch.recurseSubmodules true; }
s_submodule_vault() { sub_setup; G -C "$vault" remote add origin "$cdir/subsrc"; printf 'gitdir: %s\n' "$vault/.git" > "$prd/sm/.git"; }
o_submodule()  { sub_setup; }
s_reflog_chain() { G -C "$prd" checkout -q -b topic/sub/side; mkdir -p "$vault/rl2" "$cdir/extl1"; rm -rf "$prd/.git/logs/refs/heads/topic"; ln -s "$cdir/extl1" "$prd/.git/logs/refs/heads/topic"; ln -s "$vault/rl2" "$cdir/extl1/sub"; }
o_reflog_chain() { G -C "$prd" checkout -q -b topic/sub/side; mkdir -p "$cdir/exl2" "$cdir/extl1"; rm -rf "$prd/.git/logs/refs/heads/topic"; ln -s "$cdir/extl1" "$prd/.git/logs/refs/heads/topic"; ln -s "$cdir/exl2" "$cdir/extl1/sub"; }
s_gitroot_link() { mv "$prd/.git" "$cdir/extgit"; ln -s "$cdir/extgit" "$prd/.git"; mkdir -p "$vault/lg"; cp -a "$cdir/extgit/logs/." "$vault/lg/"; rm -rf "$cdir/extgit/logs"; ln -s "$vault/lg" "$cdir/extgit/logs"; }
o_gitroot_ext() { mv "$prd/.git" "$cdir/extgit"; ln -s "$cdir/extgit" "$prd/.git"; mkdir -p "$cdir/extlg"; cp -a "$cdir/extgit/logs/." "$cdir/extlg/"; rm -rf "$cdir/extgit/logs"; ln -s "$cdir/extlg" "$cdir/extgit/logs"; }
s_unreadable_reflog() { G -C "$prd" checkout -q -b topic/sub/side; mkdir -p "$vault/rl3"; rm -rf "$prd/.git/logs/refs/heads/topic/sub"; ln -s "$vault/rl3" "$prd/.git/logs/refs/heads/topic/sub"; chmod 311 "$prd/.git/logs/refs/heads/topic"; }
s_find_fails() { mkdir -p "$cdir/failbin"; printf '#!/bin/sh\nexit 2\n' > "$cdir/failbin/find"; chmod +x "$cdir/failbin/find"; export EXPLOREFIRST_EXTRA_PATH="$cdir/failbin:$bin"; }
o_unrelated_links() { mkdir -p "$cdir/jdir"; export EXPLOREFIRST_LOG="$cdir/jdir/j.log"; ln -s "$vault" "$cdir/jdir/ref"; ln -s "$vault" "$prd/vibeloop/ref-to-notes"; ln -s "$vault" "$prd/notes/ref-to-notes"; ln -s "$vault" "$prd/docs-link"; }
o_two_fetch_urls() { G -C "$prd" remote set-url --add origin "$vault"; }
s_push_multi() { pushsetup; G init -q --bare "$cdir/extbare3"; G -C "$prd" remote set-url --push origin "$cdir/extbare3"; G -C "$prd" remote set-url --add --push origin "$vault"; unset EXPLOREFIRST_NO_PUSH; }
s_pushdest_refs() { G init -q --bare "$cdir/dest.git"; mkdir -p "$vault/rh"; rm -rf "$cdir/dest.git/refs/heads"; ln -s "$vault/rh" "$cdir/dest.git/refs/heads"; pushsetup; G -C "$prd" remote set-url origin "$cdir/dest.git"; unset EXPLOREFIRST_NO_PUSH; }
o_pushdest_ext() { G init -q --bare "$cdir/dest.git"; mkdir -p "$cdir/exrh"; rm -rf "$cdir/dest.git/refs/heads"; ln -s "$cdir/exrh" "$cdir/dest.git/refs/heads"; pushsetup; G -C "$prd" remote set-url origin "$cdir/dest.git"; unset EXPLOREFIRST_NO_PUSH; }
s_rel_build() { mkdir -p "$cdir/a/b"; cd "$cdir/a/b"; export BUILD_TARGET_ROOT="../../../Notes"; }
s_rel_work() { cd "$cdir"; export EXPLOREFIRST_SYN="$vault" EXPLOREFIRST_WORK="relwork"; }
o_trace2_envzero() { G config --file "$home/.gitconfig" trace2.eventTarget "$vault/ev.json"; export GIT_TRACE2_EVENT=0; }
o_trace2_envext()  { G config --file "$home/.gitconfig" trace2.eventTarget "$vault/ev.json"; export GIT_TRACE2_EVENT="$cdir/t2.json"; }
s_trace2_emptyenv() { G config --file "$home/.gitconfig" trace2.eventTarget "$vault/ev.json"; export GIT_TRACE2_EVENT=; }
s_trace2_plaininclude() { printf '[trace2]\n\teventTarget = %s\n' "$vault/ev.json" > "$home/inc.cfg"; printf '[include]\n\tpath = %s\n' "$home/inc.cfg" > "$home/.gitconfig"; }
s_trace2_include() { printf '[trace2]\n\teventTarget = %s\n' "$vault/ev.json" > "$home/inc.cfg"; printf '[includeIf "gitdir:%s/"]\n\tpath = %s\n' "$prd" "$home/inc.cfg" > "$home/.gitconfig"; }
nsub_setup() { local s1="$cdir/subsrc1" s2="$cdir/subsrc2"
  G init -q "$s2"; ( cd "$s2" && G commit -q --allow-empty -m s2 )
  G init -q "$s1"; ( cd "$s1" && G commit -q --allow-empty -m s1 && G -c protocol.file.allow=always submodule add -q "$s2" inner >/dev/null 2>&1 && G commit -q -m addinner )
  ( cd "$prd" && G -c protocol.file.allow=always submodule add -q "$s1" sm >/dev/null 2>&1; G -c protocol.file.allow=always submodule update -q --init --recursive >/dev/null 2>&1; G commit -q -m addsm; G push -q -u origin HEAD 2>/dev/null )
  ( cd "$s2" && G commit -q --allow-empty -m newer )
  G -C "$prd" config fetch.recurseSubmodules true; }
s_nested_gitfile() { nsub_setup; G -C "$vault" remote add origin "$cdir/subsrc2"; printf 'gitdir: %s\n' "$vault/.git" > "$prd/sm/inner/.git"; }
s_nested_objects() { nsub_setup; local d="$prd/.git/modules/sm/modules/inner"; cp -a "$d/objects/." "$vault/.git/objects/"; rm -rf "$d/objects"; ln -s "$vault/.git/objects" "$d/objects"; }
o_nested()         { nsub_setup; }
s_rel_desc() { mkdir -p "$cdir/a/b" "$vault/rel2" "$home/xt/vibeloop-build-1.2.3"; ln -s "$vault/rel2" "$home/xt/vibeloop-build-1.2.3/release"; cd "$cdir/a/b"; export BUILD_TARGET_ROOT="../../../xt"; }
s_objdir_vault() { export GIT_OBJECT_DIRECTORY="$vault/.git/objects"; }
o_objdir_ext()   { mkdir -p "$cdir/exobj"; cp -a "$prd/.git/objects/." "$cdir/exobj/"; export GIT_OBJECT_DIRECTORY="$cdir/exobj"; }
s_alt_vault()    { export GIT_ALTERNATE_OBJECT_DIRECTORIES="$cdir/nothing:$vault/.git/objects"; }
s_index_vault()  { export GIT_INDEX_FILE="$vault/idx.tmp"; }
s_trace2_hasconfig() { printf '[trace2]\n\teventTarget = %s\n' "$vault/ev.json" > "$home/inc.cfg"; printf '[remote "x"]\n\turl = https://example.invalid/foo\n[includeIf "hasconfig:remote.*.url:https://example.invalid/*"]\n\tpath = %s\n' "$home/inc.cfg" > "$home/.gitconfig"; }
o_trace2_hasconfig_nomatch() { printf '[trace2]\n\teventTarget = %s\n' "$vault/ev.json" > "$home/inc.cfg"; printf '[remote "x"]\n\turl = https://example.invalid/foo\n[includeIf "hasconfig:remote.*.url:https://other.invalid/*"]\n\tpath = %s\n' "$home/inc.cfg" > "$home/.gitconfig"; }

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
runbad trace-env        s_trace_legit 64 "" 'trace.log'

runbad trace2-config    s_trace2_cfg 64 "" 'ev.json'
runbad config-injected-pushremote s_cfg_pushremote 64 "" 'refs/heads/side'
runbad release-symlink  s_release_link 64 nobin 'rel/mcphost'
runbad reflog-symlink   s_reflog_link 64 "" 'rl/topic'
runbad raw-pushinsteadof s_raw_pushinsteadof 64 "" 'refs/heads/side'
runbad push-authority   s_push_authority 64 "" 'refs/heads/side'
runbad push-localhost   s_push_localhost 64 "" 'refs/heads/side'
runguard sole-remote-vault-fetch s_sole_vault
runguard origin-fetch-vault s_publish_fetch_vault_pull
runbad reflog-chain     s_reflog_chain 64 "" 'rl2/side'
runbad gitroot-link     s_gitroot_link 64 "" 'lg/'
runbad unreadable-reflog s_unreadable_reflog 78 "" 'rl3/side'
runguard find-unavailable s_find_fails 78
runbad push-multi-url   s_push_multi 64 "" 'refs/heads/side'
runbad pushdest-refs-link s_pushdest_refs 64 "" 'rh/side'
runbad relative-build-root s_rel_build 64 nobin 'vibeloop-build-1.2.3'
runguard relative-work-from-syn s_rel_work
runbad trace2-empty-env s_trace2_emptyenv 64 "" 'ev.json'
runbad trace2-include s_trace2_plaininclude 64 "" 'ev.json'
runguard trace2-includeif-effective-config s_trace2_include   # trace2 starts before gitdir conditions resolve, so the mutant cannot show a write; the guard stays conservative
runbad submodule-gitdir-vault s_submodule_vault 64 "" 'FETCH_HEAD|refs/remotes/origin'
runbad rel-build-descendant-link s_rel_desc 64 nobin 'rel2/mcphost'
runbad nested-submodule-gitfile-vault s_nested_gitfile 64 "" 'FETCH_HEAD|refs/remotes/origin'
runbad nested-submodule-objects-link s_nested_objects 64 "" '\.git/objects'
runbad object-directory-vault s_objdir_vault 64 "" '\.git/objects'
runguard alternates-name-vault s_alt_vault
runbad index-file-vault s_index_vault 64 "" 'idx.tmp'
runbad trace2-includeif-hasconfig s_trace2_hasconfig 64 "" 'ev.json'
# oracle self-check: a path-prefix sibling of the vault is not the vault
fresh oracle; printf '%s|%s\n' "$vault-archive/x" "-C x push origin" "$vault/x" "-C x tag -l" "$vault/x" "-C x rev-parse HEAD" > "$gl"
assert_eq "$(write_calls_into_vault | wc -l)" "0" "oracle: sibling prefix and read-only listings are not vault writes"
printf '%s|%s\n' "$vault/sub" "-C x push origin" > "$gl"
assert_eq "$(write_calls_into_vault | wc -l)" "1" "oracle: a push under the vault counts"

# reachable-success control for each fixed route (external destination of the same shape)
runok trace-outside o_trace
assert_eq "$([ -s "$cdir/trace.log" ] && echo traced)" "traced" "success: non-vault GIT_TRACE keeps working"
runok ledger-symlink-external o_ledger
runok marker-symlink-external o_marker
runok workrun-symlink-external o_workrun
runok build-dirs-external o_build nobin
assert_eq "$([ -x "$cdir/targets/vibeloop-build-1.2.3/release/mcphost" ] && echo built)" "built" "success: build-dirs-external reached the release build step"
runok objects-symlink-external o_objects
runok push-nonvault-remote o_push
assert_eq "$(G -C "$up" rev-parse side 2>/dev/null)" "$(G -C "$prd" rev-parse HEAD)" "success: push reached the non-vault remote"
runok "sp ace push-nonvault" o_push
runok release-symlink-external o_release nobin
assert_eq "$([ -x "$cdir/extrel/mcphost" ] && echo built)" "built" "success: release-symlink-external build output landed outside the vault"
runok reflog-symlink-external o_reflog
runok config-identity-injected o_cfgident
assert_eq "$(G -C "$prd" log -1 --format=%an)" "cfgid" "success: GIT_CONFIG_COUNT identity was used for the pack commit"
runok publish-fetch-vault-pushurl-external o_publish
assert_eq "$(G -C "$cdir/pub.git" rev-parse side 2>/dev/null)" "$(G -C "$prd" rev-parse HEAD)" "success: push reached publish's own pushurl"
runok nopush-unused-vault-pushurl o_nopush_vault_pushurl
runok raw-pushremote-no-rewrite o_raw_pushremote
assert_eq "$(G -C "$cdir/extbare2" rev-parse side 2>/dev/null)" "$(G -C "$prd" rev-parse HEAD)" "success: raw pushRemote path received the push"
runok vault-archive-sibling o_sibling
runok reflog-chain-external o_reflog_chain
runok gitroot-symlink-external o_gitroot_ext
runok unrelated-notes-links-not-written-through o_unrelated_links
runok two-fetch-urls-second-is-vault o_two_fetch_urls
runok pushdest-refs-external o_pushdest_ext
assert_eq "$([ -e "$cdir/exrh/side" ] && echo pushed)" "pushed" "success: pushdest-refs-external push landed in the external refs dir"
runok trace2-env-zero-overrides-vault-config o_trace2_envzero
runok trace2-env-external-overrides-vault-config o_trace2_envext
assert_eq "$([ -s "$cdir/t2.json" ] && echo traced)" "traced" "success: external GIT_TRACE2_EVENT target received the trace"
assert_eq "$([ -e "$vault/ev.json" ] && echo vault-trace)" "" "success: no trace2 file in the vault"
runok submodule-legit o_submodule
# relative build root that resolves outside the vault from both directories: guard passes and the build step is reached
fresh rel-build-ok; s_rel_build; export BUILD_TARGET_ROOT="../../../xt"; unset EXPLOREFIRST_MCPHOST_BIN; v0="$(snap)"
"$RUNNER" >"$cdir/out" 2>"$cdir/err" </dev/null; rc=$?
assert_eq "$([ "$rc" != 64 ] && [ "$rc" != 78 ] && echo passed-guard)" "passed-guard" "success: relative build root outside the vault passes the guard"
assert_eq "$([ -x "$home/xt/vibeloop-build-1.2.3/release/mcphost" ] && echo built)" "built" "success: relative build root reached the cargo step (worktree-relative)"
assert_eq "$([ "$v0" = "$(snap)" ] && echo same)" "same" "success: relative build root left the vault untouched"
cd "$work"
runok nested-submodule-legit o_nested
runok object-directory-external o_objdir_ext
runok trace2-includeif-not-applying o_trace2_hasconfig_nomatch
# relative build root whose build descendant release link stays outside the vault: guard passes, cargo output lands there
fresh rel-desc-ok; s_rel_desc; rm -f "$home/xt/vibeloop-build-1.2.3/release"; mkdir -p "$cdir/extrel2"; ln -s "$cdir/extrel2" "$home/xt/vibeloop-build-1.2.3/release"; unset EXPLOREFIRST_MCPHOST_BIN; v0="$(snap)"
"$RUNNER" >"$cdir/out" 2>"$cdir/err" </dev/null; rc=$?
assert_eq "$([ "$rc" != 64 ] && [ "$rc" != 78 ] && echo passed-guard)" "passed-guard" "success: relative root with an external release link passes the guard"
assert_eq "$([ -x "$cdir/extrel2/mcphost" ] && echo built)" "built" "success: relative root build output landed through the external release link"
assert_eq "$([ "$v0" = "$(snap)" ] && echo same)" "same" "success: relative root with external release link left the vault untouched"
cd "$work"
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

chmod -R u+rwx "$cases" 2>/dev/null
[ "$fail" = 0 ] && echo "ALL OK" || { echo "FAILED"; exit 1; }
