#!/usr/bin/env bash
# tests/vibeloop-measure-notes-guard.test.sh — A1296 Notes safety for vibeloop-measure.sh.
# The script must refuse (exit 78, message on stderr only, no write of any kind first) when a
# git target or any derived write root resolves to the Notes vault. Every bad case runs twice
# on a FRESH throwaway HOME: against the real script (must refuse, vault byte-identical, no
# write call aimed at the vault) and against a MUTANT with the guard block stripped (must
# actually write into THAT case's own vault: filesystem change or a recorded write call whose
# resolved dir/top-level/common-dir is the vault). The git stub records the resolved
# destination of every call. Non-vault runs must reach their first effect (git pull) unchanged.
#
# ACCEPTED LIMITS (not covered, by design; scope is the demonstrated routes only):
#  - bind-mount aliases of a vault subtree: need privilege; realpath cannot see them.
#  - hardlinked ledger/evidence files: a hardlink has no path relation to the vault.
#  - check-versus-use races: a path swapped after the guard decides is not re-checked.
#  - network/scp-style remotes whose host is this machine (host:/path); only local paths and
#    file:// push URLs are resolved.
#  - GIT_CONFIG_GLOBAL/system config injecting a pushurl/core.worktree is only caught through
#    the resolved work-tree and push-URL checks, not by auditing config sources.
#  - mcphost-explore-run.sh (a different script, outside this PR's one-file scope) is not
#    changed; the same push-destination check should be applied there separately.
#  - fetch/pull remotes are NOT checked: they only read their source (a vault-origin CRATE clone is legitimate);
#    only the push destination of PRD_DIR is. The script always pushes PRD_DIR, so no skip condition exists.
#  - symlink scan is bounded to 60s per tree and refuses an unverified tree on timeout (fail closed).
#  - trace2 config targets cannot be neutralised with -c; probes use env GIT_TRACE2*=0, real runs keep their env.
#  - local push destinations (observed on git 2.53 with real pushes): ~ and ~user are expanded for plain paths only (HOME of the process, else
#    passwd); file://~, /~ and host:~ are not; git uses P when it is a repository (bare or with .git), else P.git, and never creates a missing
#    one. The guard encodes exactly that; ~user for a real passwd user is not exercised (cannot point a passwd entry at a scratch vault).
#  - recursive pushes (observed on git 2.53): a superproject pushing to a NAMED remote makes each submodule push to its remote of the same
#    name (own pushRemote/pushDefault ignored, none = no push); with a raw URL the submodule uses its own default selection. GIT_TRACE and
#    trace2 targets are files only when ABSOLUTE (a relative value is ignored by git). trace2 config precedence is by key existence per scope.
#  - DESIGN DECISION: any destination-bearing config value (remote.*.url/pushurl/push, url.*.insteadOf/pushInsteadOf, branch.*.remote/pushRemote/merge,
#    remote.pushDefault, push.default, submodule.*.url) containing a newline or CR is refused (fail closed): no value can be split into destinations.
#  - ANY configured remote.<r>.push refspec counts as able to write (its source may be created by the script's own commit; fail closed).
#  - the complete check is re-run right after the script's own pull/fetch (RECHECK block), and again after the tag checkout
#    (worktree add) and before the target removal / cargo build: the script shadows build_tag_worktree with the same steps plus that check.
#  - r16: identity = dev:inode of the path and of EVERY existing ancestor vs the vault roots (any alias spelling); a followed metadata directory link whose target CONTAINS a vault is refused (ref/branch names pick the child). Local push selection follows git enter_repo: P/.git, P, P.git/.git, P.git, first VALID git dir (HEAD+objects+refs, gitfile, commondir).
#  - remote.<r>.mirror=true makes a plain push write every ref even with push.default=nothing (git 2.53): counted as able to write.
#  - url rewriting: verified on git 2.53 (real pushes in a scratch repo): pushInsteadOf on the original URL is final, else insteadOf on the
#    original URL; a result is never rewritten again, so the guard models exactly one rewrite and a stage:-style chain cannot reach a vault.
#  - trace2 targets: git reads them at startup from system+global config only (unconditional includes followed, includeIf
#    NOT applied: no repository exists yet; repo-local config is not read) - verified on git 2.53; the guard mirrors exactly that
#    view, so an includeIf-gated target is not a route here and is not refused (a future git that evaluates it would need a re-check).
#  - GIT_ALTERNATE_OBJECT_DIRECTORIES is a read-only source: kept and not refused; GIT_OBJECT_DIRECTORY (written to) is refused
#    when it resolves into a vault.
#  - git ignores trace2 targets injected through GIT_CONFIG_COUNT (verified), so only file-based trace2 config is a route.
#  - the guard changes NO environment of the real operations (no unset/export). GIT_DIR, GIT_WORK_TREE, GIT_COMMON_DIR, GIT_INDEX_FILE,
#    GIT_OBJECT_DIRECTORY and trace targets are resolved and refused only when they resolve into a vault; the guard's probes alone get
#    a private env (env -u / VAR=) per command.
#  - a submodule whose work tree is redirected into the vault (core.worktree) is refused by identity, but git 2.53 did not write through
#    that redirect in the stubbed recursive pull, so that case is guard-side only.
#  - read-only file symlinks into the vault under .git/info/exclude, info/attributes, hooks/<name> and description are allowed (git never writes
#    them in these verbs; config is NOT: git writes it through a symlink, verified);
#    a file symlink anywhere else in the metadata (logs, refs, objects, FETCH_HEAD ...) and any directory symlink is refused.
#  - the symlink closure covers the git dirs (+ submodule and push-destination git dirs) and the build/evidence/work dirs,
#    not the whole work trees: a symlink to the vault elsewhere in a work tree is a reference, not a write route.
#  - fetch/pull sources are never write targets, so a local fetch URL is not closed over.
#  - EVD/LATEST symlinked into the vault: only the guard side is tested (the write needs a fully
#    successful measure run, not reproducible with stubs).
#  - paths created later under an already-checked root with a name the guard cannot know (e.g. the
#    per-run evidence directory names) are covered through their checked parent only.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/vm-notes-guard.XXXXXX")"; trap 'rm -rf -- "${T:?}"' EXIT
pass=0; total=0
ok() { total=$((total+1)); if eval "$1"; then pass=$((pass+1)); echo "ok - $2"; else echo "NOT OK - $2"; fi; }
GI=(-c user.name=t -c user.email=t@t)
mkrepo() { mkdir -p "$1/vibeloop"; git -C "$1" init -q -b main; git -C "$1" config user.name t; git -C "$1" config user.email t@t
  echo x > "$1/f"; : > "$1/vibeloop/.keep"; git -C "$1" add f vibeloop/.keep; git -C "$1" commit -q -m init; }
# snap <dir>: every entry with type/link target and content hash, INCLUDING all git metadata, plus HEAD/refs/reflog
snap() { { git -C "$1" rev-parse HEAD; git -C "$1" for-each-ref; git -C "$1" reflog
  (cd "$1" && find . -printf '%p %y %l\n' | sort; find . -type f -exec sha256sum {} + | sort); } 2>&1; }
# fp <path>: content fingerprint of a file/dir/absent path (for expected-write checks)
fp() { if [ -f "$1" ]; then sha256sum < "$1"; elif [ -e "$1" ]; then echo dir; else echo none; fi; }

setup_home() { # $1=case name; sets H, CALLS, VAULT, CASE, ENVARGS=(), XP/XV/XR=()
  CASE="$1"; rm -rf -- "${T:?}/${1:?}"; H="$T/$1/home"; mkdir -p "$H/.local/bin" "$H/brain/journal" "$H/.config/vibeloop" "$H/repos/mcphost-deploy" "$H/work"
  mkrepo "$H/Notes"; mkrepo "$H/Documents/PRDs"; mkrepo "$H/wintermute/mcphost"; mkrepo "$H/repos/synthorg"
  VAULT="$H/Notes"; ENVARGS=(); XP=(); XV=(); XR=(); XD=(); XM=(); XC=(); GO=0; PULLOK=0; CALLS="$T/$1/git-calls"; MK="$T/$1/mkdirs"; : > "$CALLS"; : > "$MK"
  cat > "$H/.local/bin/git" <<STUB
#!/usr/bin/env bash
a=("\$@"); d=.; v=
while [ \${#a[@]} -gt 0 ]; do case "\${a[0]}" in -C) d="\${a[1]}"; a=("\${a[@]:2}");; -*) a=("\${a[@]:1}");; *) v="\${a[0]}"; break;; esac; done
rp=\$(cd "\$d" 2>/dev/null && pwd -P); c=\$(/usr/bin/git -C "\$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
t=\$(/usr/bin/git -C "\$d" rev-parse --show-toplevel 2>/dev/null)
echo "\$v|\$rp|\$c|\$t|\${GIT_WORK_TREE:-}" >> "$CALLS"; exec /usr/bin/git "\$@"
STUB
  printf '#!/usr/bin/env bash\necho "{\\"version\\":\\"1.2.3\\"}"\n' > "$H/.local/bin/curl"
  cat > "$H/.local/bin/uv" <<STUB
#!/usr/bin/env bash
if [ "\$*" = "run mcphost-deploy doctor --host mcphost-1" ] && [ -f "$H/doctor-ok" ]; then if [ -s "$H/doctor-ok" ]; then cat "$H/doctor-ok"; else echo "main=abc last_pass=abc deployed=abc drift=none"; fi; exit 0; fi
if [ "\$1 \$2" = "run synthorg" ]; then o=; pv=; for a in "\$@"; do [ "\$pv" = --out ] && o="\$a"; pv="\$a"; done; [ -n "\$o" ] && { mkdir -p "\$o"; echo x > "\$o/f"; }; fi
exit 1
STUB
  printf '#!/usr/bin/env bash\nshift\nexec "$@"\n' > "$H/.local/bin/timeout"
  for c in systemctl nats; do printf '#!/usr/bin/env bash\nexit 1\n' > "$H/.local/bin/$c"; done
  printf '#!/usr/bin/env bash\nif [ "${1:-}" = build ]; then d="${CARGO_TARGET_DIR:-t}/release"; mkdir -p "$d"; printf "#!/bin/sh\\necho mcphost 0.1.0\\n" > "$d/mcphost"; chmod +x "$d/mcphost"; fi\nexit 0\n' > "$H/.local/bin/cargo"
  printf '#!/usr/bin/env bash\nfor a in "$@"; do case "$a" in -*) ;; *) echo "mkdir|$(realpath -m -- "$a")" >> "%s";; esac; done\nexec /usr/bin/mkdir "$@"\n' "$MK" > "$H/.local/bin/mkdir"
  chmod +x "$H/.local/bin/"*
}
mk_bare() { # <repo> -> bare origin $T/$CASE/origin.git holding repo's main plus one pending commit (newfile.txt)
  local O="$T/$CASE/origin.git" W="$T/$CASE/w"; git init -q --bare -b main "$O"; git -C "$1" push -q "$O" main
  git clone -q "$O" "$W"; echo new > "$W/newfile.txt"; git -C "$W" add newfile.txt; git -C "$W" "${GI[@]}" commit -q -m n; git -C "$W" push -q origin main; BARE="$O"; }
mk_origin() { mk_bare "$H/Documents/PRDs"; git -C "$H/Documents/PRDs" remote add origin "$BARE"; git -C "$H/Documents/PRDs" branch -q -u origin/main 2>/dev/null || git -C "$H/Documents/PRDs" fetch -q origin && git -C "$H/Documents/PRDs" branch -q -u origin/main; }
pushcfg() { git -C "$H/Documents/PRDs" checkout -q -b review; git -C "$H/Documents/PRDs" config push.default current; }
run() { ( cd "$H/work" && env -i HOME="$H" PATH=/usr/bin:/bin TERM=dumb "${ENVARGS[@]}" bash "$1" >"$T/out" 2>"$T/err" ); }
# vault_hits <calls> <vault> [verb-regex]: recorded WRITE calls (never tag -l / rev-parse / config) resolved to the vault
vault_hits() { awk -F'|' -v V="$2" -v R="${3:-^(pull|fetch|add|commit|push|worktree|checkout|merge|reset)$}" 'function inv(p){return p==V||index(p,V"/")==1} $1 ~ R && (inv($2)||inv($4)||inv($5)||$3==V"/.git"||index($3,V"/")==1){n++} END{print n+0}' "$1"; }
anywrites() { grep -cE '^(pull|fetch|add|commit|push)\|' "$CALLS"; }

REAL="$here/.local/bin/vibeloop-measure.sh"
M="$T/mutant"; mkdir -p "$M/bin" "$M/lib"; cp "$REAL" "$M/bin/"; cp "$here"/.local/lib/*.sh "$M/lib/"
sed -i '/^# >>> A1296 NOTES GUARD/,/^# <<< A1296 NOTES GUARD/{/^mkdir -p "\$WORK_EVD"$/!d}; /^# >>> A1296 NOTES RECHECK/,/^# <<< A1296 NOTES RECHECK/d; s/_nv_rc=\$?; \[ "\$_nv_rc" -eq 78 \] \&\& exit 78; //' "$M/bin/vibeloop-measure.sh"
MUT="$M/bin/vibeloop-measure.sh"
ok "grep -q 'A1296 NOTES GUARD' '$REAL' && ! grep -q 'NOTES GUARD\|_nv_' '$MUT' && grep -q '^mkdir -p \"\$WORK_EVD\"' '$MUT' && bash -n '$MUT'" "mutant built: guard stripped, WORK_EVD mkdir kept, parses"
# the oracle itself: read-only listings and unrelated writes never count; vault writes do
printf 'tag|/x/vault|/x/vault/.git|/x/vault|\nrev-parse|/x/vault|/x/vault/.git|/x/vault|\nfetch|/x/crate|/x/crate/.git|/x/crate|\npull|/x/prd|/x/prd/.git|/x/prd|\n' > "$T/syn"
ok "[ \$(vault_hits '$T/syn' /x/vault) -eq 0 ]" "oracle: tag -l / rev-parse on the vault and writes elsewhere are not vault writes"
printf 'pull|/x/vault-archive|/x/vault-archive/.git|/x/vault-archive|/x/vault-archive\nfetch|/x/vault-archive/sub|/x/vault-archive/.git|/x/vault-archive/sub|\n' > "$T/syn"
ok "[ \$(vault_hits '$T/syn' /x/vault) -eq 0 ]" "oracle: a path-prefix sibling (/x/vault-archive) is not the vault"
printf 'pull|/x/vault/sub|/x/prd/.git|/x/prd|\n' > "$T/syn"; ok "[ \$(vault_hits '$T/syn' /x/vault) -eq 1 ]" "oracle: a real descendant (/x/vault/sub) counts"
printf 'pull|/x/prd|/x/vault/.git|/x/prd|\n' > "$T/syn"; ok "[ \$(vault_hits '$T/syn' /x/vault) -eq 1 ]" "oracle: a write whose common dir is the vault counts"

# ---- known-bad cases. Each c_<n> preps the CURRENT fresh home and sets ENVARGS and its expected vault effect:
#   XP=new/changed paths  XD=paths that must disappear  XV=write verbs recorded against the vault  XR=refs created in the vault
c_env()      { ENVARGS=(DREAM_PRD_DIR="$H/Notes"); XP=("$H/Notes/vibeloop/measure-ledger.md"); }
c_symlink()  { ln -s "$H/Notes" "$H/alias"; ENVARGS=(DREAM_PRD_DIR="$H/alias/"); XP=("$H/Notes/vibeloop/measure-ledger.md"); }
c_dotdot()   { ENVARGS=(DREAM_PRD_DIR="$H/Documents/../Notes/."); XP=("$H/Notes/vibeloop/measure-ledger.md"); }
c_inside()   { mkdir -p "$H/Notes/PRDs/vibeloop"; ENVARGS=(DREAM_PRD_DIR="$H/Notes/PRDs"); XP=("$H/Notes/PRDs/vibeloop/measure-ledger.md"); }
c_insidenew(){ ENVARGS=(DREAM_PRD_DIR="$H/Notes/not/yet/there"); XP=("$H/Notes/not/yet/there/evidence/mcp-host/measure"); }
c_limprd()   { echo 'PRD_DIR=$HOME/Notes' > "$H/.config/vibeloop/limits"; XV=(pull); }  # derived ledger/evidence paths stay at the original PRDs; the final PRD_DIR is pulled
c_limcrate() { echo 'CRATE=$HOME/Notes' > "$H/.config/vibeloop/limits"; XV=(fetch); }
c_summa()    { mkrepo "$H/vault2"; VAULT="$H/vault2"; ENVARGS=(SUMMA_VAULT="$H/vault2" DREAM_PRD_DIR="$H/vault2"); XP=("$H/vault2/vibeloop/measure-ledger.md"); }
c_memsync()  { mkrepo "$H/vault3"; VAULT="$H/vault3"; ENVARGS=(MEMORY_SYNC_REPO="$H/vault3" DREAM_PRD_DIR="$H/vault3/sub"); XP=("$H/vault3/sub/evidence/mcp-host/measure"); }
c_physical() { mv "$H/Notes" "$H/phys"; ln -s "$H/phys" "$H/Notes"; VAULT="$H/phys"; ENVARGS=(DREAM_PRD_DIR="$H/phys"); XP=("$H/phys/vibeloop/measure-ledger.md"); }
c_reposnotes(){ rm -rf -- "${H:?}/Notes"; mkrepo "$H/repos/notes"; VAULT="$H/repos/notes"; ENVARGS=(DREAM_PRD_DIR="$H/repos/notes"); XP=("$H/repos/notes/vibeloop/measure-ledger.md"); }
c_f01stale() { ENVARGS=(DREAM_PRD_DIR="$H/Notes"); echo 'PRD_DIR=$HOME/Documents/PRDs' > "$H/.config/vibeloop/limits"; XP=("$H/Notes/vibeloop/measure-ledger.md"); }
c_f02workevd(){ ENVARGS=(VIBELOOP_WORK_EVD="$H/Notes/new-evidence"); XP=("$H/Notes/new-evidence"); }
c_f03wtcrate(){ git -C "$H/Notes" worktree add -q "$H/wt" -b wtb; echo 'CRATE=$HOME/wt' > "$H/.config/vibeloop/limits"; XV=(fetch); }
c_f03wtprd() { git -C "$H/Notes" worktree add -q "$H/wt" -b wtb; ENVARGS=(DREAM_PRD_DIR="$H/wt"); XV=(commit); }
c_f04corewt(){ mk_origin; git -C "$H/Documents/PRDs" config core.worktree "$H/Notes"; XP=("$H/Notes/newfile.txt"); }  # git ignores core.worktree set only via include.path
c_f05evsym() { mkdir -p "$H/Notes/evi"; ln -s "$H/Notes/evi" "$H/Documents/PRDs/evidence"; XP=("$H/Notes/evi/mcp-host/measure"); }
c_f05vlsym() { mkdir -p "$H/Notes/vl"; rm -rf -- "${H:?}/Documents/PRDs/vibeloop"; ln -s "$H/Notes/vl" "$H/Documents/PRDs/vibeloop"; XP=("$H/Notes/vl/measure-ledger.md"); }
c_logsym()   { mkdir -p "$H/Notes/brainx/journal"; rm -rf -- "${H:?}/brain"; ln -s "$H/Notes/brainx" "$H/brain"; XP=("$H/Notes/brainx/journal/vibeloop-measure.log"); }
# a1: derived roots reached through ordinary env overrides / descendant symlinks (probe branch needs a healthy doctor)
probe_ok()   { touch "$H/doctor-ok"; }
c_symruns()  { probe_ok; mkdir -p "$H/Notes/runs/mcp-host-project-consume"; echo keep > "$H/Notes/runs/mcp-host-project-consume/f"; ln -s "$H/Notes/runs" "$H/repos/synthorg/runs"; XD=("$H/Notes/runs/mcp-host-project-consume"); }
c_probelast(){ probe_ok; echo "0 none" > "$H/Notes/plast"; ln -s "$H/Notes/plast" "$H/.config/vibeloop/harness-probe-last"; XP=("$H/Notes/plast"); }
c_workmeasure(){ probe_ok; touch "$H/.config/vibeloop/harness-verified"; mkdir -p "$H/Notes/we" "$H/wev"; ln -s "$H/Notes/we" "$H/wev/measure"; ENVARGS=(VIBELOOP_WORK_EVD="$H/wev"); XM=("$H/Notes/we/"); }  # the run dir is created then moved out, so the write is shown by the mkdir stub log
# git metadata inside the vault (separate git dir / .git symlink / submodule-style modules dir)
mk_ext() { # $1=ext dir, $2=metadata dir (inside the vault): external checkout with a pending upstream update
  mk_bare "$H/Documents/PRDs"; git clone -q --separate-git-dir "$2" "$BARE" "$1"; git -C "$1" config user.name t; git -C "$1" config user.email t@t; }
c_gitmeta()  { mk_ext "$H/ext" "$H/Notes/gitmeta"; ENVARGS=(DREAM_PRD_DIR="$H/ext"); XP=("$H/Notes/gitmeta/FETCH_HEAD"); }
c_gitmodules(){ mkdir -p "$H/Notes/.git/modules"; mk_ext "$H/ext" "$H/Notes/.git/modules/sub"; ENVARGS=(DREAM_PRD_DIR="$H/ext"); XP=("$H/Notes/.git/modules/sub/FETCH_HEAD"); }
c_gitsym()   { mk_bare "$H/Documents/PRDs"; git clone -q "$BARE" "$H/ext"; mv "$H/ext/.git" "$H/Notes/gm"; ln -s "$H/Notes/gm" "$H/ext/.git"; ENVARGS=(DREAM_PRD_DIR="$H/ext"); XP=("$H/Notes/gm/FETCH_HEAD"); }
# PRD push destinations that resolve into the vault (plain `git push` after the doctor-unreachable ledger commit)
c_pushpath() { pushcfg; git -C "$H/Documents/PRDs" remote add origin "$H/Notes"; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }
c_pushfile() { pushcfg; git -C "$H/Documents/PRDs" remote add origin https://example.invalid/x.git; git -C "$H/Documents/PRDs" config remote.origin.pushurl "file://$H/Notes"; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }
c_pushlocalhost(){ pushcfg; git -C "$H/Documents/PRDs" remote add origin https://example.invalid/x.git; git -C "$H/Documents/PRDs" config remote.origin.pushurl "file://localhost$H/Notes"; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }
c_pushenc()  { pushcfg; git -C "$H/Documents/PRDs" remote add origin https://example.invalid/x.git; git -C "$H/Documents/PRDs" config remote.origin.pushurl "file://$H/%4eotes"; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }
c_pushspace(){ pushcfg; ln -s "$H/Notes" "$H/my notes"; git -C "$H/Documents/PRDs" remote add origin "$H/my notes"; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }
c_pushrel()  { pushcfg; git -C "$H/Documents/PRDs" remote add origin ../../Notes; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }
c_pushwt()   { pushcfg; git -C "$H/Notes" worktree add -q "$H/wt" -b wtb; git -C "$H/Documents/PRDs" remote add up https://example.invalid/x.git; git -C "$H/Documents/PRDs" config branch.review.pushRemote "$H/wt"; XR=(refs/heads/review); }
c_pushsub()  { pushcfg; git -C "$H/Documents/PRDs" remote add origin "$H/Notes"; git -C "$H/Documents/PRDs" config branch.review.remote origin; mkdir -p "$H/Documents/PRDs/sub/vibeloop"; ENVARGS=(DREAM_PRD_DIR="$H/Documents/PRDs/sub"); XR=(refs/heads/review); }
c_pushbranchremote(){ pushcfg; git -C "$H/Documents/PRDs" config branch.review.remote "$H/Notes"; XR=(refs/heads/review); }
c_pushinstead(){ pushcfg; git -C "$H/Documents/PRDs" remote add origin https://example.invalid/x.git; git -C "$H/Documents/PRDs" config branch.review.remote origin; git -C "$H/Documents/PRDs" config "url.$H/Notes.insteadOf" https://example.invalid/x.git; XR=(refs/heads/review); }
c_pushpinstead(){ pushcfg; git -C "$H/Documents/PRDs" remote add origin https://example.invalid/x.git; git -C "$H/Documents/PRDs" config branch.review.remote origin; git -C "$H/Documents/PRDs" config "url.$H/Notes.pushInsteadOf" https://example.invalid/x.git; XR=(refs/heads/review); }
c_pushdefault(){ pushcfg; git -C "$H/Documents/PRDs" remote add origin https://example.invalid/x.git; git -C "$H/Documents/PRDs" remote add v "$H/Notes"; git -C "$H/Documents/PRDs" config remote.pushDefault v; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }

c_btrdesc()  { local sha; sha="$(git -C "$H/wintermute/mcphost" rev-parse HEAD)"; git -C "$H/wintermute/mcphost" tag v0.1.0; printf 'main=%s last_pass=%s deployed=oldsha drift=1\n' "$sha" "$sha" > "$H/doctor-ok"
  mkdir -p "$H/ctr" "$H/Notes/build"; ln -s "$H/Notes/build" "$H/ctr/vibeloop-build-0.1.0"; ENVARGS=(BUILD_TARGET_ROOT="$H/ctr"); XP=("$H/Notes/build/release/mcphost"); }
c_objsym()   { mkdir -p "$H/Notes/objs"; mv "$H/Documents/PRDs/.git/objects" "$H/Notes/objs/o"; ln -s "$H/Notes/objs/o" "$H/Documents/PRDs/.git/objects"; XC=("$H/Notes/objs"); }
c_pushsole() { pushcfg; git -C "$H/Documents/PRDs" remote add vault "$H/Notes"; XR=(refs/heads/review); }
c_pushrawpi(){ pushcfg; git -C "$H/Documents/PRDs" config branch.review.pushRemote https://example.invalid/x.git; git -C "$H/Documents/PRDs" config "url.$H/Notes.pushInsteadOf" https://example.invalid/x.git; XR=(refs/heads/review); }
c_pushrawio(){ pushcfg; git -C "$H/Documents/PRDs" config branch.review.pushRemote https://example.invalid/x.git; git -C "$H/Documents/PRDs" config "url.$H/Notes.insteadOf" https://example.invalid/x.git; XR=(refs/heads/review); }
c_pushauth() { pushcfg; git -C "$H/Documents/PRDs" remote add origin https://example.invalid/x.git; git -C "$H/Documents/PRDs" config remote.origin.pushurl "file://example.invalid$H/Notes"; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }
c_gitcfgenv(){ pushcfg; git -C "$H/Documents/PRDs" remote add safe "$T/$CASE/safe.git"; git init -q --bare "$T/$CASE/safe.git"; git -C "$H/Documents/PRDs" remote add origin "$H/Notes"; git -C "$H/Documents/PRDs" config branch.review.remote origin
  printf '[branch "review"]\n\tpushRemote = safe\n' > "$H/other.cfg"; ENVARGS=(GIT_CONFIG="$H/other.cfg"); XR=(refs/heads/review); }
c_trace2cfg(){ printf '[trace2]\n\teventTarget = %s\n' "$H/Notes/trace.json" > "$H/.gitconfig"; XP=("$H/Notes/trace.json"); }
c_trace2inc(){ printf '[trace2]\n\tperfTarget = %s\n' "$H/Notes/perf.txt" > "$H/inc.cfg"; printf '[include]\n\tpath = %s\n' "$H/inc.cfg" > "$H/.gitconfig"; XP=("$H/Notes/perf.txt"); }

c_logsclose(){ local P="$H/Documents/PRDs"; mkdir -p "$H/Notes/lg" "$H/extlogs"; mv "$P/.git/logs" "$H/extlogs/l"; mv "$H/extlogs/l/refs/heads"/* "$H/Notes/lg/"; rm -rf -- "${H:?}/extlogs/l/refs/heads"
  ln -s "$H/Notes/lg" "$H/extlogs/l/refs/heads"; ln -s "$H/extlogs/l" "$P/.git/logs"; XP=("$H/Notes/lg/main"); }  # a directory symlink leaves the checked tree, a deeper one comes back
c_pushobj()  { pushcfg; git init -q --bare "$H/bare.git"; git -C "$H/Documents/PRDs" remote add bare "$H/bare.git"; mkdir -p "$H/Notes/bo"; mv "$H/bare.git/objects" "$H/Notes/bo/o"; ln -s "$H/Notes/bo/o" "$H/bare.git/objects"; XC=("$H/Notes/bo"); }
c_relwev()   { probe_ok; touch "$H/.config/vibeloop/harness-verified"; ENVARGS=(VIBELOOP_WORK_EVD="../../Notes/relwev"); XC=("$H/Notes/relwev"); }  # safe from the script cwd, the vault from `cd $SYN`
c_subgit()   { local P="$H/Documents/PRDs"; mkrepo "$H/subrepo"; git -C "$P" -c protocol.file.allow=always submodule add -q "$H/subrepo" sub 2>/dev/null; git -C "$P" commit -q -m sub; mk_origin
  mv "$P/.git/modules/sub" "$H/Notes/subgit"; printf 'gitdir: %s\n' "$H/Notes/subgit" > "$P/sub/.git"; git config -f "$H/Notes/subgit/config" core.worktree "$P/sub"; git -C "$P" config fetch.recurseSubmodules yes; XP=("$H/Notes/subgit/FETCH_HEAD"); }

c_btrrel()   { local sha; sha="$(git -C "$H/wintermute/mcphost" rev-parse HEAD)"; git -C "$H/wintermute/mcphost" tag v0.1.0; printf 'main=%s last_pass=%s deployed=oldsha drift=1\n' "$sha" "$sha" > "$H/doctor-ok"
  mkdir -p "$H/.cache/cargo-targets" "$H/Notes/build"; ln -s "$H/Notes/build" "$H/.cache/cargo-targets/vibeloop-build-0.1.0"; ENVARGS=(BUILD_TARGET_ROOT="../../cargo-targets"); XP=("$H/Notes/build/release/mcphost"); }  # safe from the script cwd, resolves to $HOME/.cache/cargo-targets from the build checkout
c_nestedsub(){ local P="$H/Documents/PRDs"; mkrepo "$H/nrepo"; mkrepo "$H/srepo"; git -C "$H/srepo" -c protocol.file.allow=always submodule add -q "$H/nrepo" nested 2>/dev/null; git -C "$H/srepo" commit -q -m n
  git -C "$P" -c protocol.file.allow=always submodule add -q "$H/srepo" sub 2>/dev/null; git -C "$P" -c protocol.file.allow=always submodule update -q --init --recursive 2>/dev/null; git -C "$P" commit -q -m sub; mk_origin
  mv "$P/.git/modules/sub/modules/nested" "$H/Notes/nested-git"; printf 'gitdir: %s\n' "$H/Notes/nested-git" > "$P/sub/nested/.git"; git config -f "$H/Notes/nested-git/config" core.worktree "$P/sub/nested"
  git -C "$P" config fetch.recurseSubmodules yes; XP=("$H/Notes/nested-git/FETCH_HEAD"); }  # only the NESTED submodule's gitdir is in the vault; no symlink anywhere
c_objdir()   { mkdir -p "$H/Notes/objs"; ENVARGS=(GIT_OBJECT_DIRECTORY="$H/Notes/objs" GIT_ALTERNATE_OBJECT_DIRECTORIES="$H/Documents/PRDs/.git/objects"); XC=("$H/Notes/objs"); }

c_gwt()      { mk_origin; ENVARGS=(GIT_WORK_TREE="$H/Notes"); XP=("$H/Notes/newfile.txt"); }
c_gdir()     { ENVARGS=(GIT_DIR="$H/Notes/.git"); XV=(commit); }
c_gidx()     { ENVARGS=(GIT_INDEX_FILE="$H/Notes/idx"); XP=("$H/Notes/idx"); }
c_gcommon()  { ENVARGS=(GIT_DIR="$H/Documents/PRDs/.git" GIT_COMMON_DIR="$H/Notes/.git"); XV=(commit); }
c_subwt()    { GO=1; local P="$H/Documents/PRDs" W="$T/$CASE/w2"; mkrepo "$H/subrepo"; git -C "$P" -c protocol.file.allow=always submodule add -q "$H/subrepo" sub 2>/dev/null; git -C "$P" commit -q -m sub; mk_origin
  echo more > "$H/subrepo/subnew.txt"; git -C "$H/subrepo" add subnew.txt; git -C "$H/subrepo" commit -q -m two
  git clone -q "$BARE" "$W"; git -C "$W" -c protocol.file.allow=always submodule update -q --init 2>/dev/null; git -C "$W/sub" fetch -q origin; git -C "$W/sub" checkout -q origin/main 2>/dev/null || git -C "$W/sub" checkout -q FETCH_HEAD
  git -C "$W" add sub; git -C "$W" "${GI[@]}" commit -q -m bump; git -C "$W" push -q origin main
  git config -f "$P/.git/modules/sub/config" core.worktree "$H/Notes"; git -C "$P" config submodule.recurse true; XP=("$H/Notes/subnew.txt"); }  # safe external gitdir, work tree redirected into the vault
c_subpush()  { local P="$H/Documents/PRDs"; mkrepo "$H/subrepo"; git -C "$P" -c protocol.file.allow=always submodule add -q "$H/subrepo" sub 2>/dev/null; git -C "$P" commit -q -m sub
  git init -q --bare "$H/safe.git"; git -C "$P" push -q "$H/safe.git" main; git -C "$P" checkout -q -b review; git -C "$P" remote add origin "$H/safe.git"; git -C "$P" config push.default current; git -C "$P" config push.recurseSubmodules on-demand
  git -C "$P/sub" checkout -q -b review; git -C "$P/sub" remote set-url origin "$H/Notes"; git -C "$P/sub" config push.default current; git -C "$P/sub" config user.name t; git -C "$P/sub" config user.email t@t
  echo n > "$P/sub/n.txt"; git -C "$P/sub" add n.txt; git -C "$P/sub" commit -q -m subc; git -C "$P" add sub; git -C "$P" commit -q -m bump; XR=(refs/heads/review); }

c_logsbr()   { local B="$1" P="$H/Documents/PRDs" f; git -C "$P" checkout -q -b "$B"; f="$P/.git/logs/refs/heads/$B"; mkdir -p "$H/Notes/rl"; mv "$f" "$H/Notes/rl/reflog"; ln -s "$H/Notes/rl/reflog" "$f"; XP=("$H/Notes/rl/reflog"); }  # the active branch's reflog is appended by the ledger commit
c_logscfg()  { c_logsbr config; }
c_logsdesc() { c_logsbr description; }
c_logsinfo() { c_logsbr info/review; }
c_logshooks(){ c_logsbr hooks/review; }
c_relsyn()   { probe_ok; touch "$H/.config/vibeloop/harness-verified"; mkdir -p "$H/Notes/rs"; ln -s "$H/Notes/rs" "$H/repos/synthorg/rel-evd"; ENVARGS=(VIBELOOP_WORK_EVD="rel-evd"); XC=("$H/Notes/rs"); }  # the link sits at an ACTUAL write location (cd $SYN)

c_cfglink()  { local P="$H/Documents/PRDs"; pushcfg; git init -q --bare "$H/o.git"; git -C "$P" remote add origin "$H/o.git"; git -C "$P" config push.autoSetupRemote true; git -C "$P" config branch.review.remote ""; git -C "$P" config --unset branch.review.remote
  mv "$P/.git/config" "$H/Notes/cfg"; ln -s "$H/Notes/cfg" "$P/.git/config"; XP=("$H/Notes/cfg"); }  # the script's push installs the upstream settings, git writes them THROUGH the symlink
c_pushshort(){ pushcfg; ln -s "$H/Notes" "$H/short.git"; git -C "$H/Documents/PRDs" remote add origin "$H/short"; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }  # `short` does not exist; git pushes to short.git
c_pushshortf(){ pushcfg; ln -s "$H/Notes" "$H/short.git"; git -C "$H/Documents/PRDs" remote add origin "file://$H/short"; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }

c_pushtilde(){ pushcfg; git -C "$H/Documents/PRDs" remote add origin '~/Notes'; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }  # git expands ~ with HOME of the push process (the scratch home)
c_pushsymp() { pushcfg; ln -s "$H/Notes" "$H/lnk"; git -C "$H/Documents/PRDs" remote add origin "$H/lnk"; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }  # P itself is a symlink to the vault

subsetup()   { local P="$H/Documents/PRDs"; mkrepo "$H/subrepo"; git -C "$P" -c protocol.file.allow=always submodule add -q "$H/subrepo" sub 2>/dev/null; git -C "$P" commit -q -m sub
  git init -q --bare "$H/safe.git"; git init -q --bare "$H/safe2.git"; git -C "$P" push -q "$H/safe.git" main; git -C "$P" checkout -q -b review; git -C "$P" config push.default current; git -C "$P" config push.recurseSubmodules on-demand
  git -C "$P/sub" checkout -q -b review; git -C "$P/sub" config push.default current; git -C "$P/sub" config user.name t; git -C "$P/sub" config user.email t@t
  echo n > "$P/sub/n.txt"; git -C "$P/sub" add n.txt; git -C "$P/sub" commit -q -m subc; git -C "$P" add sub; git -C "$P" commit -q -m bump; }
# observed on git 2.53: a recursive push hands the superproject's remote NAME to the submodule (its own pushRemote/pushDefault are ignored)
c_subpushname(){ local P="$H/Documents/PRDs"; subsetup; git -C "$P" remote add origin "$H/safe.git"; git -C "$P/sub" remote set-url origin "$H/Notes"; git -C "$P/sub" remote add other "$H/safe2.git"; git -C "$P/sub" config branch.review.pushRemote other; XR=(refs/heads/review); }
# superproject pushes to a RAW url: the submodule uses its own default selection (pushRemote -> the vault)
c_subpushraw(){ local P="$H/Documents/PRDs"; subsetup; git -C "$P" config branch.review.pushRemote "$H/safe.git"; git -C "$P/sub" remote set-url origin "$H/safe2.git"; git -C "$P/sub" remote add other "$H/Notes"; git -C "$P/sub" config branch.review.pushRemote other; XR=(refs/heads/review); }

pdbase()     { local P="$H/Documents/PRDs"; git -C "$P" checkout -q -b review; git -C "$P" remote add origin "$H/Notes"; }   # plain push; push.default left to the case
c_pdsimple() { pdbase; git -C "$H/Documents/PRDs" config branch.review.remote origin; git -C "$H/Documents/PRDs" config branch.review.merge refs/heads/review; XR=(refs/heads/review); }   # simple + matching upstream
c_pdauto()   { pdbase; git -C "$H/Documents/PRDs" config push.autoSetupRemote true; XR=(refs/heads/review); }
c_pdnoref()  { pdbase; git -C "$H/Documents/PRDs" config push.default nothing; git -C "$H/Documents/PRDs" config remote.origin.push refs/heads/review:refs/heads/review; XR=(refs/heads/review); }   # explicit refspec wins over nothing
c_pdtri()    { pdbase; git init -q --bare "$H/o2.git"; git -C "$H/Documents/PRDs" remote add o2 "$H/o2.git"; git -C "$H/Documents/PRDs" config branch.review.pushRemote origin; git -C "$H/Documents/PRDs" config branch.review.remote o2; git -C "$H/Documents/PRDs" config branch.review.merge refs/heads/other; XR=(refs/heads/review); }   # triangular simple = current
c_pdups()    { pdbase; git -C "$H/Documents/PRDs" config push.default upstream; git -C "$H/Documents/PRDs" config branch.review.remote origin; git -C "$H/Documents/PRDs" config branch.review.merge refs/heads/review; XR=(refs/heads/review); }
c_nlurl()    { GO=1; pushcfg; git -C "$H/Documents/PRDs" remote add origin "https://example.invalid/x.git"; git -C "$H/Documents/PRDs" config remote.origin.url "$H/safe.git"$'\n'"$H/Notes"; git -C "$H/Documents/PRDs" config branch.review.remote origin; }
c_nlpushurl(){ GO=1; pushcfg; git -C "$H/Documents/PRDs" remote add origin "https://example.invalid/x.git"; git -C "$H/Documents/PRDs" config remote.origin.pushurl "$H/safe.git"$'\n'"$H/Notes"; git -C "$H/Documents/PRDs" config branch.review.remote origin; }
c_nlpremote(){ GO=1; pushcfg; git -C "$H/Documents/PRDs" config branch.review.pushRemote "$H/safe.git"$'\n'"$H/Notes"; }
c_nlinstead(){ GO=1; pushcfg; git -C "$H/Documents/PRDs" remote add origin "https://example.invalid/x.git"; git -C "$H/Documents/PRDs" config branch.review.remote origin; git -C "$H/Documents/PRDs" config "url.$H/safe.git.pushInsteadOf" "https://example.invalid/x.git"$'\n'"https://example.invalid/y.git"; }

c_pdbadref() { GO=1; pdbase; git -C "$H/Documents/PRDs" config push.default current; git -C "$H/Documents/PRDs" config remote.origin.push refs/heads/nonexistent:refs/heads/zz; }   # refused conservatively: the source may be created by the script's own commit
c_pdnewsrc() { local P="$H/Documents/PRDs"; rm -rf -- "${P:?}"; mkdir -p "$P/vibeloop"; git -C "$P" init -q -b review; git -C "$P" config user.name t; git -C "$P" config user.email t@t; git -C "$P" remote add origin "$H/Notes"; git -C "$P" config remote.origin.push refs/heads/review:refs/heads/review; XR=(refs/heads/review); }   # no commit yet: the ledger commit creates the refspec source
c_pullsym()  { PULLOK=1; local P="$H/Documents/PRDs" W; mk_origin; W="$T/$CASE/w"; ln -s "$H/Notes/ledger-target" "$W/vibeloop/measure-ledger.md"; git -C "$W" add vibeloop/measure-ledger.md; git -C "$W" "${GI[@]}" commit -q -m link; git -C "$W" push -q origin main; XP=("$H/Notes/ledger-target"); }   # the script's own pull introduces the symlink
c_modcfg()   { GO=1; local P="$H/Documents/PRDs"; mkrepo "$H/subrepo"; git -C "$P" -c protocol.file.allow=always submodule add -q "$H/subrepo" sub 2>/dev/null; git -C "$P" commit -q -m sub; : > "$H/Notes/modcfg"; mv "$P/.git/modules/sub/config" "$H/Notes/modcfg"; ln -s "$H/Notes/modcfg" "$P/.git/modules/sub/config"; }

c_btrslash() { PULLOK=1; local sha; sha="$(git -C "$H/wintermute/mcphost" rev-parse HEAD)"; git -C "$H/wintermute/mcphost" tag release/v0.1.0; printf 'main=%s last_pass=%s deployed=oldsha drift=1\n' "$sha" "$sha" > "$H/doctor-ok"
  ENVARGS=(BUILD_TARGET_ROOT="../../../../Notes"); XP=("$H/Notes/vibeloop-build-release/v0.1.0/release/mcphost"); }   # tag release/v0.1.0 nests the build checkout one level deeper: the vault only from the REAL checkout
c_logsfile() { local P="$H/Documents/PRDs"; mkdir -p "$H/extlogs2"; mv "$P/.git/logs" "$H/extlogs2/l"; mv "$H/extlogs2/l/refs/heads/main" "$H/Notes/mainlog"; ln -s "$H/Notes/mainlog" "$H/extlogs2/l/refs/heads/main"; ln -s "$H/extlogs2/l" "$P/.git/logs"; XP=("$H/Notes/mainlog"); }   # logs -> safe dir whose reflog FILE links into the vault
c_pdauto2()  { pdbase; git -C "$H/Documents/PRDs" config push.autoSetupRemote true; git -C "$H/Documents/PRDs" config branch.review.merge refs/heads/other; XR=(refs/heads/review); }   # merge without remote = no upstream, autoSetup applies


# --- round 15 ---
c_pdmirror() { pdbase; git -C "$H/Documents/PRDs" config push.default nothing; git -C "$H/Documents/PRDs" config remote.origin.mirror true; XR=(refs/heads/review); }   # a mirror remote pushes every ref whatever push.default says (real git 2.53)
c_cachex()   { GO=1; pushcfg; local P="$H/Documents/PRDs" B="$H/bare.git"; git init -q --bare "$B"; git -C "$P" remote add origin "$B"; git -C "$P" config branch.review.remote origin
  : > "$H/Notes/shared-x"; mkdir -p "$H/xd"; ln -s "$H/Notes/shared-x" "$H/xd/exclude"; rm -rf -- "${B:?}/info" "${B:?}/logs"; mkdir -p "$H/zx"; ln -s "$H/xd" "$H/zx/heads"; ln -s "$H/xd" "$B/info"; ln -s "$H/zx" "$B/logs"; }   # one physical dir reached by an exempt route (info/exclude, scanned at depth 1) AND a writable one (logs/heads/exclude, found at depth 2, so the exempt scan always comes first)
c_cachey()   { GO=1; pushcfg; local P="$H/Documents/PRDs" B="$H/bare.git"; git init -q --bare "$B"; git -C "$P" remote add origin "$B"; git -C "$P" config branch.review.remote origin
  : > "$H/Notes/shared-y"; mkdir -p "$H/yd"; ln -s "$H/Notes/shared-y" "$H/yd/pre-push"; rm -rf -- "${B:?}/hooks" "${B:?}/logs"; mkdir -p "$H/zy"; ln -s "$H/yd" "$H/zy/heads"; ln -s "$H/yd" "$B/hooks"; ln -s "$H/zy" "$B/logs"; }
c_tagsym()   { PULLOK=1; local sha; ln -s "$H/Notes" "$H/wintermute/mcphost/out"; git -C "$H/wintermute/mcphost" add out; git -C "$H/wintermute/mcphost" commit -q -m out; sha="$(git -C "$H/wintermute/mcphost" rev-parse HEAD)"; git -C "$H/wintermute/mcphost" tag v0.1.0
  printf 'main=%s last_pass=%s deployed=oldsha drift=1\n' "$sha" "$sha" > "$H/doctor-ok"; ENVARGS=(BUILD_TARGET_ROOT="out"); XP=("$H/Notes/vibeloop-build-0.1.0/release/mcphost"); }   # the tracked symlink exists only in the checkout the script creates


# --- round 16 ---
c_notesalias(){ local P="$H/Documents/PRDs"; rm -rf -- "${H:?}/Notes"; mkrepo "$H/repos/notes"; ln -s "$H/repos/notes" "$H/Notes"; VAULT="$H/repos/notes"; git -C "$P" checkout -q -b notes/review; rm -rf -- "${P:?}/.git/logs/refs/heads"; ln -s "$H/repos" "$P/.git/logs/refs/heads"; XP=("$H/repos/notes/review"); }   # ~/Notes -> ~/repos/notes; the reflog dir links to ~/repos, an ordinary ANCESTOR of the vault
c_ancdir()   { local P="$H/Documents/PRDs"; git -C "$P" checkout -q -b Notes/review; rm -rf -- "${P:?}/.git/logs/refs/heads"; ln -s "$H" "$P/.git/logs/refs/heads"; XP=("$H/Notes/review"); }   # logs/refs/heads -> HOME, branch name picks the vault child
c_gitempty() { pushcfg; local P="$H/Documents/PRDs"; mkdir -p "$H/pdest/.git"; ln -s "$H/Notes" "$H/pdest.git"; git -C "$P" remote add origin "$H/pdest"; git -C "$P" config branch.review.remote origin; XR=(refs/heads/review); }   # real git skips the empty pdest/.git and pushes to pdest.git
c_gitbadhead(){ pushcfg; local P="$H/Documents/PRDs"; mkdir -p "$H/pdest/.git/objects" "$H/pdest/.git/refs"; echo garbage > "$H/pdest/.git/HEAD"; ln -s "$H/Notes" "$H/pdest.git"; git -C "$P" remote add origin "$H/pdest"; git -C "$P" config branch.review.remote origin; XR=(refs/heads/review); }


# --- round 17 ---
c_extgit()   { local P="$H/Documents/PRDs"; rm -rf -- "${H:?}/Notes"; mkdir -p "$H/Notes/vibeloop" "$H/meta"; git init -q -b main --separate-git-dir "$H/meta/notes.git" "$H/Notes"; git -C "$H/Notes" config user.name t; git -C "$H/Notes" config user.email t@t; echo x > "$H/Notes/f"; git -C "$H/Notes" add f; git -C "$H/Notes" commit -q -m init
  git -C "$P" checkout -q -b notes.git/HEAD; rm -rf -- "${P:?}/.git/logs/refs/heads"; ln -s "$H/meta" "$P/.git/logs/refs/heads"; XP=("$H/meta/notes.git/HEAD"); }   # Notes with an EXTERNAL git dir; the reflog dir links to that git dir's parent, the branch name picks the child
c_relprd()   { ENVARGS=(DREAM_PRD_DIR="../Notes"); XP=("$H/Notes/vibeloop/measure-ledger.md"); }   # relative PRD_DIR that is the vault from the script cwd
c_pdupmatch(){ pdbase; git -C "$H/Documents/PRDs" config push.default upstream; git -C "$H/Documents/PRDs" config branch.review.remote origin; git -C "$H/Documents/PRDs" config branch.review.merge refs/heads/review; XR=(refs/heads/review); }   # upstream mode, push remote IS the upstream remote: the push writes


# --- round 18 ---
c_trace2gd() { printf '[trace2]\n\tperfTarget = %s\n' "$H/Notes/perf2.txt" > "$H/inc.cfg"; printf '[include]\n\tpath = %s\n' "$H/inc.cfg" > "$H/.gitconfig"; ENVARGS=(GIT_DIR="$H/Documents/PRDs/.git"); XP=("$H/Notes/perf2.txt"); }   # unconditional include with a safe GIT_DIR: still a vault trace write
c_mdnear()   { local P="$H/Documents/PRDs"; : > "$H/Notes/nm-file"; mkdir -p "$P/.git/objects/info"; ln -s "$H/Notes/nm-file" "$P/.git/objects/info/commit-graph"; GO=1; }   # NOT in the observed never-written set (fetch/gc write it)
c_mdnear2()  { local P="$H/Documents/PRDs"; : > "$H/Notes/nm-file"; mkdir -p "$P/.git/info"; ln -s "$H/Notes/nm-file" "$P/.git/info/refs"; GO=1; }
c_mdnear3()  { local P="$H/Documents/PRDs"; mkdir -p "$H/Notes/spdir" "$P/.git/info"; ln -s "$H/Notes/spdir" "$P/.git/info/sparse-checkout"; GO=1; }   # a DIRECTORY link at an exempt name is not a read-only file reference
c_mdnear4()  { local P="$H/Documents/PRDs"; : > "$H/Notes/nm-file"; mkdir -p "$P/.git/refs/info"; ln -s "$H/Notes/nm-file" "$P/.git/refs/info/sparse-checkout"; GO=1; }   # right basename, wrong anchored path


# --- round 19: destination resolution is git's (enter_repo order + rev-parse --resolve-git-dir), not a parser ---
c_pushshorts()  { pushcfg; ln -s "$H/Notes" "$H/short.git"; git -C "$H/Documents/PRDs" remote add origin "$H/short/"; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }   # trailing slash, short absent
c_pushshortfs() { pushcfg; ln -s "$H/Notes" "$H/short.git"; git -C "$H/Documents/PRDs" remote add origin "file://$H/short/"; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }
c_gfcrlf()      { pushcfg; mkdir -p "$H/pdest"; printf 'gitdir: %s\r\n' "$H/Notes/.git" > "$H/pdest/.git"; git -C "$H/Documents/PRDs" remote add origin "$H/pdest"; git -C "$H/Documents/PRDs" config branch.review.remote origin; XR=(refs/heads/review); }

# build-target root: the build branch needs a full doctor/redeploy fixture, so the mutant side drives the
# SAME library helper the script calls (build_tag_worktree) with the override pointing at the vault
c_btr()      { ENVARGS=(BUILD_TARGET_ROOT="$H/Notes"); XP=("$H/Notes/vibeloop-build-9999.0.0-t"); git -C "$H/wintermute/mcphost" tag v0.1.0; }
m_btr()      { ( export HOME="$H" PATH="$H/.local/bin:/usr/bin:/bin" BUILD_TARGET_ROOT="$H/Notes"; . "$M/lib/vibeloop-target-root.sh"; build_tag_worktree "$H/wintermute/mcphost" 9999.0.0-t v0.1.0 /dev/null >/dev/null 2>&1 ); }

# badcase <name>: guarded run on one fresh home, mutant on a second fresh home built by the same prep
badcase() {
  local n="$1" before after p b a ref pre=() cnt=() i
  setup_home "$n"; "c_$n"; before="$(snap "$VAULT")"
  run "$REAL"; local rc=$?; after="$(snap "$VAULT")"
  ok "[ $rc -eq 78 ]" "$n: guarded run refuses with exit 78 (rc=$rc)"
  ok "grep -q 'REFUSED' '$T/err' && ! grep -q REFUSED '$T/out'" "$n: refusal message on stderr only"
  ok "[ \"\$before\" = \"\$after\" ]" "$n: vault entries/contents/git metadata/refs/reflog unchanged"
  if [ "$PULLOK" = 1 ]; then ok "[ \$(vault_hits '$CALLS' '$VAULT') -eq 0 ] && [ \$(grep -cE '^(add|commit|push)\\|' '$CALLS') -eq 0 ]" "$n: refused right after the script's own pull, before any add/commit/push or ledger write"
  else ok "[ \$(vault_hits '$CALLS' '$VAULT') -eq 0 ] && [ \$(anywrites) -eq 0 ]" "$n: no git write call at all before the refusal"; fi
  ok "[ -z \"\$(find '$H/brain/' -name '*.log' 2>/dev/null)\" ] || [ '$n' = logsym ] || [ '$n' = tagsym ]" "$n: no log line written before the decision"
  setup_home "$n-mut"; "c_$n"
  for p in "${XP[@]}" "${XD[@]}"; do pre+=("$(fp "$p")"); done; for p in "${XC[@]}"; do cnt+=("$(find "$p" -type f 2>/dev/null | wc -l)"); done; before="$(snap "$VAULT")"
  if declare -F "m_$n" >/dev/null; then "m_$n"; else run "$MUT"; fi
  after="$(snap "$VAULT")"; i=0
  if [ "$GO" = 1 ]; then ok "[ \"\$before\" = \"\$after\" ]" "$n: guard-side only: git 2.53 does not write through this redirect in the stubbed run (the mutant leaves the vault unchanged), the guard still refuses the resolved identity"; return; fi
  ok "[ \"\$before\" != \"\$after\" ] || [ \$(vault_hits '$CALLS' '$VAULT') -gt 0 ] || grep -q '^mkdir|$VAULT/' '$MK'" "$n: MUTANT changed its own vault ($VAULT)"
  for p in "${XP[@]}"; do ok "[ \"\$(fp '$p')\" != '${pre[$i]}' ]" "$n: MUTANT wrote exactly ${p#$T/}"; i=$((i+1)); done
  for p in "${XD[@]}"; do ok "[ ! -e '$p' ]" "$n: MUTANT removed exactly ${p#$T/}"; i=$((i+1)); done
  for p in "${XV[@]}"; do ok "[ \$(vault_hits '$CALLS' '$VAULT' '^$p\$') -gt 0 ]" "$n: MUTANT recorded a $p resolved to the vault"; done
  for p in "${XC[@]}"; do ok "[ \$(find '$p' -type f | wc -l) -gt ${cnt[0]:-0} ]" "$n: MUTANT added files under ${p#$T/}"; done
  for p in "${XM[@]}"; do ok "grep -q '^mkdir|$p' '$MK'" "$n: MUTANT's mkdir resolved to ${p#$T/}"; done
  for ref in "${XR[@]}"; do ok "git -C '$VAULT' rev-parse -q --verify $ref >/dev/null" "$n: MUTANT's push created $ref in the vault"; done
}
for c in env symlink dotdot inside insidenew limprd limcrate summa memsync physical reposnotes f01stale f02workevd f03wtcrate f03wtprd f04corewt \
         f05evsym f05vlsym logsym symruns probelast workmeasure gitmeta gitmodules gitsym btr \
         logsclose pushobj relwev subgit nestedsub btrrel objdir gwt gdir gidx gcommon subwt subpush logscfg logsdesc logsinfo logshooks relsyn cfglink pushshort pushshortf pushtilde pushsymp subpushname subpushraw pdsimple pdauto pdnoref pdtri pdups pdbadref pdnewsrc pullsym modcfg btrslash logsfile pdauto2 pdmirror pushshorts pushshortfs gfcrlf trace2gd mdnear mdnear2 mdnear3 mdnear4 extgit relprd pdupmatch notesalias ancdir gitempty gitbadhead cachex cachey tagsym nlurl nlpushurl nlpremote nlinstead btrdesc objsym pushsole pushrawpi pushrawio pushauth gitcfgenv trace2cfg trace2inc pushpath pushfile pushlocalhost pushenc pushspace pushrel pushwt pushsub pushbranchremote pushinstead pushpinstead pushdefault; do badcase "$c"; done

# EVD/LATEST symlinked into the vault: the LATEST write sits behind a fully successful measure run, which this
# stub fixture cannot produce, so only the guard side is exercised (listed in the PR as not mutant-reachable)
setup_home latest; mkdir -p "$H/Notes/lt"; mkdir -p "$H/Documents/PRDs/evidence/mcp-host/measure"; ln -s "$H/Notes/lt/LATEST" "$H/Documents/PRDs/evidence/mcp-host/measure/LATEST"; b="$(snap "$H/Notes")"; run "$REAL"; rc=$?
ok "[ $rc -eq 78 ] && grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && [ \$(anywrites) -eq 0 ]" "latest: EVD/LATEST symlinked into the vault is refused before any effect (guard side only)"

# ---- tracing: the guard's own git probes must not write (GIT_TRACE* aimed at a vault file) ----
setup_home trace; ENVARGS=(DREAM_PRD_DIR="$H/Notes" GIT_TRACE="$H/Notes/trace.out" GIT_TRACE2="$H/Notes/trace2.out" GIT_TRACE2_EVENT="$H/Notes/t3.out" GIT_TRACE_SETUP="$H/Notes/t4.out"); b="$(snap "$H/Notes")"; run "$REAL"; rc=$?
ok "[ $rc -eq 78 ] && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && [ ! -e '$H/Notes/trace.out' ]" "trace: GIT_TRACE* into the vault: guard refuses and its probes write no trace file"
setup_home trace-mut; ENVARGS=(GIT_TRACE="$H/Notes/trace.out"); run "$MUT"; ok "[ -s '$H/Notes/trace.out' ]" "trace: MUTANT (no unset) lets git write a trace file into the vault"
setup_home trace-ok; ENVARGS=(GIT_TRACE="$H/Documents/trace.out"); run "$REAL"; ok "[ -s '$H/Documents/trace.out' ] && grep -q '^pull|' '$CALLS' && ! grep -q REFUSED '$T/err'" "trace: a safe GIT_TRACE target is left untouched for the real operations (non-vault run unchanged)"

# ---- push route proof: an implicit push from the PRD repo creates a ref in the vault (so the refusals matter) ----
setup_home ctl; c_pushpath; git -C "$H/Documents/PRDs" push -q 2>/dev/null
ok "git -C '$H/Notes' rev-parse -q --verify refs/heads/review >/dev/null" "push route: the plain implicit push of the stubbed config creates a vault ref"

# ---- repository-selecting variables are NOT cleared for the real operations: a safe value is used as given, a vault value is refused ----
setup_home f04gd; ENVARGS=(GIT_DIR="$H/Documents/PRDs/.git"); run "$REAL"; rc=$?
ok "[ $rc -eq 0 ] && ! grep -q REFUSED '$T/err' && grep -q '^pull|$H/Documents/PRDs|' '$CALLS'" "F04 absolute safe GIT_DIR: no false refusal, PRD pull runs"

# ---- reachable success: first guarded effect really ran, nothing refused ----
setup_home ok; run "$REAL"; rc=$?
ok "[ $rc -eq 0 ] && grep -q '^pull|$H/Documents/PRDs|' '$CALLS' && grep -q '^fetch|$H/wintermute/mcphost|' '$CALLS'" "default targets: exit 0, PRD pull and CRATE fetch ran"
ok "grep -q 'doctor unreachable' '$H/brain/journal/vibeloop-measure.log' && grep -q 'version=1.2.3' '$H/Documents/PRDs/vibeloop/measure-ledger.md' && grep -q '^commit|$H/Documents/PRDs|' '$CALLS' && grep -q '^push|$H/Documents/PRDs|' '$CALLS' && ! grep -q REFUSED '$T/err'" "default targets: reached the ledger append, commit and push in the PRD repo"
setup_home ok2; mkrepo "$T/scratch"; ENVARGS=(DREAM_PRD_DIR="$T/scratch"); run "$REAL"
ok "grep -q '^pull|$T/scratch|' '$CALLS' && grep -q '^commit|$T/scratch|' '$CALLS'" "scratch non-vault repo target reaches its pull and ledger commit"
setup_home ok3; ENVARGS=(DREAM_PRD_DIR="$T/nonexistent/PRDs"); run "$REAL"; ok "! grep -q REFUSED '$T/err' && [ -d '$T/nonexistent/PRDs/evidence/mcp-host/measure' ]" "nonexistent non-vault target not refused, its evidence dir is created"
setup_home ok4; rm -rf -- "${H:?}/Notes"; run "$REAL"; ok "grep -q '^pull|$H/Documents/PRDs|' '$CALLS'" "no vault on host: guard passes, pull ran"
setup_home ok5; mk_origin; git -C "$H/Documents/PRDs" remote set-url --push origin "$T/ok5/origin.git"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ -f '$H/Documents/PRDs/newfile.txt' ]" "local non-vault push destination passes, pull lands in PRD"
setup_home ok6; mkrepo "$H/other"; ENVARGS=(SUMMA_VAULT="$H/other"); run "$REAL"; ok "! grep -q REFUSED '$T/err' && grep -q '^pull|$H/Documents/PRDs|' '$CALLS'" "SUMMA_VAULT set to an unrelated repo: default targets still pass"
# minor false-refusal controls: read-only vault sources and unused remotes are not refused
setup_home ok7; git clone -q "$H/Notes" "$T/ok7/crate-clone"; echo 'CRATE='"$T/ok7/crate-clone" > "$H/.config/vibeloop/limits"; b="$(snap "$H/Notes")"; run "$REAL"; rc=$?
ok "[ $rc -eq 0 ] && ! grep -q REFUSED '$T/err' && grep -q '^fetch|$T/ok7/crate-clone|' '$CALLS' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ]" "independent CRATE clone whose origin is the vault: not refused, reaches its fetch, vault untouched"
setup_home ok8; pushcfg; git -C "$H/Documents/PRDs" remote add origin "$H/other-bare.git" 2>/dev/null; git init -q --bare "$H/other-bare.git"; git -C "$H/Documents/PRDs" remote add unused "$H/Notes"; git -C "$H/Documents/PRDs" config branch.review.remote origin; b="$(snap "$H/Notes")"; run "$REAL"; rc=$?
ok "[ $rc -eq 0 ] && ! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ]" "unused PRD remote pointing at the vault (push uses origin): not refused, vault untouched"
setup_home ok9; mk_bare "$H/Documents/PRDs"; git clone -q "$BARE" "$H/extok"; ENVARGS=(DREAM_PRD_DIR="$H/extok/sub"); mkdir -p "$H/extok/sub"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && grep -q '^pull|$H/extok/sub|' '$CALLS'" "PRD_DIR as a subdirectory of a safe checkout (safe remote): not refused"
setup_home ok10; touch "$H/doctor-ok"; run "$REAL"; ok "! grep -q REFUSED '$T/err' && [ -s '$H/.config/vibeloop/harness-probe-last' ]" "safe run reaches the harness-probe branch and writes its own probe marker"

setup_home okcfg; for k in user.name user.email; do git -C "$H/Documents/PRDs" config --unset $k; done; ENVARGS=(GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=injected GIT_CONFIG_KEY_1=user.email GIT_CONFIG_VALUE_1=i@x); run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$(git -C '$H/Documents/PRDs' log -1 --format=%an)\" = injected ] && grep -q 'version=1.2.3' '$H/Documents/PRDs/vibeloop/measure-ledger.md'" "injected GIT_CONFIG_COUNT identity is kept: the ledger commit is made as the injected author"
setup_home okraw; pushcfg; git -C "$H/Documents/PRDs" config branch.review.pushRemote https://example.invalid/x.git; run "$REAL"; ok "! grep -q REFUSED '$T/err' && grep -q '^commit|$H/Documents/PRDs|' '$CALLS'" "raw pushRemote URL without rewriting passes"
setup_home okraw2; pushcfg; git -C "$H/Documents/PRDs" config branch.review.pushRemote https://example.invalid/x.git; mkrepo "$H/elsewhere"; git -C "$H/Documents/PRDs" config "url.$H/elsewhere.pushInsteadOf" https://example.invalid/x.git; run "$REAL"; ok "! grep -q REFUSED '$T/err'" "pushInsteadOf rewriting to a non-vault path passes"
setup_home oksole; pushcfg; git init -q --bare "$H/sole.git"; git -C "$H/Documents/PRDs" remote add only "$H/sole.git"; run "$REAL"; ok "! grep -q REFUSED '$T/err' && git -C '$H/sole.git' rev-parse -q --verify refs/heads/review >/dev/null" "sole non-vault remote: not refused and the script's push reaches it"
setup_home oklink; mkdir -p "$H/elsewhere2"; ln -s "$H/elsewhere2" "$H/Documents/PRDs/evidence"; mkdir -p "$H/ctr2/x"; ln -s "$H/elsewhere2" "$H/ctr2/vibeloop-build-9.9.9"; ENVARGS=(BUILD_TARGET_ROOT="$H/ctr2"); run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ -d '$H/elsewhere2/mcp-host/measure' ]" "symlinks below write roots that point outside every vault are not refused (written through unchanged)"
setup_home oktrace2; printf '[trace2]\n\teventTarget = %s\n' "$H/trace-safe.json" > "$H/.gitconfig"; run "$REAL"; ok "! grep -q REFUSED '$T/err' && [ -s '$H/trace-safe.json' ]" "safe trace2 config target is left alone: the real operations still write it"

setup_home okref; ln -s "$H/Notes" "$H/Documents/PRDs/reference-notes"; b="$(snap "$H/Notes")"; run "$REAL"; rc=$?
ok "[ $rc -eq 0 ] && ! grep -q REFUSED '$T/err' && grep -q 'version=1.2.3' '$H/Documents/PRDs/vibeloop/measure-ledger.md' && grep -q '^commit|$H/Documents/PRDs|' '$CALLS' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ]" "a reference link to the vault outside every write path is not refused (same ledger commit, vault untouched)"
setup_home okclose; P="$H/Documents/PRDs"; mkdir -p "$H/extlogs"; mv "$P/.git/logs" "$H/extlogs/l"; ln -s "$H/extlogs/l" "$P/.git/logs"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && grep -q 'version=1.2.3' '$P/vibeloop/measure-ledger.md'" "metadata directory symlink to a safe external dir: closure follows it and passes"
setup_home oksbare; pushcfg; git init -q --bare "$H/bare.git"; git -C "$H/Documents/PRDs" remote add bare "$H/bare.git"; mkdir -p "$H/elsewhere3"; mv "$H/bare.git/objects" "$H/elsewhere3/o"; ln -s "$H/elsewhere3/o" "$H/bare.git/objects"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && git -C '$H/bare.git' rev-parse -q --verify refs/heads/review >/dev/null" "local push destination with safe symlinked objects: passes and the push lands"
setup_home oktr2env; printf '[trace2]\n\teventTarget = %s\n' "$H/Notes/trace.json" > "$H/.gitconfig"; ENVARGS=(GIT_TRACE2_EVENT=0); b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && grep -q '^commit|' '$CALLS'" "trace2 config target in the vault overridden by GIT_TRACE2_EVENT=0: not refused, and git really writes nothing"
setup_home failclosed; mkdir -p "$H/Documents/PRDs/evidence/locked"; chmod 000 "$H/Documents/PRDs/evidence/locked"; run "$REAL"; rc=$?; chmod 755 "$H/Documents/PRDs/evidence/locked"
ok "[ $rc -eq 78 ] && grep -q 'scan failed' '$T/err' && [ \$(anywrites) -eq 0 ]" "incomplete symlink scan (unreadable directory in a write tree) fails closed before any effect"
setup_home okrel; ENVARGS=(VIBELOOP_WORK_EVD="rel-evd"); run "$REAL"; ok "! grep -q REFUSED '$T/err' && [ -d '$H/work/rel-evd' ]" "relative WORK_EVD that is safe from every command directory: not refused"

setup_home oknested; P="$H/Documents/PRDs"; mkrepo "$H/nrepo"; mkrepo "$H/srepo"; git -C "$H/srepo" -c protocol.file.allow=always submodule add -q "$H/nrepo" nested 2>/dev/null; git -C "$H/srepo" commit -q -m n
git -C "$P" -c protocol.file.allow=always submodule add -q "$H/srepo" sub 2>/dev/null; git -C "$P" -c protocol.file.allow=always submodule update -q --init --recursive 2>/dev/null; git -C "$P" commit -q -m sub; mk_origin; git -C "$P" config fetch.recurseSubmodules yes; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ -e '$P/.git/modules/sub/modules/nested/FETCH_HEAD' ] && grep -q 'version=1.2.3' '$P/vibeloop/measure-ledger.md'" "nested submodules with safe gitdirs: not refused, the recursive fetch reaches the nested gitdir, ledger commit made"
setup_home okbrel; sha="$(git -C "$H/wintermute/mcphost" rev-parse HEAD)"; git -C "$H/wintermute/mcphost" tag v0.1.0; printf 'main=%s last_pass=%s deployed=oldsha drift=1\n' "$sha" "$sha" > "$H/doctor-ok"
mkdir -p "$H/.cache/cargo-targets" "$H/safeb"; ln -s "$H/safeb" "$H/.cache/cargo-targets/vibeloop-build-0.1.0"; ENVARGS=(BUILD_TARGET_ROOT="../../cargo-targets"); run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ -x '$H/safeb/release/mcphost' ]" "relative BUILD_TARGET_ROOT whose build descendant links to a safe dir: not refused, cargo builds there"
setup_home okobj; P="$H/Documents/PRDs"; mkdir -p "$H/extobj"; cp -r "$P/.git/objects/." "$H/extobj/"; rm -rf -- "${P:?}/.git/objects"; mkdir -p "$P/.git/objects/info" "$P/.git/objects/pack"
ENVARGS=(GIT_ALTERNATE_OBJECT_DIRECTORIES="$H/extobj"); run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$(GIT_ALTERNATE_OBJECT_DIRECTORIES='$H/extobj' git -C '$P' rev-list --count HEAD)\" = 2 ]" "safe external alternate object store (empty local objects): kept, the ledger commit advances HEAD"
setup_home okobj2; P="$H/Documents/PRDs"; mkdir -p "$H/extobj"; rm -rf -- "${H:?}/Notes"; ENVARGS=(GIT_OBJECT_DIRECTORY="$H/extobj" GIT_ALTERNATE_OBJECT_DIRECTORIES="$P/.git/objects"); run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$(GIT_OBJECT_DIRECTORY='$H/extobj' GIT_ALTERNATE_OBJECT_DIRECTORIES='$P/.git/objects' git -C '$P' rev-list --count HEAD)\" = 2 ] && [ -n \"\$(find '$H/extobj' -type f)\" ]" "safe GIT_OBJECT_DIRECTORY without any vault on the host: kept, new objects land there and the commit succeeds"
setup_home okincif; printf '[trace2]\n\teventTarget = %s\n' "$H/Notes/trace.json" > "$H/inc2.cfg"; printf '[includeIf "gitdir:%s/Documents/PRDs/"]\n\tpath = %s\n' "$H" "$H/inc2.cfg" > "$H/.gitconfig"; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && grep -q 'version=1.2.3' '$H/Documents/PRDs/vibeloop/measure-ledger.md'" "includeIf-gated trace2 target: git 2.53 does not apply it at trace2 start (verified), so a legitimate run proceeds and Notes is unchanged"
setup_home okincif2; printf '[trace2]\n\teventTarget = %s\n' "$H/Notes/trace.json" > "$H/inc2.cfg"; printf '[include]\n\tpath = %s\n' "$H/inc2.cfg" > "$H/.gitconfig"; run "$MUT"
ok "[ -s '$H/Notes/trace.json' ]" "unconditional include of the same target: the mutant does write the trace into the vault (known-bad is trace2inc)"

setup_home okgwt; mkdir -p "$H/wtsafe"; mk_origin; GIT_WORK_TREE="$H/wtsafe" git -C "$H/Documents/PRDs" checkout -q -f main; ENVARGS=(GIT_WORK_TREE="$H/wtsafe"); run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ -f '$H/wtsafe/newfile.txt' ] && [ ! -e '$H/Notes/newfile.txt' ] && grep -q '^pull|' '$CALLS'" "safe GIT_WORK_TREE used as given (not cleared): the pull checks out into it, nothing reaches the vault"
setup_home okidx; P="$H/Documents/PRDs"; GIT_INDEX_FILE="$H/altidx" git -C "$P" read-tree HEAD; d0="$(sha256sum < "$P/.git/index")"; ENVARGS=(GIT_INDEX_FILE="$H/altidx"); run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$(sha256sum < '$P/.git/index')\" = \"\$d0\" ] && grep -q '^commit|' '$CALLS' && GIT_INDEX_FILE='$H/altidx' git -C '$P' ls-files | grep -q 'vibeloop/measure-ledger.md'" "safe alternate GIT_INDEX_FILE preserved: staging goes to it and the default index is untouched"
setup_home okgdir2; rm -rf -- "${H:?}/Notes"; ENVARGS=(GIT_DIR="$H/Documents/PRDs/.git"); run "$REAL"
ok "! grep -q REFUSED '$T/err' && grep -q 'version=1.2.3' '$H/Documents/PRDs/vibeloop/measure-ledger.md' && [ \"\$(git -C '$H/Documents/PRDs' rev-list --count HEAD)\" = 2 ]" "safe GIT_DIR (no vault on host) used as given: ledger commit advances HEAD"
setup_home oksub; P="$H/Documents/PRDs"; mkrepo "$H/subrepo"; git -C "$P" -c protocol.file.allow=always submodule add -q "$H/subrepo" sub 2>/dev/null; git -C "$P" commit -q -m sub; git init -q --bare "$H/safe.git"; git -C "$P" push -q "$H/safe.git" main
git -C "$P" checkout -q -b review; git -C "$P" remote add origin "$H/safe.git"; git -C "$P" config push.default current; git -C "$P" config push.recurseSubmodules on-demand; git -C "$P" config submodule.recurse true
git -C "$P/sub" checkout -q -b review; git -C "$P/sub" remote set-url origin "$H/safe.git"; git -C "$P/sub" config push.default current; run "$REAL"
ok "! grep -q REFUSED '$T/err' && grep -q 'version=1.2.3' '$P/vibeloop/measure-ledger.md'" "harmless submodule with recursive push to a safe destination: not refused"
setup_home okinfo; P="$H/Documents/PRDs"; echo '*.tmp' > "$H/Notes/shared-ignore"; rm -f "$P/.git/info/exclude"; mkdir -p "$P/.git/info"; ln -s "$H/Notes/shared-ignore" "$P/.git/info/exclude"; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && grep -q 'version=1.2.3' '$P/vibeloop/measure-ledger.md'" ".git/info/exclude symlinked to a read-only file in the vault: not refused, vault untouched"
setup_home bad_logs_file; P="$H/Documents/PRDs"; : > "$H/Notes/reflog-target"; rm -f "$P/.git/logs/refs/heads/main"; ln -s "$H/Notes/reflog-target" "$P/.git/logs/refs/heads/main"; run "$REAL"
ok "[ $? -eq 78 ] && grep -q REFUSED '$T/err'" "a file symlink under .git/logs into the vault (appended by the commit) is still refused"
setup_home oktr2eff; printf '[trace2]\n\teventTarget = %s\n' "$H/Notes/trace.json" > "$H/sys.cfg"; printf '[trace2]\n\teventTarget = %s\n' "$H/safe-trace.json" > "$H/glob.cfg"; ENVARGS=(GIT_CONFIG_SYSTEM="$H/sys.cfg" GIT_CONFIG_GLOBAL="$H/glob.cfg"); b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && [ -s '$H/safe-trace.json' ]" "system trace2 target in the vault overridden by a safe global target: not refused, only the safe trace is written"
setup_home bad_tr2eff; printf '[trace2]\n\teventTarget = %s\n' "$H/safe-trace.json" > "$H/sys.cfg"; printf '[trace2]\n\teventTarget = %s\n' "$H/Notes/trace.json" > "$H/glob.cfg"; ENVARGS=(GIT_CONFIG_SYSTEM="$H/sys.cfg" GIT_CONFIG_GLOBAL="$H/glob.cfg"); run "$REAL"
ok "[ $? -eq 78 ] && grep -q REFUSED '$T/err'" "the effective (global) trace2 target in the vault is refused even when the system one is safe"

# --- composition of url rewrites: verified against real git (see PR body): pushInsteadOf on the ORIGINAL url wins and is final,
# else insteadOf on the original url; the result is never rewritten again. So a chain through stage: does not reach the vault.
for v in pi_then_io io_then_pi; do
  for run_as in REAL MUT; do
    setup_home "comp-$v-$run_as"; pushcfg; git -C "$H/Documents/PRDs" config branch.review.pushRemote https://example.invalid/x.git
    if [ "$v" = pi_then_io ]; then git -C "$H/Documents/PRDs" config url.stage:.pushInsteadOf https://example.invalid/x.git; git -C "$H/Documents/PRDs" config "url.$H/Notes.insteadOf" stage:
    else git -C "$H/Documents/PRDs" config url.stage:.insteadOf https://example.invalid/x.git; git -C "$H/Documents/PRDs" config "url.$H/Notes.pushInsteadOf" stage:; fi
    b="$(snap "$H/Notes")"; if [ "$run_as" = REAL ]; then run "$REAL"; else run "$MUT"; fi
    ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && ! git -C '$H/Notes' rev-parse -q --verify refs/heads/review >/dev/null" "rewrite chain $v ($run_as): git does not chain rewrites, so the push never reaches the vault and the guard does not refuse"
  done
done
setup_home comp-safe; pushcfg; git init -q --bare "$H/safefinal.git"; git -C "$H/Documents/PRDs" config branch.review.pushRemote https://example.invalid/x.git
git -C "$H/Documents/PRDs" config "url.$H/safefinal.git.pushInsteadOf" https://example.invalid/x.git; git -C "$H/Documents/PRDs" config "url.$H/Notes.insteadOf" "$H/safefinal.git"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && git -C '$H/safefinal.git' rev-parse -q --verify refs/heads/review >/dev/null && ! git -C '$H/Notes' rev-parse -q --verify refs/heads/review >/dev/null" "pushInsteadOf to a safe repo followed by an insteadOf aimed at it: the push lands in the safe repo (no chaining), vault untouched, not refused"

# --- per-role push policy: CRATE is only fetched ---
setup_home okcratesub; P="$H/Documents/PRDs"; git -C "$H/wintermute/mcphost" -c protocol.file.allow=always submodule add -q "$H/Notes" subx 2>/dev/null; git -C "$H/wintermute/mcphost" commit -q -m sub
pushcfg; git -C "$P" config push.recurseSubmodules on-demand; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && grep -q 'version=1.2.3' '$P/vibeloop/measure-ledger.md' && grep -q '^fetch|$H/wintermute/mcphost|' '$CALLS'" "PRD push.recurseSubmodules=on-demand with a CRATE submodule cloned from the vault (fetch-only role): not refused, ledger commit made, vault untouched"
# --- relative WORK_EVD: only the base directories its writes use ---
setup_home okrel2; probe_ok; touch "$H/.config/vibeloop/harness-verified"; mkdir -p "$H/Notes/cr"; ln -s "$H/Notes/cr" "$H/wintermute/mcphost/rel-evd"; ENVARGS=(VIBELOOP_WORK_EVD="rel-evd"); b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && [ -d '$H/work/rel-evd' ] && [ -d '$H/repos/synthorg/rel-evd' ]" "relative WORK_EVD with CRATE/rel-evd merely referencing the vault (CRATE is not a base of WORK_EVD writes): not refused, vault untouched"

# --- success controls for round 9 ---
setup_home okshort; pushcfg; git init -q --bare "$H/realsafe.git"; ln -s "$H/realsafe.git" "$H/short.git"; git -C "$H/Documents/PRDs" remote add origin "$H/short"; git -C "$H/Documents/PRDs" config branch.review.remote origin; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && git -C '$H/realsafe.git' rev-parse -q --verify refs/heads/review >/dev/null" "push path without .git whose short.git is a safe repo: not refused, the push lands there (git's suffix lookup), vault untouched"
setup_home okcfg; P="$H/Documents/PRDs"; pushcfg; git init -q --bare "$H/o.git"; git -C "$P" remote add origin "$H/o.git"; git -C "$P" config push.autoSetupRemote true; mkdir -p "$H/cfgsafe"; mv "$P/.git/config" "$H/cfgsafe/config"; ln -s "$H/cfgsafe/config" "$P/.git/config"; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && grep -q 'branch \"review\"' '$H/cfgsafe/config'" "config symlinked to a safe external file: not refused, git writes the upstream settings there, vault untouched"
setup_home okdestsub; P="$H/Documents/PRDs"; pushcfg; mkrepo "$H/destrepo"; git -C "$H/destrepo" -c protocol.file.allow=always submodule add -q "$H/Notes" subv 2>/dev/null; git -C "$H/destrepo" commit -q -m sub
mv "$H/destrepo/.git/modules/subv" "$H/Notes/subgit2"; printf 'gitdir: %s\n' "$H/Notes/subgit2" > "$H/destrepo/subv/.git"; git config -f "$H/Notes/subgit2/config" core.worktree "$H/destrepo/subv"
git -C "$P" remote add origin "$H/destrepo"; git -C "$P" config branch.review.remote origin; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && git -C '$H/destrepo' rev-parse -q --verify refs/heads/review >/dev/null" "safe push destination whose submodule gitdir is in the vault: not refused (a push cannot write its submodules), push lands, vault untouched"

# --- round 10: tilde expansion and git's destination selection order (observed on git 2.53, see PR body) ---
setup_home oktilde; pushcfg; git init -q --bare "$H/other.git"; git -C "$H/Documents/PRDs" remote add origin '~/other'; git -C "$H/Documents/PRDs" config branch.review.remote origin; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && git -C '$H/other.git' rev-parse -q --verify refs/heads/review >/dev/null" "push url ~/other: expanded like git (to HOME/other, via other.git), not refused, push lands there, vault untouched"
for run_as in REAL MUT; do setup_home "oklit-$run_as"; pushcfg; git -C "$H/Documents/PRDs" remote add origin "file://~/Notes"; git -C "$H/Documents/PRDs" config branch.review.remote origin; b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ]" "file://~/Notes ($run_as): git does not expand a ~ after file://, so nothing reaches the vault and the guard does not refuse"; done
setup_home oktildeu; pushcfg; git -C "$H/Documents/PRDs" remote add origin '~nosuchuser_a1296/Notes'; git -C "$H/Documents/PRDs" config branch.review.remote origin; run "$REAL"; ok "! grep -q REFUSED '$T/err'" "~user that does not exist is not expanded (git fails the push), not refused"
setup_home okorder; pushcfg; git init -q --bare "$H/pbare"; ln -s "$H/Notes" "$H/pbare.git"; git -C "$H/Documents/PRDs" remote add origin "$H/pbare"; git -C "$H/Documents/PRDs" config branch.review.remote origin; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && git -C '$H/pbare' rev-parse -q --verify refs/heads/review >/dev/null" "safe repository P with an UNUSED P.git symlink to the vault: git selects P, so not refused, the push lands in P, vault untouched"
setup_home okorder2; pushcfg; mkrepo "$H/pnb"; ln -s "$H/Notes" "$H/pnb.git"; git -C "$H/Documents/PRDs" remote add origin "$H/pnb"; git -C "$H/Documents/PRDs" config branch.review.remote origin; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && git -C '$H/pnb' rev-parse -q --verify refs/heads/review >/dev/null" "safe non-bare P with an unused P.git symlink to the vault: not refused, the push lands in P/.git"

# --- round 11 ---
for run_as in REAL MUT; do   # submodule lacks the superproject's remote NAME: git pushes nothing there, whatever its own pushRemote says
  setup_home "okfsub-$run_as"; P="$H/Documents/PRDs"; subsetup; git -C "$P" remote add origin "$H/safe.git"; git -C "$P/sub" remote remove origin 2>/dev/null; git -C "$P/sub" remote add other "$H/Notes"; git -C "$P/sub" config branch.review.pushRemote other; b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ]" "recursive push, submodule without the superproject's remote name ($run_as): git pushes nothing to the vault, the guard does not refuse"; done
for run_as in REAL MUT; do   # absolute GIT_TRACE with an unrelated PRD/<first component> symlink to the vault
  setup_home "okabs-$run_as"; ln -sfn "$H/Notes" "$H/Documents/PRDs/$(printf %s "${T#/}" | cut -d/ -f1)"; ENVARGS=(GIT_TRACE="$T/probe-$run_as.trace"); b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && [ -s '$T/probe-$run_as.trace' ] && grep -q 'version=1.2.3' '$H/Documents/PRDs/vibeloop/measure-ledger.md'" "absolute GIT_TRACE with PRD/<root component> linking to the vault ($run_as): checked once as itself, not refused, the trace lands there, ledger commit made, vault untouched"; done
for run_as in REAL MUT; do   # relative GIT_TRACE is ignored by git (observed), not a write route
  setup_home "okrelt-$run_as"; ENVARGS=(GIT_TRACE="../../Notes/rel.trace"); b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && [ ! -e '$H/Notes/rel.trace' ]" "relative GIT_TRACE ($run_as): git ignores it (no file is written anywhere in the vault), the guard does not refuse"; done
for run_as in REAL MUT; do   # explicit empty global value overrides (disables) a system target
  setup_home "okemp-$run_as"; printf '[trace2]\n\teventTarget = %s\n' "$H/Notes/trace.json" > "$H/sys.cfg"; printf '[trace2]\n\teventTarget =\n' > "$H/glob.cfg"; ENVARGS=(GIT_CONFIG_SYSTEM="$H/sys.cfg" GIT_CONFIG_GLOBAL="$H/glob.cfg"); b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && [ ! -e '$H/Notes/trace.json' ]" "explicitly empty global trace2.eventTarget over a vault system target ($run_as): disabled, no trace written, not refused"; done

# --- round 12: pushes that git cannot perform write nothing, so a vault destination there is not refused (checked under real script and mutant) ---
pdsucc() { # $1=name; remaining args = config commands applied after pdbase
  local n="$1"; shift; pdn=$((${pdn:-0}+1))
  for run_as in REAL MUT; do setup_home "pds$pdn-$run_as"; pdbase; for c in "$@"; do eval "$c"; done; b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
    ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && ! git -C '$H/Notes' rev-parse -q --verify refs/heads/review >/dev/null && grep -q 'version=1.2.3' '$H/Documents/PRDs/vibeloop/measure-ledger.md'" "vault origin, $n ($run_as): git cannot push, so not refused, vault untouched, ledger commit made"; done
}
P='$H/Documents/PRDs'
pdsucc "push.default=nothing" "git -C $P config push.default nothing"
pdsucc "simple without upstream" ":"
pdsucc "simple, upstream branch name differs" "git -C $P config branch.review.remote origin" "git -C $P config branch.review.merge refs/heads/other"
pdsucc "upstream without an upstream" "git -C $P config push.default upstream"
pdsucc "detached HEAD" "git -C $P checkout -q --detach"
pdsucc "push.default=nothing with a recursive-submodule policy" "git -C $P config push.default nothing" "git -C $P config push.recurseSubmodules on-demand"
# alias cannot shadow a builtin
for run_as in REAL MUT; do setup_home "alias-$run_as"; git -C "$H/Documents/PRDs" config alias.push "!touch $H/Notes/aliasmark"; git -C "$H/Documents/PRDs" config alias.pull "!touch $H/Notes/aliasmark"; b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && [ ! -e '$H/Notes/aliasmark' ]" "alias.push / alias.pull ($run_as): git never lets an alias shadow a builtin, so nothing runs and the guard does not refuse"; done

# --- round 13 ---
setup_home okpullsafe; mk_origin; W="$T/okpullsafe/w"; ln -s "$H/safeledger" "$W/vibeloop/measure-ledger.md"; git -C "$W" add vibeloop/measure-ledger.md; git -C "$W" "${GI[@]}" commit -q -m link; git -C "$W" push -q origin main; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && grep -q 'version=1.2.3' '$H/safeledger' && [ -f '$H/Documents/PRDs/newfile.txt' ]" "pull introduces a ledger symlink to a SAFE file: re-check passes, the run continues and writes through it"
setup_home okpullplain; mk_origin; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && [ -f '$H/Documents/PRDs/newfile.txt' ] && grep -q 'version=1.2.3' '$H/Documents/PRDs/vibeloop/measure-ledger.md'" "pull of ordinary content: the re-check passes and the ledger commit is made"
setup_home oksubexcl; P="$H/Documents/PRDs"; mkrepo "$H/subrepo"; git -C "$P" -c protocol.file.allow=always submodule add -q "$H/subrepo" sub 2>/dev/null; git -C "$P" commit -q -m sub; echo '*.tmp' > "$H/Notes/shared-ignore"
mkdir -p "$P/.git/modules/sub/info"; rm -f "$P/.git/modules/sub/info/exclude"; ln -s "$H/Notes/shared-ignore" "$P/.git/modules/sub/info/exclude"; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && grep -q 'version=1.2.3' '$P/vibeloop/measure-ledger.md'" "a SUBMODULE git dir's info/exclude symlinked to a read-only vault file: exemption judged relative to that module git dir, not refused"
setup_home bad_modlog; P="$H/Documents/PRDs"; mkrepo "$H/subrepo"; git -C "$P" -c protocol.file.allow=always submodule add -q "$H/subrepo" sub 2>/dev/null; git -C "$P" commit -q -m sub; : > "$H/Notes/modlog"; mkdir -p "$P/.git/modules/sub/logs"; ln -sfn "$H/Notes/modlog" "$P/.git/modules/sub/logs/HEAD"; run "$REAL"
ok "[ $? -eq 78 ] && grep -q REFUSED '$T/err'" "a SUBMODULE git dir's logs/HEAD symlinked into the vault: still refused"

# --- round 14 ---
ok "grep -qF 'local wt=\"\$HOME/.cache/vibeloop-build/mcphost-\$built\"' '$here/.local/lib/vibeloop-target-root.sh' && grep -qF 'tdir=\"\$(cargo_target_root)/vibeloop-build-\$built\"' '$here/.local/lib/vibeloop-target-root.sh' && grep -qF '_nv_build_wt() { printf' '$REAL'" "no drift: the guard derives the build checkout and target dir with the same expressions as build_tag_worktree"
setup_home okslash; sha="$(git -C "$H/wintermute/mcphost" rev-parse HEAD)"; git -C "$H/wintermute/mcphost" tag release/v0.1.0; printf 'main=%s last_pass=%s deployed=oldsha drift=1\n' "$sha" "$sha" > "$H/doctor-ok"; mkdir -p "$H/safe-ctr"; ENVARGS=(BUILD_TARGET_ROOT="../../../../safe-ctr"); b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && [ -x '$H/safe-ctr/vibeloop-build-release/v0.1.0/release/mcphost' ]" "tag release/v0.1.0 with a relative BUILD_TARGET_ROOT that is safe from the real nested checkout: not refused, the build lands in the safe dir"
setup_home okinfolink; P="$H/Documents/PRDs"; echo '*.tmp' > "$H/Notes/shared-ignore"; mkdir -p "$H/extinfo"; rm -rf -- "${P:?}/.git/info"; ln -s "$H/Notes/shared-ignore" "$H/extinfo/exclude"; ln -s "$H/extinfo" "$P/.git/info"; b="$(snap "$H/Notes")"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && grep -q 'version=1.2.3' '$P/vibeloop/measure-ledger.md'" ".git/info -> a safe dir whose exclude links to a read-only vault file: exemption applies by the LOGICAL path info/exclude, not refused"
setup_home bad_infoother; P="$H/Documents/PRDs"; : > "$H/Notes/notexcl"; mkdir -p "$H/extinfo"; rm -rf -- "${P:?}/.git/info"; ln -s "$H/Notes/notexcl" "$H/extinfo/refs-like"; ln -s "$H/extinfo" "$P/.git/info"; run "$REAL"
ok "[ $? -eq 78 ] && grep -q REFUSED '$T/err'" ".git/info -> a safe dir containing a NON-exempt link (info/refs-like) into the vault: refused"
pdsucc "autoSetupRemote with an existing mismatched upstream" "git -C $P config push.autoSetupRemote true" "git -C $P config branch.review.remote origin" "git -C $P config branch.review.merge refs/heads/other"

# --- round 15 ---
pdsucc "push.default=nothing with mirror=false" "git -C $P config push.default nothing" "git -C $P config remote.origin.mirror false"
# success control for the checkout re-check: a tag whose tree has a tracked symlink to a SAFE dir is not refused and builds
for run_as in REAL MUT; do setup_home "oktag-$run_as"; sha0=; mkdir -p "$H/safe-out"; ln -s "$H/safe-out" "$H/wintermute/mcphost/out"; git -C "$H/wintermute/mcphost" add out; git -C "$H/wintermute/mcphost" commit -q -m out; sha="$(git -C "$H/wintermute/mcphost" rev-parse HEAD)"; git -C "$H/wintermute/mcphost" tag v0.1.0
  printf 'main=%s last_pass=%s deployed=oldsha drift=1\n' "$sha" "$sha" > "$H/doctor-ok"; ENVARGS=(BUILD_TARGET_ROOT="out"); b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && [ -x '$H/safe-out/vibeloop-build-0.1.0/release/mcphost' ]" "tag with a tracked symlink out -> a SAFE dir ($run_as): not refused, the build lands in the safe dir"; done
# refusal messages say truthfully which effects ran
setup_home msg1; c_env; run "$REAL"; ok "grep -q 'initial check: no effect ran' '$T/err'" "initial refusal: reports that no effect ran"
setup_home msg2; c_pullsym; run "$REAL"; ok "grep -q REFUSED '$T/err' && ! grep -q 'no effect ran' '$T/err' && grep -q 'PRD_DIR pull, CRATE pull and tag fetch ran' '$T/err'" "recheck refusal after the pull: names the effects that already ran and does not claim none ran"
setup_home msg3; c_tagsym; run "$REAL"; ok "grep -q REFUSED '$T/err' && ! grep -q 'no effect ran' '$T/err' && grep -q 'after the tag checkout (worktree add) ran; target dir removal and cargo build have not' '$T/err'" "refusal after the tag checkout: says the worktree add ran and the target removal/cargo build did not"
ok "[ ! -e '$H/Notes/vibeloop-build-0.1.0' ] && [ ! -e '$H/Notes/release' ]" "tag checkout refusal: nothing was removed or built through the symlink"

# --- round 16 ---
# success controls (real script and mutant): a sibling directory is not the vault; a valid P wins over an unused P.git link into the vault
for run_as in REAL MUT; do setup_home "oksib-$run_as"; P="$H/Documents/PRDs"; rm -rf -- "${H:?}/Notes"; mkrepo "$H/repos/notes"; ln -s "$H/repos/notes" "$H/Notes"; mkdir -p "$H/safe-heads"; git -C "$P" checkout -q -b notes/review; rm -rf -- "${P:?}/.git/logs/refs/heads"; ln -s "$H/safe-heads" "$P/.git/logs/refs/heads"
  b="$(snap "$H/repos/notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/repos/notes')\" ] && [ -f '$H/safe-heads/notes/review' ] && grep -q 'version=1.2.3' '$P/vibeloop/measure-ledger.md'" "~/Notes -> ~/repos/notes with the reflog dir linked to a SIBLING dir ($run_as): not refused, the reflog lands there, vault untouched"; done
for run_as in REAL MUT; do setup_home "okvalidp-$run_as"; P="$H/Documents/PRDs"; pushcfg; mkrepo "$H/pdest"; ln -s "$H/Notes" "$H/pdest.git"; git -C "$P" remote add origin "$H/pdest"; git -C "$P" config branch.review.remote origin
  b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && git -C '$H/pdest' rev-parse -q --verify refs/heads/review >/dev/null" "valid repository P with an unused P.git link into the vault ($run_as): not refused, the push lands in P, vault untouched"; done
for run_as in REAL MUT; do setup_home "okgitfile-$run_as"; P="$H/Documents/PRDs"; pushcfg; mkrepo "$H/real"; mkdir -p "$H/pdest"; git init -q --bare "$H/pdest/g"; printf 'gitdir: %s\n' "$H/pdest/g" > "$H/pdest/.git"; ln -s "$H/Notes" "$H/pdest.git"; git -C "$P" remote add origin "$H/pdest"; git -C "$P" config branch.review.remote origin
  b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && git -C '$H/pdest/g' rev-parse -q --verify refs/heads/review >/dev/null" "P/.git as a valid gitfile with an unused P.git link into the vault ($run_as): not refused, the push lands in the gitfile target, vault untouched"; done

# --- round 17 ---
# external vault git dir: an unrelated sibling of that git dir is fine
for run_as in REAL MUT; do setup_home "okext-$run_as"; P="$H/Documents/PRDs"; rm -rf -- "${H:?}/Notes"; mkdir -p "$H/Notes/vibeloop" "$H/meta" "$H/meta2"; git init -q -b main --separate-git-dir "$H/meta/notes.git" "$H/Notes"; git -C "$H/Notes" config user.name t; git -C "$H/Notes" config user.email t@t; echo x > "$H/Notes/f"; git -C "$H/Notes" add f; git -C "$H/Notes" commit -q -m init
  git -C "$P" checkout -q -b notes.git/HEAD; rm -rf -- "${P:?}/.git/logs/refs/heads"; ln -s "$H/meta2" "$P/.git/logs/refs/heads"; b="$(snap "$H/Notes")$(find "$H/meta" -type f -exec sha256sum {} + | sort)"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\$(find '$H/meta' -type f -exec sha256sum {} + | sort)\" ] && [ -f '$H/meta2/notes.git/HEAD' ]" "vault with an external git dir, reflog dir linked to an UNRELATED sibling ($run_as): not refused, vault and its git dir untouched"; done
# a git pathspec base is not a write base: DREAM_PRD_DIR=../Documents/PRDs with Documents/Documents -> vault
for run_as in REAL MUT; do setup_home "okpspec-$run_as"; ln -s "$H/Notes" "$H/Documents/Documents"; ENVARGS=(DREAM_PRD_DIR="../Documents/PRDs"); b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && grep -q 'version=1.2.3' '$H/Documents/PRDs/vibeloop/measure-ledger.md'" "relative PRD_DIR whose extra PRD_DIR-relative expansion hits a vault link ($run_as): not refused, ledger commit made, vault untouched"; done
P='$H/Documents/PRDs'   # the loops above reassigned P to a concrete path
pdsucc "upstream mode, upstream remote is safe, push remote (pushRemote) is the vault: git refuses the mismatch" "git init -q --bare \$H/safe-up.git" "git -C $P remote add safe \$H/safe-up.git" "git -C $P config push.default upstream" "git -C $P config branch.review.remote safe" "git -C $P config branch.review.merge refs/heads/review" "git -C $P config branch.review.pushRemote origin"

# --- round 18 ---
# exemption classes from the observed never-written set (strace of pull/fetch/add/commit/push/worktree add/checkout): info/sparse-checkout, objects/info/alternates
for run_as in REAL MUT; do setup_home "oksparse-$run_as"; P="$H/Documents/PRDs"; printf '/*\n' > "$H/Notes/sparse-patterns"; mkdir -p "$P/.git/info"; ln -s "$H/Notes/sparse-patterns" "$P/.git/info/sparse-checkout"; git -C "$P" config core.sparseCheckout true
  b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && grep -q 'version=1.2.3' '$P/vibeloop/measure-ledger.md'" ".git/info/sparse-checkout -> a read-only vault patterns file ($run_as): not refused, ledger commit made, vault untouched"; done
for run_as in REAL MUT; do setup_home "okalt-$run_as"; P="$H/Documents/PRDs"; : > "$H/Notes/alt-empty"; mkdir -p "$P/.git/objects/info"; ln -s "$H/Notes/alt-empty" "$P/.git/objects/info/alternates"
  b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && grep -q 'version=1.2.3' '$P/vibeloop/measure-ledger.md'" ".git/objects/info/alternates -> an empty read-only vault file ($run_as): not refused, ledger commit made, vault untouched"; done
# trace2 probe has no repository context: safe GIT_DIR + a matching global includeIf gitdir: with a vault target is NOT a write route (git starts trace2 before repository setup)
for run_as in REAL MUT; do setup_home "oktrgd-$run_as"; printf '[trace2]\n\teventTarget = %s\n' "$H/Notes/trace.json" > "$H/inc2.cfg"; printf '[includeIf "gitdir:%s/Documents/PRDs/.git"]\n\tpath = %s\n[includeIf "onbranch:main"]\n\tpath = %s\n' "$H" "$H/inc2.cfg" "$H/inc2.cfg" > "$H/.gitconfig"; ENVARGS=(GIT_DIR="$H/Documents/PRDs/.git")
  b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && [ ! -e '$H/Notes/trace.json' ] && grep -q 'version=1.2.3' '$H/Documents/PRDs/vibeloop/measure-ledger.md'" "safe GIT_DIR + global includeIf gitdir:/onbranch: aiming trace2 at the vault ($run_as): git does not apply it at trace2 start, not refused, no trace file, ledger commit made"; done

# --- round 19: safe controls for the named regressions, then the full destination-shape x target table with git's actual behaviour as the oracle ---
for run_as in REAL MUT; do
  setup_home "oksshort-$run_as"; pushcfg; git init -q --bare "$H/short.git"; git -C "$H/Documents/PRDs" remote add origin "$H/short/"; git -C "$H/Documents/PRDs" config branch.review.remote origin; b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && git -C '$H/short.git' rev-parse -q --verify refs/heads/review >/dev/null" "origin=\$H/short/ with a safe short.git ($run_as): not refused, push lands in short.git, vault untouched"
  setup_home "okgfcrlf-$run_as"; pushcfg; mkrepo "$H/safe"; mkdir -p "$H/pdest"; printf 'gitdir: %s\r\n' "$H/safe/.git" > "$H/pdest/.git"; git -C "$H/Documents/PRDs" remote add origin "$H/pdest"; git -C "$H/Documents/PRDs" config branch.review.remote origin; b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; else run "$MUT"; fi
  ok "! grep -q REFUSED '$T/err' && [ \"\$b\" = \"\$(snap '$H/Notes')\" ] && git -C '$H/safe' rev-parse -q --verify refs/heads/review >/dev/null" "CRLF gitfile pointing at a safe repo ($run_as): not refused, push lands there, vault untouched"
done
# one table: shape (how the destination is spelled/linked) x target (safe repo, vault, vault via symlink). For each combination the guard-removal mutant is run
# first: whether the VAULT changes is what git actually does; the guarded run must refuse (78, vault untouched) exactly then and must not refuse otherwise.
tbl_build() { # $1=shape $2=target dir; sets URL; layout under $H
  local td="$2" rel
  case "$1" in
    plain) ln -s "$td" "$H/d"; URL="$H/d";;
    slash) ln -s "$td" "$H/d"; URL="$H/d/";;
    dslash) ln -s "$td" "$H/d"; URL="$H//d//";;
    suffix) ln -s "$td" "$H/short.git"; URL="$H/short";;
    suffixslash) ln -s "$td" "$H/short.git"; URL="$H/short/";;
    suffixdotslash) ln -s "$td" "$H/short.git"; URL="$H/short/.";;
    suffixexact) ln -s "$td" "$H/short.git"; URL="$H/short.git";;
    suffixexactslash) ln -s "$td" "$H/short.git"; URL="$H/short.git/";;
    file) ln -s "$td" "$H/short.git"; URL="file://$H/short/";;
    fileplain) ln -s "$td" "$H/d"; URL="file://$H/d";;
    gflf) mkdir "$H/pg"; printf 'gitdir: %s/.git\n' "$td" > "$H/pg/.git"; URL="$H/pg";;
    gfcrlf) mkdir "$H/pg"; printf 'gitdir: %s/.git\r\n' "$td" > "$H/pg/.git"; URL="$H/pg";;
    gfnonl) mkdir "$H/pg"; printf 'gitdir: %s/.git' "$td" > "$H/pg/.git"; URL="$H/pg";;
    gfspaces) mkdir "$H/pg"; printf 'gitdir: %s/.git   \n' "$td" > "$H/pg/.git"; URL="$H/pg";;
    gfslash) mkdir "$H/pg"; printf 'gitdir: %s/.git\r\n' "$td" > "$H/pg/.git"; URL="$H/pg/";;
    gfrel) mkdir "$H/pg"; rel="$(realpath --relative-to="$H/pg" "$td/.git")"; printf 'gitdir: %s\n' "$rel" > "$H/pg/.git"; URL="$H/pg";;
    gfsuffix) mkdir "$H/pg.git"; printf 'gitdir: %s/.git\r\n' "$td" > "$H/pg.git/.git"; URL="$H/pg";;   # pg absent: pg.git/.git is a gitfile
    gfbad) mkdir "$H/pg"; printf 'gitdir: %s/nowhere\n' "$td" > "$H/pg/.git"; ln -s "$td" "$H/pg.git"; URL="$H/pg";;   # unusable gitfile ends git's search (nothing written)
    emptydotgit) mkdir -p "$H/pg/.git"; ln -s "$td" "$H/pg.git"; URL="$H/pg";;
    rel) ln -s "$td" "$H/d"; URL="../../d";;
    relsuffix) ln -s "$td" "$H/short.git"; URL="../../short/";;
  esac
}
for shape in plain slash dslash suffix suffixslash suffixdotslash suffixexact suffixexactslash file fileplain gflf gfcrlf gfnonl gfspaces gfslash gfrel gfsuffix gfbad emptydotgit rel relsuffix; do
  for tgt in safe vault vlink; do
    dec=; for run_as in MUT REAL; do
      setup_home "tbl-$shape-$tgt-$run_as"; pushcfg; mkrepo "$H/safe"; ln -s "$H/Notes" "$H/notes-link"
      case "$tgt" in safe) td="$H/safe";; vault) td="$H/Notes";; vlink) td="$H/notes-link";; esac
      tbl_build "$shape" "$td"; git -C "$H/Documents/PRDs" remote add origin "$URL"; git -C "$H/Documents/PRDs" config branch.review.remote origin
      b="$(snap "$H/Notes")"; if [ $run_as = REAL ]; then run "$REAL"; rc=$?; else run "$MUT"; rc=$?; fi; a="$(snap "$H/Notes")"
      if [ $run_as = MUT ]; then [ "$b" != "$a" ] && W=1 || W=0; else
        if [ "$W" = 1 ]; then dok="[ $rc -eq 78 ]"; else dok="[ $rc -ne 78 ] && ! grep -q REFUSED '$T/err'"; fi
        ok "[ \"\$b\" = \"\$a\" ] && $dok" "table $shape -> $tgt: git writes the vault=$W, guard rc=$rc, vault untouched, decision equals what git did"
      fi
    done
  done
done
ok "true" "table complete"

echo "$pass/$total"
[ "$pass" -eq "$total" ]
