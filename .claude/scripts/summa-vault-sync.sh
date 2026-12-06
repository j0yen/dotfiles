#!/usr/bin/env bash
# summa-vault-sync.sh — dual-purpose hook.
#   Claude Code: SessionStart (async, timeout 20).
#   hermes: on_session_start — hermes only accepts nothing or
#     {"context":...} on stdout for that event, so this script prints
#     NOTHING on stdout, ever, in either caller.
#
# Keeps the summa wiki vault (~/Notes) current on every node that runs
# it: clone if absent, `git pull --rebase --autostash` if present, and
# `summa index` if wiki/ actually changed. All observability goes to a
# log file, never stdout: one line per run at $SYNC_LOG, shape
#   <ts> <host> <action> <result>
#
# Never retries in a loop and never pushes — this script only pulls the
# vault forward; summa-commit.service (on the node that owns writes)
# still owns pushing.
#
# Best-effort; silent on stdout on every path.

set -uo pipefail

SUMMA_VAULT="${SUMMA_VAULT:-$HOME/Notes}"
SUMMA_VAULT_REMOTE="${SUMMA_VAULT_REMOTE:-https://github.com/j0yen/notes.git}"
SYNC_LOG="${SYNC_LOG:-$HOME/.cache/summa/sync.log}"
# Resolve the summa binary explicitly — non-interactive ssh sessions and
# the hermes gateway unit's PATH may not include ~/.local/bin.
SUMMA_BIN="${SUMMA_BIN:-$(command -v summa || echo "$HOME/.local/bin/summa")}"

mkdir -p "$(dirname "$SYNC_LOG")" 2>/dev/null || true
host="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo unknown)"

log() {
    # log <action> <result...> — appended to $SYNC_LOG only, never stdout.
    local action="$1"
    shift
    local ts
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '%s %s %s %s\n' "$ts" "$host" "$action" "$*" >>"$SYNC_LOG" 2>/dev/null || true
}

if ! command -v git >/dev/null 2>&1; then
    log "skip" "no-git"
    exit 0
fi

err_file="$(mktemp 2>/dev/null || echo /dev/null)"
cleanup() { [ "$err_file" = "/dev/null" ] || rm -f "$err_file"; }
trap cleanup EXIT

# ---- Vault absent: clone -------------------------------------------------
if [ ! -d "$SUMMA_VAULT" ]; then
    if timeout 60 git clone --quiet --depth 50 "$SUMMA_VAULT_REMOTE" "$SUMMA_VAULT" >/dev/null 2>"$err_file"; then
        log "clone" "ok"
    else
        first_err="$(head -n1 "$err_file" 2>/dev/null | sed -E 's#(https?|ssh|git|file)://[^ '"'"']+#<url>#g; s#git@[^ :]+:[^ ]+#<url>#g; s#(resolve host:) [^ ]+#\1 <host>#g')"
        log "clone" "fail ${first_err:-unknown error}"
    fi
    exit 0
fi

# ---- Vault present but not a git repo: nothing safe to do ----------------
if [ ! -d "$SUMMA_VAULT/.git" ]; then
    log "skip" "not-a-git-repo"
    exit 0
fi

# ---- Vault present and a git repo: pull ----------------------------------
# (A1296 G5) a session-start hook is not a sync writer. It takes the shared writer lock FIRST,
# never waiting, before any other repository command; then it applies the shared gate (another
# writer's merge/rebase in progress, Obsidian in exclusive mode) and only fast-forwards an
# attached branch. `pull --rebase --autostash` here started the 12-01 11:37:01 rebase that left
# carbon ~/Notes detached for four days. It never aborts anything: with --ff-only it starts no
# rebase or merge, so any one in progress belongs to another writer and is left alone (r3).
exec 9>"$SUMMA_VAULT/.git/wm-sync.lock"
if ! flock -n 9; then log "skip" "writer-lock-held"; exit 0; fi

# >>> A1296 notes-writer-gate (generated from plan/proposals/gate/notes-writer-gate.sh by gate/generate.sh; edit there)
# The one coordination boundary every git writer of a Notes checkout applies AFTER taking
# .git/wm-sync.lock and BEFORE any other repository command.
# wm_gate_state <repo>: the first in-progress git operation found, empty when none. A commit, pull
# or merge during one would finish or corrupt another writer's operation, so writers refuse.
wm_gate_state() {
  local s
  for s in MERGE_HEAD rebase-merge rebase-apply CHERRY_PICK_HEAD REVERT_HEAD sequencer BISECT_LOG; do
    if [ -e "$1/.git/$s" ]; then echo "$s"; return 0; fi
  done
  return 0
}
# wm_gate_obsidian_mode <instance>: exclusive | concurrent | unset. The mode file is written only by
# the recovery runbook (J1) from Joe's recorded D4; no file, or any other content, is "unset" and
# every writer behaves as it did before A1296 (no default is applied).
wm_gate_obsidian_mode() {
  local m
  m="$(head -n1 "${MEMORY_SYNC_OBSIDIAN_MODE_FILE:-$HOME/.config/wintermute-memory-sync/$1-obsidian-mode}" 2>/dev/null || true)"
  case "$m" in exclusive|concurrent) echo "$m" ;; *) echo unset ;; esac
}
# wm_gate_obsidian_running: a process whose executable or comm is named obsidian (snap, deb, AppImage
# and flatpak installs all run one; MEMORY_SYNC_OBSIDIAN_PROC overrides the name). Command-line
# text never counts, so a shell or grep that mentions the word is not Obsidian.
wm_gate_obsidian_running() {
  local n="${MEMORY_SYNC_OBSIDIAN_PROC:-obsidian}" d e
  for d in /proc/[0-9]*; do
    e="$(readlink "$d/exe" 2>/dev/null)" || continue
    e="${e% (deleted)}"
    [ "${e##*/}" = "$n" ] && return 0
  done
  pgrep -x -- "$n" >/dev/null 2>&1
}
# wm_gate_defer <instance>: prints the reason and succeeds when this run must not touch the checkout
# (exclusive mode while Obsidian runs); fails otherwise.
wm_gate_defer() {
  if [ "$(wm_gate_obsidian_mode "$1")" = exclusive ] && wm_gate_obsidian_running; then
    echo "obsidian running (mode exclusive)"
    return 0
  fi
  return 1
}
# <<< A1296 notes-writer-gate

busy="$(wm_gate_state "$SUMMA_VAULT")"
if [ -n "$busy" ]; then log "skip" "in-progress-$busy"; exit 0; fi
if why="$(wm_gate_defer notes)"; then log "skip" "deferred ${why}"; exit 0; fi
if ! git --no-optional-locks -C "$SUMMA_VAULT" symbolic-ref -q HEAD >/dev/null 2>&1; then log "skip" "detached-head"; exit 0; fi
# (A1296 r4) no upstream: a pull would only fetch and fail, so nothing is run (no fetch, no ref update).
if ! git --no-optional-locks -C "$SUMMA_VAULT" rev-parse -q --verify '@{upstream}' >/dev/null 2>&1; then log "skip" "no-upstream"; exit 0; fi
before_head="$(git --no-optional-locks -C "$SUMMA_VAULT" rev-parse HEAD 2>/dev/null || true)"
if timeout 45 git -C "$SUMMA_VAULT" pull --ff-only --quiet >/dev/null 2>"$err_file"; then
    log "pull" "ok"
    after_head="$(git --no-optional-locks -C "$SUMMA_VAULT" rev-parse HEAD 2>/dev/null || true)"
    if [ -n "$before_head" ] && [ "$before_head" != "$after_head" ] && [ -x "$SUMMA_BIN" ]; then
        changed="$(git --no-optional-locks -C "$SUMMA_VAULT" diff --name-only "$before_head" "$after_head" -- wiki/ 2>/dev/null)"
        if [ -n "$changed" ]; then
            if SUMMA_VAULT="$SUMMA_VAULT" timeout 60 "$SUMMA_BIN" index >/dev/null 2>&1; then
                log "index" "ok"
            else
                log "index" "fail"
            fi
        fi
    fi
else
    first_err="$(head -n1 "$err_file" 2>/dev/null | sed -E 's#(https?|ssh|git|file)://[^ '"'"']+#<url>#g; s#git@[^ :]+:[^ ]+#<url>#g; s#(resolve host:) [^ ]+#\1 <host>#g')"
    log "pull" "fail ${first_err:-unknown error}"
fi

exit 0
