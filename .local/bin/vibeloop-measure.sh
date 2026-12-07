#!/usr/bin/env bash
# vibeloop-measure — the mcphost-buildloop's deploy→measure step (event-driven, not clock-driven).
# Runs hourly from claude-vibeloop-measure.timer. It measures ONLY when:
#   - a newer mcphost than the one on the hub has been built (then: redeploy w/ rollback, then measure), or
#   - calibration runs remain for the deployed version (repeat runs to size the noise floor).
# Guards: skip if MEASURE-STOP present (plain STOP no longer halts measurement — req 10),
#         a cycle is running (bounded after 3 consecutive skips — req 11), the loop was
#         quota-limited in the last hour, or MAX_MEASURES_PER_DAY (3) sessions_spent already
#         ran in 24h (line count no longer counts — req 2/4). Results land in the PRDs repo:
#   evidence/mcp-host/measure/<version>-<ts>/{measure.json,ledger.jsonl}, evidence/mcp-host/measure/LATEST,
#   vibeloop/measure-ledger.md (one line per run) — dream reads LATEST; carbon reads via vibeloop-ctl measure.
#
# PRD-mcphost-measure-guards adds two more, in .local/lib/vibeloop-measure-guards.sh
# (sourced below, function-only so tests/vibeloop-measure-guards.test.sh can exercise
# the decision logic against fixture JSON with no network/systemctl calls — run it with
# `bash tests/vibeloop-measure-guards.test.sh` from the repo root):
#   - proxy gate: immediately after a successful redeploy, before the harness probe or
#     any truth-tier session, run `synthorg consume --tier proxy`; zero bootstraps writes
#     `proxy=0/<n> truth=skipped`, publishes `proxy-failed`, and skips the truth tier.
#   - cleanup: after the truth or proxy tier finishes, delete every `panel_`/`probe-`
#     tenant via `admin.tenant_delete_by_prefix` (dry_run=false) and record
#     `cleanup=<n> tenants_after=<n>` on the run's ledger line. VIBELOOP_KEEP_TENANTS=1
#     skips the delete for debugging (`cleanup=kept`).
set -uo pipefail
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/usr/local/bin:/usr/bin:/bin"
PRD_DIR="${DREAM_PRD_DIR:-$HOME/Documents/PRDs}"; LOG="$HOME/brain/journal/vibeloop-measure.log"
CRATE="$HOME/wintermute/mcphost"; DEPLOY="$HOME/repos/mcphost-deploy"; SYN="$HOME/repos/synthorg"
BRIEF="$HOME/Documents/Notes/mcp-host-project.md"; URL="${MCPHOST_PUBLIC_URL:-https://mcphost.dev/mcp}"; HOST=mcphost-1
MLEDGER="$PRD_DIR/vibeloop/measure-ledger.md"; EVD="$PRD_DIR/evidence/mcp-host/measure"; CAL="$HOME/.config/vibeloop/calibration-remaining"
PROXY_EVD="$PRD_DIR/evidence/mcp-host/proxy"; ADMIN_KEY_FILE="$HOME/.config/mcphost/admin-key"
# Long-running evidence (minutes to an hour of writes) must never live inside
# $PRD_DIR while it's incomplete — claude-vibeloop-tick.sh's `git pull --rebase
# --autostash`, /build's lane-claim.sh `git reset --hard`, and interactive
# sessions all touch that checkout concurrently, and a directory caught
# mid-write there can vanish under a rebase/autostash cycle (2026-09-08
# 18:55Z: ledger.jsonl went missing mid-run, reappeared seconds later on
# autostash pop). Write to $WORK_EVD instead and land_evidence() the finished
# directory into $PRD_DIR only once, right before it's committed.
WORK_EVD="${VIBELOOP_WORK_EVD:-$HOME/.cache/vibeloop-evidence}"  # mkdir moved below the A1296 Notes guard
land_evidence() { # $1 = work dir, $2 = final dir inside $PRD_DIR
  mkdir -p "$(dirname "$2")"; rm -rf "$2"; mv "$1" "$2"; }
export WORK_EVD
# Anonymous /healthz is `{"ok":true}` only (PRD-mcphost-healthz-minimal); the
# version is served only with the admin bearer, the same header the deploy
# prober sends (PRD-mcphost-deploy-healthz-auth). Without it every tick from
# 2026-09-06T21:50Z on read an empty version and exited as "hub unreachable".
probe_deployed_version() {
  local hdr=()
  [ -s "$ADMIN_KEY_FILE" ] && hdr=(-H "Authorization: Bearer $(cat "$ADMIN_KEY_FILE")")
  curl -s --max-time 10 "${hdr[@]}" "${URL%/mcp}/healthz" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("version",""))' 2>/dev/null
}
BASELINE="$PRD_DIR/vibeloop/baseline.json"  # PRD-mcphost-baseline-anchor: the standing baseline pointer; written only below (baseline_set/baseline_reanchored)
# PRD-mcphost-seed-noise-floor: the sweep's own output, beside the measure
# ledger (Requirement 2). Pinned three-seed env contract: leg one reuses
# the proxy gate's own $SYNTHORG_SEED below (never re-run); legs two/three
# are NOISE_FLOOR_SEED_2/3 — named constants, overridable, never
# `date +%s` (the cycle-19 randomized-seed defect this PRD exists to bury).
NOISE_FLOOR="$PRD_DIR/vibeloop/noise-floor.json"
NOISE_FLOOR_SEED_2="${NOISE_FLOOR_SEED_2:-17}"
NOISE_FLOOR_SEED_3="${NOISE_FLOOR_SEED_3:-42}"
[ -f "$HOME/.config/vibeloop/limits" ] && { set -a; . "$HOME/.config/vibeloop/limits"; set +a; }
MAX_MEASURES_PER_DAY="${MAX_MEASURES_PER_DAY:-0}"   # 0 = no daily cap (Joe 11-01 #195 "stop using rationing limits")
VIBELOOP_KEEP_TENANTS="${VIBELOOP_KEEP_TENANTS:-0}"  # P1 req 7: debug switch, keeps a run's tenants on the hub
# PRD-mcphost-baseline-anchor: set by a future candidate-run trigger — no invocation path in
# this script sets it yet (every run today is a "plain" comparable run against the deployed
# head), but the staleness refusal and the baseline-write guard below both key off it so that
# whichever PRD wires an actual candidate build/measure path in gets the policy for free.
VIBELOOP_CANDIDATE="${VIBELOOP_CANDIDATE:-0}"
PROXY_FIELD=""  # set by run_proxy_gate on a proxy pass; carried onto the truth-tier ledger line (AC5)
CL="$PRD_DIR/vibeloop/cost-ledger.jsonl"
cost_sum() { # $1=window_secs
  python3 - "$CL" "$1" <<'PY'
import json,sys,time,calendar
path,win=sys.argv[1],float(sys.argv[2]); now=time.time(); total=0.0
try:
    for line in open(path):
        line=line.strip()
        if not line: continue
        try: r=json.loads(line)
        except Exception: continue
        try: t=calendar.timegm(time.strptime(r.get("ts",""),"%Y-%m-%dT%H:%M:%SZ"))
        except Exception: continue
        if now - t <= win: total += float(r.get("usd") or 0)
except FileNotFoundError:
    pass
print(f"{total:.4f}")
PY
}
ledger_cost() { # $1=kind $2=usd $3=ref $4=cost_known(true/false)
  python3 - "$CL" "$1" "$2" "$3" "$4" <<'PY'
import json,sys,datetime
path,kind,usd,ref,known=sys.argv[1:6]
row={"ts":datetime.datetime.now(datetime.UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),"kind":kind,"usd":round(float(usd),6),"ref":ref,"cost_known":known=="true"}
with open(path,"a") as f: f.write(json.dumps(row)+"\n")
PY
}
sum_session_cost() { # $1=ledger.jsonl path -> "usd known(true/false)"
  python3 - "$1" <<'PY'
import json,sys
path=sys.argv[1]; total=0.0; known=True; n=0
try:
    for line in open(path):
        line=line.strip()
        if not line: continue
        try: r=json.loads(line)
        except Exception: continue
        n+=1
        c=r.get("cost_usd")
        if c is None: known=False
        else: total+=float(c)
except FileNotFoundError:
    known=False
print(f"{total:.6f} {'true' if (known and n>0) else 'false'}")
PY
}
budget_hit() { # $1=sum $2=max $3=frac -> 1/0
  awk -v s="$1" -v m="$2" -v f="$3" 'BEGIN{print (m>0 && s>=f*m)?1:0}'
}
ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
log() { echo "$(ts) $*" >> "$LOG"; }
bus() { command -v nats >/dev/null 2>&1 && timeout 5 nats --server "${NATS_URL:-nats://127.0.0.1:4222}" pub wm.vibeloop.measure "$1" >/dev/null 2>&1; return 0; }
# PRD-mcphost-baseline-anchor: standing-baseline helpers. `baseline_version`
# reads the field vibeloop-ctl and the staleness guard both need; the other
# two read/write the whole 7-field pointer file.
baseline_version() { [ -f "$BASELINE" ] && python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('version',''))" "$BASELINE" 2>/dev/null; }
baseline_run_dir() { [ -f "$BASELINE" ] && python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('run_dir',''))" "$BASELINE" 2>/dev/null; }
# Eligibility per the Baseline policy / AC5: pinned seed, pinned composition,
# strict (unfiltered) segments, truth tier — a measure.json missing any of
# these predates comparability (wall-clock seed, no composition fingerprint)
# and must never be selectable as a baseline. Prints "eligible <seed>
# <corpus_fp> <composition_fp> <sessions>" or "ineligible".
measure_comparability() { # $1=measure.json path
  python3 - "$1" <<'PY'
import json,sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("ineligible"); sys.exit()
tier = d.get("tier", "truth")
seed = d.get("seed")
corpus_fp = (d.get("corpus") or {}).get("fingerprint")
comp_fp = (d.get("composition") or {}).get("fingerprint")
segfilt = d.get("segments_filter")
sessions = d.get("sessions")
if tier != "truth" or seed is None or not corpus_fp or not comp_fp or segfilt is not None:
    print("ineligible")
else:
    print(f"eligible {seed} {corpus_fp} {comp_fp} {sessions}")
PY
}
# Requirement 1: write the 7-field pointer on baseline set/re-anchor only.
write_baseline() { # $1=run_dir $2=version $3=seed $4=corpus_fp $5=composition_fp $6=sessions
  python3 - "$BASELINE" "$1" "$2" "$3" "$4" "$5" "$6" <<'PY'
import json,sys,datetime
path, run_dir, version, seed, corpus_fp, composition_fp, sessions = sys.argv[1:8]
d = {
    "run_dir": run_dir, "version": version, "seed": int(seed),
    "corpus_fingerprint": corpus_fp, "composition_fingerprint": composition_fp,
    "sessions": int(sessions),
    "created_at": datetime.datetime.now(datetime.UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
with open(path, "w") as f:
    json.dump(d, f, indent=2); f.write("\n")
PY
}
# PRD-mcphost-measure-guards: function-only, sourced after ts/log/bus/sum_session_cost/
# ledger_cost exist (it calls them) and before any guard runs (it's called from both the
# redeploy branch and the harness-probe/measure tail below).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/vibeloop-measure-guards.sh"
# PRD-vibeloop-measure-self-authorized-redeploy: MEASURE_UNATTENDED_DEPLOY=off
# is the operator killswitch for the migrate flags/env var below (requirement
# 5); ROLLED_BACK_STATE is the "don't retry a rolled-back range until
# last_pass changes" pointer (requirement 8).
MEASURE_UNATTENDED_DEPLOY="${MEASURE_UNATTENDED_DEPLOY:-on}"
ROLLED_BACK_STATE="$(rolled_back_state_path)"
# PRD-build-worktree-targets-off-root: function-only (cargo_target_root,
# build_tag_worktree, cleanup_tag_worktree) — the release-tag build path
# below uses these so its ~52G CARGO_TARGET_DIR never sits on the root
# filesystem. tests/vibeloop-target-root.test.sh sources this file directly.
. "$(dirname "${BASH_SOURCE[0]}")/../lib/vibeloop-target-root.sh"
# >>> A1296 NOTES GUARD
# A1296 Notes safety. PRD_DIR/CRATE and every path derived from them are final here (env,
# limits file and libs have run); nothing above writes anywhere (WORK_EVD's mkdir was moved
# below this block). Refuse, to stderr only, before any write, if a git target, its git
# metadata, the destination of the push this script performs, a trace target or any derived
# write root (including every pre-existing symlink below one) is the Notes vault by any route.
# Accepted limits: see tests/vibeloop-measure-notes-guard.test.sh header.
# The environment the real git/cargo operations see is NOT changed at all (no unset/export): every variable that can redirect a
# write (GIT_DIR, GIT_WORK_TREE, GIT_COMMON_DIR, GIT_INDEX_FILE, GIT_OBJECT_DIRECTORY, trace targets) is resolved and refused
# only when it resolves into a vault. The guard's probes get a private environment per command (env -u/VAR=): _nv_g keeps the
# operation's view of the repository (target probes); _nv_gv also drops the repository-selecting variables (vault/submodule/
# destination identities, which must not be polluted by e.g. GIT_DIR); both drop GIT_CONFIG (git config only), GIT_TRACE*, and
# force trace2 off by env (config-file trace2 targets cannot be overridden with -c), and take no optional locks.
_nv_env=(-u GIT_CONFIG); for _nv_k in $(compgen -e | grep -E '^GIT_TRACE[A-Z0-9_]*$'); do _nv_env+=(-u "$_nv_k"); done
_nv_env+=(GIT_TRACE2=0 GIT_TRACE2_EVENT=0 GIT_TRACE2_PERF=0)
_nv_gx=_nv_g
_nv_g() { env "${_nv_env[@]}" git --no-optional-locks "$@"; }
_nv_gv() { env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE -u GIT_NAMESPACE "${_nv_env[@]}" git --no-optional-locks "$@"; }
_nv_rp() { realpath -m -- "$1" 2>/dev/null || printf '%s' "$1"; }   # symlinks resolved on the longest existing prefix
_nv_in() { [ "$1" = "$2" ] || [ "${1#"$2"/}" != "$1" ]; }           # $1 equals or lies under $2
_nv_id() { stat -Lc '%d:%i' -- "$1" 2>/dev/null; }
_nv_phase="initial check: no effect ran"   # updated at every RECHECK so the refusal says truthfully which effects already ran
_nv_refuse() { echo "vibeloop-measure: REFUSED: $1 resolves to the Notes vault, or cannot be verified (A1296 Notes safety); $_nv_phase" >&2; exit 78; }
_nv_meta() { # $1=path [$2=v: neutral probes] -> _nv_a (nearest existing dir), _nv_gd/_nv_cd/_nv_tl = real git dir, common dir, work-tree top ('' if none)
  local gx=_nv_g; [ "${2:-}" = v ] && gx=_nv_gv
  _nv_a="$1"; while [ ! -d "$_nv_a" ] && [ "$_nv_a" != / ]; do _nv_a="$(dirname "$_nv_a")"; done
  _nv_gd="$($gx -C "$_nv_a" rev-parse --absolute-git-dir 2>/dev/null)" && _nv_gd="$(_nv_rp "$_nv_gd")" || _nv_gd=
  _nv_cd="$($gx -C "$_nv_a" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" && _nv_cd="$(_nv_rp "$_nv_cd")" || _nv_cd=
  _nv_tl="$($gx -C "$_nv_a" rev-parse --show-toplevel 2>/dev/null)" && _nv_tl="$(_nv_rp "$_nv_tl")" || _nv_tl=
}
_nv_roots=(); _nv_ids=(); _nv_rootdirs=()
for _nv_v in "$HOME/Notes" "${SUMMA_VAULT:-}" "${MEMORY_SYNC_REPO:-}" "$HOME/repos/notes"; do
  [ -n "$_nv_v" ] && [ -d "$_nv_v" ] || continue
  _nv_roots+=("$(_nv_rp "$_nv_v")"); _nv_rootdirs+=("$(_nv_rp "$_nv_v")"); _nv_ids+=("$(_nv_id "$_nv_v")"); _nv_meta "$_nv_v" v
  for _nv_x in "$_nv_gd" "$_nv_cd"; do [ -n "$_nv_x" ] && { _nv_roots+=("$_nv_x"); _nv_rootdirs+=("$_nv_x"); _nv_ids+=("$(_nv_id "$_nv_x")"); }; done
done
_nv_hit() { local r; for r in "${_nv_roots[@]}"; do _nv_in "$1" "$r" && return 0; done; return 1; }
_nv_hitid() { # the path, or ANY existing ancestor of its physical location, has the dev:inode of a vault root / vault git dir (aliases of every spelling)
  local p i id; [ -n "$1" ] || return 1; p="$(_nv_rp "$1")"
  while :; do
    if [ -e "$p" ]; then id="$(_nv_id "$p")"; for i in "${_nv_ids[@]}"; do [ "$id" = "$i" ] && return 0; done; fi
    [ "$p" = / ] || [ "$p" = . ] && break; p="$(dirname "$p")"
  done; return 1
}
_nv_vaultbelow() { # $1=dir: is a vault root BELOW (or equal to) $1, by path or by the dev:inode of any ancestor of a vault root? Writing under such a dir with
  # names the script does not choose (branch/ref names in logs/ refs/ objects/) can land inside the vault.
  local d="$1" r p i id; id="$(_nv_id "$d")"
  for r in "${_nv_rootdirs[@]}"; do
    _nv_in "$r" "$d" && return 0
    p="$r"; while :; do [ -n "$id" ] && [ "$(_nv_id "$p")" = "$id" ] && return 0; [ "$p" = / ] || [ "$p" = . ] && break; p="$(dirname "$p")"; done
  done; return 1
}
_nv_nice=(); command -v ionice >/dev/null 2>&1 && _nv_nice+=(ionice -c3); command -v nice >/dev/null 2>&1 && _nv_nice+=(nice -n19)
_nv_seen=(); _nv_walked=(); _nv_mseen=(); _nv_subseen=(); _nv_pr=0
_nv_exempt() { # $1=symlink path $2=git-dir root (resolved): a read-only file reference git never writes, matched ONLY on the path relative to the
  # git directory that CONTAINS it: description, info/exclude, info/attributes, hooks/<one name> (never written by the verbs this script runs).
  # A link under .git/modules/<sub>/ is judged relative to THAT module git dir (found by its HEAD+objects, nesting followed), not to the superproject.
  # NOT config/config.worktree (git writes them through a symlink: observed on git 2.53), nor anything under logs/ refs/ objects/ modules/ worktrees/,
  # nor index, HEAD, packed-refs, FETCH_HEAD.
  local base="$2" rel="${1#"$2"/}" rest comp pre found
  while [ "${rel#modules/}" != "$rel" ]; do
    rest="${rel#modules/}"; pre=; found=
    while [ -n "$rest" ]; do
      comp="${rest%%/*}"; pre="${pre:+$pre/}$comp"
      [ "$rest" = "$comp" ] && break; rest="${rest#*/}"
      if [ -f "$base/modules/$pre/HEAD" ] && [ -d "$base/modules/$pre/objects" ]; then found="$pre"; break; fi
    done
    [ -n "$found" ] || return 1
    base="$base/modules/$found"; rel="$rest"
  done
  case "$rel" in description|info/exclude|info/attributes|info/sparse-checkout|objects/info/alternates|hooks/?*) case "$rel" in hooks/*/*) return 1;; esac; return 0;; esac; return 1
}
_nv_close() { # $1=label $2=dir [$3=meta]: symlink CLOSURE. Scan the dir for symlinks (any depth); each must not resolve into a vault, and
  # each directory symlink is itself followed (visited set on dev:inode, 400-dir bound). Any scan error/timeout/bound refuses.
  local -a work=("$2") workl=("") ls=(); local d dl r l ll t id n=0 w rootr=
  while [ "${#work[@]}" -gt 0 ]; do
    d="${work[0]}"; work=("${work[@]:1}"); dl="${workl[0]}"; workl=("${workl[@]:1}"); r="$(_nv_rp "$d")"; dl="${dl:-$r}"
    _nv_hit "$r" && _nv_refuse "$1"; _nv_hitid "$r" && _nv_refuse "$1"
    [ -d "$r" ] || continue
    for w in "${_nv_walked[@]}"; do _nv_in "$r" "$w" && continue 2; done   # (strict walks only)
    id="$(_nv_id "$r")"
    # CACHE KEY: a strict (non-meta) scan has no exemptions, so it covers any later scan of that directory. A metadata scan applies exemptions that
    # depend on the LOGICAL path, so it is keyed by (physical dir, logical path) and never suppresses a strict scan or a different logical route.
    if [ "${3:-}" = meta ]; then
      case " ${_nv_mseen[*]-} " in *" $id@$dl "*) continue;; esac; _nv_mseen+=("$id@$dl")
    else
      case " ${_nv_seen[*]-} " in *" $id "*) continue;; esac; _nv_seen+=("$id"); _nv_walked+=("$r")
    fi
    n=$((n + 1)); [ "$n" -eq 1 ] && rootr="$r"; [ "$n" -gt 400 ] && _nv_refuse "$1 (symlink closure exceeded 400 directories; unverified tree)"
    mapfile -d '' -t ls < <(timeout 60 "${_nv_nice[@]}" find -P "$r" -type l -print0 2>/dev/null; [ $? -eq 0 ] || printf 'NV-FAIL\0')
    for l in "${ls[@]}"; do
      [ "$l" = NV-FAIL ] && _nv_refuse "$1 (symlink scan failed or timed out; unverified tree)"
      t="$(_nv_rp "$l")"; ll="$dl${l#"$r"}"   # ll = the LOGICAL path (as seen from the root before any directory link was followed)
      if [ "${3:-}" = meta ] && [ ! -d "$t" ] && _nv_exempt "$ll" "$rootr"; then continue; fi   # read-only file reference at an anchored LOGICAL metadata path
      _nv_hit "$t" && _nv_refuse "symlink $l below $1"; _nv_hitid "$l" && _nv_refuse "symlink $l below $1"
      [ -d "$t" ] && [ "${3:-}" = meta ] && _nv_vaultbelow "$t" && _nv_refuse "symlink $l below $1 (a directory that contains the vault)"
      [ -d "$t" ] && { work+=("$t"); workl+=("$ll"); }
    done
  done
}
_nv_gitclose() { # $1=label $2=repo/work-tree dir [$3=depth] [$4=v] [$5=nosub]: git dir + common dir (symlink closure), the WORK TREE identity, and recursively
  # (depth<=8, visited set) every populated submodule: its git dirs, work tree and, when the script pushes recursively, its push destination
  local sub top gd cd2 p depth="${3:-0}" id md="${4:-}" base gx=_nv_g
  [ "$md" = v ] && gx=_nv_gv
  _nv_meta "$2" $md; top="$_nv_tl"; gd="$_nv_gd"; cd2="$_nv_cd"
  [ -n "$top" ] && { _nv_hit "$top" && _nv_refuse "$1 (work tree)"; _nv_hitid "$top" && _nv_refuse "$1 (work tree)"; }
  for p in "$gd" "$cd2"; do [ -n "$p" ] && { _nv_hit "$p" && _nv_refuse "$1 (git metadata)"; _nv_hitid "$p" && _nv_refuse "$1 (git metadata)"; _nv_close "$1 git dir" "$p" meta; }; done
  [ -n "$top" ] || return 0
  [ "${5:-}" = nosub ] && return 0   # a push destination: pushes cannot write its submodules, only its own metadata matters
  [ "$depth" -ge 8 ] && _nv_refuse "$1 (submodule nesting deeper than 8; unverified)"
  base="$top"; [ "$depth" -gt 0 ] && base="$2"
  while IFS= read -r -d '' sub; do   # gitlinks (mode 160000)
    [[ "$sub" == 160000\ * ]] || continue; sub="${sub#*$'\t'}"; [ -e "$base/$sub/.git" ] || continue
    _nv_meta "$base/$sub" v; id="$(_nv_id "$_nv_gd")"; case " ${_nv_subseen[*]-} " in *" $id "*) continue;; esac; _nv_subseen+=("$id")
    for p in "$_nv_gd" "$_nv_cd" "$_nv_tl"; do [ -n "$p" ] && { _nv_hit "$p" && _nv_refuse "$1 submodule $sub"; _nv_hitid "$p" && _nv_refuse "$1 submodule $sub"; }; done
    [ "$_nv_pr" = 1 ] && [ "$_nv_nopush" != 1 ] && _nv_pushdest "$1 submodule $sub push destination" "$base/$sub" v "$_nv_prn"
    _nv_gitclose "$1 submodule $sub" "$base/$sub" $((depth + 1)) v
  done < <($gx -C "$base" ls-files -s -z 2>/dev/null)
}
_nv_repo() { # $1=label $2=path: git dir/common dir/work tree must not be, or lie in, a vault; closure over the git metadata
  _nv_meta "$2"
  for _nv_x in "$_nv_gd" "$_nv_cd" "$_nv_tl"; do [ -n "$_nv_x" ] && _nv_hit "$_nv_x" && _nv_refuse "$1 (git metadata/work tree)"; done
  _nv_hitid "$_nv_gd" && _nv_refuse "$1 (git dir)"; _nv_hitid "$_nv_cd" && _nv_refuse "$1 (git common dir)"
  _nv_gitclose "$1" "$2"
}
_nv_tv() { # $1=label $2=trace target value: a trace file the real operation would write must not be in a vault
  local v="$2" c; case "$v" in ""|0|1|2|3|4|5|6|7|8|9|true|false|yes|no|on|off) return;; esac
  v="${v#af_unix:}"; v="${v#stream:}"; v="${v#dgram:}"
  # git treats only an ABSOLUTE value as a file/socket path (a relative one is ignored with a warning: observed on git 2.53), and it is
  # checked once, as itself (never joined with a repository directory)
  case "$v" in /*) _nv_hit "$(_nv_rp "$v")" && _nv_refuse "$1 trace target";; esac
}
_nv_trace() { # GIT_TRACE* env values, and the EFFECTIVE trace2 targets git reads at startup: system + global config (global wins,
  # unconditional includes followed, includeIf conditions evaluated WITHOUT a repository, as at trace2 start; verified on git 2.53)
  local k kv ov key v
  for k in $(compgen -e | grep -E '^GIT_TRACE[A-Z0-9_]*$'); do _nv_tv "$k" "${!k}"; done
  for kv in GIT_TRACE2:trace2.normalTarget GIT_TRACE2_EVENT:trace2.eventTarget GIT_TRACE2_PERF:trace2.perfTarget; do
    ov="${kv%%:*}"; key="${kv#*:}"
    [ -n "${!ov:-}" ] && continue   # a non-empty env var takes precedence over any config target (its own value was checked above)
    # by key EXISTENCE per scope: an explicitly empty global value overrides (disables) a system target; global replaces system
    # _nv_gv: NO repository context (GIT_DIR/GIT_WORK_TREE dropped, cwd /): git starts trace2 before repository setup, so a gitdir:/onbranch:/hasconfig:
    # includeIf never matches there even when GIT_DIR names a repository (verified on git 2.53: a matching global includeIf target is not written)
    if v="$(_nv_gv -C / config --global --includes --get "$key" 2>/dev/null)"; then :; elif v="$(_nv_gv -C / config --system --includes --get "$key" 2>/dev/null)"; then :; else continue; fi
    _nv_tv "trace2 config $key" "$v"
  done
}
_nv_rewrite() { # $1=repo dir $2=raw url -> url after git's own rewriting for a push: pushInsteadOf (longest prefix), else insteadOf
  local u="$2" rec key val base best bl mode
  for mode in pushinsteadof insteadof; do
    best=; bl=0
    while IFS= read -r -d '' rec; do
      key="${rec%%$'\n'*}"; val="${rec#*$'\n'}"; case "$key" in url.*."$mode") ;; *) continue;; esac
      base="${key#url.}"; base="${base%."$mode"}"
      [ -n "$val" ] && [ "${u#"$val"}" != "$u" ] && [ "${#val}" -gt "$bl" ] && { bl="${#val}"; best="$base"; }
    done < <($_nv_gx -C "$1" config -z --get-regexp '^url\..*\.(pushinsteadof|insteadof)$' 2>/dev/null)
    [ -n "$best" ] && { printf '%s' "$best${u:$bl}"; return; }
  done
  printf '%s' "$u"
}
_nv_prn=''; _nv_nopush=0; _nv_built=''
# the build checkout and cargo target dir EXACTLY as build_tag_worktree derives them (vibeloop-target-root.sh; a test asserts the lib still uses these
# expressions), parameterised by the real `built` once it is known (a tag such as release/v0.1.0 gives a nested path)
_nv_build_wt() { printf '%s' "$HOME/.cache/vibeloop-build/mcphost-$1"; }
_nv_build_td() { printf '%s' "$(cargo_target_root)/vibeloop-build-$1"; }
_nv_nlscan() { # $1=label $2=dir $3=gx: DESIGN DECISION (fail closed): any destination-bearing config value containing a newline or CR is refused,
  # so no value can ever be split into several destinations; a newline in such a value is never legitimate here
  local rec v
  while IFS= read -r -d '' rec; do
    v="${rec#*$'\n'}"; case "$v" in *$'\n'*|*$'\r'*) _nv_refuse "$1 (a destination-bearing config value contains a newline)";; esac
  done < <($3 -C "$2" config -z --get-regexp '^(remote\..*\.(url|pushurl|push)|url\..*\.(insteadof|pushinsteadof)|branch\..*\.(remote|pushremote|merge)|remote\.pushdefault|push\.default|submodule\..*\.url)$' 2>/dev/null)
}
_nv_canpush() { # $1=dir $2=branch $3=remote $4=remote-is-a-configured-name: can the script's plain `git push` write ANY destination? (modelled on real git 2.53)
  local d="$1" br="$2" r="$3" pd am bru bm
  # an explicit remote.<r>.push refspec is used whatever push.default says, and its source may only come into existence at the script's own
  # commit (e.g. refs/heads/<branch> of a repository with no commit yet): fail closed, any configured refspec counts as able to write
  [ "$4" = 1 ] && [ -n "$($_nv_gx -C "$d" config --get-all "remote.$r.push" 2>/dev/null)" ] && return 0
  # remote.<r>.mirror=true makes a plain push write every ref whatever push.default says (observed on git 2.53 with push.default=nothing)
  [ "$4" = 1 ] && [ -n "$($_nv_gx -C "$d" config --get "remote.$r.mirror" 2>/dev/null)" ] && [ "$($_nv_gx -C "$d" config --type=bool --get "remote.$r.mirror" 2>/dev/null)" != false ] && return 0
  [ -n "$br" ] || return 1                                                                                 # detached HEAD: "not currently on a branch"
  pd="$($_nv_gx -C "$d" config --get push.default 2>/dev/null)"; pd="${pd:-simple}"
  am="$($_nv_gx -C "$d" config --type=bool --get push.autoSetupRemote 2>/dev/null)"
  bru="$($_nv_gx -C "$d" config --get "branch.$br.remote" 2>/dev/null)"; bm="$($_nv_gx -C "$d" config --get "branch.$br.merge" 2>/dev/null)"
  case "$pd" in
    nothing) return 1;;
    upstream) if [ -n "$bru" ] && [ -n "$bm" ]; then [ "$r" = "$bru" ]   # an upstream exists: git refuses (observed, 2.53) unless the push remote IS the upstream remote
              else [ "$am" = true ]; fi;;
    simple) if [ -z "$bru" ] || [ -z "$bm" ]; then   # no usable upstream (observed: merge without remote counts as none): autoSetupRemote creates it
              [ "$am" = true ] && return 0; [ "$r" != "${bru:-origin}" ]; return   # else only a triangular push (like current) can write
            fi
            [ "$r" != "$bru" ] && return 0                                      # upstream exists: autoSetupRemote does NOT apply; triangular behaves like current
            [ "$bm" = "refs/heads/$br" ];;                                      # same remote: upstream name must match
    *) return 0;;   # current, matching, unknown: may write (conservative)
  esac
}
_nv_enter() { # $1=local destination path: git's enter_repo candidates in git's order (P/.git, P, P.git/.git, P.git) after stripping trailing slashes. A REGULAR
  # file is selected on existence (a gitfile; git then fails if it is invalid), a directory only when git says it is a git directory. Sets _nv_k (the candidate's
  # base path) and _nv_rg (the real git directory git reports). rc 0 = selected, 1 = git opens nothing (no candidate, or the selected gitfile is unusable: the push fails), 2 = git resolved it to something not an absolute path (refuse).
  local p="$1" c b i r; _nv_k=; _nv_rg=
  while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
  for i in 0 1 2 3; do
    case $i in 0) c="$p/.git"; b="$p";; 1) c="$p"; b="$p";; 2) c="$p.git/.git"; b="$p.git";; 3) c="$p.git"; b="$p.git";; esac
    if [ -f "$c" ] || [ -d "$c" ]; then
      r="$(_nv_gv -C / rev-parse --resolve-git-dir "$c" 2>/dev/null)" || { [ -f "$c" ] && return 1; continue; }   # a directory that is not a git dir is skipped; an unusable gitfile ENDS git's search with a failure (observed: no fallback to P.git, nothing is opened or written)
      case "$r" in /*) ;; *) return 2;; esac
      _nv_k="$b"; _nv_rg="$(_nv_rp "$r")"; return 0
    fi
  done
  return 1
}
_nv_pushdest() { # $1=label $2=repo dir [$3=v] [$4=forced remote name]: the destination of the plain `git push` of that repo (fetch/pull sources only read).
  # $4 is the recursive-submodule case (observed on git 2.53): when the superproject pushes to a NAMED remote, `--recurse-submodules` pushes the
  # submodule to the remote of the SAME NAME in the submodule (its own pushRemote/pushDefault are ignored; no such remote = no push); when the
  # superproject pushes to a raw URL the submodule uses its own default selection.
  local lbl="$1" d top br r u us=() rs=() k; _nv_gx=_nv_g; [ "${3:-}" = v ] && _nv_gx=_nv_gv
  _nv_meta "$2" ${3:-}; d="$_nv_a"; top="$_nv_tl"; [ -n "$top" ] || return 0
  br="$($_nv_gx -C "$d" symbolic-ref -q --short HEAD 2>/dev/null)"
  r=; [ -n "$br" ] && r="$($_nv_gx -C "$d" config --get "branch.$br.pushRemote" 2>/dev/null)"
  [ -n "$r" ] || r="$($_nv_gx -C "$d" config --get remote.pushDefault 2>/dev/null)"
  [ -n "$r" ] || { [ -n "$br" ] && r="$($_nv_gx -C "$d" config --get "branch.$br.remote" 2>/dev/null)"; }
  mapfile -t rs < <($_nv_gx -C "$d" remote 2>/dev/null)
  [ -n "${4:-}" ] && r="$4"
  if [ -z "$r" ]; then
    for k in "${rs[@]}"; do [ "$k" = origin ] && r=origin; done
    [ -n "$r" ] || { [ "${#rs[@]}" -eq 1 ] && r="${rs[0]}"; }; [ -n "$r" ] || r=origin
  fi
  r_is_name=0; for k in "${rs[@]}"; do [ "$k" = "$r" ] && r_is_name=1; done
  _nv_nlscan "$lbl" "$d" "$_nv_gx"
  if [ -z "${3:-}" ]; then   # the script's own top-level push: does git's real behaviour let it write at all (push.default=nothing, no usable upstream ...)?
    _nv_canpush "$d" "$br" "$r" "$r_is_name" || { _nv_nopush=1; return 0; }
  fi
  [ -z "${3:-}" ] && { _nv_prn=''; [ "$r_is_name" = 1 ] && _nv_prn="$r"; }   # the top-level PRD push decides the name passed down to submodules
  [ -n "${4:-}" ] && [ "$r_is_name" != 1 ] && return 0                       # forced name absent in the submodule: git pushes nothing there
  if [ "$r_is_name" = 1 ]; then mapfile -t us < <($_nv_gx -C "$d" remote get-url --push --all "$r" 2>/dev/null)
  else us=("$(_nv_rewrite "$d" "$r")"); fi
  for u in "${us[@]}"; do
    case "$u" in
      file://*) u="${u#file://}"; case "$u" in */*) u="/${u#*/}";; *) continue;; esac       # any authority means the local path
                u="${u//\\/\\\\}"; u="$(printf '%b' "${u//%/\\x}")";;                   # percent-decode
      *://*) continue;;                                                                      # network URL
    esac
    [ "$u" != "${u%%:*}" ] && case "${u%%:*}" in */*) ;; *) continue;; esac                  # scp-style host:path
    case "$u" in   # a leading ~ / ~user is expanded by git's local receive-pack (HOME of this process, else the passwd entry); file://~ and /~ are NOT
      "~"|"~/"*) u="$HOME${u#\~}";;
      "~"*) k="${u#\~}"; k="${k%%/*}"; r="$(getent passwd "$k" 2>/dev/null | cut -d: -f6)"; [ -n "$r" ] && u="$r${u#\~"$k"}";;
    esac
    case "$u" in /*) ;; *) u="$top/$u";; esac
    # git's own lookup decides (enter_repo, strict=0): the guard no longer parses gitfiles or judges repository validity itself. It mirrors only the
    # candidate ORDER and the trailing-slash strip (_nv_enter) and asks `git rev-parse --resolve-git-dir` (git's is_git_directory + read_gitfile) which
    # real git directory each candidate is. A destination git cannot open (nothing exists, or an unusable gitfile) cannot be written; an unparsable resolver answer is refused (fail closed).
    _nv_enter "$u"; case $? in 1) continue;; 2) _nv_refuse "$lbl (git resolved the destination to a non-absolute path)";; esac
    k="$(_nv_rp "$_nv_k")"; _nv_hit "$k" && _nv_refuse "$lbl"
    _nv_hit "$_nv_rg" && _nv_refuse "$lbl"; _nv_hitid "$_nv_rg" && _nv_refuse "$lbl"
    _nv_meta "$_nv_rg" v; for _nv_x in "$_nv_gd" "$_nv_cd"; do [ -n "$_nv_x" ] && _nv_hit "$_nv_x" && _nv_refuse "$lbl"; done
    _nv_hitid "$_nv_gd" && _nv_refuse "$lbl"; _nv_hitid "$_nv_cd" && _nv_refuse "$lbl"
    [ -d "$k" ] && { _nv_meta "$k" v; [ -n "$_nv_tl" ] && _nv_hit "$_nv_tl" && _nv_refuse "$lbl (work tree)"; _nv_hitid "$_nv_tl" && _nv_refuse "$lbl (work tree)"; }
    [ -n "$_nv_rg" ] && _nv_gitclose "$lbl" "$_nv_rg" 1 v nosub   # the push writes objects/refs/logs there: close over THAT metadata only
  done
}
_nv_check_all() { # every identity/closure check below, re-runnable: it is called again right after the script's own pull/fetch (see RECHECK)
  [ "${#_nv_roots[@]}" -gt 0 ] || return 0
  _nv_seen=(); _nv_walked=(); _nv_mseen=(); _nv_subseen=(); _nv_pr=0; _nv_nopush=0
  _nv_lock="${MCPHOST_DEPLOY_LOCK_PATH:-$HOME/.cache/mcphost-deploy/redeploy.lock}"; _nv_cfg="$HOME/.config/vibeloop"
  # RELATIVE PATHS: each destination is expanded only against the base directory(ies) its actual write resolves from:
  #   cwd   script process (redirects, mkdir, git -C X, rm, mv, cat)                -> PRD_DIR CRATE MLEDGER BASELINE NOISE_FLOOR LOG CAL cfg/state/lock files
  #   prd   cwd + PRD_DIR (also passed as pathspec to `git -C $PRD_DIR add`)        -> EVD PROXY_EVD CL
  #   wev   cwd + $SYN (`cd $SYN && synthorg consume --out $WORK_EVD/...`)         -> WORK_EVD and its measure/proxy/noise-floor children
  #   build cwd + the build checkout (`rm -rf $tdir` here, `cd $wt && cargo build`) -> cargo target root and vibeloop-build-*
  #   git   cwd + every `git -C` directory (PRD_DIR CRATE SYN)                       -> GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY
  _nv_bc="$(_nv_rp "$PWD")"; _nv_bp="$(_nv_rp "$PRD_DIR")"; _nv_bk="$(_nv_rp "$CRATE")"; _nv_bs="$(_nv_rp "$SYN")"; _nv_bw="$(_nv_rp "$(_nv_build_wt "${_nv_built:-x}")")"
  _nv_exp() { local b bs; case "$1" in cwd) bs=("$_nv_bc");; prd) bs=("$_nv_bc");;   # EVD/PROXY_EVD/CL: only the script process writes them; PRD_DIR is a git PATHSPEC base there (index writes = git-dir closure), not a write base
     wev) bs=("$_nv_bc" "$_nv_bs");; build) bs=("$_nv_bc" "$_nv_bw");; *) bs=("$_nv_bc" "$_nv_bp" "$_nv_bk" "$_nv_bs");; esac
    case "$2" in /*) printf '%s\0' "$2";; *) for b in "${bs[@]}"; do printf '%s\0' "$(_nv_rp "$b/$2")"; done;; esac; }
  # exact destinations (and the directories above them): symlinked components resolved on the longest existing prefix
  for _nv_p in cwd:"$PRD_DIR" cwd:"$PRD_DIR/vibeloop" cwd:"$PRD_DIR/evidence" cwd:"$PRD_DIR/evidence/mcp-host" cwd:"$CRATE" cwd:"$MLEDGER" prd:"$EVD" prd:"$EVD/LATEST" prd:"$PROXY_EVD" \
      cwd:"$BASELINE" cwd:"$NOISE_FLOOR" prd:"$CL" cwd:"$LOG" cwd:"$(dirname "$LOG")" wev:"$WORK_EVD" wev:"$WORK_EVD/measure" wev:"$WORK_EVD/proxy" wev:"$WORK_EVD/noise-floor" cwd:"$DEPLOY" cwd:"$SYN" \
      cwd:"$SYN/runs" cwd:"$SYN/runs/mcp-host-project-consume" cwd:"$CAL" cwd:"$(dirname "$CAL")" cwd:"$_nv_cfg" cwd:"$_nv_cfg/harness-verified" cwd:"$_nv_cfg/harness-probe-last" \
      cwd:"$_nv_cfg/measure-cycle-skips" cwd:"$HOME/.cache/vibeloop" cwd:"$HOME/.cache/vibeloop/harness-probe" cwd:"$HOME/.cache/vibeloop-build" build:"$(cargo_target_root)" cwd:"$(_nv_build_wt "${_nv_built:-x}")" build:"$(_nv_build_td "${_nv_built:-x}")" \
      cwd:"$_nv_lock" cwd:"$(dirname "$_nv_lock")" cwd:"$ROLLED_BACK_STATE" cwd:"$(dirname "$ROLLED_BACK_STATE")"; do
    while IFS= read -r -d '' _nv_q; do _nv_hit "$(_nv_rp "$_nv_q")" && _nv_refuse "derived write path ${_nv_p#*:}"; done < <(_nv_exp "${_nv_p%%:*}" "${_nv_p#*:}")
  done
  # does the script's plain push recurse into submodules (push.recurseSubmodules on-demand/only, or submodule.recurse)?
  _nv_meta "$PRD_DIR"; _nv_x="$(_nv_g -C "$_nv_a" config --get push.recurseSubmodules 2>/dev/null)"
  case "$_nv_x" in on-demand|only) _nv_pr=1;; "") [ "$(_nv_g -C "$_nv_a" config --type=bool --get submodule.recurse 2>/dev/null)" = true ] && _nv_pr=1;; esac
  _nv_pushdest "PRD_DIR push destination" "$PRD_DIR"   # first: it records the remote NAME a recursive push hands to the submodules
  _nv_repo PRD_DIR "$PRD_DIR"; _nv_pr=0   # CRATE is only pulled/fetched, never pushed: no push policy applies to it
  _nv_repo CRATE "$CRATE"; _nv_trace
  for _nv_k in GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY; do   # write-redirecting variables: refuse only when they resolve into a vault
    [ -n "${!_nv_k:-}" ] || continue
    while IFS= read -r -d '' _nv_q; do
      _nv_hit "$(_nv_rp "$_nv_q")" && _nv_refuse "$_nv_k"; _nv_hitid "$_nv_q" && _nv_refuse "$_nv_k"
      case "$_nv_k" in GIT_DIR|GIT_COMMON_DIR|GIT_OBJECT_DIRECTORY) [ -d "$_nv_q" ] && _nv_close "$_nv_k" "$_nv_q" meta;; esac
    done < <(_nv_exp git "${!_nv_k}")
  done
  # symlink closure ONLY below trees the script writes through (not the whole work trees: reference links are fine)
  for _nv_p in cwd:"$PRD_DIR/vibeloop" prd:"$PRD_DIR/evidence" wev:"$WORK_EVD" cwd:"$HOME/.cache/vibeloop/harness-probe" cwd:"$HOME/.cache/vibeloop-build"; do
    while IFS= read -r -d '' _nv_q; do [ -e "$_nv_q" ] || [ -L "$_nv_q" ] && _nv_close "write dir ${_nv_p#*:}" "$_nv_q"; done < <(_nv_exp "${_nv_p%%:*}" "${_nv_p#*:}")
  done
  # derived build descendants (vibeloop-build-<tag>): the glob is expanded separately inside EACH base a relative cargo root resolves against
  while IFS= read -r -d '' _nv_q; do
    for _nv_e in "$_nv_q"/vibeloop-build-*; do [ -e "$_nv_e" ] || [ -L "$_nv_e" ] && _nv_close "build dir $_nv_e" "$_nv_e"; done
  done < <(_nv_exp build "$(cargo_target_root)")
}
_nv_check_all
mkdir -p "$WORK_EVD"
# <<< A1296 NOTES GUARD
mkdir -p "$EVD" "$PROXY_EVD" "$(dirname "$CAL")"; [ -f "$CAL" ] || echo 2 > "$CAL"
VIBELOOP_WATCHDOG_SECS="${VIBELOOP_WATCHDOG_SECS:-1200}"
SYNTHORG_SEED="${SYNTHORG_SEED:-0}"                                          # PRD-mcphost-measure-comparable req 5: fixed, never wall-clock.
COMPOSITION="${SYNTHORG_COMPOSITION:-corpora/mcphost/panel-composition.yaml}" # req 6: pinned, relative to $SYN.
CYCLE_SKIPS="$HOME/.config/vibeloop/measure-cycle-skips"
# req 10: STOP (written by vibeloop itself on plateau) no longer halts
# measurement — the plateau is a statement about PRDs, not an instruction to
# stop observing the endpoint. Only a human-deleted MEASURE-STOP does.
[ -f "$PRD_DIR/vibeloop/MEASURE-STOP" ] && { log "skip: MEASURE-STOP present: $(head -c 200 "$PRD_DIR/vibeloop/MEASURE-STOP" 2>/dev/null)"; exit 0; }
# req 11: an hourly timer racing cycles that run over an hour can starve this
# job forever on "skip: cycle running" alone — after three consecutive skips
# for that reason, wait for the cycle (bounded) instead of skipping a fourth.
if systemctl --user is-active --quiet claude-vibeloop-work.service; then
  skips=$(cat "$CYCLE_SKIPS" 2>/dev/null || echo 0); skips=${skips:-0}
  if [ "$skips" -ge 3 ]; then
    log "cycle running after $skips consecutive skips; waiting up to ${VIBELOOP_WATCHDOG_SECS}s"
    waited=0
    while systemctl --user is-active --quiet claude-vibeloop-work.service && [ "$waited" -lt "$VIBELOOP_WATCHDOG_SECS" ]; do
      sleep 10; waited=$((waited+10))
    done
    echo 0 > "$CYCLE_SKIPS"
    systemctl --user is-active --quiet claude-vibeloop-work.service && log "cycle still running after ${waited}s wait; proceeding anyway"
  else
    echo $((skips+1)) > "$CYCLE_SKIPS"; log "skip: cycle running"; exit 0
  fi
else
  echo 0 > "$CYCLE_SKIPS"
fi
since=$(date -u -d '1 hour ago' +%Y-%m-%dT%H:%M:%SZ)
awk -v s="$since" '$1 > s' "$HOME/brain/journal/vibeloop-auto.log" 2>/dev/null | grep -q 'quota-limited' && { log "skip: quota-limited in the last hour"; exit 0; }
since24=$(date -u -d '24 hours ago' +%Y-%m-%dT%H:%M:%SZ)
# req 2/4: sum sessions_spent (a missing field reads as 0), not lines — a
# refusal or a skip that opens no session must not bind the daily cap.
runs24=$(awk -v s="$since24" '$1 > s' "$MLEDGER" 2>/dev/null | grep -o 'sessions_spent=[0-9]*' | awk -F= '{sum+=$2} END{print sum+0}')
[ "$MAX_MEASURES_PER_DAY" -gt 0 ] && [ "$runs24" -ge "$MAX_MEASURES_PER_DAY" ] && { log "skip: daily cap ($runs24/$MAX_MEASURES_PER_DAY)"; exit 0; }
git -C "$PRD_DIR" pull -q --ff-only >/dev/null 2>&1
# --- what is built vs what is deployed ---
git -C "$CRATE" pull -q --ff-only >/dev/null 2>&1
git -C "$CRATE" fetch -q --tags origin >/dev/null 2>&1
# >>> A1296 NOTES RECHECK
# The pull/fetch above can bring in new content (a tracked symlink at a ledger/evidence path, new submodule or metadata links) AFTER the checks
# at the top. Re-run the complete check (same function, fresh visited sets) before the first write that depends on pulled content.
_nv_phase="after the script's own first effects: mkdir of evidence/calibration dirs, calibration file init, PRD_DIR pull, CRATE pull and tag fetch ran; no ledger write, commit or push, no build"
_nv_check_all
# <<< A1296 NOTES RECHECK
deployed=$(probe_deployed_version)
[ -z "$deployed" ] && { log "skip: hub healthz unreachable"; bus "{\"event\":\"hub-unreachable\",\"ts\":\"$(ts)\"}"; exit 0; }
# PRD-vibeloop-measure-deploy-last-pass req 1: target selection comes from
# `mcphost-deploy doctor` — the canonical main/last_pass/deployed-sha/drift
# reckoning `mcphost-deploy-refuse-ungated` already computes for its own
# `redeploy --sha ... --skip-if-ungated` gate — instead of this script's own
# git-tag/HEAD heuristic (rel_tag/built/build_ref, removed here) and its own
# hand-rolled extend-gate/autobuilder gate check (removed below with the old
# GATE RED branch). Single source of truth for "is prod behind a green
# main?", per SKILL.md's shipping-contract doctrine: new shipping/gate
# responsibilities are added at their one authority, not re-enumerated here.
doctor_txt=$( cd "$DEPLOY" && timeout 30 uv run mcphost-deploy doctor --host "$HOST" 2>&1 )
doctor_rc=$?
if [ "$doctor_rc" -ne 0 ] || [ -z "$doctor_txt" ]; then
  log "skip: mcphost-deploy doctor unreachable/failed (rc=$doctor_rc): $(printf '%s' "$doctor_txt" | head -c 200)"
  # req 6/AC7: doctor-unreachable is a recorded deploy outcome now, not a
  # silent skip -- no last_pass was ever read, so deploy_range is empty.
  echo "$(ts) version=$deployed $(deploy_ledger_fields skipped doctor-unreachable "" "$deployed") sessions_spent=0" >> "$MLEDGER"
  git -C "$PRD_DIR" add vibeloop/measure-ledger.md && git -C "$PRD_DIR" commit -q -m "measure: skip, doctor unreachable" -- vibeloop/measure-ledger.md && git -C "$PRD_DIR" push -q 2>/dev/null
  exit 0
fi
read -r doc_main doc_last_pass doc_deployed doc_drift <<< "$(doctor_parse <<< "$doctor_txt")"
DRIFT_FIELD=$(deploy_drift_field "$doc_drift")
[ -z "$doc_main" ] && { log "skip: doctor output unparseable: $(printf '%s' "$doctor_txt" | head -c 200)"; exit 0; }
# PRD-mcphost-baseline-anchor req 3/AC4: a candidate run is refused before
# any session opens (redeploy, harness probe, or truth-tier consume all sit
# below this) when the standing baseline names a version other than what's
# deployed now. A plain run is never refused here — it's the mechanism that
# re-anchors a stale baseline (below, once its own measurement completes).
if [ "$VIBELOOP_CANDIDATE" = 1 ]; then
  bv=$(baseline_version)
  if [ -n "$bv" ] && [ "$bv" != "$deployed" ]; then
    log "candidate run refused: baseline stale (baseline=$bv deployed=$deployed)"
    echo "$(ts) version=$deployed candidate_refused=1 baseline=baseline_stale baseline_version=$bv deployed_version=$deployed $DRIFT_FIELD sessions_spent=0" >> "$MLEDGER"
    git -C "$PRD_DIR" add vibeloop/measure-ledger.md && git -C "$PRD_DIR" commit -q -m "measure: candidate refused, baseline stale ($bv != $deployed)" -- vibeloop/measure-ledger.md && git -C "$PRD_DIR" push -q 2>/dev/null
    bus "{\"event\":\"baseline-stale\",\"baseline_version\":\"$bv\",\"deployed_version\":\"$deployed\",\"ts\":\"$(ts)\"}"
    exit 0
  fi
fi
cal=$(cat "$CAL"); reason=""; redeployed=0
# PRD-mcphost-deploy-on-green-land requirement 2/5 (P0/AC6): take the SAME
# shared lock `deploy-on-land`'s `redeploy_lock`/`constants.
# redeploy_lock_path()` uses before deciding anything -- `flock(2)` locks
# are keyed by the underlying file, not which program opened it, so this
# and Python's `fcntl.flock` on the same path genuinely exclude each other.
# Held for the whole decision+redeploy window below (released before the
# harness-probe/truth-tier tail, which can run minutes and has nothing to
# do with mutual exclusion on the box).
REDEPLOY_LOCK_PATH="${MCPHOST_DEPLOY_LOCK_PATH:-$HOME/.cache/mcphost-deploy/redeploy.lock}"
mkdir -p "$(dirname "$REDEPLOY_LOCK_PATH")"
exec 9>"$REDEPLOY_LOCK_PATH"
if ! flock -w 300 9; then
  log "skip: redeploy lock busy (deploy-on-land or another measure cycle holds it)"
  exit 0
fi
target=$(lastpass_target "$doc_last_pass" "$doc_deployed")
# requirement 5/AC6: deployed == last_pass is the on-land idempotence case
# this requirement exists for -- distinct from "no last_pass known at all"
# (empty/"none"), which stays silent here exactly as before.
if [ "${target%% *}" != redeploy ] && [ -n "$doc_last_pass" ] && [ "$doc_last_pass" != "none" ] && [ "$doc_last_pass" = "$doc_deployed" ]; then
  log "redeploy skipped (on-land already)"
  echo "$(ts) version=$deployed redeploy=skipped cause=on-land-already last_pass=$doc_last_pass $(deploy_ledger_fields skipped on-land-already "" "$doc_deployed") $DRIFT_FIELD sessions_spent=0" >> "$MLEDGER"
  git -C "$PRD_DIR" add vibeloop/measure-ledger.md && git -C "$PRD_DIR" commit -q -m "measure: redeploy skipped, on-land already deployed last_pass=$doc_last_pass" -- vibeloop/measure-ledger.md && git -C "$PRD_DIR" push -q 2>/dev/null
fi
# PRD-vibeloop-measure-self-authorized-redeploy: the deploy-outcome fields
# every ledger line from here on carries (Goals: "one deploy outcome per
# run with its cause"). Default is "nothing was due this cycle" -- the
# redeploy branch below overwrites all four the moment it decides otherwise.
deploy_outcome=not-due; deploy_cause=none; deploy_range=""; deployed_sha_field="$doc_deployed"
if [ "${target%% *}" = redeploy ]; then
  lp_sha="${target#redeploy }"
  # req 1/2: the authorization range is built from the SAME doctor read used
  # to pick this target -- $doc_deployed and $lp_sha are both this run's own
  # variables, never a cached file. $deployed is the healthz semantic version
  # (e.g. "0.43.0"), never a sha -- mcphost-deploy's authorize check compares
  # against its own sha-based deployed reckoning and refuses on a version-vs-
  # sha mismatch (observed live 2026-09-12T12:52Z: authorize
  # '0.43.0..0f24e14...' did not match 'bb5b466...0f24e14...'). doc_deployed
  # is the sha doctor_parse just read from the same doctor call.
  authorize_range=$(deploy_authorize_range "$doc_deployed" "$lp_sha")
  if rolled_back_pending "$ROLLED_BACK_STATE" "$lp_sha"; then
    # req 8/AC8: the same range already rolled back once -- do not retry it
    # every hour; wait for last_pass itself to move (a new green build).
    log "skip: rolled-back-pending-new-green for last_pass=$lp_sha (range $authorize_range)"
    deploy_outcome=skipped; deploy_cause=rolled-back-pending-new-green; deploy_range="$authorize_range"
  else
  # req 1: build exactly the sha doctor named as last_pass. `doctor` only
  # ever names a TAGGED sha (GitLog.last_pass_sha() reads the newest tag),
  # so the tag itself is the build_ref -- same worktree-off-root machinery
  # the old release-tag path used (PRD-build-worktree-targets-off-root).
  rel_tag=$(git -C "$CRATE" describe --tags --exact-match "$lp_sha" 2>/dev/null)
  if [ -z "$rel_tag" ]; then
    log "skip: doctor last_pass=$lp_sha has no matching tag in $CRATE — can't resolve a build target"
    deploy_outcome=skipped; deploy_cause=unresolvable-last-pass; deploy_range="$authorize_range"
    echo "$(ts) version=unknown redeploy=skipped cause=unresolvable-last-pass last_pass=$lp_sha $(deploy_ledger_fields "$deploy_outcome" "$deploy_cause" "$deploy_range" "$deployed_sha_field") $DRIFT_FIELD sessions_spent=0" >> "$MLEDGER"
    git -C "$PRD_DIR" add vibeloop/measure-ledger.md && git -C "$PRD_DIR" commit -q -m "measure: last_pass $lp_sha unresolvable, redeploy skipped" -- vibeloop/measure-ledger.md && git -C "$PRD_DIR" push -q 2>/dev/null
    exit 0
  fi
  built="${rel_tag#v}"
# >>> A1296 NOTES RECHECK
  # the real checkout / target dir names are known only now (the tag can contain path separators): re-run the complete check with them
  _nv_phase="after pulls/fetch and the earlier ledger/evidence/probe steps (those ran; the tag checkout, target dir removal and cargo build have not)"
  _nv_built="$built"; _nv_check_all
  # The tag checkout is created INSIDE the library's build_tag_worktree and may contain tracked symlinks (e.g. out -> Notes with BUILD_TARGET_ROOT=out)
  # that make the target dir / cargo write reach a vault. Shadow the library function with the SAME steps plus a full re-check after the worktree
  # add and BEFORE the first effect that depends on the checkout (target dir removal, cargo build). A refusal exits 78 from this function's own
  # command-substitution shell, before any of those effects; the call site below turns rc 78 into the script's exit.
  build_tag_worktree() {
    local crate="$1" b="$2" build_ref="$3" logfile="${4:-/dev/null}" wt tdir
    wt="$(_nv_build_wt "$b")"; tdir="$(_nv_build_td "$b")"
    git -C "$crate" worktree remove --force "$wt" >/dev/null 2>&1 || true
    git -C "$crate" worktree add --detach -f "$wt" "$build_ref" >>"$logfile" 2>&1 || return 1
    _nv_phase="after the tag checkout (worktree add) ran; target dir removal and cargo build have not"
    _nv_built="$b"; _nv_check_all
    if ! ( cd "$wt" && CARGO_TARGET_DIR="$tdir" cargo build --release -q ) >>"$logfile" 2>&1; then
      rm -rf "$tdir"
      git -C "$crate" worktree remove --force "$wt" >/dev/null 2>&1
      return 1
    fi
    echo "$tdir/release/mcphost"
  }
# <<< A1296 NOTES RECHECK
  log "hub behind: last_pass $rel_tag ($lp_sha) ahead of deployed ($doc_deployed) — building the tag"
  # PRD-build-worktree-targets-off-root: CARGO_TARGET_DIR lives under
  # cargo_target_root() (off the root filesystem), not under the worktree
  # itself; build_tag_worktree cleans up both worktree and target dir on
  # its own failure.
  BUILT_BIN="$(build_tag_worktree "$CRATE" "$built" "$rel_tag" "$LOG")" || { _nv_rc=$?; [ "$_nv_rc" -eq 78 ] && exit 78; log "build failed at $rel_tag"; exit 0; }
  bin_v=$("$BUILT_BIN" version 2>/dev/null | awk '{print $NF}')
  if [ "$bin_v" != "$built" ]; then
    log "skip: built binary reports $bin_v, manifest says $built"; cleanup_tag_worktree "$CRATE" "$built"; exit 0
  fi
  log "redeploying last_pass $lp_sha ($built) from $BUILT_BIN"
  # PRD-mcphost-deployed-head req 2/3/7, AC1/AC2/AC8: capture the tool's own
  # exit code (not just success/fail) and its stdout (the probe's
  # [ok]/[FAIL] check lines + compat_check verdict) so the ledger line below
  # can record from/to versions, `deploy_failed` with the numeric exit code,
  # and the probe result — not just a journal-only note. `--skip-if-ungated`
  # is redeploy_mod's OWN gate check (PRD-mcphost-deploy-refuse-ungated) —
  # doctor and this flag must agree, but the flag is authoritative: it's the
  # one enforced at the actual deploy boundary.
  #
  # PRD-vibeloop-measure-self-authorized-redeploy req 1/5: the authorized
  # path adds exactly two flags plus one env var on top of the existing
  # invocation -- MEASURE_UNATTENDED_DEPLOY=off is the only thing that
  # drops them, reverting to the old (always-refused-on-a-migration) call.
  hub_before="$deployed"
  redeploy_rc=0
  unattended=0; unattended_deploy_enabled && unattended=1
  redeploy_args=(redeploy --host "$HOST" --binary "$BUILT_BIN" --sha "$lp_sha" --skip-if-ungated)
  if [ "$unattended" = 1 ]; then
    while IFS= read -r f; do redeploy_args+=("$f"); done < <(redeploy_migrate_flags 1)
    redeploy_out=$( cd "$DEPLOY" && MCPHOST_DEPLOY_AUTHORIZE="$authorize_range" timeout 900 uv run mcphost-deploy "${redeploy_args[@]}" 2>&1 ) || redeploy_rc=$?
  else
    redeploy_out=$( cd "$DEPLOY" && timeout 900 uv run mcphost-deploy "${redeploy_args[@]}" 2>&1 ) || redeploy_rc=$?
  fi
  echo "$redeploy_out" >> "$LOG"
  # the detached worktree AND its cargo target-dir have served their
  # purpose — free both now, redeploy succeeded or failed (req 5).
  cleanup_tag_worktree "$CRATE" "$built"
  if [ "$redeploy_rc" -eq 0 ] && printf '%s' "$redeploy_out" | grep -q '^redeploy  skipped'; then
    # Defensive: doctor said last_pass was gated but the tool's own
    # (authoritative) check at deploy time disagreed -- e.g. a gate verdict
    # cache changed between the doctor read and this call. Never claim a
    # deploy happened; fall through to the req-2 clean-skip path below,
    # exactly as if target had been "measure".
    :
  else
    read -r deploy_outcome deploy_cause <<< "$(classify_deploy_outcome "$redeploy_rc" "$redeploy_out")"
    deploy_range="$authorize_range"
    # req 5/AC6: the killswitch names ITS OWN reason -- whatever cause the
    # tool's journal printed is a moot point when this step never even
    # tried to authorize the migration.
    [ "$unattended" != 1 ] && deploy_cause=disabled-by-step
    if [ "$deploy_outcome" = deployed ]; then
      deployed=$(probe_deployed_version)
      # deployed_sha (P0 req 3) is a sha, not the healthz semantic version --
      # the tool only ever returns 0 here after its own probe confirmed
      # $lp_sha is serving, so that's the post-run doctor-shaped truth
      # without a second live doctor round-trip.
      deployed_sha_field="$lp_sha"
      log "redeploy ok: hub now $deployed"; echo 2 > "$CAL"; cal=2; reason="new-version"; redeployed=1
      compat=$(echo "$redeploy_out" | grep -o 'compat_check: [a-z]*' | head -1 | awk '{print $2}'); compat=${compat:-unknown}
      # req 1/AC1: the redeploy event's own ledger + journal lines — from/to
      # versions, the last_pass sha it targeted, deploy_drift, and the probe
      # result. A successful `mcphost-deploy redeploy` only ever returns exit
      # 0 when its own probe already passed, so probe=pass is exact here.
      log "redeploy  target=last_pass sha=$lp_sha"
      echo "$(ts) version=$built redeploy=ok target=last_pass sha=$lp_sha from=$hub_before to=$deployed probe=pass compat_check=$compat $(deploy_ledger_fields "$deploy_outcome" "$deploy_cause" "$deploy_range" "$deployed_sha_field") $DRIFT_FIELD sessions_spent=0" >> "$MLEDGER"
      git -C "$PRD_DIR" add vibeloop/measure-ledger.md && git -C "$PRD_DIR" commit -q -m "measure: redeploy $hub_before -> $deployed ok (last_pass $lp_sha), probe pass" -- vibeloop/measure-ledger.md && git -C "$PRD_DIR" push -q 2>/dev/null
      bus "{\"event\":\"redeploy-ok\",\"from\":\"$hub_before\",\"to\":\"$deployed\",\"ts\":\"$(ts)\"}"
      # a landed deploy proves the range is no longer stuck rolled-back.
      clear_rolled_back_pending "$ROLLED_BACK_STATE"
      # req 3/AC3/AC4: proxy gate runs immediately after a successful redeploy,
      # before the harness probe or any truth-tier session — a zero-bootstrap
      # result writes its own terminal ledger line and this script exits here.
      proxy_out="$PROXY_EVD/$deployed-$(date -u +%Y%m%dT%H%M%SZ)"
      run_proxy_gate "$deployed" "$URL" "$proxy_out" || exit 0
      # PRD-mcphost-seed-noise-floor requirement 1/4: two more proxy-tier
      # legs at two more pinned seeds, riding the gate that just passed as
      # leg one. Never guarded with `|| exit 0` — a sweep failure must
      # never turn the gate red (AC4); run_noise_floor_sweep always
      # returns 0 and records its own incomplete/skip state in the ledger.
      run_noise_floor_sweep "$deployed" "$URL" "$proxy_out/measure.json" "$SYNTHORG_SEED"
    else
      # req 4/AC3/AC4: a refused or rolled-back deploy is NOT an error for
      # this step — $deployed (the hub's serving version) is unchanged, the
      # outcome/cause are recorded, and the run falls through to measure
      # whatever is still deployed (no early `exit 0` here anymore) so the
      # loop stays green and measuring. deployed_sha stays $doc_deployed --
      # the sha this run's own doctor read said was serving before the
      # (failed) attempt; nothing changed it.
      deployed_sha_field="$doc_deployed"
      [ "$deploy_outcome" = rolled-back ] && record_rolled_back_pending "$ROLLED_BACK_STATE" "$lp_sha"
      # PRD-mcphost-deploy-incompatible-migration requirement 4: re-reading
      # `doctor` right after names how many consecutive cycles this streak
      # is now at, in this same run record, rather than only in the next
      # cycle's separately-timed doctor read.
      deploy_refused_field=""
      if [ "$redeploy_rc" -eq 5 ]; then
        refused_doctor_txt=$( cd "$DEPLOY" && timeout 30 uv run mcphost-deploy doctor --host "$HOST" 2>&1 )
        refused_n=$(echo "$refused_doctor_txt" | grep -oE 'deploy_refused_cycles=[0-9]+' | head -1 | cut -d= -f2)
        deploy_refused_field=" deploy_refused=${refused_n:-1}"
      fi
      log "redeploy $deploy_outcome rc=$redeploy_rc (hub still $deployed) cause=$deploy_cause — continuing to measure"
      echo "$(ts) version=$built deploy_failed=1 exit_code=$redeploy_rc redeploy=FAILED-rolled-back-to-$deployed measured=no $(deploy_ledger_fields "$deploy_outcome" "$deploy_cause" "$deploy_range" "$deployed_sha_field") $DRIFT_FIELD sessions_spent=0$deploy_refused_field" >> "$MLEDGER"
      git -C "$PRD_DIR" add vibeloop/measure-ledger.md && git -C "$PRD_DIR" commit -q -m "measure: last_pass redeploy $lp_sha $deploy_outcome rc=$redeploy_rc (cause=$deploy_cause)" -- vibeloop/measure-ledger.md && git -C "$PRD_DIR" push -q 2>/dev/null
      bus "{\"event\":\"redeploy-$deploy_outcome\",\"version\":\"$built\",\"exit_code\":$redeploy_rc,\"cause\":\"$deploy_cause\",\"ts\":\"$(ts)\"}"
      # no `exit 0` here (req 4) — falls through to the measure tail below.
    fi
  fi
  fi
fi
# requirement 2/5 (P0/AC6): release the shared lock now -- the decision and
# any redeploy this cycle made are done; the harness-probe/truth-tier tail
# below has nothing to do with mutual exclusion on the box and can run
# minutes, so it must not hold `deploy-on-land` out for that long.
flock -u 9
if [ "$redeployed" -ne 1 ]; then
  # req 2: nothing new gated to ship (target=measure), or the tool's own
  # gate check disagreed with doctor's read and skipped defensively above --
  # either way this is the clean-skip path: journal it once, never a
  # failed-redeploy/rollback line, and still measure whatever is running.
  if [ -n "$doc_main" ] && [ "$doc_main" != "$doc_last_pass" ]; then
    log "redeploy  skipped  (cause=ungated sha=$doc_main deployed=$doc_deployed)"
    echo "$(ts) version=$deployed redeploy=skipped cause=ungated head=$doc_main $(deploy_ledger_fields "$deploy_outcome" "$deploy_cause" "$deploy_range" "$deployed_sha_field") $DRIFT_FIELD sessions_spent=0" >> "$MLEDGER"
    git -C "$PRD_DIR" add vibeloop/measure-ledger.md && git -C "$PRD_DIR" commit -q -m "measure: redeploy skipped, head ungated (last_pass already deployed)" -- vibeloop/measure-ledger.md && git -C "$PRD_DIR" push -q 2>/dev/null
  fi
  if [ "$cal" -gt 0 ]; then reason="calibration($cal left)"
  else
    log "skip: $deployed already measured, no calibration runs left"
    echo "$(ts) version=$deployed $(deploy_ledger_fields "$deploy_outcome" "$deploy_cause" "$deploy_range" "$deployed_sha_field") sessions_spent=0" >> "$MLEDGER"
    git -C "$PRD_DIR" add vibeloop/measure-ledger.md && git -C "$PRD_DIR" commit -q -m "measure: skip, no calibration left ($deployed)" -- vibeloop/measure-ledger.md && git -C "$PRD_DIR" push -q 2>/dev/null
    exit 0
  fi
fi
# --- harness gate: measure only once a live session has completed signup -> publish -> call ---
VER="$HOME/.config/vibeloop/harness-verified"; PROBE_LAST="$HOME/.config/vibeloop/harness-probe-last"; PROBE_EVERY="${HARNESS_PROBE_SECS:-21600}"
if [ ! -f "$VER" ]; then
  now=$(date +%s); last=$(cat "$PROBE_LAST" 2>/dev/null | cut -d' ' -f1); last=${last:-0}
  last_head=$(cat "$PROBE_LAST" 2>/dev/null | cut -d' ' -f2); syn_head=$(git -C "$SYN" rev-parse --short HEAD 2>/dev/null)
  # The backoff only applies while the harness is unchanged: a new synthorg commit re-probes at once
  # (2026-09-04: a scorer fix shipped at 04:16Z and the probe sat on its 6 h backoff until 08:45Z).
  if [ "$last_head" = "$syn_head" ] && [ $((now-last)) -lt "$PROBE_EVERY" ]; then log "skip: harness unverified; next probe in $(( (PROBE_EVERY-(now-last))/60 )) min (synthorg $syn_head unchanged)"; exit 0; fi
  echo "$now $syn_head" > "$PROBE_LAST"; pd="$HOME/.cache/vibeloop/harness-probe"; rm -rf "$pd" "$SYN/runs/mcp-host-project-consume"; mkdir -p "$pd"
  log "harness probe: one live session (signup -> publish -> call?)"
  ( cd "$SYN" && SYNTHORG_LLM_MODE=record SYNTHORG_LLM_BACKEND=cli ANTHROPIC_MODEL="${SYNTHORG_MODEL_MID:-claude-sonnet-4-6}" timeout 900 uv run synthorg consume "$BRIEF" --endpoint "$URL" --out "$pd" --seed "$SYNTHORG_SEED" --composition "$COMPOSITION" --segments rapid_prototyper --panel 1 --deployed-version "$deployed" ) >> "$LOG" 2>&1
  verdict=$(python3 - "$pd/ledger.jsonl" <<'PY2'
import json,sys
try: rows=[json.loads(l) for l in open(sys.argv[1]) if l.strip()]
except Exception: print("no-ledger"); sys.exit()
r=rows[-1] if rows else {}
ok = r.get("t_first_own_call") is not None and (r.get("accuracy") or 0) > 0
print("pass" if ok else f"fail t_first_publish={r.get('t_first_publish')} t_first_own_call={r.get('t_first_own_call')} accuracy={r.get('accuracy')} family={r.get('failure_family')} cost={r.get('cost_usd')}")
PY2
)
  read -r probe_usd probe_known <<< "$(sum_session_cost "$pd/ledger.jsonl")"
  ledger_cost probe "$probe_usd" "$deployed" "$probe_known"
  if [ "$verdict" = "pass" ]; then
    date -u +%FT%TZ > "$VER"; log "harness probe PASS — measurement enabled from now on"
    # req 1: a probe that ran spends one session — the day's cap must see it.
    echo "$(ts) version=$deployed harness-probe=PASS $(deploy_ledger_fields "$deploy_outcome" "$deploy_cause" "$deploy_range" "$deployed_sha_field") $DRIFT_FIELD sessions_spent=1" >> "$MLEDGER"
    git -C "$PRD_DIR" add vibeloop/measure-ledger.md "$CL" && git -C "$PRD_DIR" commit -q -m "measure: harness probe passed on $deployed" -- vibeloop/measure-ledger.md "$CL" && git -C "$PRD_DIR" push -q 2>/dev/null
    bus "{\"event\":\"harness-verified\",\"ts\":\"$(ts)\"}"
  else
    log "harness probe FAIL ($verdict) — not measuring; will re-probe in $((PROBE_EVERY/3600))h"
    cleanup_field=$(cleanup_tenants)
    echo "$(ts) version=$deployed harness-probe=FAIL $verdict $(deploy_ledger_fields "$deploy_outcome" "$deploy_cause" "$deploy_range" "$deployed_sha_field") $DRIFT_FIELD sessions_spent=1${PROXY_FIELD} $cleanup_field" >> "$MLEDGER"
    # PRD-mcphost-seed-noise-floor: a sweep may have already landed
    # noise-floor.json + its own ledger line before the harness probe
    # failed and exited here — thread it into this commit (when it
    # exists — `git add` on a not-yet-written path is fatal, not a no-op)
    # so it's never stranded uncommitted.
    add_paths=("$PROXY_EVD" vibeloop/measure-ledger.md "$CL")
    [ -f "$NOISE_FLOOR" ] && add_paths+=(vibeloop/noise-floor.json)
    git -C "$PRD_DIR" add "${add_paths[@]}" && git -C "$PRD_DIR" commit -q -m "measure: harness probe failed on $deployed" -- "${add_paths[@]}" && git -C "$PRD_DIR" push -q 2>/dev/null
    exit 0
  fi
fi
# --- measure ---
final_out="$EVD/$deployed-$(date -u +%Y%m%dT%H%M%SZ)"; out="$WORK_EVD/measure/$(basename "$final_out")"; mkdir -p "$out"; rm -rf "$SYN/runs/mcp-host-project-consume"
log "measure start version=$deployed reason=$reason out=$out"
# req 5/6/7: fixed seed + pinned composition + fail-before-any-call on a
# panel the corpus can't serve, instead of a wall-clock seed and a
# re-derived-per-run panel that check_comparable/attribution can't use.
# SYNTHORG_JUDGE_PROVIDER (PRD-cross-model-judge): when set in limits, consume
# re-judges every session on the second provider and fills
# measure.json.judge_agreement (advisory; degrades silently if codex is
# unauthenticated). VIBELOOP_COMPARE_INCUMBENT=1 adds the incumbent-compare leg
# (switch verdicts per segment) to every truth-tier measure — roughly doubles
# the run's sessions. Both are operator decisions of 2026-09-08.
( cd "$SYN" && SYNTHORG_LLM_MODE=record SYNTHORG_LLM_BACKEND=cli SYNTHORG_LLM_CONCURRENCY="${SYNTHORG_LLM_CONCURRENCY:-4}" ANTHROPIC_MODEL="${SYNTHORG_MODEL_MID:-claude-sonnet-4-6}" SYNTHORG_JUDGE_PROVIDER="${SYNTHORG_JUDGE_PROVIDER:-}" timeout 5400 uv run synthorg consume "$BRIEF" --endpoint "$URL" --out "$out" --seed "$SYNTHORG_SEED" --composition "$COMPOSITION" --strict-segments --deployed-version "$deployed" ${VIBELOOP_COMPARE_INCUMBENT:+--compare-incumbent} ) >> "$LOG" 2>&1; rc=$?
# req 1: the truth tier just finished (success or failure) — clean up now,
# before either branch below writes the run's terminal ledger line.
cleanup_field=$(cleanup_tenants)
if [ ! -f "$out/measure.json" ]; then
  # req 1: no measure.json means no observably-completed session to count —
  # ledger.jsonl is only ever written once, at the end of a successful
  # consume run, so a killed/failed run leaves nothing on disk to sum from.
  ns=0; [ -f "$out/ledger.jsonl" ] && ns=$(wc -l < "$out/ledger.jsonl" 2>/dev/null || echo 0)
  log "measure FAILED rc=$rc (no measure.json) sessions_spent=$ns"
  echo "$(ts) version=$deployed reason=$reason measured=FAILED rc=$rc $(deploy_ledger_fields "$deploy_outcome" "$deploy_cause" "$deploy_range" "$deployed_sha_field") $DRIFT_FIELD sessions_spent=$ns${PROXY_FIELD} $cleanup_field" >> "$MLEDGER"
  if [ "$ns" -gt 0 ]; then
    read -r fail_usd fail_known <<< "$(sum_session_cost "$out/ledger.jsonl")"
    ledger_cost measure "$fail_usd" "$deployed" "$fail_known"
  fi
  rmdir "$out" 2>/dev/null
  # land whatever's left (usually nothing, rmdir already cleaned the empty
  # case) so the final catch-all `git add "$EVD"` below can see it.
  [ -d "$out" ] && land_evidence "$out" "$final_out"
  out="$final_out"
else
  summary=$(python3 - "$out/measure.json" <<'PY'
import json,sys;d=json.load(open(sys.argv[1]))
seg=d.get('by_segment') or {}
print(f"satisfaction={d.get('satisfaction')} wow_rate={d.get('wow_rate')} sessions={d.get('sessions')} failures={json.dumps(d.get('failures'))} segments={len(seg)}")
PY
)
  ns=$(python3 -c "import json;print(json.load(open('$out/measure.json')).get('sessions',0))" 2>/dev/null || echo 0)
  read -r meas_usd meas_known <<< "$(sum_session_cost "$out/ledger.jsonl")"
  ledger_cost measure "$meas_usd" "$deployed" "$meas_known"
  # req 3: fold this run's deploy decision into measure.json itself, not
  # just the ledger line — a later reader of the evidence directory alone
  # (no ledger context) still sees what the deploy step did this cycle.
  merge_deploy_fields_json "$out/measure.json" "$deploy_outcome" "$deploy_cause" "$deploy_range" "$deployed_sha_field"
  # PRD-mcphost-baseline-anchor req 2: the prior-run-of-the-same-version
  # comparison this used to be (req 9) is superseded, not kept alongside —
  # lift now runs against whatever run.baseline.json names, read before this
  # run has any chance to become the new baseline itself (below), so a
  # run's own baseline write never turns it into a self-comparison.
  lift_field=""
  base_dir=$(baseline_run_dir)
  if [ -n "$base_dir" ] && [ -d "$base_dir" ]; then
    if lift_txt=$(cd "$SYN" && uv run synthorg lift --baseline "$base_dir" --candidate "$out" --out "$out/lift.json" 2>&1); then
      lift_field=" lift=\"$(echo "$lift_txt" | tr '\n' ' ' | tr -d '"')\""
    else
      lift_field=" lift_error=\"$(echo "$lift_txt" | tr '\n' ' ' | tr -d '"')\""
    fi
    # PRD-mcphost-harness-sample-size req 3 (operator decision 2026-09-08):
    # after the first lift, extend ONLY the segments lift left `undecided`,
    # VIBELOOP_EXTEND_ROUNDS rounds of VIBELOOP_EXTEND_ADD sessions each
    # (limits: 1 × 3 → at most 6 per segment; lift's own
    # --max-sessions-per-segment stays the ceiling), re-lifting after each
    # round. `--extend` refuses baseline-role runs and moved endpoints itself,
    # so a baseline is never grown here. A failed round logs and stops; the
    # first lift's result stands.
    if [ -f "$out/lift.json" ] && [ "${VIBELOOP_EXTEND_ROUNDS:-0}" -gt 0 ]; then
      for round in $(seq 1 "${VIBELOOP_EXTEND_ROUNDS}"); do
        # lift.json's per-segment list is `segments` (an array of {segment, decision:{decision,n,...}, satisfaction:{...}});
        # `by_segment` is accepted as a fallback for older lift outputs. Reading the wrong key silently
        # yields "nothing undecided" — which is exactly what happened on the first 0.27.0 candidate (2026-09-08 16:03Z).
        und=$(python3 -c "import json;d=json.load(open('$out/lift.json'));segs=d.get('segments') or d.get('by_segment') or [];print(','.join(s['segment'] for s in segs if (s.get('decision') or {}).get('decision')=='undecided'))" 2>/dev/null)
        [ -n "$und" ] || { log "extend: every segment decided after round $((round-1))"; break; }
        log "extend round $round: undecided=$und add=${VIBELOOP_EXTEND_ADD:-3}"
        ext_rc=0
        # req 8 (2026-09-08T22:05Z re-lift refusal): an extend round that ran in non-compare
        # mode against a compare-mode truth run left measure.json without compare_incumbent,
        # and synthorg lift refused with "compare mode mismatch (baseline='compare',
        # candidate='non-compare')" — extension sessions must run in the same mode as the
        # run they extend, so this carries the identical conditional flag forward.
        ( cd "$SYN" && SYNTHORG_LLM_MODE=record SYNTHORG_LLM_BACKEND=cli SYNTHORG_LLM_CONCURRENCY="${SYNTHORG_LLM_CONCURRENCY:-4}" ANTHROPIC_MODEL="${SYNTHORG_MODEL_MID:-claude-sonnet-4-6}" SYNTHORG_JUDGE_PROVIDER="${SYNTHORG_JUDGE_PROVIDER:-}" timeout 3600 uv run synthorg consume "$BRIEF" --extend "$SYN/runs/mcp-host-project-consume" --segments "$und" --add "${VIBELOOP_EXTEND_ADD:-3}" --out "$out" --endpoint "$URL" --deployed-version "$deployed" ${VIBELOOP_COMPARE_INCUMBENT:+--compare-incumbent} ) >> "$LOG" 2>&1 || ext_rc=$?
        # (--extend names synthorg's own run directory — the one holding config.yaml/traces that the
        #  truth-tier consume just wrote — while --out stays the evidence dir; passing the evidence
        #  dir to --extend fails with FileNotFoundError config.yaml, seen 2026-09-08T17:04Z)
        if [ "$ext_rc" -ne 0 ]; then log "extend round $round failed rc=$ext_rc — keeping the pre-extend lift"; break; fi
        if lift_txt=$(cd "$SYN" && uv run synthorg lift --baseline "$base_dir" --candidate "$out" --out "$out/lift.json" 2>&1); then
          lift_field=" lift=\"$(echo "$lift_txt" | tr '\n' ' ' | tr -d '"')\" extend_rounds=$round"
        else
          lift_field=" lift_error=\"$(echo "$lift_txt" | tr '\n' ' ' | tr -d '"')\" extend_rounds=$round"
        fi
      done
      # session count and cost now include the extension rounds
      ns=$(python3 -c "import json;print(json.load(open('$out/measure.json')).get('sessions',0))" 2>/dev/null || echo "$ns")
    fi
  fi
  # land the finished run into the PRD checkout now — this is the last point
  # anything reads/writes it as a work-in-progress. Everything from here on
  # (baseline.json's run_dir, EVD/LATEST, the ledger's dir= field, and the
  # final git add) must name the landed, committed path, not the work dir.
  land_evidence "$out" "$final_out"; out="$final_out"
  # req 1/3/4/AC1/AC3/AC5: a plain (non-candidate) comparable run sets the
  # baseline when none stands yet, or re-anchors it when the standing one
  # names a version other than what's deployed now. A candidate run, or a
  # run that predates comparability, never touches baseline.json.
  baseline_field=""
  if [ "$VIBELOOP_CANDIDATE" != 1 ]; then
    read -r elig elig_seed elig_corpus_fp elig_comp_fp elig_sessions <<< "$(measure_comparability "$out/measure.json")"
    if [ "$elig" = "eligible" ]; then
      cur_bv=$(baseline_version)
      if [ -z "$cur_bv" ]; then
        write_baseline "$out" "$deployed" "$elig_seed" "$elig_corpus_fp" "$elig_comp_fp" "$elig_sessions"
        baseline_field=" baseline=baseline_set"
        log "baseline_set: $out ($deployed)"
        git -C "$PRD_DIR" add vibeloop/baseline.json && git -C "$PRD_DIR" commit -q -m "measure: baseline_set at $deployed ($(basename "$out"))" -- vibeloop/baseline.json && git -C "$PRD_DIR" push -q 2>/dev/null
        bus "{\"event\":\"baseline-set\",\"version\":\"$deployed\",\"run_dir\":\"$out\",\"ts\":\"$(ts)\"}"
      elif [ "$cur_bv" != "$deployed" ]; then
        write_baseline "$out" "$deployed" "$elig_seed" "$elig_corpus_fp" "$elig_comp_fp" "$elig_sessions"
        baseline_field=" baseline=baseline_reanchored"
        log "baseline_reanchored: $out ($cur_bv -> $deployed)"
        git -C "$PRD_DIR" add vibeloop/baseline.json && git -C "$PRD_DIR" commit -q -m "measure: baseline_reanchored $cur_bv -> $deployed ($(basename "$out"))" -- vibeloop/baseline.json && git -C "$PRD_DIR" push -q 2>/dev/null
        bus "{\"event\":\"baseline-reanchored\",\"from\":\"$cur_bv\",\"to\":\"$deployed\",\"run_dir\":\"$out\",\"ts\":\"$(ts)\"}"
      fi
    fi
  fi
  echo "$(basename "$out")" > "$EVD/LATEST"; [ "$reason" != "new-version" ] && echo $((cal-1)) > "$CAL"
  echo "$(ts) version=$deployed reason=$reason $summary dir=$(basename "$out") $(deploy_ledger_fields "$deploy_outcome" "$deploy_cause" "$deploy_range" "$deployed_sha_field") $DRIFT_FIELD sessions_spent=$ns$lift_field$baseline_field${PROXY_FIELD} $cleanup_field" >> "$MLEDGER"
  log "measure ok: $summary sessions_spent=$ns$lift_field$baseline_field${PROXY_FIELD} $cleanup_field"
fi
# PRD-mcphost-seed-noise-floor: same conditional-pathspec guard as the
# harness-probe-FAIL commit above — noise-floor.json only exists once a
# sweep has actually written it at least once.
final_add_paths=("$EVD" "$PROXY_EVD" vibeloop/measure-ledger.md "$CL")
[ -f "$NOISE_FLOOR" ] && final_add_paths+=(vibeloop/noise-floor.json)
git -C "$PRD_DIR" add "${final_add_paths[@]}" && git -C "$PRD_DIR" commit -q -m "measure: $deployed ($reason) — $(tail -n1 "$MLEDGER" | cut -c21-120)" -- "${final_add_paths[@]}" && git -C "$PRD_DIR" push -q 2>/dev/null
bus "{\"event\":\"measured\",\"version\":\"$deployed\",\"reason\":\"$reason\",\"line\":$(tail -n1 "$MLEDGER" | python3 -c 'import json,sys;print(json.dumps(sys.stdin.read().strip()))'),\"ts\":\"$(ts)\"}"
