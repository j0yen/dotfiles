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
#  - the guard clears GIT_DIR/GIT_WORK_TREE/... for the whole run (intended: git -C is honest).
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/vm-notes-guard.XXXXXX")"; trap 'rm -rf -- "${T:?}"' EXIT
pass=0; total=0
ok() { total=$((total+1)); if eval "$1"; then pass=$((pass+1)); echo "ok - $2"; else echo "NOT OK - $2"; fi; }
GI=(-c user.name=t -c user.email=t@t)
mkrepo() { mkdir -p "$1"; git -C "$1" init -q -b main; echo x > "$1/f"; git -C "$1" add f; git -C "$1" "${GI[@]}" commit -q -m init; }
# snap <dir>: HEAD, refs, reflog, every entry (type/link target) and every file's content hash
snap() { { git -C "$1" rev-parse HEAD; git -C "$1" for-each-ref; git -C "$1" reflog
  (cd "$1" && find . -path ./.git -prune -o -printf '%p %y %l\n' | sort; find . -path ./.git -prune -o -type f -exec sha256sum {} + | sort); } 2>&1; }

setup_home() { # $1=case name; sets H, CALLS, VAULT, ENVARGS=()
  rm -rf -- "${T:?}/${1:?}"; H="$T/$1/home"; mkdir -p "$H/.local/bin" "$H/brain/journal" "$H/.config/vibeloop"
  mkrepo "$H/Notes"; mkrepo "$H/Documents/PRDs"; mkrepo "$H/wintermute/mcphost"
  VAULT="$H/Notes"; ENVARGS=(); CALLS="$T/$1/git-calls"; : > "$CALLS"
  cat > "$H/.local/bin/git" <<STUB
#!/usr/bin/env bash
d=.; v=\$1; [ "\$1" = -C ] && { d=\$2; v=\$3; }
rp=\$(cd "\$d" 2>/dev/null && pwd -P); c=\$(/usr/bin/git -C "\$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
t=\$(/usr/bin/git -C "\$d" rev-parse --show-toplevel 2>/dev/null)
echo "\$v|\$rp|\$c|\$t|\${GIT_WORK_TREE:-}" >> "$CALLS"; exec /usr/bin/git "\$@"
STUB
  for c in curl systemctl nats timeout; do printf '#!/usr/bin/env bash\nexit 1\n' > "$H/.local/bin/$c"; done
  chmod +x "$H/.local/bin/"*
}
mk_origin() { # PRDs gets an upstream with one pending fast-forward adding newfile.txt
  local O="$T/$CASE/origin.git" W="$T/$CASE/w"; git init -q --bare -b main "$O"
  git -C "$H/Documents/PRDs" remote add origin "$O"; git -C "$H/Documents/PRDs" push -q origin main
  git -C "$H/Documents/PRDs" branch -q -u origin/main; git clone -q "$O" "$W"; echo new > "$W/newfile.txt"
  git -C "$W" add newfile.txt; git -C "$W" "${GI[@]}" commit -q -m n; git -C "$W" push -q origin main; }
run() { env -i HOME="$H" PATH=/usr/bin:/bin TERM=dumb "${ENVARGS[@]}" bash "$1" >"$T/out" 2>"$T/err"; }
# vault_hits <calls> <vault>: recorded write calls whose resolved dir/top-level/work-tree/common dir is the vault
vault_hits() { awk -F'|' -v V="$2" '$1 ~ /^(pull|fetch|add|commit|push|worktree|checkout|merge|reset)$/ && (index($2,V)==1 || index($4,V)==1 || index($5,V)==1 || $3==V"/.git"){n++} END{print n+0}' "$1"; }
anywrites() { grep -cE '^(pull|fetch|add|commit|push)\|' "$CALLS"; }

REAL="$here/.local/bin/vibeloop-measure.sh"
M="$T/mutant"; mkdir -p "$M/bin" "$M/lib"; cp "$REAL" "$M/bin/"; cp "$here"/.local/lib/*.sh "$M/lib/"
sed -i '/^# >>> A1296 NOTES GUARD/,/^# <<< A1296 NOTES GUARD/{/^mkdir -p "\$WORK_EVD"$/!d}' "$M/bin/vibeloop-measure.sh"
MUT="$M/bin/vibeloop-measure.sh"
ok "grep -q 'A1296 NOTES GUARD' '$REAL' && ! grep -q 'NOTES GUARD\|_nv_' '$MUT' && grep -q '^mkdir -p \"\$WORK_EVD\"' '$MUT' && bash -n '$MUT'" "mutant built: guard stripped, WORK_EVD mkdir kept, parses"
# the hit detector itself: unrelated writes must not count as a vault write
printf 'fetch|/x/crate|/x/crate/.git|/x/crate|\npull|/x/prd|/x/prd/.git|/x/prd|\n' > "$T/syn"
ok "[ \$(vault_hits '$T/syn' /x/vault) -eq 0 ]" "detector: CRATE/PRD writes elsewhere are not vault writes"
printf 'pull|/x/prd|/x/vault/.git|/x/prd|\n' > "$T/syn"; ok "[ \$(vault_hits '$T/syn' /x/vault) -eq 1 ]" "detector: a common-dir == vault write counts"

# ---- known-bad cases: each defines prep+ENVARGS (+VAULT) for the CURRENT fresh home ----
c_env()      { ENVARGS=(DREAM_PRD_DIR="$H/Notes"); }
c_symlink()  { ln -s "$H/Notes" "$H/alias"; ENVARGS=(DREAM_PRD_DIR="$H/alias/"); }
c_dotdot()   { ENVARGS=(DREAM_PRD_DIR="$H/Documents/../Notes/."); }
c_inside()   { mkdir -p "$H/Notes/PRDs"; ENVARGS=(DREAM_PRD_DIR="$H/Notes/PRDs"); }
c_insidenew(){ ENVARGS=(DREAM_PRD_DIR="$H/Notes/not/yet/there"); }
c_limprd()   { echo 'PRD_DIR=$HOME/Notes' > "$H/.config/vibeloop/limits"; }
c_limcrate() { echo 'CRATE=$HOME/Notes' > "$H/.config/vibeloop/limits"; }
c_summa()    { mkrepo "$H/vault2"; VAULT="$H/vault2"; ENVARGS=(SUMMA_VAULT="$H/vault2" DREAM_PRD_DIR="$H/vault2"); }
c_memsync()  { mkrepo "$H/vault3"; VAULT="$H/vault3"; ENVARGS=(MEMORY_SYNC_REPO="$H/vault3" DREAM_PRD_DIR="$H/vault3/sub"); }
c_physical() { mv "$H/Notes" "$H/phys"; ln -s "$H/phys" "$H/Notes"; VAULT="$H/phys"; ENVARGS=(DREAM_PRD_DIR="$H/phys"); }
c_reposnotes(){ rm -rf -- "${H:?}/Notes"; mkrepo "$H/repos/notes"; VAULT="$H/repos/notes"; ENVARGS=(DREAM_PRD_DIR="$H/repos/notes"); }
c_f01stale() { ENVARGS=(DREAM_PRD_DIR="$H/Notes"); echo 'PRD_DIR=$HOME/Documents/PRDs' > "$H/.config/vibeloop/limits"; }  # derived EVD/MLEDGER stay in the vault
c_f02workevd(){ ENVARGS=(VIBELOOP_WORK_EVD="$H/Notes/new-evidence"); }
c_f03wtcrate(){ git -C "$H/Notes" worktree add -q "$H/wt" -b wtb; echo 'CRATE=$HOME/wt' > "$H/.config/vibeloop/limits"; }
c_f03wtprd() { git -C "$H/Notes" worktree add -q "$H/wt" -b wtb; ENVARGS=(DREAM_PRD_DIR="$H/wt"); }
c_f04corewt(){ mk_origin; git -C "$H/Documents/PRDs" config core.worktree "$H/Notes"; }  # (git ignores core.worktree set only via include.path, so the direct key is the real route)
c_f05evsym() { mkdir -p "$H/Notes/evi"; ln -s "$H/Notes/evi" "$H/Documents/PRDs/evidence"; }
c_f05vlsym() { mkdir -p "$H/Notes/vl"; ln -s "$H/Notes/vl" "$H/Documents/PRDs/vibeloop"; }
c_logsym()   { mkdir -p "$H/Notes/brainx/journal"; rm -rf -- "${H:?}/brain"; ln -s "$H/Notes/brainx" "$H/brain"; }
c_pushpath() { git -C "$H/Documents/PRDs" remote add origin "$H/Notes"; }
c_pushfile() { git -C "$H/Documents/PRDs" remote add origin https://example.invalid/x.git; git -C "$H/Documents/PRDs" config remote.origin.pushurl "file://$H/Notes"; }
c_pushrel()  { git -C "$H/Documents/PRDs" remote add origin ../../Notes; }
c_pushwt()   { git -C "$H/Notes" worktree add -q "$H/wt" -b wtb; git -C "$H/Documents/PRDs" remote add up https://example.invalid/x.git; git -C "$H/Documents/PRDs" config branch.main.pushRemote "$H/wt"; }

# badcase <name> <mut|guardonly>
badcase() {
  local n="$1" mode="$2" before after
  CASE="$n"; setup_home "$n"; "c_$n"; before="$(snap "$VAULT")"
  run "$REAL"; local rc=$?; after="$(snap "$VAULT")"
  ok "[ $rc -eq 78 ]" "$n: guarded run refuses with exit 78 (rc=$rc)"
  ok "grep -q 'REFUSED' '$T/err' && ! grep -q REFUSED '$T/out'" "$n: refusal message on stderr only"
  ok "[ \"\$before\" = \"\$after\" ]" "$n: vault HEAD/refs/reflog/entries/contents unchanged"
  ok "[ \$(vault_hits '$CALLS' '$VAULT') -eq 0 ] && [ \$(anywrites) -eq 0 ]" "$n: no git write call at all before the refusal"
  ok "[ -z \"\$(find '$H/brain/' -name '*.log' 2>/dev/null)\" ] || [ '$n' = logsym ]" "$n: no log line written before the decision"
  CASE="$n-mut"; setup_home "$n-mut"; "c_$n"; before="$(snap "$VAULT")"
  run "$MUT"; after="$(snap "$VAULT")"
  if [ "$mode" = mut ]; then
    ok "[ \"\$before\" != \"\$after\" ] || [ \$(vault_hits '$CALLS' '$VAULT') -gt 0 ]" "$n: MUTANT writes into this case's own vault ($VAULT)"
  else
    ok "grep -qE '^(pull|fetch)\|' '$CALLS'" "$n: MUTANT proceeds to its git effects (route is push-only; see push-route control)"
  fi
}
for c in env symlink dotdot inside insidenew limprd limcrate summa memsync physical reposnotes f01stale f02workevd f03wtcrate f03wtprd f04corewt f05evsym logsym; do badcase "$c" mut; done
for c in f05vlsym pushpath pushfile pushrel pushwt; do badcase "$c" guardonly; done

# push-route control: the configured push destination really is a write route into the vault
CASE=ctl; setup_home ctl; c_pushpath; git -C "$H/Documents/PRDs" push -q origin HEAD:refs/heads/a1296-probe 2>/dev/null
ok "git -C '$H/Notes' rev-parse -q --verify refs/heads/a1296-probe >/dev/null" "push route: a push from the PRD repo creates a ref in the vault (so refusing the remote matters)"

# ---- F04: GIT_* redirection cleared, safe targets proceed and write only to themselves ----
CASE=f04gwt; setup_home f04gwt; mk_origin; ENVARGS=(GIT_WORK_TREE="$H/Notes"); b="$(snap "$H/Notes")"; run "$REAL"; rc=$?
ok "[ $rc -eq 0 ] && [ -f '$H/Documents/PRDs/newfile.txt' ] && [ ! -e '$H/Notes/newfile.txt' ] && [ \"\$b\" = \"\$(snap '$H/Notes')\" ]" "F04 GIT_WORK_TREE=vault: pull lands in the PRD checkout, nothing in the vault"
CASE=f04gwt-mut; setup_home f04gwt-mut; mk_origin; ENVARGS=(GIT_WORK_TREE="$H/Notes"); run "$MUT"
ok "[ -e '$H/Notes/newfile.txt' ] || [ \$(vault_hits '$CALLS' '$H/Notes') -gt 0 ]" "F04 MUTANT with GIT_WORK_TREE=vault checks the pull out into the vault"
CASE=f04gd; setup_home f04gd; ENVARGS=(GIT_DIR="$H/Documents/PRDs/.git"); run "$REAL"; rc=$?
ok "[ $rc -eq 0 ] && ! grep -q REFUSED '$T/err' && grep -q '^pull|$H/Documents/PRDs|' '$CALLS'" "F04 absolute safe GIT_DIR: no false refusal, PRD pull runs"

# ---- reachable success: first guarded effect really ran ----
CASE=ok; setup_home ok; run "$REAL"; rc=$?
ok "[ $rc -eq 0 ] && grep -q '^pull|$H/Documents/PRDs|' '$CALLS' && grep -q '^fetch|$H/wintermute/mcphost|' '$CALLS'" "default targets: exit 0, PRD pull and CRATE fetch ran"
ok "grep -q 'hub healthz unreachable' '$H/brain/journal/vibeloop-measure.log' && ! grep -q REFUSED '$T/err'" "default targets: script's own skip logged, no refusal"
CASE=ok2; setup_home ok2; mkrepo "$T/scratch"; ENVARGS=(DREAM_PRD_DIR="$T/scratch"); run "$REAL"
ok "grep -q '^pull|$T/scratch|' '$CALLS'" "scratch non-vault repo target reaches its pull"
CASE=ok3; setup_home ok3; ENVARGS=(DREAM_PRD_DIR="$T/nonexistent/PRDs"); run "$REAL"; ok "! grep -q REFUSED '$T/err'" "nonexistent non-vault target not refused"
CASE=ok4; setup_home ok4; rm -rf -- "${H:?}/Notes"; run "$REAL"; ok "grep -q '^pull|$H/Documents/PRDs|' '$CALLS'" "no vault on host: guard passes, pull ran"
CASE=ok5; setup_home ok5; mk_origin; git -C "$H/Documents/PRDs" remote set-url --push origin "$T/ok5/origin.git"; run "$REAL"
ok "! grep -q REFUSED '$T/err' && [ -f '$H/Documents/PRDs/newfile.txt' ]" "local non-vault push destination passes, pull lands in PRD"
CASE=ok6; setup_home ok6; mkrepo "$H/other"; ENVARGS=(SUMMA_VAULT="$H/other"); run "$REAL"; ok "! grep -q REFUSED '$T/err' && grep -q '^pull|$H/Documents/PRDs|' '$CALLS'" "SUMMA_VAULT set to an unrelated repo: default targets still pass"

echo "$pass/$total"
[ "$pass" -eq "$total" ]
